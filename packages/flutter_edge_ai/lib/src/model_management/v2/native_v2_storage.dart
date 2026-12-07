/// Install storage v2 on a native platform: the store, the root (opened on
/// first use), the installer, the recovery and the records.
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform, visibleForTesting;

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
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
    show excludeFromBackup, hostPlatform, v2FilePath;
import 'package:flutter_edge_ai/src/model_management/v2/v2_storage.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart'
    show edgeAiLog, warnInRelease;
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
    );
  }

  @override
  Future<InstallationDraft?> draftFor(ModelSpec spec) async {
    final InstallationDraft draft;
    try {
      draft = InstallationDraft.of(spec);
    } on ArgumentError {
      return null;
    }
    // A path a manifest of this release cannot hold (a name its URL gave
    // that is not portable) stays on the 2.8 path.
    final probe = draft.manifest(
      sizes: {for (final f in draft.files) f.path: 0},
      installedAt: DateTime.utc(2026),
    );
    if (classifyManifest(probe.installationId, probe.encode())
        is! OwnManifest) {
      return null;
    }
    // Windows: a path the native loaders may not open (MAX_PATH).
    if (_platform == TargetPlatform.windows) {
      final root = await _rootPath();
      for (final file in draft.files) {
        final path = v2FilePath(
          root,
          draft.digest,
          file.path,
          context: p.windows,
        );
        if ('$path.part'.length >= 260) {
          edgeAiLog(
            'Install storage: ${spec.name} stays on the 2.8 path: '
            '$path.part is ${'$path.part'.length} characters (MAX_PATH).',
          );
          return null;
        }
      }
    }
    for (final file in draft.files) {
      // A name the recovery would take for a part.
      if (file.path.endsWith('.part')) return null;
      // Installed already by 2.8 (D3), or a later release's record.
      if (await _legacy.isInstalled(file.path) ||
          await _legacy.isUnknownRecord(file.path)) {
        return null;
      }
    }
    return draft;
  }

  @override
  Future<Map<String, String>?> filesOf(ModelSpec spec) async {
    final String installationId;
    try {
      installationId = InstallationDraft.of(spec).installationId;
    } on ArgumentError {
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
    final digest = installationId.substring(installationId.indexOf(':') + 1);
    return {
      for (final f in stored.manifest.files)
        f.path: v2FilePath(root, digest, f.path),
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
      switch (await _ownManifestOf(
        spec,
        ManifestStore(_store),
        byRecords: false,
      )) {
        final manifest?
            when manifest.state == InstallationState.installed &&
                // Every file of it: a 2.8 install of some of its names may
                // be about to take them (`releaseV2FilesOf`).
                spec.files.every(
                  (f) => manifest.files.any((m) => m.path == f.filename),
                ) =>
          manifest.installationId,
        _ => null,
      };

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
    CancelToken? cancelToken,
    List<void Function(int percent)?> progress = const [],
  }) async => (await _installerOf()).install(
    draft,
    expectedSizes: expectedSizes,
    active: active,
    cancelToken: cancelToken,
    progress: progress,
  );

  @override
  Future<void> removeReplaced(InstallationDraft draft) => _lane.run(() async {
    final manifests = ManifestStore(_store);
    final installed = [
      for (final m in await manifests.readAll())
        if (m case OwnManifest(
          :final manifest,
        ) when manifest.state == InstallationState.installed)
          manifest,
    ];
    for (final id in replacedInstallations(draft, installed)) {
      final digest = id.substring(id.indexOf(':') + 1);
      // An install of it that runs now publishes again.
      if (_busy.contains(digest)) continue;
      await manifests.delete(id);
      // A file still open (Windows) stays: the sweep at the next start
      // deletes a directory no manifest names.
      final dir = Directory(
        v2FilePath(await _rootPath(), id.substring(id.indexOf(':') + 1), ''),
      );
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } on FileSystemException catch (e) {
        warnInRelease(
          'Install storage: ${dir.path} could not be deleted ($e); the next '
          'start deletes it.',
        );
      }
    }
  });

  @override
  Future<void> release(Set<String> names) => _lane.runOrJoin(() async {
    for (final name in names) {
      await _forgetName(name);
    }
  });

  @override
  Future<void> releaseFilesOf(ModelSpec spec) async {
    String? installs;
    final names = <String>{};
    for (final file in spec.files) {
      if (file.source case FileSource(:final path)) {
        try {
          installs ??= p.join(await _rootPath(), 'installs');
        } on Object {
          // No root: no file of it is under it.
        }
        if (installs != null && p.isWithin(installs, path)) continue;
      }
      names.add(file.filename);
    }
    await release(names);
  }

  @override
  Future<Set<String>> uninstall(ModelSpec spec) => _lane.runOrJoin(() async {
    final manifests = ManifestStore(_store);
    final manifest = await _ownManifestOf(spec, manifests);
    if (manifest == null) return const <String>{};
    // Before the manifest goes: a root that cannot open keeps it.
    final root = await _rootPath();
    final id = manifest.installationId;
    await manifests.delete(id);
    final digest = id.substring(id.indexOf(':') + 1);
    if (_busy.contains(digest)) {
      warnInRelease(
        'Install storage: ${manifest.displayName} was uninstalled while an '
        'install of it runs; that install installs it again.',
      );
    } else {
      await _deleteBytes(Directory(v2FilePath(root, digest, '')));
    }
    return {for (final f in manifest.files) f.path};
  });

  /// [spec]'s own manifest: by the installation id its sources give; else
  /// by where its files are (each a [FileSource], as a spec restored after
  /// a restart has them, or, with [byRecords], the location of its record of
  /// that name, as for a spec of another source or one rebuilt from the
  /// records): the one installation of [spec]'s role in one of those
  /// directories that lists every file of it. A restored file can be in
  /// another installation's directory (the record of a name is the later
  /// install's), so every directory is a candidate; one installation per
  /// role holds a main file (7.5), so two are not. Null when none is.
  ///
  /// [byRecords] is the uninstall's: an installation of the spec's names and
  /// role is that model's slot, whatever its source, as a 2.8 file of the
  /// name was. Not an activation's: a spec the 2.8 path installed (bundled,
  /// the MAX_PATH rule) must not take the installation its install is about
  /// to take the names from. The root is opened once the spec has a file
  /// path or a record somewhere; one that cannot open is none.
  Future<InstallationManifest?> _ownManifestOf(
    ModelSpec spec,
    ManifestStore manifests, {
    bool byRecords = true,
  }) async {
    try {
      final stored = await manifests.read(
        InstallationDraft.of(spec).installationId,
      );
      if (stored is OwnManifest) return stored.manifest;
    } on ArgumentError {
      // A source install storage v2 does not install from: maybe restored.
    }
    final paths = <String>[
      for (final file in spec.files)
        if (file.source case FileSource(:final path))
          path
        else if (byRecords)
          ?(await records.loadModel(file.filename))?.v2Path,
    ];
    if (paths.isEmpty) return null;
    final String root;
    try {
      root = await _rootPath();
    } on Object catch (e) {
      warnInRelease(
        'Install storage: the install root could not be opened ($e); files '
        'of ${spec.name} there, if any, are not matched to their '
        'installation this time (an activation names none, an uninstall '
        'leaves them).',
      );
      return null;
    }
    final installs = p.join(root, 'installs');
    final role = installationRoleOf(spec);
    final ids = {
      for (final path in paths)
        if (p.isWithin(installs, path))
          '$role:${p.split(p.relative(path, from: installs)).first}',
    };
    final candidates = [
      for (final stored in await manifests.readAll())
        if (stored case OwnManifest(:final manifest)
            when ids.contains(manifest.installationId) &&
                spec.files.every(
                  (f) => manifest.files.any((m) => m.path == f.filename),
                ))
          manifest,
    ];
    return candidates.length == 1 ? candidates.single : null;
  }

  /// The installations an install writes now: their bytes stay, as it
  /// publishes them again. A part kept for reuse is not one.
  Set<String> get _busy => _installer?.inFlightDigests ?? const <String>{};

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
      final digest = manifest.installationId.substring(
        manifest.installationId.indexOf(':') + 1,
      );
      final rest = [
        for (final f in manifest.files)
          if (f.path != name) f,
      ];
      final FileSystemEntity bytes;
      if (rest.isEmpty) {
        await manifests.delete(manifest.installationId);
        bytes = Directory(v2FilePath(await _rootPath(), digest, ''));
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
          ),
        );
        bytes = File(v2FilePath(await _rootPath(), digest, name));
      }
      if (!_busy.contains(digest)) await _deleteBytes(bytes);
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
  Future<void> dropUninstalled() => dropUninstalledInstalls(
    store: _store,
    root: _rootPath,
    lane: _lane,
    ownsRoot: _ownRoot,
    installing: () => _installer?.installingDigests ?? const {},
  );

  @override
  Future<void> recover() => recoverV2Installs(
    store: _store,
    root: _rootPath,
    lane: _lane,
    replay: _replay,
    partIsHeld: _partIsHeld,
    ownsRoot: _ownRoot,
    installing: () => _installer?.installingDigests ?? const {},
  );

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
