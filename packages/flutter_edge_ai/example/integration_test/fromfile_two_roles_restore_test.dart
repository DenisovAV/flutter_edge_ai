// Two roles pick two files of one name with `fromFile` — an ORT-GenAI LLM
// folder and a Whisper folder both load from `genai_config.json` — and a
// restart restores each model from its own file, in a real process start
// (the host tests restart only a model manager).
//
// The engines here record the path core hands them; no model runs, so the
// files are a few bytes in the app's support directory.
//
// Run, as two processes (the second is the restart):
//   flutter test integration_test/fromfile_two_roles_restore_test.dart -d macos \
//     --dart-define=PHASE=install [--dart-define=ORDER=stt-first]
//   flutter test integration_test/fromfile_two_roles_restore_test.dart -d macos \
//     --dart-define=PHASE=restore
// Without PHASE it installs and checks in one process (no restart).
//
// No setUp/setUpAll: each test prepares itself, so a failure is reported as
// that test's failure, never as an empty, green run.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

const _phase = String.fromEnvironment('PHASE');
const _order = String.fromEnvironment('ORDER', defaultValue: 'llm-first');

/// What core handed each engine, by role.
final _seen = <String, String>{};

/// Thrown by the engines once they have recorded the path: no model is built.
final class _Recorded implements Exception {
  const _Recorded();
}

final class _RecordingEngine implements InferenceEngineProvider {
  @override
  String get name => 'recording inference engine';
  @override
  int get priority => 100;
  @override
  bool canHandle(InferenceModelSpec spec) => true;
  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    _seen['llm'] = config.modelPath;
    throw const _Recorded();
  }
}

final class _RecordingStt implements SttBackendProvider {
  @override
  String get name => 'recording STT backend';
  @override
  int get priority => 100;
  @override
  bool canHandle(SttModelSpec spec) => true;
  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) async {
    _seen['stt'] = config.modelPath;
    _seen['stt tokenizer'] = config.tokenizerPath ?? '';
    throw const _Recorded();
  }
}

/// The two folders, in the app's support directory: the same in both runs.
Future<({File llm, File whisper, File tokenizer})> _folders() async {
  final base = path.join(
    (await getApplicationSupportDirectory()).path,
    'fromfile_two_roles_test',
  );
  File file(String relative) => File(path.join(base, relative));
  return (
    llm: file('qwen/genai_config.json'),
    whisper: file('whisper/genai_config.json'),
    tokenizer: file('whisper/tokenizer.json'),
  );
}

Future<void> _install() async {
  final f = await _folders();
  for (final file in [f.llm, f.whisper, f.tokenizer]) {
    file
      ..createSync(recursive: true)
      ..writeAsBytesSync(Uint8List(4096)..[0] = file.path.length);
  }
  Future<void> llm() => FlutterEdgeAi.installModel(
    modelType: ModelType.general,
    fileType: ModelFileType.onnx,
  ).fromFile(f.llm.path).install();
  Future<void> stt() => FlutterEdgeAi.installStt()
      .modelFromFile(f.whisper.path)
      .tokenizerFromFile(f.tokenizer.path)
      .ofType(SttModelType.whisper)
      .install();
  if (_order == 'stt-first') {
    await stt();
    await llm();
  } else {
    await llm();
    await stt();
  }
}

/// Builds both active models and checks that each engine got its own file.
Future<void> _expectEachFromItsOwn() async {
  final f = await _folders();
  _seen.clear();
  await expectLater(
    FlutterEdgeAi.getActiveModel(maxTokens: 1024),
    throwsA(isA<_Recorded>()),
  );
  await expectLater(FlutterEdgeAi.getActiveStt(), throwsA(isA<_Recorded>()));
  debugPrint('[two roles] $_seen');
  expect(_seen['llm'], f.llm.path);
  expect(_seen['stt'], f.whisper.path);
  expect(_seen['stt tokenizer'], f.tokenizer.path);
}

/// Uninstalls both models and deletes the folders; the folders go even when
/// an uninstall throws.
Future<void> _cleanUp() async {
  try {
    await FlutterEdgeAi.uninstallStt();
    await FlutterEdgeAi.uninstallModel('genai_config.json');
  } finally {
    final f = await _folders();
    final dir = f.llm.parent.parent;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}

/// Runs [body], then [_cleanUp]. When [body] fails, that failure is the
/// test's: a cleanup that fails after it is printed, not thrown over it.
Future<void> _thenCleanUp(Future<void> Function() body) async {
  try {
    await body();
  } catch (_) {
    try {
      await _cleanUp();
    } catch (e) {
      debugPrint('[two roles] cleanup after a failure failed too: $e');
    }
    rethrow;
  }
  await _cleanUp();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<void> initialize() => FlutterEdgeAi.initialize(
    inferenceEngines: [_RecordingEngine()],
    sttBackends: [_RecordingStt()],
  );

  if (!const ['', 'install', 'restore'].contains(_phase) ||
      !const ['llm-first', 'stt-first'].contains(_order)) {
    testWidgets('PHASE and ORDER are ones this test knows', (_) async {
      fail(
        'PHASE "$_phase" (install, restore or unset), ORDER "$_order" '
        '(llm-first or stt-first)',
      );
    });
  } else if (_phase == 'install') {
    testWidgets('install: an LLM folder and a Whisper folder ($_order)', (
      _,
    ) async {
      await initialize();
      await _install();
      await _expectEachFromItsOwn();
    });
  } else if (_phase == 'restore') {
    testWidgets('restore after a restart: each model from its own folder', (
      _,
    ) async {
      await _thenCleanUp(() async {
        await initialize();
        final f = await _folders();
        expect(
          f.llm.existsSync() && f.whisper.existsSync(),
          isTrue,
          reason: 'run PHASE=install first',
        );
        await _expectEachFromItsOwn();
      });
    });
  } else {
    testWidgets('one process: each model from its own folder', (_) async {
      await initialize();
      await _thenCleanUp(() async {
        await _install();
        await _expectEachFromItsOwn();
      });
    });
  }
}
