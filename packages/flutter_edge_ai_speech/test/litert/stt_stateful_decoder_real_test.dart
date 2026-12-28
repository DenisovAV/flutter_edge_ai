// Real-model check of #949: a stateless and a stateful export of one Whisper
// checkpoint give the same token ids for the bundled clip, through SttCore on
// the host CPU.
//
// The files are not in the repo. STT_STATEFUL_DIR names a directory with
// `tokenizer.json` (openai/whisper-tiny's, which base shares) and, per size,
// `whisper_<size>_30s_f32.tflite` (the catalog's stateless file) and
// `whisper_<size>_stateful_f32.tflite` (litert-torch's `asr_model.tflite`:
// `python -m litert_torch.generative.export_hf openai/whisper-<size>
// --task=automatic_speech_recognition --quantization_recipe=None
// --input_sec=30 --keep_temporary_files=True`). Without it, or without a
// size's pair, that test is skipped.
@Tags(['whisper-artifacts'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart' show PreferredBackend;
import 'package:flutter_edge_ai_speech/src/litert/litert_speech_recognizer.dart'
    show pcm16LEToFloat32;
import 'package:flutter_edge_ai_speech/src/litert/stt_core.dart';
import 'package:flutter_edge_ai_speech/src/model/stt_model_profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final dir = Platform.environment['STT_STATEFUL_DIR'];
  // 16 kHz mono PCM16 after a 44-byte header: "She had your dark suit in
  // greasy wash water all year."
  Float32List clip() => pcm16LEToFloat32(
    File('example/assets/test_audio.wav').readAsBytesSync().sublist(44),
  );

  Future<List<int>> tokens(String model) async {
    final core = await SttCore.load(
      modelPath: '$dir/$model',
      tokenizerPath: '$dir/tokenizer.json',
      profile: const SttModelProfile.whisper(),
      backend: PreferredBackend.cpu,
    );
    try {
      return core.transcribeTokens(clip());
    } finally {
      core.dispose();
    }
  }

  for (final size in ['tiny', 'base']) {
    test(
      'whisper-$size: stateless and stateful give the same tokens',
      () async {
        final stateless = 'whisper_${size}_30s_f32.tflite';
        final stateful = 'whisper_${size}_stateful_f32.tflite';
        if (dir == null ||
            !File('$dir/$stateless').existsSync() ||
            !File('$dir/$stateful').existsSync()) {
          markTestSkipped('STT_STATEFUL_DIR has no $stateless + $stateful');
          return;
        }
        final a = await tokens(stateless);
        final b = await tokens(stateful);
        // ignore: avoid_print
        print('whisper-$size ${a.length} tokens: $a');
        expect(a.length, greaterThan(4 + 5), reason: 'a sentence, not a stub');
        expect(b, a);
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}
