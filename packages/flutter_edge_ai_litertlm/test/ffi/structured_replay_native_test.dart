// A replayed tool history on the REAL libLiteRtLm, in the host VM, through
// core's chat: the question, the model's call and the tool's result are
// given to a new chat as history, as Genkit gives every request, and the
// model must answer from the result rather than call the tool again.
//
// Opt-in, skipped unless LITERTLM_LLM is set:
// - LITERTLM_LLM=<a .litertlm with native tool calling: FunctionGemma 270M,
//   Gemma 4 E2B>; LITERTLM_LLM_TYPE=<ModelType name, default functionGemma>;
// - LITERTLM_BACKEND=cpu|gpu (default cpu), LITERTLM_RUNS (default 3).
//
//   LITERTLM_LLM=…/functiongemma-270M-it.litertlm \
//     flutter test test/ffi/structured_replay_native_test.dart
@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/litert_lm_engine.dart';
import 'package:flutter_edge_ai_litertlm/src/litert_lm_engine_host.dart';
import 'package:flutter_test/flutter_test.dart';

final _env = Platform.environment;
final _modelPath = _env['LITERTLM_LLM'];
final _type = ModelType.values.byName(
  _env['LITERTLM_LLM_TYPE'] ?? 'functionGemma',
);
final _backend = PreferredBackend.values.byName(
  _env['LITERTLM_BACKEND'] ?? 'cpu',
);
final _runs = int.parse(_env['LITERTLM_RUNS'] ?? '3');
final _skip = _modelPath == null
    ? 'LITERTLM_LLM is not set'
    : !File(_modelPath!).existsSync()
    ? 'LITERTLM_LLM names no file: $_modelPath'
    : null;

class _Host extends LiteRtLmEngineHost {
  _Host(this.dir);
  final String dir;
  @override
  Future<String> cacheDir() async => dir;
}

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
  test(
    'a replayed tool history is answered, not called again',
    () async {
      final cache = Directory.systemTemp.createTempSync('structured_replay_');
      debugLiteRtLmEngineHost = _Host(cache.path);
      final model = await const LiteRtLmEngine().createModel(
        InferenceModelSpec(
          name: 'structured-replay',
          modelSource: FileSource(_modelPath!),
          modelType: _type,
          fileType: ModelFileType.litertlm,
        ),
        RuntimeConfig(
          maxTokens: 2048,
          modelPath: _modelPath!,
          preferredBackend: _backend,
        ),
      );
      var answered = 0;
      try {
        for (var run = 0; run < _runs; run++) {
          final chat = await model.openChat(
            tools: const [_tool],
            supportsFunctionCalls: true,
            topK: 1,
          );
          try {
            for (final m in [
              const Message(text: "What's the weather in Paris?", isUser: true),
              Message.toolCall(
                calls: const [
                  FunctionCallResponse(
                    name: 'get_weather',
                    args: {'city': 'Paris'},
                  ),
                ],
              ),
              Message.toolResponse(
                toolName: 'get_weather',
                response: {'temp_c': 18, 'sky': 'cloudy'},
              ),
            ]) {
              await chat.addQueryChunk(m);
            }
            final reply = await chat.generateChatResponse();
            // ignore: avoid_print
            print('RESULT structured_replay/${_type.name} run $run: $reply');
            if (reply is TextResponse) answered++;
          } finally {
            await chat.close();
          }
        }
        // ignore: avoid_print
        print(
          'RESULT structured_replay/${_type.name} answered=$answered/$_runs',
        );
        expect(answered, _runs);
      } finally {
        await model.close();
        debugLiteRtLmEngineHost = null;
        cache.deleteSync(recursive: true);
      }
    },
    skip: _skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
