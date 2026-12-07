/// The install transaction of install storage v2 (design 7.2, as cut down
/// for PR 2: no journal). Native only.
///
/// 1. Plan, a lane step: which files are installed intact already (skipped)
///    and which are transferred; the root sentinel (7.3 step 0) before the
///    first installation directory is created.
/// 2. Transfer, outside the lane: each file into its deterministic part,
///    `installs/<16 hex>/<file>.part`.
/// 3. Publish, a lane step: the skipped files are still there, every part
///    has the size it was written with and the one expected, each part is
///    renamed to its final name, and the manifest is written: the publish
///    point.
///
/// A failure or cancel before the manifest deletes what this attempt wrote
/// (its parts, and the files it renamed); what an earlier install published
/// stays. A process death leaves only bytes no manifest names, which the
/// sweep at the next start deletes (7.3). A second install of an
/// installation that is being installed is refused at its plan.
library;

import 'dart:io';

import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show activeFileRefusal;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/handlers/fetched_file.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show excludeFromBackup;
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

/// The store key that makes the store authoritative over `installs/` (7.3
/// step 0), and its value.
const String rootSentinelKey = 'fea_v2_root';
const String rootSentinelValue = '{"schema":1}';

/// Installs [InstallationDraft]s under one v2 root.
final class V2Install {
  V2Install({
    required InstallStateStore store,
    required String root,
    required LifecycleLane lane,
    required PartFetch fetch,
    DateTime Function()? now,
  }) : _store = store,
       _manifests = ManifestStore(store),
       _root = root,
       _lane = lane,
       _fetch = fetch,
       _now = now ?? DateTime.now;

  final InstallStateStore _store;
  final ManifestStore _manifests;
  final String _root;
  final LifecycleLane _lane;
  final PartFetch _fetch;
  final DateTime Function() _now;

  /// The installations being installed: a second install of one of them
  /// is refused at its plan, a lane step, until the first has ended.
  final _installing = <String>{};

  /// The directory of [draft]'s installation.
  String directoryOf(InstallationDraft draft) =>
      p.join(_root, 'installs', draft.digest);

  /// Where [file] of [draft] is once installed.
  String finalPathOf(InstallationDraft draft, DraftFile file) =>
      p.joinAll([directoryOf(draft), ...file.path.split('/')]);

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
  Future<InstallationManifest> install(
    InstallationDraft draft, {
    Map<String, int> expectedSizes = const {},
    List<ModelSpec> active = const [],
    CancelToken? cancelToken,
    List<void Function(int percent)?> progress = const [],
  }) async {
    final plan = await _lane.run(
      () => _plan(draft, expectedSizes: expectedSizes, active: active),
    );
    if (plan.toWrite.isEmpty) return plan.previous!;
    try {
      return await _transferAndPublish(
        draft,
        plan,
        expectedSizes: expectedSizes,
        cancelToken: cancelToken,
        progress: progress,
      );
    } finally {
      _installing.remove(draft.installationId);
    }
  }

  Future<InstallationManifest> _transferAndPublish(
    InstallationDraft draft,
    _Plan plan, {
    required Map<String, int> expectedSizes,
    required CancelToken? cancelToken,
    required List<void Function(int percent)?> progress,
  }) async {
    // What this attempt created, deleted again unless the manifest is
    // written.
    final written = <String>[];
    try {
      final fetched = <DraftFile, FetchedFile>{};
      for (final (i, file) in draft.files.indexed) {
        if (!plan.toWrite.contains(file)) continue;
        final part = '${finalPathOf(draft, file)}.part';
        written.add(part);
        fetched[file] = await _fetch(
          file.source,
          part,
          cancelToken: cancelToken,
          onProgress: i < progress.length ? progress[i] : null,
        );
      }
      // A transfer that ended as the install was cancelled is not published.
      cancelToken?.throwIfCancelled();
      final manifest = await _lane.run(
        () => _publish(
          draft,
          plan,
          fetched,
          expectedSizes: expectedSizes,
          renamed: written,
        ),
      );
      for (final file in fetched.values) {
        await file.recorded();
      }
      return manifest;
    } on Object {
      for (final path in written.reversed) {
        await _deleteIfThere(path);
      }
      rethrow;
    }
  }

  Future<_Plan> _plan(
    InstallationDraft draft, {
    required Map<String, int> expectedSizes,
    required List<ModelSpec> active,
  }) async {
    if (_installing.contains(draft.installationId)) {
      throw StateError(
        '${draft.displayName} is being installed already; wait for that '
        'install to end, then install it again if it failed.',
      );
    }
    final stored = await _manifests.read(draft.installationId);
    final previous = stored is OwnManifest ? stored.manifest : null;
    final toWrite = <DraftFile>[];
    for (final file in draft.files) {
      final recorded = previous?.files
          .where((f) => f.path == file.path)
          .firstOrNull;
      final size = await _sizeOf(finalPathOf(draft, file));
      final expected = expectedSizes[file.path];
      final intact =
          recorded != null &&
          size == recorded.sizeBytes &&
          (expected == null || expected == size);
      if (!intact) toWrite.add(file);
    }
    if (toWrite.isEmpty) return _Plan(previous, toWrite);

    for (final file in toWrite) {
      if (expectedSizes[file.path] == null) continue;
      for (final model in active) {
        if (_installationIdOf(model) == draft.installationId) {
          throw StateError(activeFileRefusal(file.path, model));
        }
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
    _installing.add(draft.installationId);
    return _Plan(previous, toWrite);
  }

  Future<InstallationManifest> _publish(
    InstallationDraft draft,
    _Plan plan,
    Map<DraftFile, FetchedFile> fetched, {
    required Map<String, int> expectedSizes,
    required List<String> renamed,
  }) async {
    final sizes = <String, int>{};
    for (final file in draft.files) {
      if (plan.toWrite.contains(file)) continue;
      final size = await _sizeOf(finalPathOf(draft, file));
      final recorded = plan.previous!.files.firstWhere(
        (f) => f.path == file.path,
      );
      if (size != recorded.sizeBytes) {
        throw StateError(
          '${file.path} of ${draft.displayName} was removed while it was '
          'being installed; install ${draft.displayName} again.',
        );
      }
      sizes[file.path] = size!;
    }
    for (final file in plan.toWrite) {
      final part = '${finalPathOf(draft, file)}.part';
      final size = await _sizeOf(part);
      final want = expectedSizes[file.path] ?? fetched[file]!.sizeBytes;
      if (size != want) {
        throw ModelValidationException.mismatch(
          size == null
              ? '${file.path}: the transfer finished, but left no file.'
              : '${file.path} is $size bytes, $want expected. Nothing was '
                    'installed; the next install transfers it again.',
          filePath: part,
          actualSize: size,
          expectedSize: want,
        );
      }
      sizes[file.path] = size!;
    }
    for (final file in plan.toWrite) {
      final target = finalPathOf(draft, file);
      await File('$target.part').rename(target);
      renamed.add(target);
    }
    await excludeFromBackup(directoryOf(draft));
    final manifest = draft.manifest(
      sizes: sizes,
      installedAt: _now(),
      rev: (plan.previous?.rev ?? 0) + 1,
    );
    await _manifests.put(manifest);
    return manifest;
  }
}

final class _Plan {
  _Plan(this.previous, this.toWrite);

  /// The stored manifest of the installation, if any.
  final InstallationManifest? previous;

  /// The files transferred; the others are installed intact.
  final List<DraftFile> toWrite;
}

String? _installationIdOf(ModelSpec spec) {
  try {
    return InstallationDraft.of(spec).installationId;
  } on ArgumentError {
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
  } on FileSystemException {
    // Gone already, or held open (Windows): the sweep at the next start
    // deletes bytes no manifest names.
  }
}
