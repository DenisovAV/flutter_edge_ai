// What core 2.9.4 asks of a web session: how a turn ended, its numbers, the
// thinking budget, a tool choice for one message, a copy of the session and
// the tokens in its context; video and a repetition penalty refused.
//
// tool/test_all.sh runs it in Chrome (dart2js and dart2wasm). By hand:
//   flutter test --platform chrome test/web/litert_lm_web_core_294_test.dart
// startTurn, startTurnWith and cloneSession are core's to call.
// ignore_for_file: invalid_use_of_protected_member
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/engine_web.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/web_inference_model.dart';
import 'package:flutter_edge_ai_litertlm/src/thinking_token_budget.dart';
import 'package:flutter_edge_ai_litertlm/src/web/web_llm_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Resolves the active model to a blob URL; nothing is read from it.
class _Resolver implements WebModelSourceResolver {
  @override
  Future<({WebModelSource model, String? loraPath})>
  resolveActiveInferenceModel() async =>
      (model: const BlobUrlModelSource('blob:fake'), loraPath: null);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A page whose conversations answer "ok" and end their stream with [ending]
/// (none when null).
class _Page {
  _Page({this.ending, this.beforeReply, this.callFirst = false});

  final Map<String, Object?>? ending;

  /// What the model takes before its first chunk.
  final Duration? beforeReply;

  /// A tool call before the answer.
  final bool callFirst;

  /// What opening a conversation takes.
  Duration opening = Duration.zero;

  /// Engines created.
  int engines = 0;

  /// Each conversation's create options, and the texts each was sent.
  final created = <Map<Object?, Object?>>[];
  final sent = <List<String>>[];
  int closed = 0;
  int clones = 0;

  JSObject _conversation([List<String> history = const []]) {
    final texts = [...history];
    sent.add(texts);
    return JSObject()
      ..['sendMessageStream'] = ((JSAny? message, [JSAny? options]) {
        texts.add('${message.dartify()}');
        final chunks = [
          if (callFirst)
            {
              'role': 'assistant',
              'tool_calls': [
                {
                  'type': 'function',
                  'function': {
                    'name': 'get_weather',
                    'arguments': <String, Object?>{},
                  },
                },
              ],
            },
          {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'ok'},
            ],
          },
          ?ending,
        ];
        return JSObject()
          ..['next'] = (() {
            final result = JSObject()..['done'] = chunks.isEmpty.toJS;
            if (chunks.isNotEmpty) result['value'] = chunks.removeAt(0).jsify();
            return Future<JSObject>.delayed(
              beforeReply ?? Duration.zero,
              () => result,
            ).toJS;
          }).toJS;
      }).toJS
      ..['cancel'] = (() {}).toJS
      ..['getHistory'] = (() => Future.value(JSArray<JSObject>()).toJS).toJS
      ..['getTokenCount'] = (() => Future.value(
        (10 * texts.length).toJS,
      ).toJS).toJS
      ..['clone'] = (() {
        clones++;
        return Future.value(_conversation(texts)).toJS;
      }).toJS
      ..['close'] = (() {
        closed++;
        return Future<void>.value().toJS;
      }).toJS;
  }

  void install() {
    final engine = JSObject()
      ..['settings'] = {'backend': 2, 'maxNumTokens': 4096}.jsify()
      ..['createConversation'] = ((JSAny? options) {
        created.add(options.dartify()! as Map<Object?, Object?>);
        return Future<JSObject>.delayed(opening, _conversation).toJS;
      }).toJS
      ..['close'] = (() => Future<void>.value().toJS).toJS;
    final constructor = globalContext.callMethod<JSObject>(
      'eval'.toJS,
      '''(() => {
        function Engine() {}
        Engine.prototype.createConversation = function () {};
        Engine.prototype.createSession = function () {};
        Engine.prototype.close = function () {};
        return Engine;
      })()'''
          .toJS,
    );
    constructor['create'] = ((JSAny? options) {
      engines++;
      return Future<JSObject>.value(engine).toJS;
    }).toJS;
    globalContext['litertLmReady'] = Future<void>.value().toJS;
    globalContext['litertLm'] = JSObject()
      ..['Engine'] = constructor
      ..['Backend'] = {'GPU_ARTISAN': 1, 'CPU': 2, 'GPU': 3}.jsify();
  }

  LiteRtLmWebInferenceModel model({
    ModelType modelType = ModelType.gemma4,
    int? thinkingTokenBudget,
    int? maxConcurrentSessions,
  }) {
    install();
    final model = LiteRtLmWebInferenceModel(
      createEngine: () => createLiteRtLmWebEngine(_Resolver(), maxTokens: 4096),
      maxTokens: 4096,
      modelType: modelType,
      thinkingTokenBudget: thinkingTokenBudget,
      maxConcurrentSessions: maxConcurrentSessions,
      onClose: () {},
    );
    addTearDown(model.close);
    return model;
  }
}

const _hi = Message(text: 'Hi', isUser: true);

const _tools = [
  Tool(
    name: 'get_weather',
    description: 'The weather',
    parameters: {'type': 'object', 'properties': <String, Object?>{}},
  ),
];

Map<String, Object?> _ending(String reason, [Map<String, Object?>? stats]) => {
  'role': 'assistant',
  'finish_reason': reason,
  'executor_stats': ?stats,
};

void main() {
  for (final (reason, cap, exact) in [
    ('stop', null, TurnEnd.endOfSequence),
    ('stop', 64, null),
    ('max_tokens', 64, TurnEnd.contextLimit),
    (null, null, null),
  ]) {
    test('finish reason $reason with maxOutputTokens $cap: the turn ended '
        'exactly $exact', () async {
      final page = _Page(ending: reason == null ? null : _ending(reason));
      final session = await page.model().openSession(maxOutputTokens: cap);
      await session.addQueryChunk(_hi);
      final turn = session.startTurn();
      expect(await turn.text.join(), 'ok');
      expect(await turn.exactEnd, exact);
      final metrics = await turn.metrics;
      // Without the runtime's end of the reply nothing was measured.
      expect(metrics?.timeToFirstToken, reason == null ? isNull : isNotNull);
      expect(metrics?.outputTokens, isNull);
    });
  }

  test('a turn\'s numbers are its decode steps and their speed', () async {
    final page = _Page(
      beforeReply: const Duration(milliseconds: 300),
      ending: _ending('stop', {
        'module_name': 'LLM',
        'metrics': {'plain_steps': 12},
        'latencies_us': {'plain_step_time': 400000},
      }),
    );
    final chat = await page.model().openChat();
    await chat.addQueryChunk(_hi);
    await chat.generateChatResponse();
    expect(chat.lastTurnEnd, TurnEnd.endOfSequence);
    final metrics = chat.lastTurnMetrics!;
    expect(metrics.outputTokens, 12);
    expect(metrics.tokensPerSecond, closeTo(30, 0.001));
    expect(metrics.inputTokens, isNull);
    expect(
      metrics.timeToFirstToken!.inMilliseconds,
      inInclusiveRange(290, 5000),
    );
  });

  test('a message that waits for another session\'s reply counts its time to '
      'the first token with the wait, as natively', () async {
    final page = _Page(
      beforeReply: const Duration(milliseconds: 300),
      ending: _ending('stop'),
    );
    final model = page.model();
    final first = await model.openSession();
    final second = await model.openSession();
    await first.addQueryChunk(_hi);
    await second.addQueryChunk(_hi);
    final replies = [first.startTurn(), second.startTurn()];
    await Future.wait([for (final turn in replies) turn.text.drain<void>()]);
    // The first reply takes three reads of 300 ms.
    expect(
      (await replies.last.metrics)!.timeToFirstToken!.inMilliseconds,
      inInclusiveRange(1150, 5000),
    );
  });

  test('opening the conversation again for a replayed history is not in the '
      'time to the first token, as natively', () async {
    final page = _Page(ending: _ending('stop'));
    final session = await page.model().openSession();
    await session.addQueryChunk(_hi);
    await session.addQueryChunk(const Message(text: 'Hello.'));
    await session.addQueryChunk(_hi);
    page.opening = const Duration(milliseconds: 600);
    final turn = session.startTurn();
    await turn.text.drain<void>();
    expect(page.created, hasLength(2));
    expect(
      (await turn.metrics)!.timeToFirstToken!.inMilliseconds,
      lessThan(500),
    );
  });

  test('a reply that starts with a tool call, which comes whole, has no time '
      'to the first token', () async {
    final page = _Page(
      callFirst: true,
      ending: _ending('stop', {
        'module_name': 'LLM',
        'metrics': {'plain_steps': 12},
        'latencies_us': {'plain_step_time': 400000},
      }),
    );
    final session = await page.model().openEngineSession(
      SessionRequest(tools: _tools),
    );
    await session.addQueryChunk(_hi);
    final turn = session.startTurn();
    await turn.text.drain<void>();
    final metrics = (await turn.metrics)!;
    expect(metrics.timeToFirstToken, isNull);
    expect(metrics.outputTokens, 12);
  });

  group('the thinking budget', () {
    Object? budgetOf(Map<Object?, Object?> options) =>
        (options['thinkingConfig'] as Map?)?['thinkingTokenBudget'];

    test('of a session replaces the engine\'s', () async {
      final page = _Page();
      final model = page.model(thinkingTokenBudget: 512);
      expect(model.supportsThinkingTokenBudget, isTrue);
      await model.openSession(enableThinking: true, thinkingTokenBudget: 64);
      await model.openSession(enableThinking: true);
      await model.openSession();
      expect(page.created.map(budgetOf), [64, 512, null]);
    });

    test('of LiteRtLmEngine reaches the page', () async {
      final page = _Page()..install();
      activeWebModelSource = _Resolver.new;
      addTearDown(
        () => activeWebModelSource = WebModelSourceResolver.forActiveModel,
      );
      final model = await const LiteRtLmEngine(thinkingTokenBudget: 256)
          .createModel(
            InferenceModelSpec(
              name: 'm.litertlm',
              modelSource: ModelSource.network('https://example.com/m'),
              modelType: ModelType.gemma4,
              fileType: ModelFileType.litertlm,
            ),
            const RuntimeConfig(maxTokens: 4096, modelPath: ''),
          );
      addTearDown(model.close);
      await model.openSession(enableThinking: true);
      expect(budgetOf(page.created.single), 256);
    });

    test('LiteRT-LM cannot take fails the open before the engine '
        'loads', () async {
      final page = _Page();
      await expectLater(
        page.model().openEngineSession(
          SessionRequest(
            enableThinking: true,
            thinkingTokenBudget: maxThinkingTokenBudget + 1,
          ),
        ),
        throwsArgumentError,
      );
      expect(page.engines, 0);
    });
  });

  test('a repetition penalty and video are refused, nothing is sent', () async {
    final page = _Page();
    final model = page.model();
    expect(model.supportsRepetitionPenalty, isFalse);
    await expectLater(
      model.openSession(repetitionPenalty: 1.2),
      throwsUnsupportedError,
    );
    expect(page.created, isEmpty);

    final session = await model.openSession();
    expect(session.supportsVideoFrames, isFalse);
    await expectLater(
      session.addQueryChunk(
        Message.withVideo(text: 'clip', frames: [Uint8List(1)], isUser: true),
      ),
      throwsUnsupportedError,
    );
    await session.addQueryChunk(_hi);
    await session.getResponse();
    expect(page.sent.single.single, isNot(contains('clip')));
  });

  group('a tool choice for one message', () {
    test('auto over all tools is an ordinary turn', () async {
      final page = _Page();
      final session = await page.model().openEngineSession(
        SessionRequest(tools: _tools),
      );
      await session.addQueryChunk(_hi);
      final turn = session.startTurnWith(
        const TurnOptions(toolChoice: ToolChoice.auto),
      );
      expect(await turn.text.join(), 'ok');
    });

    Matcher refusal(String reason) => throwsA(
      isA<UnsupportedError>().having(
        (e) => e.message,
        'message',
        contains(reason),
      ),
    );

    for (final (options, reason) in [
      (
        const TurnOptions(toolChoice: ToolChoice.required),
        'Use ToolChoice.auto',
      ),
      (const TurnOptions(toolChoice: ToolChoice.none), 'Use ToolChoice.auto'),
      (const TurnOptions(allowedTools: {'get_weather'}), 'no allowedTools'),
      (
        const TurnOptions(
          toolChoice: ToolChoice.auto,
          allowedTools: {'get_weather'},
        ),
        'no allowedTools',
      ),
    ]) {
      test('${options.toolChoice} ${options.allowedTools} is refused at once '
          'and the message stays queued', () async {
        final page = _Page();
        final session = await page.model().openEngineSession(
          SessionRequest(tools: _tools),
        );
        await session.addQueryChunk(_hi);
        expect(() => session.startTurnWith(options), refusal(reason));
        expect(page.sent.single, isEmpty);
        await session.getResponse();
        expect(page.sent.single.single, contains('Hi'));
      });
    }

    test('auto is refused where the session has no tools of its own', () async {
      for (final (type, request, reason) in [
        (ModelType.gemmaIt, SessionRequest(tools: _tools), 'from a prompt'),
        (
          ModelType.gemma4,
          SessionRequest(tools: _tools, toolChoice: ToolChoice.none),
          'opened without tools',
        ),
      ]) {
        final session = await _Page()
            .model(modelType: type)
            .openEngineSession(request);
        expect(
          () => session.startTurnWith(
            const TurnOptions(toolChoice: ToolChoice.auto),
          ),
          refusal(reason),
        );
      }
    });
  });

  group('a copy of a chat', () {
    test('has the history and the queued message, and goes its own '
        'way', () async {
      final page = _Page();
      final model = page.model(maxConcurrentSessions: 2);
      final chat = await model.openChat();
      await chat.addQueryChunk(_hi);
      await chat.generateChatResponse();
      await chat.addQueryChunk(const Message(text: 'queued', isUser: true));

      final copy = await chat.clone();
      expect(page.clones, 1);
      expect(page.created, hasLength(1), reason: 'no conversation was opened');
      expect(model.engineSessions, hasLength(2));
      await expectLater(chat.clone(), throwsStateError);

      await chat.close();
      await copy.generateChatResponse();
      expect(page.sent, hasLength(2));
      expect(page.sent.first, hasLength(1));
      expect(page.sent.last, [contains('Hi'), contains('queued')]);

      await copy.close();
      expect(model.engineSessions, isEmpty);
      expect(page.closed, 2);
    });
  });

  test('the tokens in the context are the runtime\'s count', () async {
    final session = await _Page().model().openSession();
    await session.addQueryChunk(_hi);
    await session.getResponse();
    expect(await session.contextTokens(), 10);
    await session.close();
    await expectLater(session.contextTokens(), throwsStateError);
  });

  test('the tokens in the context are unknown from a stop until a reply '
      'reaches its end, in a copy too', () async {
    final page = _Page(
      beforeReply: const Duration(milliseconds: 20),
      ending: _ending('stop'),
    );
    final session = await page.model().openSession();
    Future<void> reply() async {
      await session.addQueryChunk(_hi);
      await session.getResponse();
    }

    await reply();
    expect(await session.contextTokens(), isNotNull);

    for (final cancel in [true, false]) {
      await session.addQueryChunk(_hi);
      if (cancel) {
        await session.startTurn().text.first;
      } else {
        final turn = session.startTurn();
        final text = turn.text.drain<void>();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await session.stopGeneration();
        await text;
        expect(await turn.end, TurnEnd.stopped);
      }
      expect(await session.contextTokens(), isNull, reason: 'cancel $cancel');
      final copy = await session.cloneSession();
      expect(await copy.contextTokens(), isNull);

      await reply();
      expect(await session.contextTokens(), isNotNull);
      // Nothing left to stop.
      await session.stopGeneration();
      expect(await session.contextTokens(), isNotNull);
    }
  });

  test('the tokens in the context are unknown after a stop that the runtime '
      'answers with the end of the stream alone', () async {
    final session = await _Page(
      beforeReply: const Duration(milliseconds: 50),
    ).model().openSession();
    await session.addQueryChunk(_hi);
    await for (final _ in session.startTurn().text) {
      await session.stopGeneration();
    }
    expect(await session.contextTokens(), isNull);
  });
}
