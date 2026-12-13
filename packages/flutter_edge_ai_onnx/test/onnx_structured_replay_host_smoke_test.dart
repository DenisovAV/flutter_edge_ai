// Host smoke test for a replayed history (REAL ORT-GenAI through the real
// `dart:ffi` worker, through core's chat): a history given to a new chat, as
// Genkit gives every request, reaches the chat template by role.
//
// Skips cleanly unless the libraries and a model are available locally:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=/dir/with/libonnxruntime+libonnxruntime-genai
//   ONNX_SMOKE_GENAI_MODEL_DIR=/dir/with/genai_config.json
//   ONNX_SMOKE_MODEL_TYPE=qwen   (ModelType name; gemmaIt for Gemma 3)
// Written against Qwen2.5-0.5B-Instruct (int4 CPU) and gemma-3-270m-it (fp32
// CPU), both from onnxruntime-genai 0.20.0's model builder.
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';

const _tool = Tool(
  name: 'get_weather',
  description: 'Gets the current weather for a city.',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string', 'description': 'The city name'},
    },
    'required': ['city'],
  },
);

void main() {
  final libsDir = Platform.environment[genAiLibsDirEnvVar];
  final modelDir = Platform.environment['ONNX_SMOKE_GENAI_MODEL_DIR'];
  final modelType = ModelType.values.byName(
    Platform.environment['ONNX_SMOKE_MODEL_TYPE'] ?? 'qwen',
  );
  final available =
      libsDir != null &&
      libsDir.isNotEmpty &&
      modelDir != null &&
      File('$modelDir/genai_config.json').existsSync();

  late GenAiFfiClient client;
  late OnnxInferenceModel model;
  setUpAll(() async {
    if (!available) return;
    client = GenAiFfiClient();
    await client.load(modelDir, contextWindow: 1024);
    model = OnnxInferenceModel(
      client: client,
      maxTokens: 1024,
      modelType: modelType,
      activeBackend: null,
      onClose: () {},
    );
  });
  tearDownAll(() async {
    if (available) await model.close();
  });

  Future<ModelResponse> replay(
    List<Message> history, {
    bool tools = false,
  }) async {
    final chat = await model.openChat(
      tools: tools ? const [_tool] : const [],
      supportsFunctionCalls: tools,
      topK: 1,
      maxOutputTokens: 48,
    );
    try {
      for (final m in history) {
        await chat.addQueryChunk(m);
      }
      final reply = await chat.generateChatResponse();
      // ignore: avoid_print
      print('RESULT onnx_replay/${modelType.name} tools=$tools: $reply');
      return reply;
    } finally {
      await chat.close();
    }
  }

  test('a replayed conversation is answered from its earlier turns', () async {
    final reply = await replay(const [
      Message(text: 'My name is Ada. Reply with OK only.', isUser: true),
      Message(text: 'OK'),
      Message(
        text: 'What is my name? Answer with the name only.',
        isUser: true,
      ),
    ]);
    expect(reply, isA<TextResponse>());
    expect((reply as TextResponse).token.toLowerCase(), contains('ada'));
  }, skip: available ? false : 'ORT-GenAI libraries or model not available');

  test('a replayed tool history renders without a template error', () async {
    final reply = await replay([
      const Message(text: "What's the weather in Paris?", isUser: true),
      Message.toolCall(
        text: '{"name": "get_weather", "parameters": {"city": "Paris"}}',
        calls: const [
          FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
        ],
      ),
      Message.toolResponse(
        toolName: 'get_weather',
        response: {'temp_c': 18, 'sky': 'cloudy'},
      ),
    ], tools: true);
    expect(reply, isNotNull);
  }, skip: available ? false : 'ORT-GenAI libraries or model not available');
}
