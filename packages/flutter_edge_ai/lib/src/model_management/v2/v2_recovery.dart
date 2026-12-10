/// Recovery of install storage v2 at start (design 7.3, as cut down for
/// PR 2: no journal). Native only. Its decisions and deletes are one step of
/// the lifecycle lane; what it asks the platform (the replay, the
/// downloader's tasks) is asked before, outside the lane.
library;

import 'dart:io';

import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_install.dart'
    show rootSentinelKey;
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show installationDirName, v2FilePath, v2InstallsDir;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:path/path.dart' as p;

/// Recovers `<root>/i/` after the last run, in this order:
///
/// 0. Without the root sentinel the store does not speak for `i/`
///    (no install wrote it, or it reads empty, as iOS `UserDefaults` does
///    before the first unlock after a restart): nothing is swept this run.
///    Nor when [ownsRoot] says another running instance of the app holds
///    the root (desktop): its store may not show what it installed.
/// 1. [replay] brings back the downloads that finished while the app was
///    dead (Android's `resumeFromBackground()`, through core's
///    `BackgroundCompletions`, #873); one that fails sweeps nothing, since
///    the completions it would have held are not known. Nothing is
///    cancelled or reset: a download that still runs keeps running.
/// 2. [partIsHeld] is asked for every part: a live download or a held
///    completion keeps it. Null (the downloader did not answer) keeps it and
///    every part not asked yet, said once in release builds. Only a part it
///    answered false for is deleted below: one that appears after the asking
///    (a background download moved into place) is kept.
/// 3. In one step of [lane]:
///    - an installed manifest whose required file is missing or of another
///      size is deleted, as uninstalled: a backup restore (Android Auto
///      Backup, iCloud) brings the store back without the files;
///    - every directory no stored manifest names (own, a later release's
///      or one this release cannot read) is deleted, unless a part in it is
///      kept;
///    - in an own manifest's directory, every file it does not name is
///      deleted, a kept part excepted; a later release's or a corrupt
///      manifest's directory keeps its files, its unheld parts excepted.
///
///    The directories of the installs that run then ([installing],
///    directory names) are not touched.
///
/// [root] is opened only when the sentinel is there. Never throws for a
/// file it cannot delete (Windows keeps an open file): it says so in release
/// builds, and the next start tries again.
Future<void> recoverV2Installs({
  required InstallStateStore store,
  required Future<String> Function() root,
  required LifecycleLane lane,
  required Future<bool> Function() replay,
  required Future<bool?> Function(String partPath) partIsHeld,
  Future<bool> Function()? ownsRoot,
  Set<String> Function()? installing,
}) async {
  if (await store.read(rootSentinelKey) == null) {
    edgeAiLog(
      'Install storage: the stored state does not name its installs '
      '(no $rootSentinelKey); nothing is swept this run.',
    );
    return;
  }
  if (ownsRoot != null && !await ownsRoot()) {
    edgeAiLog(
      'Install storage: this process does not hold the install root\'s lock '
      '(another running instance of the app, or a lock error said above); '
      'nothing is swept this run.',
    );
    return;
  }
  if (!await replay()) {
    warnInRelease(
      'Install storage: the downloads that finished while the app was closed '
      'could not be replayed; nothing is swept this run.',
    );
    return;
  }
  final rootPath = await root();
  final installs = Directory(p.join(rootPath, v2InstallsDir));
  // A restore of the store without the root (it is outside backups) has
  // no i/: nothing to sweep, but its manifests are dropped below.
  final swept = await installs.exists();

  // Outside the lane: the downloader's answers. Only a part it said it
  // does not hold is deleted; one first seen in the lane step (a download
  // moved into place meanwhile) is kept, as an unasked one is.
  final unheld = <String>{};
  var asking = true;
  var unchecked = 0;
  await for (final f
      in swept
          ? installs.list(recursive: true)
          : const Stream<FileSystemEntity>.empty()) {
    if (f is! File || !f.path.endsWith('.part')) continue;
    if (!asking) {
      unchecked++;
      continue;
    }
    switch (await partIsHeld(f.path)) {
      case true:
        break;
      case false:
        unheld.add(f.path);
      case null:
        asking = false;
        unchecked++;
    }
  }
  if (unchecked > 0) {
    warnInRelease(
      'Install storage: the downloader did not answer; $unchecked partial '
      'download(s) under ${installs.path} are kept unchecked until the next '
      'start.',
    );
  }

  await lane.run(() async {
    final manifests = ManifestStore(store);
    final busy = installing?.call() ?? const <String>{};
    final ownFiles = <String, Set<String>>{};
    final named = <String>{};
    // Files a later release's manifest names, wherever they are.
    final foreignFiles = <String>{};
    for (final stored in await manifests.readAll()) {
      final dir = installationDirName(stored.installationId);
      if (stored case CorruptManifest(:final reason)) {
        // Kept with its files, and not listed: said (#975 panel F9).
        warnInRelease(
          'Install storage: installation ${stored.installationId} cannot be '
          'read ($reason); it is kept, with its files. Installing the model '
          'again replaces it.',
        );
      }
      if (stored case OwnManifest(:final manifest)) {
        if (await _droppedAsUninstalled(manifests, rootPath, manifest, busy)) {
          // Its directory goes below, unnamed.
          continue;
        }
        ownFiles[dir] = {
          for (final f in manifest.files)
            p.normalize(v2FilePath(rootPath, manifest.installationId, f.path)),
        };
      }
      named.add(dir);
      // A later release may name a file in another installation's
      // directory; this release's manifests name only their own.
      if (stored case ForeignManifest(:final artifacts)) {
        for (final artifact in artifacts) {
          if (artifactKeyProblem(artifact) == null) {
            // `v2:<16 hex>/<path>`, in the directory of the first 8.
            final [hex, ...path] = artifact.substring(3).split('/');
            final dir = installationDirName(hex);
            named.add(dir);
            foreignFiles.add(
              p.normalize(p.joinAll([rootPath, v2InstallsDir, dir, ...path])),
            );
          }
        }
      }
    }

    if (!swept) return;
    await for (final entry in installs.list()) {
      final name = p.basename(entry.path);
      if (busy.contains(name)) continue;
      final files = entry is Directory
          ? [
              await for (final f in entry.list(recursive: true))
                if (f is File) f.path,
            ]
          : const <String>[];
      bool kept(String path) =>
          path.endsWith('.part') && !unheld.contains(path);
      final keeps = files.any(kept);
      if (!named.contains(name)) {
        if (!keeps) await _delete(entry);
        continue;
      }
      final own = ownFiles[name];
      for (final path in files) {
        if (kept(path)) continue;
        final isPart = path.endsWith('.part');
        final normalized = p.normalize(path);
        if (foreignFiles.contains(normalized)) continue;
        if (isPart || (own != null && !own.contains(normalized))) {
          await _delete(File(path));
        }
      }
    }
  });
}

/// Decision F alone, as the start runs it before restoring the active
/// models: in one step of [lane], every installed own manifest whose
/// required file is missing or of another size is deleted, as uninstalled
/// (a backup restore brings the store back without the files), each said in
/// release builds. Its bytes are left to [recoverV2Installs]. Without the
/// root sentinel nothing is read, nor when [ownsRoot] says another running
/// instance of the app holds the root (its store may show what it installs
/// now); the installs that run then ([installing]) are left.
Future<void> dropUninstalledInstalls({
  required InstallStateStore store,
  required Future<String> Function() root,
  required LifecycleLane lane,
  Future<bool> Function()? ownsRoot,
  Set<String> Function()? installing,
}) async {
  if (await store.read(rootSentinelKey) == null) return;
  if (ownsRoot != null && !await ownsRoot()) {
    edgeAiLog(
      'Install storage: this process does not hold the install root\'s '
      'lock; installs are not checked this run.',
    );
    return;
  }
  final rootPath = await root();
  await lane.run(() async {
    final manifests = ManifestStore(store);
    final busy = installing?.call() ?? const <String>{};
    for (final stored in await manifests.readAll()) {
      if (stored case OwnManifest(:final manifest)) {
        await _droppedAsUninstalled(manifests, rootPath, manifest, busy);
      }
    }
  });
}

/// Deletes [manifest] when it is installed, not being installed ([busy]),
/// and a required file of it is missing or of another size; says so in
/// release builds. Whether it did.
Future<bool> _droppedAsUninstalled(
  ManifestStore manifests,
  String rootPath,
  InstallationManifest manifest,
  Set<String> busy,
) async {
  if (manifest.state != InstallationState.installed ||
      busy.contains(installationDirName(manifest.installationId))) {
    return false;
  }
  final missing = await _missingFile(rootPath, manifest);
  if (missing == null) return false;
  await manifests.delete(manifest.installationId);
  warnInRelease(
    'Install storage: ${manifest.displayName} is not installed any more: '
    '$missing (a backup restore brings the records back without the '
    'files; a lost write of its record does the same). Install it again to '
    'use it.',
  );
  return true;
}

/// Whether every required file of [manifest] is under [root] at its size:
/// null when it is; else which file is not, and how.
Future<String?> _missingFile(String root, InstallationManifest manifest) async {
  for (final f in manifest.files) {
    if (!f.required) continue;
    final file = File(v2FilePath(root, manifest.installationId, f.path));
    if (!await file.exists()) return '${f.path} is missing';
    final size = await file.length();
    if (size != f.sizeBytes) {
      return '${f.path} is $size bytes, ${f.sizeBytes} recorded';
    }
  }
  return null;
}

Future<void> _delete(FileSystemEntity entity) async {
  try {
    await entity.delete(recursive: true);
  } on FileSystemException catch (e) {
    warnInRelease(
      'Install storage: ${entity.path} could not be deleted ($e); the next '
      'start tries again.',
    );
  }
}
