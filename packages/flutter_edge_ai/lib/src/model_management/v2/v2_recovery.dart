/// Recovery of install storage v2 at start (design 7.3, as cut down for
/// PR 2: no journal). Native only; a step of the lifecycle lane that runs
/// before any install of this run.
library;

import 'dart:io';

import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_install.dart'
    show rootSentinelKey;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:path/path.dart' as p;

/// Recovers `<root>/installs/` after the last run, in this order:
///
/// 0. Without the root sentinel the store does not speak for `installs/`
///    (no install wrote it, or it reads empty, as iOS `UserDefaults` does
///    before the first unlock after a restart): nothing is swept this run.
/// 1. [replay] brings back the downloads that finished while the app was
///    dead (Android's `resumeFromBackground()`, through core's
///    `BackgroundCompletions`, #873); one that fails sweeps nothing, since
///    the completions it would have held are not known. Nothing is
///    cancelled or reset: a download that still runs keeps running.
/// 2. The sweep deletes, under `installs/` only, every directory no stored
///    manifest names (own, a later release's or one this release cannot
///    read), and every `.part` in a named one, except where a part is one
///    [partIsHeld] says a live download or a held completion is for: that
///    directory and that part stay for the next install of it. The
///    directories of the installs that run now ([installing], digests) are
///    not touched.
///
/// [root] is opened only when the sentinel is there.
///
/// Never throws for a file it cannot delete (Windows keeps an open file):
/// the next start tries again.
Future<void> recoverV2Installs({
  required InstallStateStore store,
  required Future<String> Function() root,
  required Future<bool> Function() replay,
  required Future<bool> Function(String partPath) partIsHeld,
  Set<String> installing = const {},
}) async {
  if (await store.read(rootSentinelKey) == null) {
    edgeAiLog(
      'Install storage: the stored state does not name its installs '
      '(no $rootSentinelKey); nothing is swept this run.',
    );
    return;
  }
  final installs = Directory(p.join(await root(), 'installs'));
  if (!await replay()) {
    edgeAiLog(
      'Install storage: the downloads that finished while the app was closed '
      'could not be replayed; nothing under ${installs.path} is swept this '
      'run.',
    );
    return;
  }
  if (!await installs.exists()) return;

  final named = <String>{};
  for (final stored in await ManifestStore(store).readAll()) {
    named.add(_digestOf(stored.installationId));
    // A later release may name a file in another installation's directory;
    // this release's manifests name only their own.
    if (stored case ForeignManifest(:final artifacts)) {
      for (final artifact in artifacts) {
        if (artifact.startsWith('v2:')) {
          named.add(artifact.substring(3).split('/').first);
        }
      }
    }
  }

  await for (final entry in installs.list()) {
    final name = p.basename(entry.path);
    if (installing.contains(name)) continue;
    final parts = entry is Directory
        ? [
            await for (final f in entry.list(recursive: true))
              if (f is File && f.path.endsWith('.part')) f.path,
          ]
        : const <String>[];
    final kept = <String>{
      for (final part in parts)
        if (await partIsHeld(part)) part,
    };
    if (named.contains(name)) {
      for (final part in parts) {
        if (!kept.contains(part)) await _delete(File(part));
      }
    } else if (kept.isEmpty) {
      await _delete(entry);
    }
  }
}

String _digestOf(String installationId) =>
    installationId.substring(installationId.indexOf(':') + 1);

Future<void> _delete(FileSystemEntity entity) async {
  try {
    await entity.delete(recursive: true);
  } on FileSystemException catch (e) {
    edgeAiLog('Install storage: could not delete ${entity.path} ($e).');
  }
}
