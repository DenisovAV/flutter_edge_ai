import 'package:flutter_edge_ai/src/chat.dart';
import 'package:flutter_edge_ai/src/message.dart';
import 'package:flutter_edge_ai/src/model.dart';
import 'package:flutter_edge_ai/src/model_response.dart';
import 'package:flutter_edge_ai/src/parsing/sdk_text_extractor.dart';
import 'package:flutter_edge_ai/src/tool.dart';
import 'package:flutter_edge_ai/src/interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// The LiteRT-LM C++ runtime streams a Gemma 4 tool-call turn as the raw
/// OpenAI-style `{"role":"assistant","tool_calls":[...]}` JSON (one or more
/// concatenated objects) AND exposes the same JSON via `lastRawResponse`.
///
/// Those raw JSON tokens are protocol, not answer text — they must never reach
/// the text channel (the agent's `TextChunkEvent`, or voice synthesis).
/// Regression from the token-streaming path: the SDK-passthrough format reports
/// "no function call in text", so the funcBuffer never suppressed the JSON and
/// it leaked token-by-token into the UI (tester screenshot). The structured
/// call is still surfaced from `lastRawResponse` at end-of-stream.
final class _SdkSession extends InferenceModelSession
    with RawSdkResponseSession {
  @override
  EngineTurn startTurn() => EngineTurn(text: getResponseAsync(), end: null);

  @override
  void validateMessage(Message message) {}

  _SdkSession(this.tokens, this.raw);

  final List<String> tokens;
  final String? raw;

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

InferenceChat _gemma4Chat(List<String> tokens, {String? raw}) => InferenceChat(
  sessionCreator: () async => _SdkSession(tokens, raw),
  maxTokens: 1024,
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm,
  supportsFunctionCalls: true,
  tools: [
    const Tool(
      name: 'runIntent',
      description: 'run an intent',
      parameters: {
        'type': 'object',
        'properties': {
          'intent': {'type': 'string', 'description': 'intent'},
        },
      },
    ),
  ],
);

Future<List<ModelResponse>> _streamGemma4(
  List<String> tokens, {
  String? raw,
}) async {
  final chat = _gemma4Chat(tokens, raw: raw);
  await chat.initSession();
  await chat.addQuery(const Message(text: 'hi', isUser: true));
  return chat.generateChatResponseAsync().toList();
}

InferenceChat _functionGemmaChat(
  List<String> tokens, {
  String? raw,
  required ModelFileType fileType,
}) => InferenceChat(
  sessionCreator: () async => _SdkSession(tokens, raw),
  maxTokens: 1024,
  modelType: ModelType.functionGemma,
  fileType: fileType,
  supportsFunctionCalls: true,
  tools: [
    const Tool(
      name: 'multiply',
      description: 'Multiply two numbers',
      parameters: {
        'type': 'object',
        'properties': {
          'a': {'type': 'number'},
          'b': {'type': 'number'},
        },
      },
    ),
  ],
);

void main() {
  test(
    'a Gemma 4 tool-call JSON turn never leaks into the text channel',
    () async {
      const raw =
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
          '{"name":"runIntent","arguments":{"intent":"get_current_time"}}}]}';
      // The SDK streams the JSON as text tokens...
      final responses = await _streamGemma4(
        const [
          '{"role":"assistant",',
          '"tool_calls":[{"type":"function",',
          '"function":{"name":"runIntent",',
          '"arguments":{"intent":"get_current_time"}}}]}',
        ],
        raw: raw, // ...and exposes the same JSON via lastRawResponse.
      );

      expect(
        responses.whereType<TextResponse>().map((t) => t.token).join(),
        isEmpty,
        reason: 'raw tool-call JSON must not reach the user as text',
      );
      final calls = responses.whereType<FunctionCallResponse>().toList();
      expect(calls, hasLength(1));
      expect(calls.single.name, 'runIntent');
      expect(calls.single.args['intent'], 'get_current_time');
    },
  );

  test(
    'parallel Gemma 4 calls (concatenated JSON) suppress text, surface all',
    () async {
      // Exactly the tester's screenshot: two back-to-back tool_calls objects.
      const raw =
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
          '{"name":"runIntent","arguments":{"intent":"get_current_time"}}}]}'
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
          '{"name":"runIntent","arguments":{"intent":"get_current_date_and_time"}}}]}';
      // Streamed as one blob token (the whole turn), same content in lastRawResponse.
      final responses = await _streamGemma4(const [raw], raw: raw);

      expect(
        responses.whereType<TextResponse>(),
        isEmpty,
        reason: 'no part of the concatenated tool-call JSON may reach the user',
      );
      final parallel = responses
          .whereType<ParallelFunctionCallResponse>()
          .toList();
      expect(parallel, hasLength(1));
      expect(parallel.single.calls.map((c) => c.args['intent']).toList(), [
        'get_current_time',
        'get_current_date_and_time',
      ]);
    },
  );

  test('a Gemma 4 plain-text reply still streams token-by-token', () async {
    // No tool call → lastRawResponse is null. Plain natural language must NOT be
    // suppressed and must keep its streaming granularity.
    final responses = await _streamGemma4(const [
      'The ',
      'current ',
      'time ',
      'is ',
      '9pm.',
    ], raw: null);

    final text = responses
        .whereType<TextResponse>()
        .map((t) => t.token)
        .toList();
    expect(text.join(), 'The current time is 9pm.');
    expect(text.length, greaterThan(1), reason: 'token-by-token preserved');
    expect(responses.whereType<FunctionCallResponse>(), isEmpty);
  });

  test(
    'a suppressed JSON stream with no parseable call degrades to text',
    () async {
      // Defensive: a `{`-leading blob whose lastRawResponse yields no tool_calls
      // must NOT be silently dropped — surface it as text (pre-fix behavior).
      const blob = '{"weird":"shape","no":"tool_calls"}';
      final responses = await _streamGemma4(const [blob], raw: blob);

      expect(responses.whereType<FunctionCallResponse>(), isEmpty);
      expect(
        responses.whereType<TextResponse>().map((t) => t.token).join(),
        blob,
        reason: 'must not silently drop model output',
      );
    },
  );

  test(
    'leading whitespace before the tool-call JSON is still suppressed',
    () async {
      // Chat templates often prepend a newline/space before the JSON — the probe
      // classifies on the first NON-whitespace char, so this must still swallow.
      const raw =
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
          '{"name":"runIntent","arguments":{"intent":"x"}}}]}';
      final responses = await _streamGemma4(const [
        '\n', // whitespace-only tokens: deferred classification (keep probing)
        '  ',
        '{"role":"assistant",',
        '"tool_calls":[{"type":"function","function":'
            '{"name":"runIntent","arguments":{"intent":"x"}}}]}',
      ], raw: raw);

      expect(
        responses.whereType<TextResponse>(),
        isEmpty,
        reason: 'leading whitespace + the JSON are both suppressed',
      );
      final calls = responses.whereType<FunctionCallResponse>().toList();
      expect(calls, hasLength(1));
      expect(calls.single.args['intent'], 'x');
    },
  );

  test('leading whitespace before a plain-text reply is preserved', () async {
    // Same deferred-classification path, but the first non-whitespace char is
    // NOT '{' → plain text. The probed leading whitespace must survive.
    final responses = await _streamGemma4(const [
      '  ',
      'Hello ',
      'world',
    ], raw: null);

    expect(
      responses.whereType<TextResponse>().map((t) => t.token).join(),
      '  Hello world',
    );
    expect(responses.whereType<FunctionCallResponse>(), isEmpty);
  });

  test(
    'a suppressed JSON stream with a NULL lastRawResponse degrades to text',
    () async {
      // Distinct branch from the non-null-but-empty case above: the end-of-stream
      // `if (raw != null)` guard is skipped entirely, so only the safety net can
      // surface the output. A partial/aborted turn must not be silently dropped.
      const blob = '{"role":"assistant","tool_calls":[]}';
      final responses = await _streamGemma4(const [blob], raw: null);

      expect(responses.whereType<FunctionCallResponse>(), isEmpty);
      expect(
        responses.whereType<TextResponse>().map((t) => t.token).join(),
        blob,
        reason: 'must not silently drop output when lastRawResponse is null',
      );
    },
  );

  test('a suppressed tool-call turn is recorded in chat history', () async {
    // The tool-call must land in history (before the caller's tool-response), or
    // the response is orphaned and corrupts replayed history on session rotation
    // — the reason the end-of-stream block records it explicitly.
    const raw =
        '{"role":"assistant","tool_calls":[{"type":"function","function":'
        '{"name":"runIntent","arguments":{"intent":"x"}}}]}';
    final chat = _gemma4Chat(const [raw], raw: raw);
    await chat.initSession();
    await chat.addQuery(const Message(text: 'hi', isUser: true));
    await chat.generateChatResponseAsync().toList();

    final toolCalls = chat.fullHistory.where(
      (m) => m.type == MessageType.toolCall,
    );
    expect(toolCalls, hasLength(1));
  });

  test(
    'a whitespace-only reply is flushed at end of stream, not dropped',
    () async {
      // The stream ends while still unclassified (only whitespace tokens seen), so
      // neither the swallow nor the tool-call block fires — the end-of-stream flush
      // is the SOLE guard against silently dropping this output.
      final responses = await _streamGemma4(const ['  ', '\n'], raw: null);

      expect(responses.whereType<FunctionCallResponse>(), isEmpty);
      expect(
        responses.whereType<TextResponse>().map((t) => t.token).join(),
        '  \n',
        reason: 'whitespace-only reply must be flushed, not swallowed',
      );
    },
  );

  group('prose and then a call in one Gemma 4 generation', () {
    // What LiteRT-LM streams when Gemma 4 writes a sentence and then calls a
    // tool: one JSON object per chunk, the call a chunk of its own with no
    // content. The chat sees each chunk through SdkTextExtractor, as the FFI
    // and web sessions hand it over; lastRawResponse is the chunks joined.
    String textChunk(String text) =>
        '{"role":"assistant","content":[{"type":"text","text":"$text"}]}';
    String callChunk(String intent) =>
        '{"role":"assistant","tool_calls":[{"type":"function","function":'
        '{"name":"runIntent","arguments":{"intent":"<|\\"|>$intent<|\\"|>"}}}]}';
    final prose = [
      textChunk('I need to call the device_info skill '),
      textChunk('to find out what accelerator I am running on.'),
    ];

    Future<(InferenceChat, List<ModelResponse>)> run(
      List<String> chunks,
    ) async {
      final chat = _gemma4Chat(
        chunks.map(SdkTextExtractor.extractTextFromResponse).toList(),
        raw: chunks.join(),
      );
      await chat.initSession();
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      return (chat, await chat.generateChatResponseAsync().toList());
    }

    test('streams the prose, never the JSON, then the call', () async {
      final (_, responses) = await run([...prose, callChunk('accelerator')]);

      final text = responses.whereType<TextResponse>().map((t) => t.token);
      expect(
        text.join(),
        'I need to call the device_info skill '
        'to find out what accelerator I am running on.',
      );
      expect(text.any((t) => t.isEmpty), isFalse);
      final call = responses.whereType<FunctionCallResponse>().single;
      expect(call.name, 'runIntent');
      expect(call.args['intent'], 'accelerator');
      expect(
        responses.last,
        same(call),
        reason: 'the call comes after the prose',
      );
    });

    test('two calls after the prose surface together', () async {
      final (_, responses) = await run([
        ...prose,
        callChunk('accelerator'),
        callChunk('memory'),
      ]);

      expect(
        responses.whereType<TextResponse>().map((t) => t.token).join(),
        isNot(contains('{')),
      );
      final parallel = responses.whereType<ParallelFunctionCallResponse>();
      expect(parallel.single.calls.map((c) => c.args['intent']), [
        'accelerator',
        'memory',
      ]);
    });

    for (final (label, supports, choice) in [
      ('supportsFunctionCalls is off', false, ToolChoice.auto),
      ('toolChoice is none', true, ToolChoice.none),
    ]) {
      test('when $label the call stays visible as JSON', () async {
        // The declarations still reach LiteRT-LM, so the model may call;
        // the chat does not handle the call, so it must not vanish.
        final chunks = [...prose, callChunk('accelerator')];
        final chat = InferenceChat(
          sessionCreator: () async => _SdkSession(
            chunks.map(SdkTextExtractor.extractTextFromResponse).toList(),
            chunks.join(),
          ),
          maxTokens: 1024,
          modelType: ModelType.gemma4,
          fileType: ModelFileType.litertlm,
          supportsFunctionCalls: supports,
          toolChoice: choice,
          tools: const [Tool(name: 'runIntent', description: 'run an intent')],
        );
        await chat.initSession();
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        final responses = await chat.generateChatResponseAsync().toList();

        final text = responses.whereType<TextResponse>().map((t) => t.token);
        expect(text.join(), contains('"tool_calls"'));
        expect(responses.whereType<FunctionCallResponse>(), isEmpty);
      });
    }

    test(
      'two calls joined in one token after the prose stay out of the text',
      () async {
        final (_, responses) = await run([
          ...prose,
          callChunk('accelerator') + callChunk('memory'),
        ]);

        expect(
          responses.whereType<TextResponse>().map((t) => t.token).join(),
          isNot(contains('tool_calls')),
        );
        expect(
          responses.whereType<ParallelFunctionCallResponse>().single.calls.map(
            (c) => c.args['intent'],
          ),
          ['accelerator', 'memory'],
        );
      },
    );

    test('an empty tool_calls chunk after the prose stays visible', () async {
      const empty = '{"role":"assistant","tool_calls":[]}';
      final chat = _gemma4Chat([
        ...prose.map(SdkTextExtractor.extractTextFromResponse),
        empty,
      ]);
      await chat.initSession();
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      final responses = await chat.generateChatResponseAsync().toList();

      final text = responses.whereType<TextResponse>().map((t) => t.token);
      expect(text.join(), contains(empty));
      expect(responses.whereType<FunctionCallResponse>(), isEmpty);
    });

    test(
      'a call chunk no call can be read from is surfaced, not dropped',
      () async {
        // Not the `{"type":"function", ...}` shape LiteRT-LM writes, so
        // extractToolCalls reads no call from it.
        const unreadable =
            '{"role":"assistant","tool_calls":[{"function":'
            '{"name":"runIntent","arguments":{"intent":"x"}}}]}';
        for (final raw in [
          null,
          [...prose, unreadable].join(),
        ]) {
          final chat = _gemma4Chat([
            ...prose.map(SdkTextExtractor.extractTextFromResponse),
            unreadable,
          ], raw: raw);
          await chat.initSession();
          await chat.addQuery(const Message(text: 'hi', isUser: true));
          final responses = await chat.generateChatResponseAsync().toList();

          final text = responses.whereType<TextResponse>().map((t) => t.token);
          expect(text.join(), contains(unreadable), reason: 'raw: $raw');
          expect(responses.whereType<FunctionCallResponse>(), isEmpty);
        }
      },
    );

    test(
      'prose that ends like a thought tag does not swallow the call',
      () async {
        // The thinking filter holds back a trailing "<" in case it starts
        // <|channel>; the call chunk is taken out before that filter.
        final (_, responses) = await run([
          textChunk('Checking whether 2 <'),
          callChunk('accelerator'),
        ]);

        final text = responses.whereType<TextResponse>().map((t) => t.token);
        expect(text.join(), 'Checking whether 2 <');
        expect(
          responses.whereType<FunctionCallResponse>().single.args['intent'],
          'accelerator',
        );
      },
    );

    test(
      'a chunk with text and a call streams the text, records the call',
      () async {
        const combined =
            '{"role":"assistant","content":[{"type":"text","text":"Sure. "}],'
            '"tool_calls":[{"type":"function","function":'
            '{"name":"runIntent","arguments":{"intent":"<|\\"|>x<|\\"|>"}}}]}';
        final (chat, responses) = await run([combined]);

        expect(
          responses.whereType<TextResponse>().map((t) => t.token).join(),
          'Sure. ',
        );
        expect(
          responses.whereType<FunctionCallResponse>().single.name,
          'runIntent',
        );
        expect(
          chat.fullHistory
              .singleWhere((m) => m.type == MessageType.toolCall)
              .text,
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
          '{"name":"runIntent","arguments":{"intent":"x"}}}]}',
        );
      },
    );

    test('generateChatResponse records the call without the prose', () async {
      final chunks = [...prose, callChunk('accelerator')];
      final chat = _gemma4Chat(
        chunks.map(SdkTextExtractor.extractTextFromResponse).toList(),
        raw: chunks.join(),
      );
      await chat.initSession();
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      final response = await chat.generateChatResponse();

      expect(response, isA<FunctionCallResponse>());
      expect(
        chat.fullHistory
            .singleWhere((m) => m.type == MessageType.toolCall)
            .text,
        '{"role":"assistant","tool_calls":[{"type":"function","function":'
        '{"name":"runIntent","arguments":{"intent":"accelerator"}}}]}',
      );
    });

    test('history records the call without the prose chunks', () async {
      final (chat, _) = await run([...prose, callChunk('accelerator')]);

      final call = chat.fullHistory.singleWhere(
        (m) => m.type == MessageType.toolCall,
      );
      expect(
        call.text,
        '{"role":"assistant","tool_calls":[{"type":"function","function":'
        '{"name":"runIntent","arguments":{"intent":"accelerator"}}}]}',
        reason: 'the call object alone, escape tokens stripped (#248)',
      );
      expect(call.toolCalls.single.args['intent'], 'accelerator');
      expect(
        chat.fullHistory.where(
          (m) => !m.isUser && m.type != MessageType.toolCall,
        ),
        isEmpty,
        reason: 'the prose is not recorded as an assistant text turn',
      );
    });
  });

  group('FunctionGemma on .litertlm takes the same passthrough path', () {
    // What LiteRT-LM's FunctionGemma data processor returns for a call.
    const raw =
        '{"role":"assistant","tool_calls":[{"type":"function","function":'
        '{"name":"multiply","arguments":{"a":1234.0,"b":5678.0}}}]}';
    const question = Message(text: 'what is 1234 times 5678?', isUser: true);

    test('its tool-call JSON never reaches the text channel', () async {
      final chat = _functionGemmaChat(
        const [raw],
        raw: raw,
        fileType: ModelFileType.litertlm,
      );
      await chat.initSession();
      await chat.addQuery(question);
      final responses = await chat.generateChatResponseAsync().toList();

      expect(responses.whereType<TextResponse>(), isEmpty);
      final call = responses.whereType<FunctionCallResponse>().single;
      expect(call.name, 'multiply');
      expect(call.args, {'a': 1234.0, 'b': 5678.0});
    });

    test('the sync path surfaces the same call', () async {
      final chat = _functionGemmaChat(
        const [raw],
        raw: raw,
        fileType: ModelFileType.litertlm,
      );
      await chat.initSession();
      await chat.addQuery(question);
      final response = await chat.generateChatResponse();

      expect(response, isA<FunctionCallResponse>());
      expect((response as FunctionCallResponse).name, 'multiply');
    });

    test('on .task the same JSON is not read as a passthrough call', () async {
      // MediaPipe has no native tools: FunctionGemma there writes its own wire
      // format into the text stream, and a JSON blob is just text.
      final chat = _functionGemmaChat(
        const [raw],
        raw: raw,
        fileType: ModelFileType.task,
      );
      await chat.initSession();
      await chat.addQuery(question);
      final responses = await chat.generateChatResponseAsync().toList();

      expect(responses.whereType<FunctionCallResponse>(), isEmpty);
    });
  });
}
