// On-device check of Whisper `.litertlm` containers through the public STT
// API: the container's graph is copied once to the app's cache and
// transcribes the bundled clip; a second load reuses the copy; a container
// installed as another model type is refused: only Whisper containers load.
//
// The files are not downloaded by the test. STT_STATEFUL_DIR names a
// directory the app can read (on Android /data/local/tmp/...) with
// `tokenizer.json` (openai/whisper-tiny's), `whisper_tiny_stateful_f32
// .litertlm` (litert-torch's `model.litertlm`, see the package test
// stt_stateful_decoder_real_test.dart for the export command; required) and
// optionally litert-community's `whisper_tiny_30s_i8.litertlm` and
// `whisper_tiny_30s_i8_stateful.litertlm`.
//
// Run: flutter test integration_test/stt_litertlm_container_test.dart -d <id> --no-uninstall \
//        --dart-define=STT_STATEFUL_DIR=<dir> [--dart-define=SPEECH_BACKEND=gpu]
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart'
    show getApplicationCacheDirectory;

import 'registry_evidence.dart';

const _dir = String.fromEnvironment('STT_STATEFUL_DIR');

/// WAV data chunk starts after the 44-byte canonical PCM header.
const _wavHeaderBytes = 44;

Future<Uint8List> _pcm() async {
  final wav = await rootBundle.load('assets/test/test_audio.wav');
  return Uint8List.sublistView(wav.buffer.asUint8List(), _wavHeaderBytes);
}

Future<void> _install(String model, SttModelType type) =>
    FlutterEdgeAi.installStt()
        .modelFromFile('$_dir/$model')
        .tokenizerFromFile('$_dir/tokenizer.json')
        .ofType(type)
        .install();

/// The graph copies in the app's cache, by path, with their modification
/// times.
Future<Map<String, DateTime>> _copies() async {
  final dir = Directory(
    '${(await getApplicationCacheDirectory()).path}/flutter_edge_ai_speech/stt',
  );
  if (!dir.existsSync()) return {};
  return {
    for (final f in dir.listSync(recursive: true).whereType<File>())
      if (f.path.endsWith('.tflite')) f.path: f.lastModifiedSync(),
  };
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final (model, required) in [
    ('whisper_tiny_stateful_f32.litertlm', true),
    ('whisper_tiny_30s_i8.litertlm', false),
    ('whisper_tiny_30s_i8_stateful.litertlm', false),
  ]) {
    testWidgets('$model transcribes through the public STT API', (_) async {
      expect(_dir, isNotEmpty, reason: 'pass --dart-define=STT_STATEFUL_DIR');
      if (!File('$_dir/$model').existsSync()) {
        expect(required, isFalse, reason: '$model is required');
        markTestSkipped('no $model in $_dir');
        return;
      }
      final backend = speechBackendFromDefine();
      await FlutterEdgeAi.initialize(sttBackends: const [LiteRtSttBackend()]);
      await _install(model, SttModelType.whisper);

      final loads = <int>[];
      Map<String, DateTime>? afterFirst;
      for (var run = 0; run < 2; run++) {
        final load = Stopwatch()..start();
        final recognizer = await FlutterEdgeAi.getActiveStt(
          preferredBackend: backend,
        );
        loads.add(load.elapsedMilliseconds);
        try {
          final decode = Stopwatch()..start();
          final transcript = await recognizer.transcribe(await _pcm());
          debugPrint(
            'STT-LITERTLM[$model ${backend.name}] run $run load '
            '${loads.last} ms, transcribe ${decode.elapsedMilliseconds} ms '
            '<<<$transcript>>>',
          );
          final low = transcript.toLowerCase();
          expect(low, contains('she'));
          expect(low, contains('year'));
          // The int8 files' words drift on a GPU (the stateful one read
          // "she had jedaksu and gracie washwell all year." on Linux
          // WebGPU, "greasy" on its CPU); the f32 export's do not.
          if (!(model.contains('_i8') && backend == PreferredBackend.gpu)) {
            expect(low, contains('greasy'));
          }
        } finally {
          await recognizer.close();
        }
        if (run == 0) {
          afterFirst = await _copies();
          expect(afterFirst, isNotEmpty, reason: 'the graph was copied');
        }
      }
      expect(
        await _copies(),
        afterFirst,
        reason: 'the second load reuses the copy, it does not rewrite it',
      );
      // The first load copies the graph, the second reuses the copy.
      debugPrint('STT-LITERTLM[$model ${backend.name}] loads $loads ms');
    }, timeout: const Timeout(Duration(minutes: 15)));
  }

  testWidgets('a whisper container installed as moonshine is refused', (
    _,
  ) async {
    expect(_dir, isNotEmpty, reason: 'pass --dart-define=STT_STATEFUL_DIR');
    await FlutterEdgeAi.initialize(sttBackends: const [LiteRtSttBackend()]);
    await _install(
      'whisper_tiny_stateful_f32.litertlm',
      SttModelType.moonshine,
    );
    Object? error;
    try {
      final recognizer = await FlutterEdgeAi.getActiveStt(
        preferredBackend: PreferredBackend.cpu,
      );
      await recognizer.close();
    } catch (e) {
      error = e;
    }
    debugPrint('STT-LITERTLM-REFUSED<<<$error>>>');
    expect(
      error,
      isA<ArgumentError>().having(
        (e) => e.message,
        'message',
        contains(
          'STT loads Whisper .litertlm containers only, and this one is '
          'installed as moonshine',
        ),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}
