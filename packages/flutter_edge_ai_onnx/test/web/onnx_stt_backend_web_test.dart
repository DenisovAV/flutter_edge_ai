// The web `OnnxSttBackend`: it claims the Whisper folders the native one
// claims, so an app is told why they do not run, and refuses every load:
// onnxruntime-web has no ORT-GenAI. Imported through the barrel, so the
// conditional export is what is tested.
//
// tool/test_all.sh runs it in Chrome (dart2js and dart2wasm). Alone:
//   flutter test --platform chrome test/web/onnx_stt_backend_web_test.dart
@TestOn('browser')
library;

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';
import 'package:flutter_test/flutter_test.dart';

SttModelSpec _spec(String file, {SttModelType type = SttModelType.whisper}) =>
    SttModelSpec(
      name: 'w',
      modelSource: ModelSource.network('https://example.com/w/$file'),
      tokenizerSource: ModelSource.network(
        'https://example.com/w/tokenizer.json',
      ),
      sttModelType: type,
    );

void main() {
  test('claims what the native backend claims, at the same priority', () {
    const stt = OnnxSttBackend();
    expect(stt.priority, 10);
    expect(stt.canHandle(_spec('genai_config.json')), isTrue);
    expect(stt.canHandle(_spec('whisper.tflite')), isFalse);
    expect(
      stt.canHandle(_spec('genai_config.json', type: SttModelType.moonshine)),
      isFalse,
    );
  });

  test('refuses every load, naming ORT-GenAI', () async {
    await expectLater(
      const OnnxSttBackend().createModel(
        _spec('genai_config.json'),
        RuntimeConfig(maxTokens: 1024, modelPath: 'opfs://genai_config.json'),
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('ORT-GenAI'),
        ),
      ),
    );
  });
}
