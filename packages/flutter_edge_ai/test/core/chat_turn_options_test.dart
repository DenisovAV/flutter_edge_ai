import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/structured/structured_session.dart'
    show StructuredSession;
import 'package:flutter_test/flutter_test.dart';

/// Answers from [replies]; [options] holds what each turn was started with,
/// null for one started by [startTurn].
base class _Session extends InferenceModelSession {
  _Session([List<String> replies = const ['Hi']]) : replies = [...replies];

  final List<String> replies;
  final options = <TurnOptions?>[];
  final staged = <Message>[];

  EngineTurn _next() =>
      EngineTurn(text: Stream.value(replies.removeAt(0)), end: null);

  @override
  EngineTurn startTurn() {
    options.add(null);
    return _next();
  }

  @override
  Stream<String> getResponseAsync() => startTurn().text;

  @override
  Future<String> getResponse() => getResponseAsync().join();

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> addQueryChunk(Message message) async => staged.add(message);

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> closeSession() async {}
}

final class _OptionSession extends _Session {
  _OptionSession([super.replies]);

  @override
  EngineTurn startTurnWith(TurnOptions options) {
    this.options.add(options);
    return _next();
  }
}

/// Runs every turn itself, with core's [responsesWith].
base class _Hooks extends ChatTurnHooks {
  var plainTurns = 0;

  /// False: core's turns.
  var on = true;

  @override
  Stream<ModelResponse>? responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) => on ? _plain() : null;

  Stream<ModelResponse> _plain() async* {
    plainTurns++;
    yield const TextResponse('plain');
  }
}

final class _OptionHooks extends _Hooks {
  final asked = <(TurnOptions, int)>[];

  @override
  Stream<ModelResponse> responsesWith(
    InferenceModelSession session, {
    required int tokenBuffer,
    required TurnOptions options,
  }) {
    asked.add((options, tokenBuffer));
    return Stream.value(const TextResponse('with'));
  }
}

const _call = '{"name": "get_time", "parameters": {}}';

const _tools = [
  Tool(name: 'get_time', description: 'Time.'),
  Tool(name: 'get_place', description: 'Place.'),
];

Future<InferenceChat> _chat(
  _Session session, {
  List<Tool> tools = _tools,
  ToolChoice toolChoice = ToolChoice.auto,
  ChatTurnHooks? hooks,
  bool? supportsFunctionCalls,
  bool? runtimeInjects,
}) async {
  final chat = InferenceChat(
    sessionCreator: () async => session,
    maxTokens: 4096,
    supportsFunctionCalls: supportsFunctionCalls ?? tools.isNotEmpty,
    runtimeInjectsToolDeclarations: runtimeInjects,
    tools: tools,
    toolChoice: toolChoice,
    tokenBuffer: 77,
    turnHooks: hooks,
  );
  await chat.initSession();
  await chat.addQueryChunk(const Message(text: 'q', isUser: true));
  return chat;
}

typedef _Run = Future<List<ModelResponse>> Function(
  InferenceChat chat, {
  ToolChoice? toolChoice,
  Set<String>? allowedTools,
});

final _forms = <String, _Run>{
  'blocking': (chat, {toolChoice, allowedTools}) async => [
    await chat.generateChatResponse(
      toolChoice: toolChoice,
      allowedTools: allowedTools,
    ),
  ],
  'streaming': (chat, {toolChoice, allowedTools}) => chat
      .generateChatResponseAsync(
        toolChoice: toolChoice,
        allowedTools: allowedTools,
      )
      .toList(),
  'with tools': (chat, {toolChoice, allowedTools}) => chat
      .generateChatResponseWithTools(
        onToolCall: (_) => const {'time': 'noon'},
        toolChoice: toolChoice,
        allowedTools: allowedTools,
      )
      .toList(),
};

void main() {
  for (final MapEntry(key: name, value: run) in _forms.entries) {
    group(name, () {
      test('without options the turn starts as it always did', () async {
        final session = _OptionSession();
        await run(await _chat(session));
        expect(session.options, [null]);
      });

      test('the options reach the engine', () async {
        final session = _OptionSession(['a', 'b']);
        final chat = await _chat(session);
        final names = {'get_time'};
        await run(chat, toolChoice: ToolChoice.required, allowedTools: names);
        names.add('get_place');
        await run(chat, allowedTools: {'get_place'});
        final [first!, second!] = session.options;
        expect(first.toolChoice, ToolChoice.required);
        expect(first.allowedTools, {'get_time'});
        expect(second.toolChoice, isNull);
        expect(second.allowedTools, {'get_place'});
      });

      test('refused before anything changes: no tools, unknown, empty, or '
          'with none', () async {
        for (final (chat, choice, allowed) in [
          (
            await _chat(_OptionSession(), tools: const []),
            ToolChoice.auto,
            null,
          ),
          (await _chat(_OptionSession(), tools: const []), null, {'get_time'}),
          (await _chat(_OptionSession()), null, {'get_time', 'other'}),
          (await _chat(_OptionSession()), null, <String>{}),
          (await _chat(_OptionSession()), ToolChoice.none, {'get_time'}),
          (
            await _chat(_OptionSession(), supportsFunctionCalls: false),
            ToolChoice.none,
            null,
          ),
          (
            await _chat(_OptionSession(), toolChoice: ToolChoice.none),
            null,
            {'get_time'},
          ),
        ]) {
          await expectLater(
            run(chat, toolChoice: choice, allowedTools: allowed),
            throwsArgumentError,
          );
          expect((chat.session as _Session).options, isEmpty);
          expect(chat.fullHistory, hasLength(1));
        }
      });

      test('allowedTools on a chat set to none works with a choice of its '
          'own', () async {
        final session = _OptionSession();
        await run(
          await _chat(
            session,
            toolChoice: ToolChoice.none,
            runtimeInjects: true,
          ),
          toolChoice: ToolChoice.required,
          allowedTools: {'get_time'},
        );
        expect(session.options.single!.toolChoice, ToolChoice.required);
      });

      test('a choice among tools core has not told the model of is refused; '
          'none is not', () async {
        final session = _OptionSession();
        final chat = await _chat(session, toolChoice: ToolChoice.none);
        for (final choice in [ToolChoice.auto, ToolChoice.required]) {
          await expectLater(
            run(chat, toolChoice: choice),
            throwsUnsupportedError,
          );
        }
        expect(session.options, isEmpty);
        expect(chat.fullHistory, hasLength(1));
        await run(chat, toolChoice: ToolChoice.none);
        expect(session.options.single!.toolChoice, ToolChoice.none);
      });

      test('a structured chat refuses them', () async {
        final engine = _OptionSession(['{}']);
        final chat = InferenceChat(
          sessionCreator: () async => StructuredSession(
            engine,
            ResponseFormat.jsonSchema({'type': 'object', 'properties': {}})
                as JsonSchemaResponseFormat,
            engine: _OptionSession,
          ),
          maxTokens: 4096,
          supportsFunctionCalls: true,
          tools: _tools,
        );
        await chat.initSession();
        await chat.addQueryChunk(const Message(text: 'q', isUser: true));
        await expectLater(
          run(chat, toolChoice: ToolChoice.required),
          throwsUnsupportedError,
        );
        expect(engine.options, isEmpty);
        expect(chat.fullHistory, hasLength(1));
      });

      test('an engine without startTurnWith refuses by name; the message '
          'stays queued', () async {
        final session = _Session();
        final chat = await _chat(session);
        final tokens = chat.currentTokens;
        final staged = session.staged.length;
        await expectLater(
          run(chat, toolChoice: ToolChoice.required),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              contains('_Session'),
            ),
          ),
        );
        expect(session.options, isEmpty);
        expect(chat.fullHistory.single.text, 'q');
        expect(chat.currentTokens, tokens);
        await run(chat);
        expect(chat.fullHistory.map((m) => m.text), ['q', 'Hi']);
        expect(session.staged, hasLength(staged), reason: 'not sent again');
      });

      test('a hooked chat gets them through responsesWith', () async {
        final hooks = _OptionHooks();
        final replies = await run(
          await _chat(_Session(), hooks: hooks),
          toolChoice: ToolChoice.none,
        );
        expect(hooks.asked.single.$1.toolChoice, ToolChoice.none);
        expect(hooks.asked.single.$2, 77);
        expect(hooks.plainTurns, 0);
        expect((replies.single as TextResponse).token, 'with');
      });

      test('a hooked chat without responsesWith refuses before anything '
          'changes', () async {
        final hooks = _Hooks();
        final chat = await _chat(_Session(), hooks: hooks);
        await expectLater(
          run(chat, allowedTools: {'get_time'}),
          throwsUnsupportedError,
        );
        expect(hooks.plainTurns, 0);
        expect(chat.fullHistory.single.text, 'q');
        expect(((await run(chat)).single as TextResponse).token, 'plain');
      });
    });
  }

  for (final name in ['blocking', 'streaming']) {
    test('$name: calls are read by the choice of the message', () async {
      final off = await _chat(_OptionSession([_call]));
      final text = await _forms[name]!(off, toolChoice: ToolChoice.none);
      expect(text, everyElement(isA<TextResponse>()));
      expect(off.fullHistory.last.type, MessageType.text);

      final on = await _chat(
        _OptionSession([_call]),
        toolChoice: ToolChoice.none,
        runtimeInjects: true,
      );
      final call = await _forms[name]!(on, toolChoice: ToolChoice.required);
      expect(call.whereType<FunctionCallResponse>().single.name, 'get_time');
    });
  }

  test('in a tool loop the options apply to the first round only', () async {
    final session = _OptionSession([_call, 'Noon']);
    final chat = await _chat(session);
    await chat
        .generateChatResponseWithTools(
          onToolCall: (_) => const {'time': 'noon'},
          toolChoice: ToolChoice.required,
          allowedTools: {'get_time'},
        )
        .drain<void>();
    expect(session.options.first!.allowedTools, {'get_time'});
    expect(session.options.first!.toolChoice, ToolChoice.required);
    expect(session.options.skip(1), [null]);
  });

  test('a hooked turn refused for its options, or never listened to, leaves '
      'an unsent replay unsent', () async {
    for (final refused in [true, false]) {
      final opened = <_Session>[];
      final hooks = _Hooks();
      final chat = InferenceChat(
        sessionCreator: () async {
          opened.add(opened.length == 1 ? _FailingSession() : _Session());
          return opened.last;
        },
        maxTokens: 4096,
        supportsFunctionCalls: true,
        tools: _tools,
        turnHooks: hooks,
      );
      await chat.initSession();
      await chat.clearHistory(
        replayHistory: const [Message(text: 'old', isUser: true)],
      );
      await chat.addQueryChunk(const Message(text: 'q', isUser: true));
      if (refused) {
        await expectLater(
          chat.generateChatResponse(toolChoice: ToolChoice.auto),
          throwsUnsupportedError,
        );
      } else {
        chat.generateChatResponseAsync();
      }
      expect(chat.fullHistory, hasLength(2));
      // Core's turn fails and takes the replay with it: the next call
      // rebuilds the session.
      hooks.on = false;
      await expectLater(chat.generateChatResponse(), throwsStateError);
      await chat.addQueryChunk(const Message(text: 'next', isUser: true));
      expect(opened, hasLength(3), reason: 'refused: $refused');
      expect(opened.last.staged.map((m) => m.text), contains('old'));
    }
  });

  test('the options survive a rebuild the turn runs first', () async {
    final opened = <_Session>[];
    final chat = InferenceChat(
      sessionCreator: () async {
        // The second session is the replay's, and its turn fails.
        final session = opened.length == 1
            ? _FailingSession()
            : _OptionSession();
        opened.add(session);
        return session;
      },
      maxTokens: 4096,
      supportsFunctionCalls: true,
      tools: _tools,
    );
    await chat.initSession();
    await chat.clearHistory(
      replayHistory: const [
        Message(text: 'q', isUser: true),
        Message(text: 'a'),
      ],
    );
    await chat.addQueryChunk(const Message(text: 'next', isUser: true));
    await expectLater(chat.generateChatResponse(), throwsStateError);
    expect(opened, hasLength(2));
    await chat
        .generateChatResponseAsync(
          toolChoice: ToolChoice.required,
          allowedTools: {'get_time'},
        )
        .drain<void>();
    expect(opened, hasLength(3), reason: 'rebuilt from the history');
    expect(opened.last.options.single!.toolChoice, ToolChoice.required);
    expect(opened.last.options.single!.allowedTools, {'get_time'});
  });
}

final class _FailingSession extends _Session {
  @override
  EngineTurn startTurn() =>
      EngineTurn(text: Stream.error(StateError('broken')), end: null);
}
