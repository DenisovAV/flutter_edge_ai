// On-device check of #949: a stateless and a stateful export of one Whisper
// checkpoint give the same token ids for the bundled clip, and the stateful
// file transcribes through the public STT API.
//
// The files are not downloaded by the test. STT_STATEFUL_DIR names a
// directory the app can read (on Android /data/local/tmp/...) with
// `tokenizer.json` (openai/whisper-tiny's, which base shares) and, per size,
// `whisper_<size>_30s_f32.tflite` (the catalog's stateless file) and
// `whisper_<size>_stateful_f32.tflite` (litert-torch's `asr_model.tflite`,
// see the package test stt_stateful_decoder_real_test.dart for the export
// command). A size without its pair is skipped; tiny is required.
//
// Run: flutter test integration_test/stt_stateful_decoder_test.dart -d <id> --no-uninstall \
//        --dart-define=STT_STATEFUL_DIR=<dir> [--dart-define=SPEECH_BACKEND=gpu]
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
// ignore: implementation_imports — compares the two decoders' token ids
import 'package:flutter_edge_ai_speech/src/litert/stt_core.dart';
// ignore: implementation_imports — compares the two decoders' token ids
import 'package:flutter_edge_ai_speech/src/model/stt_model_profile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'registry_evidence.dart';

const _dir = String.fromEnvironment('STT_STATEFUL_DIR');

/// WAV data chunk starts after the 44-byte canonical PCM header.
const _wavHeaderBytes = 44;

Future<Uint8List> _pcm() async {
  final wav = await rootBundle.load('assets/test/test_audio.wav');
  return Uint8List.sublistView(wav.buffer.asUint8List(), _wavHeaderBytes);
}

Float32List _samples(Uint8List pcm) {
  final ints = Int16List.sublistView(pcm);
  return Float32List.fromList([for (final s in ints) s / 32768.0]);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final size in ['tiny', 'base']) {
    testWidgets('whisper-$size: stateless and stateful give the same tokens', (
      _,
    ) async {
      expect(_dir, isNotEmpty, reason: 'pass --dart-define=STT_STATEFUL_DIR');
      final backend = speechBackendFromDefine();
      final stateless = '$_dir/whisper_${size}_30s_f32.tflite';
      final stateful = '$_dir/whisper_${size}_stateful_f32.tflite';
      if (!File(stateful).existsSync() || !File(stateless).existsSync()) {
        expect(size, isNot('tiny'), reason: 'tiny files are required');
        markTestSkipped('no whisper-$size pair in $_dir');
        return;
      }
      final samples = _samples(await _pcm());
      Future<(List<int>, int, int)> run(String model) async {
        final load = Stopwatch()..start();
        final core = await SttCore.load(
          modelPath: model,
          tokenizerPath: '$_dir/tokenizer.json',
          profile: const SttModelProfile.whisper(),
          backend: backend,
        );
        final loadMs = load.elapsedMilliseconds;
        try {
          final decode = Stopwatch()..start();
          final ids = core.transcribeTokens(samples);
          return (ids, loadMs, decode.elapsedMilliseconds);
        } finally {
          core.dispose();
        }
      }

      final (a, aLoad, aMs) = await run(stateless);
      final (b, bLoad, bMs) = await run(stateful);
      debugPrint(
        'STT-STATEFUL[$size ${backend.name}] stateless load $aLoad ms, '
        'transcribe $aMs ms; stateful load $bLoad ms, transcribe $bMs ms; '
        '${a.length} tokens $a',
      );
      expect(a.length, greaterThan(4 + 5), reason: 'a sentence, not a stub');
      expect(b, a);
    }, timeout: const Timeout(Duration(minutes: 15)));
  }

  testWidgets('a stateful export transcribes through the public STT API', (
    _,
  ) async {
    expect(_dir, isNotEmpty, reason: 'pass --dart-define=STT_STATEFUL_DIR');
    final backend = speechBackendFromDefine();
    await FlutterEdgeAi.initialize(sttBackends: const [LiteRtSttBackend()]);
    await FlutterEdgeAi.installStt()
        .modelFromFile('$_dir/whisper_tiny_stateful_f32.tflite')
        .tokenizerFromFile('$_dir/tokenizer.json')
        .ofType(SttModelType.whisper)
        .install();
    final recognizer = await FlutterEdgeAi.getActiveStt(
      preferredBackend: backend,
    );
    try {
      final transcript = await recognizer.transcribe(await _pcm());
      debugPrint('STT-STATEFUL-PUBLIC[${backend.name}]<<<$transcript>>>');
      final low = transcript.toLowerCase();
      expect(low, contains('she'));
      expect(low, contains('greasy'));
      expect(low, contains('year'));
    } finally {
      await recognizer.close();
    }
  }, timeout: const Timeout(Duration(minutes: 15)));
}
