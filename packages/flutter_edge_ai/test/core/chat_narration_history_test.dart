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
const _phiCall =
    '<|tool_calls|>[{"name":"runIntent","arguments":{"intent":"x"}}]'
    '<|/tool_calls|>';
const _deepSeekCall =
    '<｜tool▁calls▁begin｜><｜tool▁call▁begin｜>function<｜tool▁sep｜>runIntent\n'
    '{"intent":"x"}\n<｜tool▁call▁end｜><｜tool▁calls▁end｜>';
const _deepSeekFencedCall =
    '<｜tool▁calls▁begin｜><｜tool▁call▁begin｜>function<｜tool▁sep｜>runIntent\n'
    '```json\n{"intent":"x"}\n```<｜tool▁call▁end｜><｜tool▁calls▁end｜>';
const _llamaCall = '<|python_tag|>[runIntent(intent="x")]';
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
    name: 'Qwen 3, thinking before the narration',
    type: ModelType.qwen3,
    fileType: ModelFileType.binary,
    tokens: const [
      '<think>\nI need the tool.\n</think>\n',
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
    name: 'Phi, <|tool_calls|> block',
    type: ModelType.phi,
    fileType: ModelFileType.binary,
    tokens: const [
      'Let me ',
      'check.',
      '\n',
      '<|tool_calls|>',
      '[{"name":"runIntent","arguments":{"intent":"x"}}]',
      '<|/tool_calls|>',
    ],
    raw: null,
    callText: _phiCall,
  ),
  (
    name: 'DeepSeek, tool call tokens',
    type: ModelType.deepSeek,
    fileType: ModelFileType.task,
    tokens: const [
      // DeepSeek opens in thinking mode; its answer follows </think>.
      '</think>',
      'Let me ',
      'check.',
      '\n',
      '<｜tool▁calls▁begin｜><｜tool▁call▁begin｜>function<｜tool▁sep｜>runIntent\n',
      // The stream records the call at its end token: text after it is
      // not part of the call there.
      '{"intent":"x"}\n<｜tool▁call▁end｜><｜tool▁calls▁end｜>',
    ],
    raw: null,
    callText: _deepSeekCall,
  ),
  (
    name: 'DeepSeek, arguments in a code fence',
    type: ModelType.deepSeek,
    fileType: ModelFileType.task,
    tokens: const [
      '</think>',
      'Let me ',
      'check.',
      '\n',
      '<｜tool▁calls▁begin｜>',
      '<｜tool▁call▁begin｜>',
      'function',
      '<｜tool▁sep｜>',
      'runIntent\n',
      '```json\n',
      '{"intent":"x"}',
      '\n```',
      '<｜tool▁call▁end｜><｜tool▁calls▁end｜>',
    ],
    raw: null,
    callText: _deepSeekFencedCall,
  ),
  (
    name: 'Llama, <|python_tag|> call',
    type: ModelType.llama,
    fileType: ModelFileType.task,
    tokens: const [
      'Let me ',
      'check.',
      '\n',
      '<|python_tag|>',
      '[runIntent(intent="x")]',
    ],
    raw: null,
    callText: _llamaCall,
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
            ? [
                for (final t in c.tokens)
                  if (t != 'Let me ' && t != 'check.') t,
              ]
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

  test('a DeepSeek call longer than the buffer limit is one call, streamed or '
      'not', () async {
    final note = 'x' * 1100;
    for (final streamedTurn in [false, true]) {
      final chat = await _chat(ModelType.deepSeek, ModelFileType.task, [
        '</think>',
        '<｜tool▁calls▁begin｜>',
        '<｜tool▁call▁begin｜>',
        'function',
        '<｜tool▁sep｜>',
        'save\n',
        '```json\n',
        '{"note":"$note","items":[',
        // On its own this token is a call to `delete`.
        '{"name":"delete","parameters":{}}',
        ']}',
        '\n```',
        '<｜tool▁call▁end｜><｜tool▁calls▁end｜>',
      ], null);
      final responses = streamedTurn
          ? await chat.generateChatResponseAsync().toList()
          : [await chat.generateChatResponse()];
      expect(responses.whereType<FunctionCallResponse>(), [
        FunctionCallResponse(
          name: 'save',
          args: {
            'note': note,
            'items': [
              {'name': 'delete', 'parameters': <String, dynamic>{}},
            ],
          },
        ),
      ], reason: streamedTurn ? 'streamed' : 'blocking');
    }
  });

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

  test('a call at the end of the stream after one inside it keeps its own '
      'narration', () async {
    const other = '{"name":"runIntent","parameters":{"intent":"y"}}';
    final chat = await _chat(ModelType.general, ModelFileType.task, [
      'Let me check.',
      '\n',
      _json.substring(0, _json.length - 1),
      '}',
      '\nAnd the other one.',
      '\n',
      // One token: the stream ends before it is checked inside the stream.
      other,
    ], null);
    await chat.generateChatResponseAsync().toList();

    expect(_modelTurn(chat).map((m) => (m.narration, m.text)), [
      ('Let me check.', _json),
      ('And the other one.', other),
    ]);
  });

  test(
    'a brace that is no call stays in the narration, on both paths',
    () async {
      final tokens = [
        'Use ',
        '{x',
        '}',
        ' then.',
        '\n',
        _json.substring(0, _json.length - 1),
        '}',
      ];
      for (final streamedTurn in [false, true]) {
        final chat = await _chat(
          ModelType.general,
          ModelFileType.task,
          tokens,
          null,
        );
        if (streamedTurn) {
          await chat.generateChatResponseAsync().toList();
        } else {
          await chat.generateChatResponse();
        }
        expect(_modelTurn(chat).map((m) => (m.narration, m.text)), [
          ('Use {x} then.', _json),
        ], reason: streamedTurn ? 'streamed' : 'blocking');
      }
    },
  );

  test('a passthrough narration counts toward the context', () async {
    final c = _cases.last;
    for (final streamedTurn in [false, true]) {
      Future<int> tokensAfter(List<String> tokens, String raw) async {
        final chat = await _chat(c.type, c.fileType, tokens, raw);
        final before = chat.currentTokens;
        if (streamedTurn) {
          await chat.generateChatResponseAsync().toList();
        } else {
          await chat.generateChatResponse();
        }
        return chat.currentTokens - before;
      }

      expect(
        await tokensAfter(c.tokens, c.raw!) -
            await tokensAfter(const [_callChunk], _callChunk),
        'Let me check.'.length ~/ 4,
        reason: streamedTurn ? 'streamed' : 'blocking',
      );
    }
  });

  test('a replayed narration counts toward the context', () async {
    Future<int> replayed(Message call) async {
      final chat = await _chat(
        ModelType.general,
        ModelFileType.task,
        const [],
        null,
      );
      await chat.clearHistory(
        replayHistory: [
          const Message(text: 'hi', isUser: true),
          call,
          Message.toolResponse(toolName: 'runIntent', response: {'ok': true}),
        ],
      );
      return chat.currentTokens;
    }

    final call = Message.toolCall(text: _json, calls: const [_call]);
    expect(
      await replayed(call.copyWith(narration: 'Let me check.')) -
          await replayed(call),
      'Let me check.'.length ~/ 4,
    );
  });

  test(
    'reasoning written into a passthrough text chunk is no narration',
    () async {
      final raw =
          '${_textChunk('<|channel>thought\\nhmm<channel|>Let me check.')}'
          '$_callChunk';
      final chat = await _chat(ModelType.gemma4, ModelFileType.litertlm, const [
        _callChunk,
      ], raw);
      await chat.generateChatResponse();
      expect(_modelTurn(chat).single.narration, 'Let me check.');
    },
  );

  test('a "<" in the narration of a tag format is no call start', () async {
    for (final c in _cases.where(
      (c) => const [
        ModelType.phi,
        ModelType.deepSeek,
        ModelType.llama,
      ].contains(c.type),
    )) {
      final tokens = [
        for (final t in c.tokens)
          if (t == 'Let me ') ...['Is 1 ', '< 2? ', t] else t,
      ];
      for (final streamedTurn in [false, true]) {
        final chat = await _chat(c.type, c.fileType, tokens, null);
        if (streamedTurn) {
          await chat.generateChatResponseAsync().toList();
        } else {
          await chat.generateChatResponse();
        }
        expect(_modelTurn(chat).map((m) => (m.narration, m.text)), [
          ('Is 1 < 2? Let me check.', c.callText),
        ], reason: '${c.name}, ${streamedTurn ? 'streamed' : 'blocking'}');
      }
    }
  });

  test(
    'a false start longer than the call buffer is text on both paths',
    () async {
      // The stream shows a buffer longer than maxFunctionBufferLength as text
      // and looks for a call again after it: here at the python block's
      // closing fence, which then opens the call's buffer.
      final code = List.filled(11, 'x' * 99).join('\n');
      final tokens = [
        'Here is how: ',
        '```python\n',
        for (final line in code.split('\n')) '$line\n',
        '```',
        '\nCalling:\n',
        '```json\n',
        _json,
        '\n```',
      ];
      final recorded = <Message>[];
      for (final streamedTurn in [false, true]) {
        final chat = await _chat(
          ModelType.general,
          ModelFileType.task,
          tokens,
          null,
        );
        if (streamedTurn) {
          await chat.generateChatResponseAsync().toList();
        } else {
          await chat.generateChatResponse();
        }
        recorded.add(_modelTurn(chat).single);
      }
      expect(recorded.first.narration, startsWith('Here is how: ```python'));
      expect(recorded.first, recorded.last);
    },
  );

  test('a call tag inside a streamed token splits there', () async {
    final c = _cases.firstWhere((c) => c.type == ModelType.phi);
    final tokens = [
      for (final t in c.tokens)
        if (t == 'check.')
          'check.<|tool_calls|>'
        else if (t != '<|tool_calls|>' && t != '\n')
          t,
    ];
    final chat = await _chat(c.type, c.fileType, tokens, null);
    await chat.generateChatResponseAsync().toList();
    expect(_modelTurn(chat).map((m) => (m.narration, m.text)), [
      ('Let me check.', c.callText),
    ]);
  });

  group('a call at the call buffer limit (1024 characters)', () {
    // The stream checks a buffer for a complete call first, and shows it as
    // text only when it is incomplete and longer than the limit; streamed
    // here one character per token, the blocking path reads it the same way.
    // A longer token can carry a stream's buffer past the limit and complete
    // it in one step, which the blocking path, seeing no tokens, cannot tell.
    String callOf(int length) {
      const open = '{"name":"runIntent","parameters":{"intent":"';
      const close = '"}}';
      return '$open${'x' * (length - open.length - close.length)}$close';
    }

    for (final length in [1024, 1025]) {
      test(
        '$length characters: a call with its narration on both paths',
        () async {
          final call = callOf(length);
          expect(call.length, length);
          final tokens = ['Let me check.', '\n', ...call.split('')];
          for (final streamedTurn in [false, true]) {
            final chat = await _chat(
              ModelType.general,
              ModelFileType.task,
              tokens,
              null,
            );
            if (streamedTurn) {
              await chat.generateChatResponseAsync().toList();
            } else {
              await chat.generateChatResponse();
            }
            expect(_modelTurn(chat).map((m) => (m.type, m.narration, m.text)), [
              (MessageType.toolCall, 'Let me check.', call),
            ], reason: streamedTurn ? 'streamed' : 'blocking');
          }
        },
      );
    }

    test('1026 characters: the stream shows it as text; the blocking path '
        'still parses the call, with no narration', () async {
      final call = callOf(1026);
      final tokens = ['Let me check.', '\n', ...call.split('')];
      final streamed = await _chat(
        ModelType.general,
        ModelFileType.task,
        tokens,
        null,
      );
      await streamed.generateChatResponseAsync().toList();
      expect(_modelTurn(streamed).map((m) => (m.type, m.text)), [
        (MessageType.text, 'Let me check.\n$call'),
      ]);

      final blocking = await _chat(
        ModelType.general,
        ModelFileType.task,
        tokens,
        null,
      );
      await blocking.generateChatResponse();
      expect(_modelTurn(blocking).map((m) => (m.type, m.narration, m.text)), [
        (MessageType.toolCall, null, 'Let me check.\n$call'),
      ]);
    });
  });
}
