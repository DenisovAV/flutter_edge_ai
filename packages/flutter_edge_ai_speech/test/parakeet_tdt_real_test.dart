import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
import 'package:flutter_test/flutter_test.dart';

// Reuse the example's WAV reader in the opt-in host test.
// ignore: avoid_relative_lib_imports
import '../example/lib/audio_converter.dart';

void main() {
  final env = Platform.environment;
  final model = env['PARAKEET_TDT_MODEL'];
  final tokenizer = env['PARAKEET_TDT_TOKENIZER'];
  final audio = env['PARAKEET_TDT_WAV'];
  final expected = env['PARAKEET_TDT_EXPECTED'];

  test(
    'Parakeet TDT transcribes a real WAV through the LiteRT CPU backend',
    () async {
      final wav = AudioConverter.parseWav(await File(audio!).readAsBytes());
      expect(wav.sampleRate, 16000);
      expect(wav.channels, 1);
      expect(wav.pcmData.length, lessThanOrEqualTo(80000 * 2));
      final variant = LiteRtSpeechModels.sttById(
        'parakeet-tdt-0.6b-v3',
      )!.variants.single;
      final spec = SttModelSpec(
        name: variant.id,
        modelSource: NetworkSource(variant.model.url),
        tokenizerSource: NetworkSource(variant.tokenizer.url),
        sttModelType: variant.type,
      );
      final recognizer = await const LiteRtSttBackend().createModel(
        spec,
        RuntimeConfig(
          maxTokens: 0,
          modelPath: model!,
          tokenizerPath: tokenizer!,
          preferredBackend: PreferredBackend.cpu,
        ),
      );
      try {
        expect(recognizer.streaming, isNull);
        final transcript = await recognizer.transcribe(wav.pcmData);
        // ignore: avoid_print
        print('Parakeet TDT transcript: $transcript');
        expect(transcript, expected);
      } finally {
        await recognizer.close();
      }
    },
    skip: [model, tokenizer, audio, expected].contains(null)
        ? 'Set PARAKEET_TDT_{MODEL,TOKENIZER,WAV,EXPECTED} to run'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
