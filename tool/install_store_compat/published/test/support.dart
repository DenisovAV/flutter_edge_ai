// GENERATED from ../../support_common.dart by run_downgrade_harness.sh; edit that file.
// Shared by both sides of the install-store downgrade harness; each side's
// test/support.dart is a copy (the two sides resolve different releases of
// flutter_edge_ai, so they cannot share a library). Keep them equal:
// run_downgrade_harness.sh checks it.
//
// The app's state lives in one directory, $INSTALL_COMPAT_DIR, which every
// step reopens in its own process: SharedPreferences in prefs.json (through
// a file-backed plugin store), Documents and Application Support under it.

// ignore_for_file: invalid_use_of_visible_for_testing_member

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show TtsModelTypeManifest;
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

Directory compatDir() {
  final path = Platform.environment['INSTALL_COMPAT_DIR'];
  if (path == null || path.isEmpty) {
    throw StateError('INSTALL_COMPAT_DIR is not set');
  }
  return Directory(path)..createSync(recursive: true);
}

Directory documentsDir() =>
    Directory('${compatDir().path}/documents')..createSync(recursive: true);

Directory supportDir() =>
    Directory('${compatDir().path}/support')..createSync(recursive: true);

/// Every SharedPreferences value of the app, in one file.
final class FilePrefsStore extends SharedPreferencesStorePlatform {
  FilePrefsStore(this.file);

  final File file;

  Map<String, Object> _read() {
    if (!file.existsSync()) return {};
    final raw = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    return {
      for (final MapEntry(:key, :value) in raw.entries)
        key: switch (value) {
          {'t': 'sl', 'v': final List<dynamic> list} => list.cast<String>(),
          {'t': 'd', 'v': final num d} => d.toDouble(),
          {'v': final Object v} => v,
          _ => throw FormatException('bad value of $key'),
        },
    };
  }

  void _write(Map<String, Object> values) => file.writeAsStringSync(
    jsonEncode({
      for (final MapEntry(:key, :value) in values.entries)
        key: switch (value) {
          List<String>() => {'t': 'sl', 'v': value},
          double() => {'t': 'd', 'v': value},
          _ => {'v': value},
        },
    }),
  );

  @override
  Future<bool> clear() async {
    _write({});
    return true;
  }

  @override
  Future<Map<String, Object>> getAll() async => _read();

  @override
  Future<bool> remove(String key) async {
    final values = _read()..remove(key);
    _write(values);
    return true;
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    final values = _read()..[key] = value;
    _write(values);
    return true;
  }
}

final class CompatPaths extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  @override
  Future<String?> getApplicationDocumentsPath() async => documentsDir().path;

  @override
  Future<String?> getApplicationSupportPath() async => supportDir().path;

  @override
  Future<String?> getTemporaryPath() async => Directory.systemTemp.path;
}

/// Points SharedPreferences and path_provider at [compatDir].
void useCompatPlatform() {
  SharedPreferencesStorePlatform.instance = FilePrefsStore(
    File('${compatDir().path}/prefs.json'),
  );
  PathProviderPlatform.instance = CompatPaths();
}

/// Over the 1 MB floor install validation applies to model files.
final Uint8List modelBytes = Uint8List(1024 * 1024 + 1);

/// The `fea_v2_` keys of the prefs file, as stored.
Map<String, Object?> feaV2Keys() {
  final file = File('${compatDir().path}/prefs.json');
  final raw = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  return {
    for (final MapEntry(:key, :value) in raw.entries)
      if (key.startsWith('flutter.fea_v2_')) key: value,
  };
}

// ---- What the harness installs, the same on both sides. ----

/// Imports are resolved per side: this block uses only API both releases
/// have (`package:flutter_edge_ai/src/...` paths unchanged since 2.8.0).
final inferenceA = InferenceModelSpec(
  name: 'a',
  modelSource: NetworkSource('https://h/a.task'),
  loraSource: NetworkSource('https://h/lora.bin'),
  modelType: ModelType.gemmaIt,
);

final inferenceC = InferenceModelSpec(
  name: 'c',
  modelSource: NetworkSource('https://h/c.task'),
  modelType: ModelType.general,
);

/// The app's own file, installed with `fromFile`.
File ownFile() => File('${compatDir().path}/own/own.task')
  ..createSync(recursive: true)
  ..writeAsBytesSync(modelBytes);

InferenceModelSpec ownSpec() => InferenceModelSpec(
  name: 'own',
  modelSource: FileSource(ownFile().path),
  modelType: ModelType.general,
);

final inferenceB = InferenceModelSpec(
  name: 'b',
  modelSource: NetworkSource('https://h/b.task'),
  modelType: ModelType.general,
);

final embedder = EmbeddingModelSpec(
  name: 'e',
  modelSource: NetworkSource('https://h/e.tflite'),
  tokenizerSource: NetworkSource('https://h/sentencepiece.model'),
);

final stt = SttModelSpec(
  name: 'w',
  modelSource: NetworkSource('https://h/w.tflite'),
  tokenizerSource: NetworkSource('https://h/w.json'),
  sttModelType: SttModelType.whisper,
);

final tts = TtsModelSpec(
  name: 'matcha',
  // The type's own file list: a restore looks up exactly these.
  sources: [
    for (final file in TtsModelType.matcha.manifest)
      NetworkSource('https://h/matcha/$file'),
  ],
  ttsModelType: TtsModelType.matcha,
);

/// Writes every requested file.
final class CompatDownloads implements DownloadService {
  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    await File(targetPath).writeAsBytes(modelBytes);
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
