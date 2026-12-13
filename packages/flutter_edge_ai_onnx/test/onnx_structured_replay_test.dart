// A replayed history reaches the chat template by role (#m10): the native
// session seeds a fresh generator with the turns before the last, the web
// session sends one message per turn. Before, the native session sent every
// staged message as one user message and the web one sent each as a user
// message, which Gemma 3's template refuses ("Conversation roles must
// alternate").
import 'dart:convert';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/chat_messages.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_worker.dart';

/// Gemma 3's template rule (`onnx-community/gemma-3-270m-it-ONNX`
/// `chat_template`): a leading system message is taken out, then roles must
/// alternate user/assistant starting with the user, or it raises.
void _gemma3Render(List<Map<String, String>> messages) {
  final loop = messages.isNotEmpty && messages.first['role'] == 'system'
      ? messages.sublist(1)
      : messages;
  for (var i = 0; i < loop.length; i++) {
    if ((loop[i]['role'] == 'user') != (i.isEven)) {
      throw StateError(
        'Conversation roles must alternate user/assistant/user/assistant/...',
      );
    }
  }
}

final _question = Message.text(
  text: "What's the weather in Paris?",
  isUser: true,
);
final _call = Message.toolCall(
  text: '{"name": "get_weather", "parameters": {"city": "Paris"}}',
  calls: const [
    FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
  ],
);
final _result = Message.toolResponse(
  toolName: 'get_weather',
  response: {'temp_c': 18, 'sky': 'cloudy'},
);
const _toolsPrompt = 'You have access to functions. Respond with JSON.';

List<Map<String, String>> _staged(List<Message> messages) => [
  for (final m in messages)
    ?onnxChatMessage(
      m,
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.onnx,
    ),
];

void main() {
  group('the template messages of a replayed history', () {
    test('a Genkit tool history renders through Gemma 3\'s rule', () {
      final messages = mergeOnnxChatRoles([
        {'role': 'system', 'content': 'Be brief.'},
        ..._staged([
          Message.text(text: _toolsPrompt, isUser: true),
          _question,
          _call,
          _result,
          Message.text(text: 'And in Rome?', isUser: true),
        ]),
      ]);
      expect(() => _gemma3Render(messages), returnsNormally);
      expect(messages.map((m) => m['role']), [
        'system',
        'user',
        'assistant',
        'user',
      ]);
      // Core's tools prompt and the question are one user turn.
      expect(messages[1]['content'], '$_toolsPrompt\n\n${_question.text}');
      // The call as the model wrote it, in the assistant's turn.
      expect(messages[2]['content'], _call.text);
      // The result in core's wrapper, with its tool's name, as a live chat
      // sends it, then the next question.
      expect(
        messages[3]['content'],
        startsWith('<tool_response>\nTool Name: get_weather\n'),
      );
      expect(messages[3]['content'], endsWith('And in Rome?'));
    });

    test('every message as a user message (the web session before) breaks '
        'Gemma 3', () {
      final allUser = [
        for (final m in [_question, _call, _result])
          {'role': 'user', 'content': m.text},
      ];
      expect(() => _gemma3Render(allUser), throwsStateError);
    });

    test('a model turn written as text, then its call, is one assistant '
        'turn', () {
      final messages = mergeOnnxChatRoles(
        _staged([
          _question,
          Message.text(text: 'Let me check the weather.'),
          _call,
          _result,
        ]),
      );
      expect(messages.map((m) => m['role']), ['user', 'assistant', 'user']);
      expect(
        messages[1]['content'],
        'Let me check the weather.\n${_call.text}',
      );
    });

    test('UI-only messages do not reach the model', () {
      expect(_staged([Message.systemInfo(text: 'Calling get_weather')]), []);
      expect(_staged([Message.thinking(text: 'hmm')]), []);
    });

    test('splitOnnxReplay: the turns before the last seed, the last user '
        'turn is the prompt', () {
      final split = splitOnnxReplay(_staged([_question, _call, _result]))!;
      expect(split.seed, [
        {'role': 'user', 'content': _question.text},
        {'role': 'assistant', 'content': _call.text},
      ]);
      expect(split.prompt, startsWith('<tool_response>'));
    });

    test('splitOnnxReplay leaves a turn with no model turn, or none to '
        'answer, to the single user message', () {
      expect(splitOnnxReplay(_staged([_question])), isNull);
      expect(
        splitOnnxReplay(
          _staged([Message.text(text: _toolsPrompt, isUser: true), _question]),
        ),
        isNull,
      );
      expect(splitOnnxReplay(_staged([_question, _call])), isNull);
      expect(splitOnnxReplay(_staged([_call, _result])), isNull);
    });
  });

  group('the native session (real client, fake worker)', () {
    late GenAiFfiClient client;
    late OnnxInferenceModel model;

    setUp(() async {
      client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
      await client.load('/tmp/unused-fake-model-dir');
      model = OnnxInferenceModel(
        client: client,
        maxTokens: 1024,
        modelType: ModelType.qwen,
        activeBackend: PreferredBackend.cpu,
        onClose: () {},
      );
    });

    tearDown(() => model.close());

    String script() => jsonEncode({
      'chunks': ['ok'],
      'echoSeed': true,
    });

    test('a replayed tool history seeds the fresh generator by role', () async {
      final session = await model.openSession();
      for (final m in [
        _question,
        _call,
        _result,
        Message.text(text: 'It is 18 degrees and cloudy.'),
        Message.text(text: script(), isUser: true),
      ]) {
        await session.addQueryChunk(m);
      }
      final reply = await session.getResponse();
      final seed = jsonDecode(
        RegExp(r'^\[seed=(.*)\]ok$').firstMatch(reply)!.group(1)!,
      );
      expect(seed, [
        {'role': 'user', 'content': _question.text},
        {'role': 'assistant', 'content': _call.text},
        {
          'role': 'user',
          'content': _result.transformToChatPrompt(
            type: ModelType.qwen,
            fileType: ModelFileType.onnx,
          ),
        },
        {'role': 'assistant', 'content': 'It is 18 degrees and cloudy.'},
      ]);
    });

    test('the prompt is the last user turn only', () async {
      final session = await model.openSession();
      for (final m in [_question, _call, _result]) {
        await session.addQueryChunk(m);
      }
      // The fake echoes a prompt that is not a script.
      expect(
        await session.getResponse(),
        _result.transformToChatPrompt(
          type: ModelType.qwen,
          fileType: ModelFileType.onnx,
        ),
      );
    });

    test('a live generator keeps the single user message', () async {
      final session = await model.openSession();
      await session.addQueryChunk(_question);
      await session.getResponse();
      await session.addQueryChunk(Message.text(text: 'Noted.'));
      await session.addQueryChunk(Message.text(text: script(), isUser: true));
      // Not seeded: the staged text goes as one user turn, as before.
      expect(await session.getResponse(), 'Noted.${script()}');
    });

    test('a first turn with nothing replayed is not seeded', () async {
      final session = await model.openSession();
      await session.addQueryChunk(Message.text(text: script(), isUser: true));
      expect(await session.getResponse(), '[seed=null]ok');
    });
  });

  test('a call\'s narration goes before the call in the assistant turn', () {
    final narrated = Message.toolCall(
      text: _call.text,
      calls: _call.toolCalls,
      narration: 'Let me check the weather.',
    );
    expect(_staged([narrated]), [
      {
        'role': 'assistant',
        'content': 'Let me check the weather.\n${_call.text}',
      },
    ]);
  });
}
