/// The install transaction of install storage v2 (design 7.2, as cut down
/// for PR 2: no journal). Native only.
///
/// 1. Plan, a lane step: which files are installed intact already (skipped)
///    and which are transferred; the root sentinel (7.3 step 0) before the
///    first installation directory is created.
/// 2. Transfer, outside the lane: each file into its deterministic part,
///    `i/<8 hex>/<file>.part`.
/// 3. Publish, a lane step: the skipped files are still there, every part
///    has the size it was written with and the one expected, each part is
///    renamed to its final name, and the manifest is written: the publish
///    point.
///
/// A failure or cancel before the manifest deletes what this attempt wrote
/// (its parts, and the files it renamed); what an earlier install published
/// stays. A process death leaves only bytes no manifest names, which the
/// sweep at the next start deletes (7.3). A second install of an
/// installation that is being installed joins the first at its plan.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/src/model_management/utils/file_sha256.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show activeFileKept, activeFileRefusal;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/handlers/fetched_file.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart'
    show canonicalSource;
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/replacement.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show installationDirName, v2FilePath, v2InstallsDir;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:path/path.dart' as p;

/// Writes [source]'s bytes to [partPath] (`NetworkSourceHandler.fetchTo`,
/// `fetchAssetTo`).
typedef PartFetch =
    Future<FetchedFile> Function(
      ModelSource source,
      String partPath, {
      CancelToken? cancelToken,
      void Function(int percent)? onProgress,
    });

/// The store key that makes the store authoritative over `i/` (7.3
/// step 0; stored as `fea_v2_root` under the store's namespace), and its
/// value.
const String rootSentinelKey = 'root';
const String rootSentinelValue = '{"schema":1}';

/// Core's 2.8 copy of a file name, the source and role (`inference`,
/// `embedding`, `stt`, `tts`) its record names, and whether it may be moved
/// (not on Windows) (`legacyCopyOf`): what an install of the same source and
/// role takes over.
typedef LegacyCopy = ({
  String path,
  ModelSource source,
  String role,
  bool movable,
});

/// Installs [InstallationDraft]s under one v2 root.
final class V2Install {
  V2Install({
    required InstallStateStore store,
    required this._root,
    required this._lane,
    required this._fetch,
    required this._excludeFromBackup,
    this._legacyCopy,
    DateTime Function()? now,
  }) : _store = store,
       _manifests = ManifestStore(store),
       _now = now ?? DateTime.now;

  final InstallStateStore _store;
  final ManifestStore _manifests;
  final String _root;
  final LifecycleLane _lane;
  final PartFetch _fetch;

  /// Flags an installation's directory as excluded from backup, right after
  /// its plan creates it and before any file is written into it (D3); a
  /// failure refuses the install (`excludeFromBackup` of the v2 root).
  final Future<void> Function(String directory) _excludeFromBackup;

  /// Core's 2.8 copy of a name, which a file of the same source takes over
  /// instead of downloading; null in tests that have no 2.8 records.
  final Future<LegacyCopy?> Function(String name)? _legacyCopy;
  final DateTime Function() _now;

  /// The installs between their plan and their end, by installation id:
  /// another install of one of them joins it at its plan, a lane step.
  final _inFlight = <String, Completer<InstallationManifest>>{};

  /// Parts this process finished transferring that no publish has used yet,
  /// by path: an install stopped after them (cancelled, or failed on another
  /// file) leaves them, and the next install of their installation uses
  /// them instead of transferring again, as a 2.8 install keeps each file
  /// whose download finished. Only while the part is still the size it was
  /// written with; the recovery at the next start deletes the rest.
  final _finished = <String, FetchedFile>{};

  /// The directory names of the installs between their plan and their
  /// end: an uninstall or a replacement leaves their bytes, which they
  /// publish again.
  Set<String> get inFlightDirs => {
    for (final id in _inFlight.keys) installationDirName(id),
  };

  /// The directory names holding a part kept for reuse ([_finished]) while
  /// no install of it runs.
  Set<String> get keptDirs => {
    for (final part in _finished.keys)
      p.split(p.relative(part, from: p.join(_root, v2InstallsDir))).first,
  };

  /// [inFlightDirs] and [keptDirs]: the recovery at start leaves them.
  Set<String> get installingDirs => {...inFlightDirs, ...keptDirs};

  /// The directory of [draft]'s installation.
  String directoryOf(InstallationDraft draft) =>
      v2FilePath(_root, draft.installationId, '');

  /// Where [file] of [draft] is once installed.
  String finalPathOf(InstallationDraft draft, DraftFile file) =>
      v2FilePath(_root, draft.installationId, file.path);

  /// The files of [draft] an install of it would not transfer now, with
  /// their sizes: those installed intact, and the parts this process
  /// finished ([_finished]). A reading for progress only, outside the lane.
  Future<Map<String, int>> readyFiles(
    InstallationDraft draft, {
    Map<String, int> expectedSizes = const {},
  }) async {
    final stored = await _manifests.read(draft.installationId);
    final previous = stored is OwnManifest ? stored.manifest : null;
    final ready = <String, int>{};
    for (final file in draft.files) {
      final installed = await _sizeOf(finalPathOf(draft, file));
      final recorded = previous?.files
          .where((f) => f.path == file.path)
          .firstOrNull;
      final expected = expectedSizes[file.path];
      if (recorded != null &&
          installed == recorded.sizeBytes &&
          (expected == null || expected == installed)) {
        ready[file.path] = installed!;
        continue;
      }
      final part = '${finalPathOf(draft, file)}.part';
      if (_finished[part] case final done?
          when await _sizeOf(part) == done.sizeBytes &&
              (expected == null || expected == done.sizeBytes)) {
        ready[file.path] = done.sizeBytes;
      }
    }
    return ready;
  }

  /// Installs [draft] and returns its manifest, as stored.
  ///
  /// [expectedSizes] (by file path) is checked on every file, an installed
  /// one included: one of another size is transferred again. A file the
  /// [active] model of this very installation reads is not rewritten under
  /// an expectation (`StateError`, as a 2.8 install refuses it); [progress]
  /// holds one callback per file of the draft.
  ///
  /// Throws [ModelValidationException] for a transferred file of another
  /// size, [StateError] when a skipped file was removed while this install
  /// ran (installing again transfers it), and what the transfer or the
  /// store throws. Nothing this attempt wrote is left then.
  ///
  /// An install of an installation that another install is transferring
  /// joins it: it ends as that one ends, its [progress] callbacks get 100
  /// once it is published, its [cancelToken] stops only its own wait, and
  /// its [expectedSizes] are checked against the published files
  /// ([ModelValidationException], nothing deleted: the files are the
  /// published installation's).
  Future<InstallationManifest> install(
    InstallationDraft draft, {
    Map<String, int> expectedSizes = const {},
    Map<String, String> expectedSha256 = const {},
    List<ModelSpec> active = const [],
    bool activates = true,
    String? token,
    CancelToken? cancelToken,
    List<void Function(int percent)?> progress = const [],
  }) async {
    final plan = await _lane.run(
      () => _plan(
        draft,
        expectedSizes: expectedSizes,
        expectedSha256: expectedSha256,
        active: active,
        activates: activates,
      ),
    );
    if (plan.joined case final first?) {
      // Its own install once the joined one is published: the first
      // install's caller cancelled that one, not this one's, or this is a
      // catalog install whose pin the joined one did not write, which the
      // pin rules (13.3) decide without a transfer.
      Future<InstallationManifest> again() => install(
        draft,
        expectedSizes: expectedSizes,
        expectedSha256: expectedSha256,
        active: active,
        activates: activates,
        token: token,
        cancelToken: cancelToken,
        progress: progress,
      );
      final InstallationManifest joined;
      try {
        joined = await _join(
          first,
          expectedSizes: expectedSizes,
          expectedSha256: expectedSha256,
          cancelToken: cancelToken,
          progress: progress,
        );
      } on DownloadCancelledException {
        if (cancelToken?.isCancelled ?? false) rethrow;
        return again();
      }
      if (draft.catalog case final catalog? when joined.catalog != catalog) {
        return again();
      }
      return joined;
    }
    // A file installed intact already is done.
    void reportInstalled() {
      for (final (i, file) in draft.files.indexed) {
        if (!plan.toWrite.contains(file) && i < progress.length) {
          progress[i]?.call(100);
        }
      }
    }

    if (plan.toWrite.isEmpty) {
      reportInstalled();
      // A catalog install over an installation it does not pin yet, or pins
      // to another of its variants, records its pin (13.3): one write.
      if (draft.catalog case final catalog?
          when plan.previous!.catalog != catalog) {
        return _lane.run(() async {
          final stored = await _manifests.read(draft.installationId);
          // Gone, or no longer readable, since this install planned: nothing
          // is pinned, and that is no success.
          if (stored is! OwnManifest) {
            throw StateError(
              '${draft.displayName} was uninstalled, or its installation '
              '${draft.installationId} could no longer be read, while it '
              'was being pinned to its catalog; nothing was pinned. Install '
              'it again.',
            );
          }
          // Again in the writing step: another catalog may have pinned it
          // since this install planned.
          _refuseOtherCatalog(draft, stored.manifest);
          final pinned = stored.manifest.withCatalog(catalog);
          await _manifests.put(pinned);
          return pinned;
        });
      }
      return plan.previous!;
    }
    final ended = _inFlight[draft.installationId]!;
    try {
      // Inside: a callback that throws still ends this install.
      reportInstalled();
      final manifest = await _transferAndPublish(
        draft,
        plan,
        expectedSizes: expectedSizes,
        expectedSha256: expectedSha256,
        token: token,
        cancelToken: cancelToken,
        progress: progress,
      );
      ended.complete(manifest);
      return manifest;
    } catch (error, stackTrace) {
      ended.completeError(error, stackTrace);
      rethrow;
    } finally {
      // Its own entry only: once published it is gone, and a later install
      // of the installation may have planned its own meanwhile.
      if (identical(_inFlight[draft.installationId], ended)) {
        _inFlight.remove(draft.installationId);
      }
    }
  }

  Future<InstallationManifest> _join(
    Future<InstallationManifest> first, {
    required Map<String, int> expectedSizes,
    required Map<String, String> expectedSha256,
    required CancelToken? cancelToken,
    required List<void Function(int percent)?> progress,
  }) async {
    final manifest = cancelToken == null
        ? await first
        : await Future.any([
            first,
            cancelToken.whenCancelled.then<InstallationManifest>((_) {
              cancelToken.throwIfCancelled();
              throw StateError('cancelled');
            }),
          ]);
    for (final file in manifest.files) {
      final wantSha = expectedSha256[file.path];
      if (wantSha != null && wantSha != file.sha256) {
        throw ModelValidationException.mismatch(
          '${file.path} has SHA-256 ${file.sha256 ?? 'unknown'}, $wantSha '
          'expected. It was installed by another install of it, which this '
          'one waited for.',
        );
      }
      final want = expectedSizes[file.path];
      if (want != null && want != file.sizeBytes) {
        throw ModelValidationException.mismatch(
          '${file.path} is ${file.sizeBytes} bytes, $want expected. It was '
          'installed by another install of it, which this one waited for.',
          actualSize: file.sizeBytes,
          expectedSize: want,
        );
      }
    }
    for (final onProgress in progress) {
      onProgress?.call(100);
    }
    return manifest;
  }

  Future<InstallationManifest> _transferAndPublish(
    InstallationDraft draft,
    _Plan plan, {
    required Map<String, int> expectedSizes,
    required Map<String, String> expectedSha256,
    required String? token,
    required CancelToken? cancelToken,
    required List<void Function(int percent)?> progress,
  }) async {
    // What this attempt created, deleted again unless the manifest is
    // written; a part whose transfer finished is kept for the next install
    // ([_finished]).
    final written = <String>[];
    final fetched = <DraftFile, FetchedFile>{};
    final InstallationManifest manifest;
    try {
      for (final (i, file) in draft.files.indexed) {
        if (!plan.toWrite.contains(file)) continue;
        final part = '${finalPathOf(draft, file)}.part';
        final onProgress = i < progress.length ? progress[i] : null;
        // A 2.8 copy taken over is moved in at the publish, once the
        // manifest is written: nothing to transfer.
        if (plan.takeOver[file] case final copy?) {
          fetched[file] = FetchedFile((await _sizeOf(copy)) ?? 0);
          onProgress?.call(100);
          continue;
        }
        // A kept part of another size than expected is checked, and
        // refused, at publish: the same source would give the same bytes.
        if (_finished[part] case final done?
            when await _sizeOf(part) == done.sizeBytes) {
          fetched[file] = done;
          onProgress?.call(100);
          continue;
        }
        _finished.remove(part);
        // As a 2.8 install stops before its next file.
        cancelToken?.throwIfCancelled();
        written.add(part);
        final got = await _fetch(
          // A token given to the call (the manager's download API) for a
          // download; the installation's id has none.
          switch (file.source) {
            NetworkSource(:final url, :final foreground) when token != null =>
              NetworkSource(url, authToken: token, foreground: foreground),
            final source => source,
          },
          part,
          cancelToken: cancelToken,
          onProgress: onProgress,
        );
        fetched[file] = got;
        _finished[part] = got;
      }
      // A transfer that ended as the install was cancelled is not published.
      cancelToken?.throwIfCancelled();
      manifest = await _lane.run(
        () => _publish(
          draft,
          plan,
          fetched,
          expectedSizes: expectedSizes,
          expectedSha256: expectedSha256,
          renamed: written,
        ),
      );
    } on Object {
      for (final path in written.reversed) {
        if (!_finished.containsKey(path)) await _deleteIfThere(path);
      }
      rethrow;
    }
    // Published: nothing after this point is rolled back, nor fails the
    // install (decision J). A completion not used up only stays held for a
    // part that is gone.
    for (final file in fetched.values) {
      try {
        await file.recorded();
      } on Object catch (e) {
        warnInRelease(
          'Install storage: ${draft.displayName} is installed, but its '
          'downloader could not mark a finished download as used ($e); '
          'nothing to do.',
        );
      }
    }
    return manifest;
  }

  /// One installation runs on one catalog's provider (13.3): a catalog
  /// install of files [previous] is pinned to by another catalog throws.
  static void _refuseOtherCatalog(
    InstallationDraft draft,
    InstallationManifest? previous,
  ) {
    if ((draft.catalog, previous?.catalog) case (
      (name: final wanted, variant: _),
      (name: final pinned, variant: final variant),
    ) when wanted != pinned) {
      throw ModelStorageException(
        '${draft.displayName} was not installed: it is installed from '
            "$pinned's catalog ($variant), so it runs only on that "
            "catalog's provider, and $wanted's catalog installs the same "
            'files. Uninstall it first, then install it from the other '
            'catalog.',
        null,
        'catalogPin',
      );
    }
  }

  Future<_Plan> _plan(
    InstallationDraft draft, {
    required Map<String, int> expectedSizes,
    required Map<String, String> expectedSha256,
    required List<ModelSpec> active,
    required bool activates,
  }) async {
    if (_inFlight[draft.installationId] case final first?) {
      return _Plan.joining(first.future);
    }
    final stored = await _manifests.read(draft.installationId);
    final previous = stored is OwnManifest ? stored.manifest : null;
    _refuseOtherCatalog(draft, previous);
    final all = await _manifests.readAll();
    // Two installations whose ids begin with the same 8 hex digits would
    // share a directory: about one chance in 10^6 with a hundred installs.
    final dir = installationDirName(draft.installationId);
    for (final (id, name) in [
      for (final m in all)
        (
          m.installationId,
          m is OwnManifest ? m.manifest.displayName : m.installationId,
        ),
      for (final id in _inFlight.keys) (id, id),
    ]) {
      if (id != draft.installationId && installationDirName(id) == dir) {
        throw ModelStorageException(
          '${draft.displayName} was not installed: its directory, $dir, is '
              'the one of $name (installation $id). Uninstall that model '
              'first.',
          null,
          'v2Directory',
        );
      }
    }
    // Another model of the role sharing only a companion's name (7.5).
    if (companionClash(draft, [
          for (final m in all)
            if (m case OwnManifest(:final manifest)) manifest,
        ])
        case (:final path, :final displayName)) {
      throw StateError(
        '${draft.displayName} would share $path with $displayName, another '
        'model of its kind installed from another source. Uninstall '
        '$displayName first, or install under another file name.',
      );
    }
    final toWrite = <DraftFile>[];
    for (final file in draft.files) {
      final recorded = previous?.files
          .where((f) => f.path == file.path)
          .firstOrNull;
      final size = await _sizeOf(finalPathOf(draft, file));
      final expected = expectedSizes[file.path];
      final wantSha = expectedSha256[file.path];
      final intact =
          recorded != null &&
          size == recorded.sizeBytes &&
          (expected == null || expected == size) &&
          // A file installed unhashed, or with another hash, is fetched
          // again: its bytes are not known to be the expected ones.
          (wantSha == null || wantSha == recorded.sha256);
      if (!intact) toWrite.add(file);
    }
    if (toWrite.isEmpty) return _Plan(previous, toWrite);

    // Core's 2.8 copy of a file from the same source (at its recorded size,
    // and the expected one) is taken over: moved into the installation at
    // the publish, once the manifest is written, not downloaded (PR 2c,
    // decision M); its record goes after (removeReplaced), as for a
    // download. Not on Windows (`movable`), nor one an active model reads
    // when this install does not make it active: that model keeps its file.
    // Either way it is the same model's 2.8 copy ([sameModel]): the
    // active-file refusal below does not count it, as this install never
    // writes over it.
    final sameModel = <DraftFile, String>{};
    final takeOver = <DraftFile, String>{};
    for (final file in toWrite) {
      final LegacyCopy? copy;
      try {
        copy = await _legacyCopy?.call(file.path);
      } on Object catch (e) {
        // Only an optimisation: the file downloads.
        warnInRelease(
          'Install storage: the 2.8 copy of ${file.path} could not be '
          'read ($e); it is downloaded.',
        );
        continue;
      }
      final want = expectedSizes[file.path];
      if (copy == null ||
          copy.role != draft.role ||
          canonicalSource(copy.source) != canonicalSource(file.source) ||
          (want != null && want != await _sizeOf(copy.path))) {
        continue;
      }
      final path = copy.path;
      sameModel[file] = path;
      if (copy.movable &&
          (activates || !active.any((m) => _readsFile(m, file, path)))) {
        takeOver[file] = path;
      }
    }

    // A file an active model reads by its name is not written under an
    // expectation, as a 2.8 install refuses it: one of this installation of
    // another size is kept, any other refused before anything downloads.
    // Except the same model, which this install never writes over:
    // - the active model of the slot this install replaces (Q3: new first,
    //   made active, the old installation removed after), in every role: it
    //   reads its own installation's directory;
    // - the active model of its role reading the same-source 2.8 copy this
    //   install takes over or downloads beside (PR 2c).
    // A file another model reads (another slot, role or source) is still
    // refused.
    final replaced = replacedInstallations(draft, [
      for (final m in all)
        if (m case OwnManifest(
          :final manifest,
        ) when manifest.state == InstallationState.installed)
          manifest,
    ]);
    bool isSameModel(ModelSpec model, DraftFile file) =>
        replaced.any((id) => specReadsInstallation(model, id, _root)) ||
        (installationRoleOf(model) == draft.role &&
            sameModel[file] != null &&
            _readsFile(model, file, sameModel[file]!));
    for (final file in toWrite) {
      final want = expectedSizes[file.path];
      if (want == null) continue;
      for (final model in active) {
        if (!model.files.any((f) => f.filename == file.path)) continue;
        if (isSameModel(model, file)) {
          continue;
        }
        final size = await _sizeOf(finalPathOf(draft, file));
        if (_installationIdOf(model) == draft.installationId && size != null) {
          throw ModelValidationException.mismatch(
            '${file.path} is $size bytes, $want expected. '
            '${activeFileKept(file.path, model)}',
            filePath: finalPathOf(draft, file),
            actualSize: size,
            expectedSize: want,
          );
        }
        throw StateError(activeFileRefusal(file.path, model));
      }
    }

    if (await _store.read(rootSentinelKey) == null) {
      await _store.put(rootSentinelKey, rootSentinelValue);
    }
    for (final file in toWrite) {
      await Directory(
        p.dirname(finalPathOf(draft, file)),
      ).create(recursive: true);
    }
    // D3: flagged before any file is written into it (the flag on a
    // directory covers what is renamed into it later); a flag that fails
    // refuses the install before it transfers anything.
    try {
      await _excludeFromBackup(directoryOf(draft));
    } on Object catch (e) {
      throw ModelStorageException(
        '${draft.displayName} was not installed: its directory could not be '
            'excluded from backup ($e). Nothing was downloaded; install it '
            'again.',
        e,
        'v2BackupFlag',
      );
    }
    // Its error reaches each joiner; with none, it is the install's own.
    _inFlight[draft.installationId] = Completer<InstallationManifest>()
      ..future.ignore();
    return _Plan(previous, toWrite, takeOver: takeOver);
  }

  Future<InstallationManifest> _publish(
    InstallationDraft draft,
    _Plan plan,
    Map<DraftFile, FetchedFile> fetched, {
    required Map<String, int> expectedSizes,
    required Map<String, String> expectedSha256,
    required List<String> renamed,
  }) async {
    final sizes = <String, int>{};
    final hashes = <String, String>{};
    for (final file in draft.files) {
      if (plan.toWrite.contains(file)) continue;
      final size = await _sizeOf(finalPathOf(draft, file));
      final recorded = plan.previous!.files.firstWhere(
        (f) => f.path == file.path,
      );
      if (recorded.sha256 case final sha?) hashes[file.path] = sha;
      if (size != recorded.sizeBytes) {
        throw StateError(
          '${file.path} of ${draft.displayName} was removed while it was '
          'being installed; install ${draft.displayName} again.',
        );
      }
      sizes[file.path] = size!;
    }
    for (final file in plan.toWrite) {
      if (plan.takeOver[file] case final copy?) {
        // The 2.8 copy, still as it was checked: it is the user's model,
        // never deleted here.
        final size = await _sizeOf(copy);
        if (size != fetched[file]!.sizeBytes) {
          throw StateError(
            '${file.path} of ${draft.displayName} (its 2.8 copy) changed '
            'while it was being installed; install ${draft.displayName} '
            'again.',
          );
        }
        sizes[file.path] = size!;
        if (expectedSha256[file.path] case final want?) {
          final got = await sha256OfFile(copy);
          if (got != want) {
            throw ModelValidationException.mismatch(
              '${file.path} (its 2.8 copy) has SHA-256 $got, $want '
              'expected. The copy was kept; uninstall it, then install '
              '${draft.displayName} again.',
              filePath: copy,
            );
          }
          hashes[file.path] = got;
        }
        continue;
      }
      final part = '${finalPathOf(draft, file)}.part';
      final size = await _sizeOf(part);
      final want = expectedSizes[file.path] ?? fetched[file]!.sizeBytes;
      if (size != want) {
        // Deleted here, so a delete that fails is said; the rollback tries
        // again, and the sweep at the next start after that.
        Object? failure;
        _finished.remove(part); // refused: not to be reused
        try {
          if (size != null) await File(part).delete();
        } on FileSystemException catch (e) {
          failure = e;
        }
        throw ModelValidationException.mismatch(
          size == null
              ? '${file.path}: the transfer finished, but left no file.'
              : failure == null
              ? '${file.path} is $size bytes, $want expected. The file was '
                    'deleted; the next install downloads it again.'
              : '${file.path} is $size bytes, $want expected. Deleting it '
                    'failed ($failure); nothing was installed, and the next '
                    'start deletes it.',
          filePath: part,
          actualSize: size,
          expectedSize: want,
          cause: failure,
        );
      }
      sizes[file.path] = size!;
      if (expectedSha256[file.path] case final wantSha?) {
        final got = await sha256OfFile(part);
        if (got != wantSha) {
          Object? failure;
          _finished.remove(part); // refused: not to be reused
          try {
            await File(part).delete();
          } on FileSystemException catch (e) {
            failure = e;
          }
          throw ModelValidationException.mismatch(
            failure == null
                ? '${file.path} has SHA-256 $got, $wantSha expected. The '
                      'file was deleted; the next install downloads it again.'
                : '${file.path} has SHA-256 $got, $wantSha expected. '
                      'Deleting it failed ($failure); nothing was installed, '
                      'and the next start deletes it.',
            filePath: part,
            cause: failure,
          );
        }
        hashes[file.path] = got;
      }
    }
    for (final file in plan.toWrite) {
      if (plan.takeOver.containsKey(file)) continue;
      final target = finalPathOf(draft, file);
      // A file the stored manifest names is replaced, never deleted: a
      // failure after this leaves bytes of the size this install checked.
      final existed = await File(target).exists();
      await File('$target.part').rename(target);
      _finished.remove('$target.part'); // published: nothing to reuse
      if (!existed) renamed.add(target);
    }
    final manifest = draft.manifest(
      sizes: sizes,
      sha256: hashes,
      installedAt: await _installedAt(draft),
      rev: (plan.previous?.rev ?? 0) + 1,
      // An app's reinstall of a pinned installation keeps its pin (13.3).
      keptCatalog: plan.previous?.catalog,
    );
    await _manifests.put(manifest);
    // The taken-over 2.8 copies move in now, after the manifest: until
    // here they stay where their records say. A process death between
    // leaves a manifest whose file is missing, dropped at the next start
    // (decision F) for a required file, kept without it for an optional one
    // (a LoRA), and the 2.8 copy where it was either way. One between two
    // moves of a multi-file takeover leaves a manifest missing a required
    // file, dropped at start with the copies moved before (downloaded again
    // at the next install: an accepted limit, as R1). A move that fails
    // takes the manifest back, and the copies moved before it back to
    // their 2.8 paths: nothing of a 2.8 copy is lost.
    final moved = <(String copy, String target, bool renamed)>[];
    for (final MapEntry(key: file, value: copy) in plan.takeOver.entries) {
      final target = finalPathOf(draft, file);
      try {
        try {
          await File(copy).rename(target);
          moved.add((copy, target, true));
        } on FileSystemException catch (e) {
          // Another volume: copied instead; the 2.8 copy goes with its
          // record after, as for a download.
          warnInRelease(
            'Install storage: ${file.path} was copied from its 2.8 copy, '
            'not moved ($e).',
          );
          await File(copy).copy(target);
          moved.add((copy, target, false));
        }
      } on FileSystemException catch (e) {
        for (final (copy, target, renamed) in moved.reversed) {
          try {
            renamed
                ? await File(target).rename(copy)
                : await File(target).delete();
          } on FileSystemException catch (undo) {
            warnInRelease(
              'Install storage: $target could not be put back at $copy '
              '($undo).',
            );
          }
        }
        // The previous manifest only while every required file it names
        // is still as it recorded (this publish may have replaced one), as
        // decision F would keep it: else none, and the next start sweeps
        // what is left.
        final previous = plan.previous;
        if (previous != null && await _intact(draft, previous)) {
          await _manifests.put(previous);
        } else {
          await _manifests.delete(draft.installationId);
        }
        throw ModelStorageException(
          '${draft.displayName} was not installed: its 2.8 copy of '
              '${file.path} could not be moved into its installation ($e). '
              'Install it again.',
          e,
          'install',
        );
      }
    }
    // Published: not an install that runs any more, in the same lane step
    // (an uninstall after it takes it whole). Its joiners still wait for
    // the end of [install]. In the lane step, the entry is this install's.
    _inFlight.remove(draft.installationId);
    return manifest;
  }
}

extension on V2Install {
  /// Whether every required file [manifest] names is in [draft]'s
  /// directory at the size it recorded: what decision F keeps at start.
  Future<bool> _intact(
    InstallationDraft draft,
    InstallationManifest manifest,
  ) async {
    for (final f in manifest.files) {
      if (!f.required) continue;
      if (await _sizeOf(v2FilePath(_root, draft.installationId, f.path)) !=
          f.sizeBytes) {
        return false;
      }
    }
    return true;
  }

  /// Now, to the millisecond a manifest stores, or just after the latest
  /// install of another installation naming one of [draft]'s files: the
  /// later install answers for a name, and replaces the earlier one of its
  /// slot (which shares its main file), whatever the clock says.
  Future<DateTime> _installedAt(InstallationDraft draft) async {
    var at = DateTime.fromMillisecondsSinceEpoch(
      _now().millisecondsSinceEpoch,
      isUtc: true,
    );
    final paths = {for (final f in draft.files) f.path};
    for (final m in await _manifests.readAll()) {
      if (m case OwnManifest(:final manifest)
          when manifest.installationId != draft.installationId &&
              manifest.files.any((f) => paths.contains(f.path)) &&
              !manifest.installedAt.isBefore(at)) {
        at = manifest.installedAt.add(const Duration(milliseconds: 1));
      }
    }
    return at;
  }
}

final class _Plan {
  _Plan(this.previous, this.toWrite, {this.takeOver = const {}})
    : joined = null;

  _Plan.joining(Future<InstallationManifest> this.joined)
    : previous = null,
      toWrite = const [],
      takeOver = const {};

  /// The files of [toWrite] whose 2.8 copy (by path) is taken over.
  final Map<DraftFile, String> takeOver;

  /// The install of the same installation this one joins.
  final Future<InstallationManifest>? joined;

  /// The stored manifest of the installation, if any.
  final InstallationManifest? previous;

  /// The files transferred; the others are installed intact.
  final List<DraftFile> toWrite;
}

/// Whether [spec] reads the installation [id] under [root]: its sources'
/// id, or one of its files ([FileSource]s, as a restored spec has them) in
/// that installation's directory. Synchronous: no wait between asking and
/// acting on the answer.
bool specReadsInstallation(ModelSpec spec, String id, String root) {
  if (_installationIdOf(spec) == id) return true;
  final dir = v2FilePath(root, id, '');
  return spec.files.any(
    (f) => switch (f.source) {
      FileSource(:final path) => p.isWithin(dir, path),
      _ => false,
    },
  );
}

/// Whether [model] reads [file]'s name from the file at [path].
bool _readsFile(ModelSpec model, DraftFile file, String path) =>
    model.files.any(
      (f) =>
          f.filename == file.path &&
          f.source is FileSource &&
          (f.source as FileSource).path == path,
    );

String? _installationIdOf(ModelSpec spec) {
  try {
    return InstallationDraft.of(spec).installationId;
  } on Error catch (e) {
    // Stays on the 2.8 path, or no install can hold it: none.
    if (e is! UnsupportedError && e is! ArgumentError) rethrow;
    return null;
  }
}

Future<int?> _sizeOf(String path) async {
  final file = File(path);
  return await file.exists() ? await file.length() : null;
}

Future<void> _deleteIfThere(String path) async {
  try {
    await File(path).delete();
  } on PathNotFoundException {
    // Gone already.
  } on FileSystemException catch (e) {
    // Held open (Windows): the sweep at the next start deletes bytes no
    // manifest names.
    warnInRelease(
      'Install storage: $path could not be deleted ($e); the next start '
      'deletes it.',
    );
  }
}
