import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// A model turn that says something and then calls a tool is recorded the
/// same way on every path, streamed or not: the text before the call in
/// [Message.narration], the call alone in [Message.text].
final class _Session extends InferenceModelSession with RawSdkResponseSession {
  _Session(this.tokens, this.raw);

  final List<String> tokens;
  final String? raw;

  @override
  EngineTurn startTurn() => EngineTurn(text: getResponseAsync(), end: null);
  @override
  void validateMessage(Message message) {}
  @override
  String? get lastRawResponse => raw;
  @override
  Future<void> addQueryChunk(Message message) async {}
  @override
  Future<String> getResponse() async => tokens.join();
  @override
  Stream<String> getResponseAsync() => Stream.fromIterable(tokens);
  @override
  Future<int> sizeInTokens(String text) async => text.length ~/ 4;
  @override
  Future<void> stopGeneration() async {}
  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();
  @override
  Future<void> closeSession() async {}
}

const _tool = Tool(
  name: 'runIntent',
  description: 'run an intent',
  parameters: {
    'type': 'object',
    'properties': {
      'intent': {'type': 'string'},
    },
  },
);

const _call = FunctionCallResponse(name: 'runIntent', args: {'intent': 'x'});

Future<InferenceChat> _chat(
  ModelType type,
  ModelFileType fileType,
  List<String> tokens,
  String? raw,
) async {
  final chat = InferenceChat(
    sessionCreator: () async => _Session(tokens, raw),
    maxTokens: 1024,
    modelType: type,
    fileType: fileType,
    supportsFunctionCalls: true,
    tools: const [_tool],
  );
  await chat.initSession();
  await chat.addQuery(const Message(text: 'hi', isUser: true));
  return chat;
}

List<Message> _modelTurn(InferenceChat chat) =>
    chat.fullHistory.where((m) => !m.isUser).toList();

String _textChunk(String text) =>
    '{"role":"assistant","content":[{"type":"text","text":"$text"}]}';

const _callChunk =
    '{"role":"assistant","tool_calls":[{"type":"function","function":'
    '{"name":"runIntent","arguments":{"intent":"x"}}}]}';

/// One case: a model, its file, the tokens its session streams, the raw SDK
/// response, and the call text the history keeps.
typedef _Case = ({
  String name,
  ModelType type,
  ModelFileType fileType,
  List<String> tokens,
  String? raw,
  String callText,
});

const _json = '{"name":"runIntent","parameters":{"intent":"x"}}';
const _qwenCall = '<tool_call>\n$_json\n</tool_call>';
const _fgCall =
    '<start_function_call>call:runIntent{intent:<escape>x<escape>}'
    '<end_function_call>';

final List<_Case> _cases = [
  (
    name: 'general, JSON call',
    type: ModelType.general,
    fileType: ModelFileType.task,
    tokens: const ['Let me ', 'check.', '\n', _json],
    raw: null,
    callText: _json,
  ),
  (
    name: 'Qwen, <tool_call> block',
    type: ModelType.qwen3,
    fileType: ModelFileType.binary,
    tokens: const [
      'Let me ',
      'check.',
      '\n<tool_call>\n',
      _json,
      '\n</tool_call>',
    ],
    raw: null,
    callText: _qwenCall,
  ),
  (
    name: 'FunctionGemma text',
    type: ModelType.functionGemma,
    fileType: ModelFileType.task,
    tokens: const [
      'Let me ',
      'check.',
      '<start_function_call>',
      'call:runIntent{intent:<escape>x<escape>}',
      '<end_function_call>',
    ],
    raw: null,
    callText: _fgCall,
  ),
  (
    name: 'Gemma 4 SDK passthrough',
    type: ModelType.gemma4,
    fileType: ModelFileType.litertlm,
    tokens: [
      SdkTextExtractor.extractTextFromResponse(_textChunk('Let me ')),
      SdkTextExtractor.extractTextFromResponse(_textChunk('check.')),
      _callChunk,
    ],
    raw: '${_textChunk('Let me ')}${_textChunk('check.')}$_callChunk',
    callText: _callChunk,
  ),
];

void main() {
  for (final c in _cases) {
    group(c.name, () {
      test(
        'the blocking and the streamed turn record the same message',
        () async {
          final blocking = await _chat(c.type, c.fileType, c.tokens, c.raw);
          expect(await blocking.generateChatResponse(), _call);

          final streamed = await _chat(c.type, c.fileType, c.tokens, c.raw);
          expect(
            (await streamed.generateChatResponseAsync().toList())
                .whereType<FunctionCallResponse>(),
            [_call],
          );

          final recorded = Message.toolCall(
            text: c.callText,
            calls: const [_call],
            narration: 'Let me check.',
          );
          expect(_modelTurn(blocking), [recorded]);
          expect(_modelTurn(streamed), [recorded]);
        },
      );

      test('a call with nothing before it has no narration', () async {
        final tokens = c.raw == null
            ? c.tokens.skipWhile((t) => !t.contains('<') && t != _json).toList()
            : [_callChunk];
        final raw = c.raw == null ? null : _callChunk;
        for (final streamedTurn in [false, true]) {
          final chat = await _chat(c.type, c.fileType, tokens, raw);
          if (streamedTurn) {
            await chat.generateChatResponseAsync().toList();
          } else {
            await chat.generateChatResponse();
          }
          expect(_modelTurn(chat).single.narration, isNull);
          expect(_modelTurn(chat).single.text, c.callText);
        }
      });
    });
  }

  test(
    'two calls streamed in one turn each keep their own narration',
    () async {
      const other = '{"name":"runIntent","parameters":{"intent":"y"}}';
      final chat = await _chat(ModelType.general, ModelFileType.task, [
        'Let me check.',
        '\n',
        // A call is complete when a token completes it.
        _json.substring(0, _json.length - 1),
        '}',
        '\nAnd the other one.',
        '\n',
        other.substring(0, other.length - 1),
        '}',
      ], null);
      await chat.generateChatResponseAsync().toList();

      expect(_modelTurn(chat).map((m) => (m.narration, m.text)), [
        ('Let me check.', _json),
        ('And the other one.', other),
      ]);
    },
  );

  test('a narration counts toward the context, streamed or not', () async {
    final c = _cases.first;
    final silentTokens = c.tokens.skip(2).toList();
    for (final streamedTurn in [false, true]) {
      Future<int> tokensAfter(List<String> tokens) async {
        final chat = await _chat(c.type, c.fileType, tokens, null);
        final before = chat.currentTokens;
        if (streamedTurn) {
          await chat.generateChatResponseAsync().toList();
        } else {
          await chat.generateChatResponse();
        }
        return chat.currentTokens - before;
      }

      // The fake session counts four characters a token.
      expect(
        await tokensAfter(c.tokens) - await tokensAfter(silentTokens),
        'Let me check.'.length ~/ 4,
        reason: streamedTurn ? 'streamed' : 'blocking',
      );
    }
  });
}
