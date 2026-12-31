import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('LiteRtSttBackend identity', () {
    const b = LiteRtSttBackend();
    expect(b.name, 'LiteRT STT');
    expect(b.priority, 0);
  });

  test(
    'LiteRtSttBackend.canHandle is unconditionally true (sole STT backend)',
    () {
      const b = LiteRtSttBackend();
      for (final type in SttModelType.values) {
        final spec = SttModelSpec(
          name: 'test-$type',
          modelSource: NetworkSource('https://example.com/model.tflite'),
          tokenizerSource: NetworkSource('https://example.com/tokenizer.json'),
          sttModelType: type,
        );
        expect(b.canHandle(spec), isTrue, reason: 'must handle $type');
      }
    },
  );

  // The "unimplemented families throw, naming the type" regression test
  // that used to live here was removed: as of this commit all 3
  // SttModelType values (moonshine, whisper, parakeet) resolve to a real
  // SttModelProfile, so there is no remaining "still unimplemented" family
  // to iterate over. Backend genericity (spec.sttModelType selects the
  // profile, never hardcoded) is now proven structurally by
  // stt_model_profile_test.dart's forType coverage of all 3 types, and
  // end-to-end on-device by the 3 device gates (stt_moonshine_test.dart,
  // whisper_tiny_test.dart, parakeet_ctc_test.dart).

  test('createModel requires config.tokenizerPath', () async {
    const b = LiteRtSttBackend();
    final spec = SttModelSpec(
      name: 'test',
      modelSource: NetworkSource('https://example.com/model.tflite'),
      tokenizerSource: NetworkSource('https://example.com/tokenizer.json'),
      sttModelType: SttModelType.moonshine,
    );
    const config = RuntimeConfig(maxTokens: 0, modelPath: '/tmp/model.tflite');

    await expectLater(
      () => b.createModel(spec, config),
      throwsA(isA<StateError>()),
    );
  });

  test(
    'createModel refuses an ORT-GenAI folder, naming the ONNX backend',
    () async {
      const b = LiteRtSttBackend();
      final spec = SttModelSpec(
        name: 'whisper-onnx',
        modelSource: FileSource('/m/genai_config.json'),
        tokenizerSource: FileSource('/m/tokenizer.json'),
        sttModelType: SttModelType.whisper,
      );
      for (final path in [r'/m/genai_config.json', r'C:\m\genai_config.json']) {
        await expectLater(
          () => b.createModel(
            spec,
            RuntimeConfig(
              maxTokens: 0,
              modelPath: path,
              tokenizerPath: '/m/tokenizer.json',
            ),
          ),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              contains('OnnxSttBackend'),
            ),
          ),
          reason: path,
        );
      }
    },
  );

  test('an ORT-GenAI folder of another model is refused without pointing to '
      'OnnxSttBackend, which runs Whisper only', () async {
    const b = LiteRtSttBackend();
    for (final type in [SttModelType.moonshine, SttModelType.parakeet]) {
      final spec = SttModelSpec(
        name: 'other-onnx',
        modelSource: FileSource('/m/genai_config.json'),
        tokenizerSource: FileSource('/m/tokenizer.json'),
        sttModelType: type,
      );
      await expectLater(
        () => b.createModel(
          spec,
          const RuntimeConfig(
            maxTokens: 0,
            modelPath: '/m/genai_config.json',
            tokenizerPath: '/m/tokenizer.json',
          ),
        ),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains(type.name), isNot(contains('OnnxSttBackend'))),
          ),
        ),
        reason: type.name,
      );
    }
  });
}
