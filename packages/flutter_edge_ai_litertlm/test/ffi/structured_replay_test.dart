// A history replayed into a session (Genkit's per-request history, core's
// rebuild, clearHistory(replayHistory:)) reaches LiteRT-LM by role: the
// conversation starts from the history (user, the model's turn with its
// calls, tool results) and the last turn is sent. Sent as one user message,
// FunctionGemma 270M called the tool it had already called instead of
// answering (macOS CPU, greedy, 2026-12-13). The fake below answers the way
// that model did: a call again unless its conversation holds the model's
// call.
import 'dart:convert';
import 'dart:ffi';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/bindings.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;

import 'ffi_test_support.dart';

const _tool = Tool(
  name: 'get_weather',
  description: 'The weather in a city',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string'},
    },
  },
);

const _call =
    '{"role":"assistant","tool_calls":[{"type":"function",'
    '"function":{"name":"get_weather","arguments":{"city":"Paris"}}}]}';
const _answer =
    '{"role":"assistant","content":[{"type":"text",'
    '"text":"It is 18 degrees and cloudy."}]}';

/// A model over a fake client whose conversations answer as FunctionGemma
/// did, recording the history each conversation started from.
({Future<InferenceChat> Function() chat, List<String?> histories}) _fixture(
  ModelType modelType,
) {
  final client = LiteRtLmFfiClient();
  final histories = <String?>[];
  var next = 0x7400;
  String? history;
  final called = <Pointer<LiteRtLmConversation>>{};
  client
    ..virtualCreateForTest = (historyJson) async {
      histories.add(historyJson);
      history = historyJson;
      final conv = Pointer<LiteRtLmConversation>.fromAddress(next += 8);
      client.registerLiveForTest(conv);
      return conv;
    }
    ..virtualSendForTest = (conversation) {
      final send = client.newTurnForTest(conversation);
      // The model's call is in this conversation: in the history it started
      // from, or as its own earlier reply.
      final holdsCall =
          called.contains(conversation) ||
          (jsonDecode(history ?? '[]') as List).any(
            (m) => (m as Map)['tool_calls'] != null,
          );
      if (!holdsCall) called.add(conversation);
      Future(() {
        send
          ..chunk(holdsCall ? _answer : _call)
          ..finished();
      });
      return send;
    };
  final model = ffiModelForClient(
    ffiClient: client,
    maxTokens: 1024,
    modelType: modelType,
    activeBackend: PreferredBackend.cpu,
    onClose: () {},
  );
  return (
    chat: () => model.openChat(
      tools: const [_tool],
      supportsFunctionCalls: true,
      topK: 1,
    ),
    histories: histories,
  );
}

final _history = [
  const Message(text: "What's the weather in Paris?", isUser: true),
  Message.toolCall(
    calls: const [
      FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
    ],
  ),
  Message.toolResponse(
    toolName: 'get_weather',
    response: {'temp_c': 18, 'sky': 'cloudy'},
  ),
];

void main() {
  test('a replayed tool history is answered, not called again', () async {
    final f = _fixture(ModelType.functionGemma);
    final chat = await f.chat();
    addTearDown(chat.close);
    for (final m in _history) {
      await chat.addQueryChunk(m);
    }
    final reply = await chat.generateChatResponse();
    expect(reply, isA<TextResponse>());
    expect((reply as TextResponse).token, 'It is 18 degrees and cloudy.');
    // The conversation started from the user's question and the model's
    // call; the tool result was the turn.
    final history = jsonDecode(f.histories.last!) as List;
    expect(
      [for (final m in history) (m as Map)['role']],
      ['user', 'assistant'],
    );
    expect((history.last as Map)['tool_calls'], [
      {
        'type': 'function',
        'function': {
          'name': 'get_weather',
          'arguments': {'city': 'Paris'},
        },
      },
    ]);
  });

  test('a live chat keeps one conversation: nothing is replayed', () async {
    final f = _fixture(ModelType.functionGemma);
    final chat = await f.chat();
    addTearDown(chat.close);
    await chat.addQueryChunk(_history.first);
    expect(await chat.generateChatResponse(), isA<FunctionCallResponse>());
    await chat.addQueryChunk(_history.last);
    expect(await chat.generateChatResponse(), isA<TextResponse>());
    // One conversation, created without a history; its second turn replays
    // the first exchange as the virtual backing always has.
    expect(f.histories.first, isNull);
  });

  test(
    'a model message staged on a live conversation does not reopen it',
    () async {
      final f = _fixture(ModelType.gemma4);
      final chat = await f.chat();
      addTearDown(chat.close);
      await chat.addQueryChunk(_history.first);
      expect(await chat.generateChatResponse(), isA<FunctionCallResponse>());
      await chat.addQueryChunk(_history.last);
      await chat.generateChatResponse();
      await chat.addQueryChunk(const Message(text: 'Noted.'));
      await chat.addQueryChunk(const Message(text: 'And Rome?', isUser: true));
      await chat.generateChatResponse();
      // Reopening would drop what the conversation holds: it is the one
      // conversation the session opened with.
      expect(f.histories, [null]);
    },
  );
}
