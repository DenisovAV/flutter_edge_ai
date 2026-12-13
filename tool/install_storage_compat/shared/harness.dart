// What every step of the install storage downgrade harness shares, for the
// published core (2.8.0) and the train (2.9.0) alike: both sides import this
// file by a relative path, and every core library it names exists in both
// releases under the same path.
//
// A step is one "app start" over the state the steps before it left in
// $INSTALL_COMPAT_STATE:
// - `paths/`: the app's directories, handed to core through a fake
//   path_provider (documents, application support, cache, temporary);
// - `prefs.json`: SharedPreferences, every key with its type, loaded with
//   `SharedPreferences.setMockInitialValues` at the start and saved at the
//   end of the step;
// - `seen_<step>.json`: what the step saw, for the steps after it.
//
// Downloads come from a fake download service that writes fixed bytes; no
// engine runs.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' show ModelSpec;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/remote_size_probe.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The directory the steps share.
String stateDir() {
  final dir = Platform.environment['INSTALL_COMPAT_STATE'];
  if (dir == null || dir.isEmpty) {
    throw StateError(
      'INSTALL_COMPAT_STATE is not set: run ../run_downgrade_harness.sh',
    );
  }
  return dir;
}

/// The app's application support directory: the 2.8 legacy root
/// (`flutter_gemma/`) and the install storage v2 root (`fea/`) are both
/// under it on macOS and Linux.
String supportDir() => p.join(stateDir(), 'paths', 'support');

/// 2.8's model directory on macOS and Linux.
String legacyRoot() => p.join(supportDir(), 'flutter_gemma');

/// Install storage v2's root on macOS and Linux.
String v2Root() => p.join(supportDir(), 'fea');

/// The app's documents directory, where the app keeps its own files.
String documentsDir() => p.join(stateDir(), 'paths', 'documents');

/// Captures what [body] prints (core's start-up notices among it).
Future<T> capturePrints<T>(List<String> into, Future<T> Function() body) =>
    runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) {
          into.add(line);
          parent.print(zone, line);
        },
      ),
    );

/// Every model file is over the 1 MiB core requires of one.
final modelBytes = Uint8List(1024 * 1024 + 16);

/// One app start: the fake platform, the stored preferences, core's
/// services with the fake download service. Call before
/// `FlutterEdgeAi.initialize`.
Future<FixedDownloads> startApp() async {
  final paths = p.join(stateDir(), 'paths');
  PathProviderPlatform.instance = _StatePaths(paths);
  // This file is only ever imported by the steps' tests.
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues(_loadPrefs());
  final downloads = FixedDownloads();
  await ServiceRegistry.initialize(
    downloadService: downloads,
    remoteSizeProbe: _FixedSizes(),
  );
  return downloads;
}

/// Saves SharedPreferences for the next step.
Future<void> savePrefs() async {
  final prefs = await SharedPreferences.getInstance();
  final out = <String, Object>{};
  for (final key in prefs.getKeys().toList()..sort()) {
    final value = prefs.get(key);
    out[key] = switch (value) {
      final String v => {'s': v},
      final bool v => {'b': v},
      final int v => {'i': v},
      final double v => {'d': v},
      final List<Object?> v => {'l': v.cast<String>()},
      _ => throw StateError('$key holds a ${value.runtimeType}'),
    };
  }
  File(
    p.join(stateDir(), 'prefs.json'),
  ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(out));
}

Map<String, Object> _loadPrefs() {
  final file = File(p.join(stateDir(), 'prefs.json'));
  if (!file.existsSync()) return {};
  final stored = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  return {
    for (final MapEntry(:key, :value) in stored.entries)
      key: switch ((value! as Map<String, Object?>).entries.single) {
        MapEntry(key: 's', :final value) => value! as String,
        MapEntry(key: 'b', :final value) => value! as bool,
        MapEntry(key: 'i', :final value) => value! as int,
        MapEntry(key: 'd', :final value) => (value! as num).toDouble(),
        MapEntry(key: 'l', :final value) => (value! as List).cast<String>(),
        _ => throw StateError('prefs.json: $key'),
      },
  };
}

/// Every SharedPreferences key and value now, as strings.
Future<Map<String, String>> prefsNow() async {
  final prefs = await SharedPreferences.getInstance();
  return {
    for (final key in prefs.getKeys().toList()..sort())
      key: jsonEncode(prefs.get(key)),
  };
}

/// The `fea_v2_*` keys of [all].
Map<String, String> v2Keys(Map<String, String> all) => {
  for (final MapEntry(:key, :value) in all.entries)
    if (key.startsWith('fea_v2_')) key: value,
};

/// Every file under [root], by path relative to it, with its size and
/// modification time: what "untouched" is compared by.
Map<String, String> tree(String root) {
  final dir = Directory(root);
  if (!dir.existsSync()) return {};
  return {
    for (final entity
        in dir.listSync(recursive: true, followLinks: false).toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      p.relative(entity.path, from: root): switch (entity) {
        final File f =>
          '${f.lengthSync()}@${f.lastModifiedSync().microsecondsSinceEpoch}',
        _ => 'dir',
      },
  };
}

/// Writes what [step] saw, for the steps after it.
void writeSeen(String step, Map<String, Object?> seen) => File(
  p.join(stateDir(), 'seen_$step.json'),
).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(seen));

/// What [step] saw.
Map<String, Object?> readSeen(String step) =>
    jsonDecode(File(p.join(stateDir(), 'seen_$step.json')).readAsStringSync())
        as Map<String, Object?>;

/// Writes [modelBytes] to every download's target, and keeps where each
/// went.
final class FixedDownloads implements DownloadService {
  /// Each download: URL and target path, in order.
  final downloads = <(String url, String target)>[];

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    downloads.add((url, targetPath));
    await File(targetPath).create(recursive: true);
    await File(targetPath).writeAsBytes(modelBytes, flush: true);
  }

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    await download(url, targetPath);
    yield 100;
  }
}

final class _FixedSizes implements RemoteSizeProbe {
  @override
  Future<int?> sizeOf(
    String url, {
    String? token,
    CancelToken? cancelToken,
  }) async => modelBytes.length;
}

final class _StatePaths extends PathProviderPlatform {
  _StatePaths(this.root);

  final String root;

  String _dir(String name) {
    final dir = Directory(p.join(root, name))..createSync(recursive: true);
    return dir.path;
  }

  @override
  Future<String?> getApplicationDocumentsPath() async => _dir('documents');

  @override
  Future<String?> getApplicationSupportPath() async => _dir('support');

  @override
  Future<String?> getApplicationCachePath() async => _dir('cache');

  @override
  Future<String?> getTemporaryPath() async => _dir('tmp');

  @override
  Future<String?> getLibraryPath() async => _dir('library');
}

/// The file names of [spec] (a restored spec is named after its file, an
/// installed one after its model: the files are what identifies it).
List<String>? fileNames(ModelSpec? spec) =>
    spec == null ? null : [for (final f in spec.files) f.filename];
