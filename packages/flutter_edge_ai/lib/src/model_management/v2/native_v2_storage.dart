/// Install storage v2 on a native platform: the store, the root (opened on
/// first use), the installer, the recovery and the records.
library;

import 'package:flutter_edge_ai/src/model_management/model_leases.dart'
    show ModelLeases;
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform, visibleForTesting;

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model.dart' show ModelFileType;
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart'
    show canonicalSource;
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show foreignRecordMessage;
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/manifest_model_repository.dart';
import 'package:flutter_edge_ai/src/model_management/v2/replacement.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_install.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_recovery.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show
        excludeFromBackup,
        hostPlatform,
        installationDirName,
        v2FilePath,
        v2InstallsDir;
import 'package:flutter_edge_ai/src/model_management/v2/v2_storage.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:path/path.dart' as p;

/// [V2Storage] over [store] and the 2.8 records in [legacy].
final class NativeV2Storage implements V2Storage {
  NativeV2Storage({
    required this._store,
    required this._legacy,
    required this._lane,
    required this._fetch,
    required this._openRoot,
    required this._replay,
    required this._partIsHeld,
    required this._forgetLegacy,
    this._legacyCopy,
    TargetPlatform? platform,
  }) : _platform = platform ?? hostPlatform();

  final TargetPlatform _platform;
  final InstallStateStore _store;
  final ModelRepository _legacy;
  final LifecycleLane _lane;
  final PartFetch _fetch;
  final Future<String> Function() _openRoot;
  final Future<bool> Function() _replay;
  final Future<bool?> Function(String partPath) _partIsHeld;

  /// Forgets the 2.8 record of a name, and core's copy under it (never an
  /// app's `fromFile` file): a name is either 2.8 or install storage v2.
  final Future<void> Function(String name) _forgetLegacy;

  /// Core's 2.8 copy of a name, which an install of the same source takes
  /// over (`legacyCopyOf`).
  final Future<LegacyCopy?> Function(String name)? _legacyCopy;

  /// The root, once opened: a failure is not kept, the next use tries again.
  String? _root;
  V2Install? _installer;

  /// The records core reads: every installed manifest's files, then [legacy].
  @override
  late final ManifestModelRepository records = ManifestModelRepository(
    legacy: _legacy,
    store: _store,
    root: _rootPath,
    forgetName: (id) => _lane.runOrJoin(() => _forgetName(id)),
  );

  Future<String> _rootPath() async => _root ??= await _openRoot();

  Future<V2Install> _installerOf() async {
    final root = await _rootPath();
    return _installer ??= V2Install(
      store: _store,
      root: root,
      lane: _lane,
      fetch: _fetch,
      excludeFromBackup: excludeFromBackup,
      legacyCopy: _legacyCopy,
    );
  }

  @override
  Future<InstallationDraft?> draftFor(ModelSpec spec) async {
    final InstallationDraft draft;
    try {
      draft = InstallationDraft.of(spec);
    } on UnsupportedError {
      return null;
    }
    Never refuse(String why) => throw ModelStorageException(
      '${spec.name} was not installed: $why. Nothing was downloaded.',
      null,
      'install',
    );
    // A name its URL gave that a manifest cannot hold (on Windows, one
    // Windows cannot hold).
    final probe = draft.manifest(
      sizes: {for (final f in draft.files) f.path: 0},
      installedAt: DateTime.utc(2026),
    );
    if (classifyManifest(probe.installationId, probe.encode())
        case CorruptManifest(:final reason)) {
      refuse('a file name of it cannot be stored ($reason)');
    }
    for (final file in draft.files) {
      // A name the recovery would take for a part.
      if (file.path.endsWith('.part')) {
        refuse(
          '${file.path} ends in .part, which install storage keeps for '
          'partial downloads',
        );
      }
      // A later release's record of the name.
      if (await _legacy.isUnknownRecord(file.path)) {
        refuse(
          '${file.path} was installed by a newer version of the app; '
          'uninstall it there first',
        );
      }
    }
    // Windows: a path the native loaders may not open (MAX_PATH).
    if (_platform == TargetPlatform.windows) {
      final root = await _rootPath();
      for (final file in draft.files) {
        final part =
            '${v2FilePath(root, draft.installationId, file.path, context: p.windows)}.part';
        if (part.length >= 260) {
          refuse(
            'its path $part is ${part.length} characters, and Windows '
            'opens no path of 260 or more (MAX_PATH); install it under a '
            'shorter file name',
          );
        }
      }
    }
    return draft;
  }

  @override
  Future<Map<String, String>?> filesOf(ModelSpec spec) async {
    final String installationId;
    try {
      installationId = InstallationDraft.of(spec).installationId;
    } on Error catch (e) {
      // Stays on the 2.8 path, or no install can hold it: none.
      if (e is! UnsupportedError && e is! ArgumentError) rethrow;
      return null;
    }
    return filesOfInstallation(installationId);
  }

  @override
  Future<Map<String, String>?> filesOfInstallation(
    String installationId,
  ) async {
    final stored = await ManifestStore(_store).read(installationId);
    if (stored is! OwnManifest ||
        stored.manifest.state != InstallationState.installed) {
      return null;
    }
    final root = await _rootPath();
    return {
      for (final f in stored.manifest.files)
        f.path: v2FilePath(root, installationId, f.path),
    };
  }

  @override
  Future<Map<String, ModelSource>?> sourcesOfInstallation(
    String installationId,
  ) async {
    final stored = await ManifestStore(_store).read(installationId);
    if (stored is! OwnManifest ||
        stored.manifest.state != InstallationState.installed) {
      return null;
    }
    return manifestSources(stored.manifest);
  }

  @override
  Future<String?> installationOf(ModelSpec spec) async =>
      // Not a built-in OS model's: its active identity names no
      // installation (one carrier is one slot: an install under another
      // model type replaces it).
      spec is InferenceModelSpec && spec.fileType == ModelFileType.builtIn
      ? null
      : switch (await _ownManifestOf(
          spec,
          ManifestStore(_store),
          byRecords: false,
        )) {
          final manifest? when manifest.state == InstallationState.installed =>
            manifest.installationId,
          _ => null,
        };

  @override
  Future<ModelInfo?> legacyRecordOf(String name) => _legacy.loadModel(name);

  @override
  Future<void> forgetLegacyRecord(String name) =>
      _lane.runOrJoin(() => _forgetLegacy(name));

  @override
  Future<String?> installationListing(String role, List<String> names) async {
    final matches = [
      for (final stored in await ManifestStore(_store).readAll())
        if (stored case OwnManifest(:final manifest)
            when manifest.role == role &&
                manifest.state == InstallationState.installed &&
                names.every((n) => manifest.files.any((f) => f.path == n)))
          manifest,
    ];
    if (matches.length != 1) return null;
    final match = matches.single;
    // A 2.8 record of one of the names from another source (written while
    // the app was downgraded, or kept for the active model an install of
    // another source did not replace) says the identity is that model.
    final sources = manifestSources(match);
    for (final name in names) {
      final record = await _legacy.loadModel(name);
      if (record != null &&
          (record.source is FileSource ||
              canonicalSource(record.source) !=
                  canonicalSource(sources[name]!))) {
        return null;
      }
    }
    return match.installationId;
  }

  @override
  Future<Map<String, int>> readyFiles(
    InstallationDraft draft, {
    Map<String, int> expectedSizes = const {},
  }) async =>
      (await _installerOf()).readyFiles(draft, expectedSizes: expectedSizes);

  @override
  Future<InstallationManifest> install(
    InstallationDraft draft, {
    Map<String, int> expectedSizes = const {},
    List<ModelSpec> active = const [],
    bool activates = true,
    String? token,
    CancelToken? cancelToken,
    List<void Function(int percent)?> progress = const [],
  }) async => (await _installerOf()).install(
    draft,
    expectedSizes: expectedSizes,
    active: active,
    activates: activates,
    token: token,
    cancelToken: cancelToken,
    progress: progress,
  );

  @override
  Future<void> removeReplaced(
    InstallationDraft draft, {
    List<ModelSpec> Function()? active,
  }) => _lane.run(() async {
    final manifests = ManifestStore(_store);
    final installed = {
      for (final m in await manifests.readAll())
        if (m case OwnManifest(
          :final manifest,
        ) when manifest.state == InstallationState.installed)
          manifest.installationId: manifest,
    };
    // Gone already (a later install replaced it, or an uninstall): it
    // replaces nothing.
    final own = installed[draft.installationId];
    if (own == null) return;
    final root = await _rootPath();
    for (final id in replacedInstallations(draft, installed.values)) {
      // Only an earlier install is replaced: of two installs of one slot
      // that ran at once, the later published one stays. One an install
      // writes now publishes again. One an active model reads stays (the
      // one made active last keeps its files): asked right before the
      // delete, with no wait between, as an activation does not wait for
      // this step.
      // One a lease holds stays too, until its uninstall (design 6.2).
      if (!installed[id]!.installedAt.isBefore(own.installedAt) ||
          _busy.contains(installationDirName(id)) ||
          ModelLeases.holds(id) ||
          (active?.call() ?? const []).any(
            (s) => specReadsInstallation(s, id, root),
          )) {
        continue;
      }
      // The install is complete (decision J): a failure here is said, and
      // the old installation stays until the next replacement or uninstall.
      try {
        await manifests.delete(id);
        // A file still open (Windows) stays: the sweep at the next start
        // deletes a directory no manifest names.
        await _deleteBytes(Directory(v2FilePath(root, id, '')));
      } on Object catch (e) {
        warnInRelease(
          'Install storage: ${installed[id]!.displayName}, replaced by '
          '${draft.displayName}, could not be removed ($e).',
        );
      }
    }
    // A name is either 2.8 or install storage v2: the 2.8 records of the
    // names it took go, with core's copies, as a 2.8 install replaced the
    // file under its name. The install is complete (decision J): a failure
    // here is said, and the record stays for its uninstall to take.
    // A 2.8 file an active model still reads (installed with
    // `install(activate: false)`) stays until the next start (C3), which
    // restores that model from this installation first.
    final installs = p.join(root, v2InstallsDir);
    final readers = active?.call() ?? const <ModelSpec>[];
    for (final file in draft.files) {
      if (readers.any(
        (m) => m.files.any(
          (f) =>
              f.filename == file.path &&
              f.source is FileSource &&
              !p.isWithin(installs, (f.source as FileSource).path),
        ),
      )) {
        continue;
      }
      try {
        await _forgetLegacy(file.path);
      } on Object catch (e) {
        warnInRelease(
          'Install storage: the earlier record of ${file.path} could not be '
          'removed ($e).',
        );
      }
    }
  });

  @override
  Future<void> clearFor(ModelSpec spec) => _lane.run(() async {
    final manifests = ManifestStore(_store);
    final names = {for (final f in spec.files) f.filename};
    final role = installationRoleOf(spec);
    final slot = slotOf(spec);
    final held = [
      for (final m in await manifests.readAll())
        if (m case OwnManifest(
          :final manifest,
        ) when manifest.files.any((f) => names.contains(f.path)))
          manifest,
    ];
    for (final manifest in held) {
      if (manifest.role != role || manifestSlotOf(manifest) != slot) {
        final name = manifest.files
            .firstWhere((f) => names.contains(f.path))
            .path;
        throw StateError(
          '$name belongs to ${manifest.displayName}; uninstall it first.',
        );
      }
    }
    // Every lease first: none is removed when a later one is held.
    for (final manifest in held) {
      ModelLeases.refuse(
        installationId: manifest.installationId,
        what: 'Uninstalling ${manifest.displayName}',
      );
    }
    for (final manifest in held) {
      await _uninstallManifest(manifests, manifest);
    }
  });

  @override
  Future<StoredManifest?> storedManifest(String installationId) =>
      ManifestStore(_store).read(installationId);

  @override
  Future<List<InstallationManifest>> manifests() async => [
    for (final stored in await ManifestStore(_store).readAll())
      if (stored case OwnManifest(:final manifest)) manifest,
  ];

  @override
  Future<bool> uninstallInstallation(String installationId) =>
      _lane.runOrJoin(() async {
        final manifests = ManifestStore(_store);
        final stored = await manifests.read(installationId);
        if (stored is! OwnManifest) return false;
        await _uninstallManifest(manifests, stored.manifest);
        return true;
      });

  /// The carrier is the slot (design 7.5, new first): the new manifest is
  /// put, then every other own installation of the carrier goes (the same
  /// model installed before under another model type). A later release's
  /// manifest at its id is kept and nothing is written: there are no bytes
  /// to protect, and it may say more than this release would.
  @override
  Future<bool> publishFileless(
    ModelSpec spec, {
    ({String name, String variant})? catalog,
  }) => _lane.runOrJoin(() async {
    final draft = InstallationDraft.fileless(spec);
    final carrier = filelessCarrier(spec as InferenceModelSpec);
    final manifests = ManifestStore(_store);
    // A later release's installation of the carrier, under any model type,
    // holds the slot: nothing is written beside it.
    if ((await manifests.readAll()).any(
      (m) => m is ForeignManifest && _carrierInRaw(m.raw) == carrier,
    )) {
      return false;
    }
    switch (await manifests.read(draft.installationId)) {
      case ForeignManifest():
        return false;
      case OwnManifest(:final manifest):
        // Installed already: a catalog install pins it (13.3), an app's
        // reinstall keeps its pin, another catalog's is refused.
        final pinned = manifest.catalog;
        if (catalog != null && catalog != pinned) {
          if (pinned != null && pinned.name != catalog.name) {
            throw ModelStorageException(
              '${spec.name} was not installed: it is installed from '
                  "${pinned.name}'s catalog (${pinned.variant}), so it runs "
                  "only on that catalog's provider. Uninstall it first, then "
                  "install it from ${catalog.name}'s catalog.",
              null,
              'catalogPin',
            );
          }
          await manifests.put(manifest.withCatalog(catalog));
        }
      case CorruptManifest() || null:
        await manifests.put(
          (catalog == null ? draft : draft.fromCatalog(catalog)).manifest(
            sizes: const {},
            installedAt: DateTime.now(),
          ),
        );
    }
    for (final stored in await manifests.readAll()) {
      if (stored case OwnManifest(:final manifest)
          when manifest.installationId != draft.installationId &&
              manifest.files.isEmpty &&
              filelessCarrierOf(manifest) == carrier) {
        await manifests.delete(manifest.installationId);
      }
    }
    return true;
  });

  @override
  Future<PinnedInstallation?> pinOf(
    ModelSpec spec, {
    bool forLoad = false,
  }) async {
    final manifest = await _ownManifestOf(
      spec,
      ManifestStore(_store),
      byRecords: false,
      strict: forLoad,
    );
    // Its pin holds in every state it records: a damaged installation still
    // runs only on its catalog's provider (a file model's own checks refuse
    // a missing file), for a built-in OS model as for a file model.
    if (manifest == null) return null;
    if (manifest.catalog case (:final name, :final variant)) {
      return (
        installationId: manifest.installationId,
        pin: (name: name, variant: variant),
      );
    }
    return null;
  }

  /// Refuses a load whose installation's pin cannot be known, saying the
  /// way out ([remedy]).
  Never _unknownPin(ModelSpec spec, String id, String why, String remedy) =>
      throw StateError(
        '${spec.name}: its installation $id $why, so whether it runs only on '
        "a catalog's provider is not known, and it is not loaded. $remedy",
      );

  /// Refused with [ModelStorageException], before anything goes, when a
  /// later release's manifest has the carrier [name].
  @override
  Future<Set<String>> uninstallFileless(
    Set<String> installationIds, {
    Future<void> Function(Set<String> present)? before,
  }) => _lane.runOrJoin(() async {
    final manifests = ManifestStore(_store);
    final present = {
      for (final id in installationIds)
        if (await manifests.read(id) case OwnManifest(
          :final manifest,
        ) when manifest.files.isEmpty)
          id,
    };
    if (present.isEmpty) return present;
    await before?.call(present);
    for (final id in present) {
      await manifests.delete(id);
    }
    return present;
  });

  @override
  Future<Set<String>> checkFilelessUninstall(
    String name,
  ) => _lane.runOrJoin(() async {
    final own = <String>{};
    for (final stored in await ManifestStore(_store).readAll()) {
      switch (stored) {
        case ForeignManifest(:final raw) when _carrierInRaw(raw) == name:
          throw ModelStorageException(
            foreignRecordMessage(name),
            null,
            'uninstall',
          );
        case OwnManifest(:final manifest)
            when manifest.files.isEmpty && filelessCarrierOf(manifest) == name:
          own.add(manifest.installationId);
        case CorruptManifest(:final raw, :final reason)
            when _carrierInRaw(raw) == name:
          warnInRelease(
            'Install storage: an installation of $name '
            '(${stored.installationId}) cannot be read ($reason); it is kept.',
          );
        default:
          break;
      }
    }
    return own;
  });

  /// The carrier a stored value names when it reads as JSON
  /// ([filelessCarrierIn]), else null.
  static String? _carrierInRaw(String raw) {
    try {
      return switch (jsonDecode(raw)) {
        final Map<String, dynamic> json => filelessCarrierIn(json['identity']),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  @override
  Future<Set<String>> uninstall(ModelSpec spec) => _lane.runOrJoin(() async {
    final manifests = ManifestStore(_store);
    // A built-in OS model's installation has no bytes: its manifest goes,
    // the root never opened.
    if (spec case InferenceModelSpec(fileType: ModelFileType.builtIn)) {
      final id = InstallationDraft.fileless(spec).installationId;
      if (await manifests.read(id) is OwnManifest) await manifests.delete(id);
      return const <String>{};
    }
    final manifest = await _ownManifestOf(spec, manifests);
    if (manifest == null) return const <String>{};
    await _uninstallManifest(manifests, manifest);
    return {for (final f in manifest.files) f.path};
  });

  /// In a lane step: [manifest] and its directory go. Its bytes stay while
  /// an install of it runs (that install publishes them again). The root
  /// is opened before the manifest goes: one that cannot open keeps it.
  Future<void> _uninstallManifest(
    ManifestStore manifests,
    InstallationManifest manifest,
  ) async {
    final id = manifest.installationId;
    ModelLeases.refuse(
      installationId: id,
      what: 'Uninstalling ${manifest.displayName}',
    );
    final root = await _rootPath();
    await manifests.delete(id);
    if (_busy.contains(installationDirName(id))) {
      warnInRelease(
        'Install storage: ${manifest.displayName} was uninstalled while an '
        'install of it runs; that install installs it again.',
      );
    } else {
      await _deleteBytes(Directory(v2FilePath(root, id, '')));
    }
  }

  /// [spec]'s own manifest: by the installation id its sources give; else
  /// by where its files are (each a [FileSource], as a spec restored after a
  /// restart or a `fromFile` of the paths core gave has them, or, with
  /// [byRecords], the location of its record of that name, as for a spec
  /// whose URL changed since): the one installation of [spec]'s role in one
  /// of those directories that lists every file of it. Null when none is.
  ///
  /// [byRecords] is the uninstall's, not an activation's: a spec the 2.8
  /// path installs (`fromFile` elsewhere, bundled) is not the installation
  /// of its names. The root is opened only once the spec has a file path
  /// or a record; one that cannot open is none, said in release builds.
  Future<InstallationManifest?> _ownManifestOf(
    ModelSpec spec,
    ManifestStore manifests, {
    bool byRecords = true,
    bool strict = false,
  }) async {
    // [strict]: one that cannot be read is refused, not "none".
    InstallationManifest? own(String id, StoredManifest? stored) =>
        switch (stored) {
          OwnManifest(:final manifest) => manifest,
          CorruptManifest(:final reason) when strict => _unknownPin(
            spec,
            id,
            'cannot be read ($reason)',
            'Install it again.',
          ),
          ForeignManifest() when strict => _unknownPin(
            spec,
            id,
            'was written by a newer version of the app',
            // A reinstall keeps a newer release's manifest, and an uninstall
            // refuses it: only that release can load it.
            'Update the app to load it.',
          ),
          _ => null,
        };
    // A built-in OS model's installation, by its id alone: never another
    // installation of files named like its carrier.
    if (spec case InferenceModelSpec(fileType: ModelFileType.builtIn)) {
      final id = InstallationDraft.fileless(spec).installationId;
      return own(id, await manifests.read(id));
    }
    try {
      final id = InstallationDraft.of(spec).installationId;
      if (own(id, await manifests.read(id)) case final manifest?) {
        return manifest;
      }
    } on Error catch (e) {
      // A source install storage v2 does not install from: maybe restored.
      if (e is! UnsupportedError && e is! ArgumentError) rethrow;
    }
    final paths = <String>[
      for (final file in spec.files)
        if (file.source case FileSource(:final path))
          path
        // Not a name with a 2.8 record of the spec's role: that record may
        // be the spec's (a model PR 2c keeps beside an installation of
        // another source).
        else if (byRecords &&
            (await _legacy.loadModel(file.filename))?.type.name !=
                installationRoleOf(spec))
          ?(await records.loadModel(file.filename))?.v2Path,
    ];
    if (paths.isEmpty) return null;
    final String root;
    try {
      root = await _rootPath();
    } on Object catch (e) {
      if (strict) {
        throw StateError(
          '${spec.name}: the install root could not be opened ($e), so its '
          'installation is not known, and it is not loaded.',
        );
      }
      warnInRelease(
        'Install storage: the install root could not be opened ($e); files '
        'of ${spec.name} there, if any, are not matched to their '
        'installation this time (an activation names none, an uninstall '
        'leaves them).',
      );
      return null;
    }
    final installs = p.join(root, v2InstallsDir);
    final dirs = {
      for (final path in paths)
        if (p.isWithin(installs, path))
          p.split(p.relative(path, from: installs)).first,
    };
    final role = installationRoleOf(spec);
    final all = await manifests.readAll();
    if (strict) {
      // One of these directories whose manifest cannot be read: it may be
      // the spec's.
      for (final stored in all) {
        if (stored is! OwnManifest &&
            dirs.contains(installationDirName(stored.installationId))) {
          own(stored.installationId, stored);
        }
      }
    }
    final candidates = [
      for (final stored in all)
        if (stored case OwnManifest(:final manifest)
            when manifest.role == role &&
                dirs.contains(installationDirName(manifest.installationId)) &&
                spec.files.every(
                  (f) => manifest.files.any((m) => m.path == f.filename),
                ))
          manifest,
    ];
    return candidates.length == 1 ? candidates.single : null;
  }

  /// The installations an install writes now: their bytes stay, as it
  /// publishes them again. A part kept for reuse is not one.
  Set<String> get _busy => _installer?.inFlightDirs ?? const <String>{};

  /// In a lane step: every installed own manifest listing [name] loses that
  /// file, its bytes there with it, and keeps every other (design 9.3 (a));
  /// one left with no file goes, with its directory. An installation an
  /// install writes now keeps its bytes. The manifest is written first:
  /// bytes that cannot be deleted (Windows keeps an open file) are said in
  /// release builds and left for the sweep at the next start.
  Future<void> _forgetName(String name) async {
    final manifests = ManifestStore(_store);
    for (final stored in await manifests.readAll()) {
      if (stored is! OwnManifest) continue;
      final manifest = stored.manifest;
      if (!manifest.files.any((f) => f.path == name)) continue;
      final id = manifest.installationId;
      final rest = [
        for (final f in manifest.files)
          if (f.path != name) f,
      ];
      final FileSystemEntity bytes;
      if (rest.isEmpty) {
        await manifests.delete(manifest.installationId);
        bytes = Directory(v2FilePath(await _rootPath(), id, ''));
      } else {
        await manifests.put(
          InstallationManifest(
            installationId: manifest.installationId,
            role: manifest.role,
            displayName: manifest.displayName,
            state: manifest.state,
            rev: manifest.rev + 1,
            identity: manifest.identity,
            installedAt: manifest.installedAt,
            files: rest,
            catalog: manifest.catalog,
          ),
        );
        bytes = File(v2FilePath(await _rootPath(), id, name));
      }
      if (!_busy.contains(installationDirName(id))) await _deleteBytes(bytes);
    }
  }

  static Future<void> _deleteBytes(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } on FileSystemException catch (e) {
      warnInRelease(
        'Install storage: ${entity.path} could not be deleted ($e); the next '
        'start deletes it.',
      );
    }
  }

  @override
  Future<void> dropUninstalled() async {
    await dropUninstalledInstalls(
      store: _store,
      root: _rootPath,
      lane: _lane,
      ownsRoot: _ownRoot,
      installing: () => _installer?.installingDirs ?? const {},
    );
    // Before the active models are restored: they read what it leaves.
    await _settleLegacyNames();
  }

  @override
  Future<void> recover() async {
    await recoverV2Installs(
      store: _store,
      root: _rootPath,
      lane: _lane,
      replay: _replay,
      partIsHeld: _partIsHeld,
      ownsRoot: _ownRoot,
      installing: () => _installer?.installingDirs ?? const {},
    );
  }

  /// A name is either 2.8 or install storage v2 (PR 2c, C3): at start,
  /// before the active models are restored, the 2.8 record of a name an
  /// installed manifest lists, of the manifest's role and from its source,
  /// goes with core's copy (`forgetLegacyName`'s rules), in one lane step:
  /// left by a process death between an install's publish and its forget,
  /// or the same model 2.8 wrote while the app was downgraded. Not when the
  /// installation's own file of the name is not there (an optional file a
  /// death kept from moving in). A record of another source (a model a
  /// downgraded 2.8 installed) stays: its identity is never restored onto
  /// this installation (C2). So does one of another role: another model's,
  /// which this installation never took over (a takeover is of its own
  /// role), and which `removeReplaced` keeps while an active model reads it.
  /// Such a model is not restored at start while an installation holds its
  /// name (C2 finds none of its role, and the name answers from install
  /// storage v2); its record and file stay for its own uninstall
  /// (`deleteModel` takes a 2.8 record of the spec's source and role only). Nothing here goes by the clock,
  /// and no installation is removed. Under the sentinel and the root lock,
  /// as the sweep; a failure is said in release builds.
  Future<void> _settleLegacyNames() async {
    if (await _store.read(rootSentinelKey) == null || !await _ownRoot()) {
      return;
    }
    await _lane.run(() async {
      final root = await _rootPath();
      for (final stored in await ManifestStore(_store).readAll()) {
        if (stored case OwnManifest(
          :final manifest,
        ) when manifest.state == InstallationState.installed) {
          final sources = manifestSources(manifest);
          for (final file in manifest.files) {
            try {
              final record = await _legacy.loadModel(file.path);
              if (record == null ||
                  record.type.name != manifest.role ||
                  record.source is FileSource ||
                  canonicalSource(record.source) !=
                      canonicalSource(sources[file.path]!) ||
                  !await File(
                    v2FilePath(root, manifest.installationId, file.path),
                  ).exists()) {
                continue;
              }
              await _forgetLegacy(file.path);
            } on Object catch (e) {
              warnInRelease(
                'Install storage: the 2.8 record of ${file.path} could not '
                'be removed ($e).',
              );
            }
          }
        }
      }
    });
  }

  /// The roots this process holds the lock of, kept open for its life: an
  /// exclusive lock on `<root>/.lock` says no other running instance of the
  /// app sweeps it. Per isolate, while a POSIX lock is per process: a second
  /// engine in one process (unsupported, Q11) would hold it too, and closing
  /// its own descriptor of the file would release this one's.
  static final _locks = <String, RandomAccessFile>{};

  Future<bool> _ownRoot() async {
    final root = await _rootPath();
    if (_locks.containsKey(root)) return true;
    final file = await File(p.join(root, '.lock')).open(mode: FileMode.append);
    try {
      await file.lock(FileLock.exclusive);
    } on FileSystemException catch (e) {
      await file.close();
      if (!lockHeldElsewhere(e, platform: _platform)) {
        warnInRelease(
          'Install storage: the lock on ${file.path} could not be taken ($e); '
          'installs are neither checked nor swept this run.',
        );
      }
      return false;
    }
    _locks[root] = file;
    return true;
  }
}

/// Whether [error], from a non-blocking lock, says another process holds
/// the lock (Windows `ERROR_LOCK_VIOLATION`; POSIX `EAGAIN` or `EACCES`),
/// not that locking failed (`ENOLCK` on a network home, a refusal).
@visibleForTesting
bool lockHeldElsewhere(
  FileSystemException error, {
  required TargetPlatform platform,
}) {
  final code = error.osError?.errorCode;
  return switch (platform) {
    TargetPlatform.windows => code == 33,
    TargetPlatform.macOS || TargetPlatform.iOS => code == 35 || code == 13,
    _ => code == 11 || code == 13,
  };
}
