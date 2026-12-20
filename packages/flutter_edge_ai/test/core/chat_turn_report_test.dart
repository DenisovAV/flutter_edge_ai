import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/chat.dart' show chatTurnErrorEndTimeout;
import 'package:flutter_edge_ai/src/structured/structured_session.dart'
    show StructuredSession;
import 'package:flutter_test/flutter_test.dart';

/// Runs one scripted turn per generation.
final class _ScriptedSession extends InferenceModelSession {
  _ScriptedSession(this.script);

  final List<EngineTurn Function()> script;

  @override
  EngineTurn startTurn() => script.removeAt(0)();

  @override
  Stream<String> getResponseAsync() => startTurn().text;

  @override
  Future<String> getResponse() => getResponseAsync().join();

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> addQueryChunk(Message message) async {}

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> closeSession() async {}
}

EngineTurn _turn({
  String text = 'Hi',
  Object? error,
  TurnEnd? end,
  bool exact = false,
  Future<TurnMetrics?>? metrics,
}) => EngineTurn(
  text: () async* {
    if (text.isNotEmpty) yield text;
    if (error != null) throw error;
  }(),
  end: end == null ? null : Future.value(end),
  exactEnd: exact ? Future.value(end) : null,
  metrics: metrics,
);

final _format = ResponseFormat.jsonSchema({
  'type': 'object',
  'properties': {},
}) as JsonSchemaResponseFormat;

const _metrics = TurnMetrics(
  inputTokens: 5,
  outputTokens: 2,
  timeToFirstToken: Duration(milliseconds: 30),
  tokensPerSecond: 40,
);

Future<InferenceChat> _chat(
  List<EngineTurn Function()> script, {
  bool structured = false,
  bool tools = false,
}) async {
  final engine = _ScriptedSession(script);
  final chat = InferenceChat(
    sessionCreator: () async => structured
        ? StructuredSession(engine, _format, engine: _ScriptedSession)
        : engine,
    maxTokens: 4096,
    supportsFunctionCalls: tools,
    tools: tools ? const [Tool(name: 'get_time', description: 'Time.')] : [],
  );
  await chat.initSession();
  await chat.addQueryChunk(const Message(text: 'q', isUser: true));
  return chat;
}

Future<void> _run(InferenceChat chat, {required bool blocking}) => blocking
    ? chat.generateChatResponse()
    : chat.generateChatResponseAsync().drain<void>();

void _shortTimeout() {
  final previous = chatTurnErrorEndTimeout;
  chatTurnErrorEndTimeout = const Duration(milliseconds: 50);
  addTearDown(() => chatTurnErrorEndTimeout = previous);
}

void main() {
  for (final blocking in [true, false]) {
    group(blocking ? 'blocking' : 'streaming', () {
      test('lastTurnEnd is an exact engine\'s end', () async {
        for (final end in [
          TurnEnd.endOfSequence,
          TurnEnd.outputLimit,
          TurnEnd.contextLimit,
          TurnEnd.stopped,
        ]) {
          final chat = await _chat([() => _turn(end: end, exact: true)]);
          expect(chat.lastTurnEnd, isNull, reason: 'no turn yet');
          await _run(chat, blocking: blocking);
          expect(chat.lastTurnEnd, end);
        }
      });

      test('of an engine that may guess, only a stop is reported', () async {
        for (final end in [
          TurnEnd.endOfSequence,
          TurnEnd.outputLimit,
          TurnEnd.contextLimit,
        ]) {
          final chat = await _chat([() => _turn(end: end)]);
          await _run(chat, blocking: blocking);
          expect(chat.lastTurnEnd, isNull, reason: end.name);
        }
        final chat = await _chat([() => _turn(end: TurnEnd.stopped)]);
        await _run(chat, blocking: blocking);
        expect(chat.lastTurnEnd, TurnEnd.stopped);
      });

      test('a closed turn fails and reports closed, exact or not', () async {
        final chat = await _chat([() => _turn(end: TurnEnd.closed)]);
        await expectLater(_run(chat, blocking: blocking), throwsStateError);
        expect(chat.lastTurnEnd, TurnEnd.closed);
      });

      test('a ContextLimitException is contextLimit, whatever the engine '
          'reports', () async {
        for (final end in [null, TurnEnd.contextLimit, TurnEnd.closed]) {
          final chat = await _chat([
            () => _turn(error: const ContextLimitException('full'), end: end),
          ]);
          await expectLater(
            _run(chat, blocking: blocking),
            throwsA(isA<ContextLimitException>()),
          );
          expect(chat.lastTurnEnd, TurnEnd.contextLimit);
        }
      });

      test('another failure leaves null, also when the engine reports an end '
          'before or after it', () async {
        final late = Completer<TurnEnd>();
        for (final end in [null, Future.value(TurnEnd.closed), late.future]) {
          final chat = await _chat([
            () => EngineTurn(
              text: _turn(error: StateError('broken')).text,
              end: end,
              exactEnd: end,
            ),
          ]);
          await expectLater(_run(chat, blocking: blocking), throwsStateError);
          expect(chat.lastTurnEnd, isNull);
          if (!late.isCompleted && end == late.future) {
            late.complete(TurnEnd.closed);
            await pumpEventQueue();
            expect(chat.lastTurnEnd, isNull);
          }
        }
      });

      test('a new turn starts from null', () async {
        final running = StreamController<String>();
        final chat = await _chat([
          () => _turn(
            end: TurnEnd.outputLimit,
            exact: true,
            metrics: Future.value(_metrics),
          ),
          () => EngineTurn(text: running.stream, end: null),
        ]);
        await _run(chat, blocking: blocking);
        expect(chat.lastTurnMetrics, same(_metrics));
        final second = _run(chat, blocking: blocking);
        await pumpEventQueue();
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
        await running.close();
        await second;
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
      });

      test('a turn that fails to start leaves nothing of the previous '
          'one', () async {
        final chat = await _chat([
          () => _turn(
            end: TurnEnd.outputLimit,
            exact: true,
            metrics: Future.value(_metrics),
          ),
          () => throw StateError('not started'),
        ]);
        await _run(chat, blocking: blocking);
        await expectLater(_run(chat, blocking: blocking), throwsStateError);
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
      });

      test('lastTurnMetrics is set when the turn is over, also when the '
          'engine reads it after the end', () async {
        final chat = await _chat([
          () => _turn(
            end: TurnEnd.endOfSequence,
            metrics: Future.delayed(
              const Duration(milliseconds: 20),
              () => _metrics,
            ),
          ),
        ]);
        await _run(chat, blocking: blocking);
        expect(chat.lastTurnMetrics, same(_metrics));
      });

      test('an exact end and metrics that never complete hold the turn no '
          'longer than chatTurnErrorEndTimeout', () async {
        _shortTimeout();
        for (final (exact, metrics) in [
          (Future.value(TurnEnd.endOfSequence), Completer<TurnMetrics?>()),
          (Completer<TurnEnd?>().future, null),
        ]) {
          final chat = await _chat([
            () => EngineTurn(
              text: Stream.value('Hi'),
              end: Future.value(TurnEnd.endOfSequence),
              exactEnd: exact,
              metrics: metrics?.future,
            ),
          ]);
          await _run(
            chat,
            blocking: blocking,
          ).timeout(const Duration(seconds: 2));
          expect(
            chat.lastTurnEnd,
            metrics == null ? null : TurnEnd.endOfSequence,
          );
          expect(chat.lastTurnMetrics, isNull);
          expect(chat.fullHistory.last.text, 'Hi');
        }
      });

      test('the turn waits for the end and an exact one, in any order: the '
          'exact one wins, null leaves a stop', () async {
        Future<TurnEnd> late(TurnEnd end) =>
            Future.delayed(const Duration(milliseconds: 20), () => end);
        final first = await _chat([
          () => EngineTurn(
            text: Stream.value('Hi'),
            end: late(TurnEnd.stopped),
            exactEnd: Future.value(TurnEnd.outputLimit),
          ),
        ]);
        await _run(first, blocking: blocking);
        expect(first.lastTurnEnd, TurnEnd.outputLimit);
        for (final (exact, expected) in [
          (TurnEnd.outputLimit, TurnEnd.outputLimit),
          (null, TurnEnd.stopped),
        ]) {
          final chat = await _chat([
            () => EngineTurn(
              text: Stream.value('Hi'),
              end: Future.value(TurnEnd.stopped),
              exactEnd: Future.delayed(
                const Duration(milliseconds: 20),
                () => exact,
              ),
            ),
          ]);
          await _run(chat, blocking: blocking);
          expect(chat.lastTurnEnd, expected);
        }
      });

      test(
        'an exact end and metrics that fail leave the reply alone',
        () async {
          final chat = await _chat([
            () => EngineTurn(
              text: Stream.value('Hi'),
              end: Future.value(TurnEnd.endOfSequence),
              exactEnd: Future.error(StateError('no end')),
              metrics: Future.error(StateError('no numbers')),
            ),
          ]);
          await _run(chat, blocking: blocking);
          expect(chat.lastTurnEnd, isNull);
          expect(chat.lastTurnMetrics, isNull);
          expect(chat.fullHistory.last.text, 'Hi');
        },
      );

      test('an engine that reports neither leaves both null', () async {
        final chat = await _chat([_turn]);
        await _run(chat, blocking: blocking);
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
      });

      test('a turn the engine runs through its hooks reports nothing of an '
          'earlier one', () async {
        var hooked = false;
        final chat = InferenceChat(
          sessionCreator: () async => _ScriptedSession([
            () => _turn(
              end: TurnEnd.outputLimit,
              exact: true,
              metrics: Future.value(_metrics),
            ),
          ]),
          maxTokens: 4096,
          turnHooks: _SwitchedHooks(() => hooked),
        );
        await chat.initSession();
        await _run(chat, blocking: blocking);
        expect(chat.lastTurnEnd, TurnEnd.outputLimit);
        hooked = true;
        await _run(chat, blocking: blocking);
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
      });

      group('structured', () {
        test('passes the engine\'s end and metrics through', () async {
          for (final exact in [true, false]) {
            final chat = await _chat([
              () => _turn(
                text: '{}',
                end: TurnEnd.endOfSequence,
                exact: exact,
                metrics: Future.delayed(
                  const Duration(milliseconds: 20),
                  () => _metrics,
                ),
              ),
            ], structured: true);
            await _run(chat, blocking: blocking);
            expect(chat.lastTurnEnd, exact ? TurnEnd.endOfSequence : null);
            expect(chat.lastTurnMetrics, same(_metrics));
          }
        });

        test('a turn without an end hands nothing over', () async {
          final chat = await _chat([
            () => EngineTurn(
              text: Stream.value('{}'),
              end: null,
              exactEnd: Future.value(TurnEnd.endOfSequence),
              metrics: Future.value(_metrics),
            ),
          ], structured: true);
          await expectLater(_run(chat, blocking: blocking), throwsStateError);
          await pumpEventQueue();
          expect(chat.lastTurnEnd, isNull);
          expect(chat.lastTurnMetrics, isNull);
        });

        test('a reply that fails its format keeps the engine\'s end', () async {
          for (final (text, end) in [
            ('{', TurnEnd.outputLimit),
            ('[]', TurnEnd.endOfSequence),
            ('', TurnEnd.stopped),
            ('{', TurnEnd.closed),
          ]) {
            final chat = await _chat([
              () => _turn(text: text, end: end, exact: true),
            ], structured: true);
            await expectLater(
              _run(chat, blocking: blocking),
              throwsA(isA<StructuredOutputException>()),
            );
            expect(chat.lastTurnEnd, end);
            expect(chat.lastTurnMetrics, isNull);
          }
        });

        test('a ContextLimitException is contextLimit, another failure '
            'null', () async {
          for (final (error, end) in [
            (const ContextLimitException('full'), TurnEnd.contextLimit),
            (StateError('broken'), null),
          ]) {
            final chat = await _chat([
              () => _turn(error: error, end: TurnEnd.closed),
            ], structured: true);
            await expectLater(
              _run(chat, blocking: blocking),
              throwsA(same(error)),
            );
            expect(chat.lastTurnEnd, end);
          }
        });
      });
    });
  }

  test('a cancelled stream reports the engine\'s end and metrics', () async {
    final end = Completer<TurnEnd>();
    final metrics = Completer<TurnMetrics?>();
    final text = StreamController<String>(
      onCancel: () {
        end.complete(TurnEnd.stopped);
        metrics.complete(_metrics);
      },
    );
    final chat = await _chat([
      () => EngineTurn(
        text: text.stream,
        end: end.future,
        metrics: metrics.future,
      ),
    ]);
    final subscription = chat.generateChatResponseAsync().listen((_) {});
    text.add('Hi');
    await pumpEventQueue();
    final cancelled = subscription.cancel();
    text.add(' there');
    await cancelled;
    await pumpEventQueue();
    expect(chat.lastTurnEnd, TurnEnd.stopped);
    expect(chat.lastTurnMetrics, same(_metrics));
  });

  group('a turn the engine runs through its hooks', () {
    Future<InferenceChat> hookedChat(ChatTurnHooks hooks) async {
      final chat = InferenceChat(
        sessionCreator: () async => _ScriptedSession([]),
        maxTokens: 4096,
        supportsFunctionCalls: true,
        tools: const [Tool(name: 'get_time', description: 'Time.')],
        turnHooks: hooks,
      );
      await chat.initSession();
      return chat;
    }

    Stream<ModelResponse> failing(Object error) async* {
      yield const TextResponse('Hi');
      throw error;
    }

    final forms = <String, Future<void> Function(InferenceChat chat)>{
      'blocking': (chat) => chat.generateChatResponse(),
      'streaming': (chat) => chat.generateChatResponseAsync().drain<void>(),
      'with tools': (chat) => chat
          .generateChatResponseWithTools(onToolCall: (_) => const {})
          .drain<void>(),
    };
    for (final MapEntry(key: name, value: run) in forms.entries) {
      test('$name: reports what the hooks say once it is done', () async {
        final hooks = _ReportingHooks(
          [() => Stream.value(const TextResponse('Hi'))],
          end: TurnEnd.outputLimit,
          metrics: _metrics,
        );
        final chat = await hookedChat(hooks);
        expect(chat.lastTurnEnd, isNull);
        await run(chat);
        expect(chat.lastTurnEnd, TurnEnd.outputLimit);
        expect(chat.lastTurnMetrics, same(_metrics));
        expect(hooks.asked, [true, true]);
      });

      test('$name: after an error, which stays the error, only a stop or a '
          'close is reported', () async {
        for (final (said, reported) in [
          (TurnEnd.closed, TurnEnd.closed),
          (TurnEnd.stopped, TurnEnd.stopped),
          (TurnEnd.endOfSequence, null),
          (TurnEnd.outputLimit, null),
          (TurnEnd.contextLimit, null),
        ]) {
          final hooks = _ReportingHooks(
            [() => failing(StateError('broken'))],
            end: said,
            metrics: _metrics,
          );
          final chat = await hookedChat(hooks);
          await expectLater(
            run(chat),
            throwsA(
              isA<StateError>().having((e) => e.message, 'message', 'broken'),
            ),
          );
          expect(chat.lastTurnEnd, reported, reason: said.name);
          expect(chat.lastTurnMetrics, same(_metrics));
          expect(hooks.asked, [true, true]);
        }
      });

      test('$name: a turn refused for its options reports nothing', () async {
        final hooks = _ReportingHooks(
          [() => Stream.value(const TextResponse('one')), Stream.empty],
          end: TurnEnd.outputLimit,
          metrics: _metrics,
        );
        final chat = await hookedChat(hooks);
        await run(chat);
        final asked = hooks.asked.length;
        await expectLater(switch (name) {
          'blocking' => chat.generateChatResponse(toolChoice: ToolChoice.auto),
          'streaming' =>
            chat.generateChatResponseAsync(toolChoice: ToolChoice.auto).drain(),
          _ =>
            chat
                .generateChatResponseWithTools(
                  onToolCall: (_) => const {},
                  toolChoice: ToolChoice.auto,
                )
                .drain(),
        }, throwsUnsupportedError);
        expect(hooks.asked, hasLength(asked));
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
      });

      test('$name: a ContextLimitException is contextLimit', () async {
        final chat = await hookedChat(
          _ReportingHooks([() => failing(const ContextLimitException('full'))]),
        );
        await expectLater(run(chat), throwsA(isA<ContextLimitException>()));
        expect(chat.lastTurnEnd, TurnEnd.contextLimit);
      });

      test('$name: null while it runs, and after it when the hooks say '
          'nothing', () async {
        final running = StreamController<ModelResponse>();
        final hooks = _ReportingHooks(
          [() => Stream.value(const TextResponse('one')), () => running.stream],
          end: TurnEnd.endOfSequence,
          metrics: _metrics,
        );
        final chat = await hookedChat(hooks);
        await run(chat);
        expect(chat.lastTurnEnd, TurnEnd.endOfSequence);
        final second = run(chat);
        running.add(const TextResponse('two'));
        await pumpEventQueue();
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
        hooks
          ..end = null
          ..metrics = null;
        await running.close();
        await second;
        expect(chat.lastTurnEnd, isNull);
        expect(chat.lastTurnMetrics, isNull);
      });
    }

    for (final name in ['streaming', 'with tools']) {
      test('$name: reports it after a cancel', () async {
        final running = StreamController<ModelResponse>();
        final hooks = _ReportingHooks(
          [() => running.stream],
          end: TurnEnd.stopped,
          metrics: _metrics,
        );
        final chat = await hookedChat(hooks);
        final turn = name == 'streaming'
            ? chat.generateChatResponseAsync()
            : chat.generateChatResponseWithTools(onToolCall: (_) => const {});
        final subscription = turn.listen((_) {});
        running.add(const TextResponse('Hi'));
        await pumpEventQueue();
        final cancelled = subscription.cancel();
        // The tool loop sees a cancel at the next event.
        if (name == 'with tools') running.add(const TextResponse(' there'));
        await cancelled;
        expect(running.hasListener, isFalse);
        expect(chat.lastTurnEnd, TurnEnd.stopped);
        expect(chat.lastTurnMetrics, same(_metrics));
        expect(hooks.asked, [true, true]);
      });
    }

    test('a turn cancelled before its stream starts reports nothing', () async {
      final hooks = _ReportingHooks(
        [() => Stream.value(const TextResponse('one')), Stream.empty],
        end: TurnEnd.outputLimit,
        metrics: _metrics,
      );
      final chat = await hookedChat(hooks);
      await chat.generateChatResponse();
      await chat.generateChatResponseAsync().listen((_) {}).cancel();
      await pumpEventQueue();
      expect(hooks.asked, hasLength(2));
      expect(chat.lastTurnEnd, isNull);
      expect(chat.lastTurnMetrics, isNull);
    });

    test('a stream nobody listens to leaves the report of the turn '
        'before it', () async {
      final chat = await hookedChat(
        _ReportingHooks([
          () => Stream.value(const TextResponse('one')),
          Stream.empty,
        ], end: TurnEnd.outputLimit),
      );
      await chat.generateChatResponse();
      chat.generateChatResponseAsync();
      await pumpEventQueue();
      expect(chat.lastTurnEnd, TurnEnd.outputLimit);
    });

    test('a stream listened to after another turn starts from null', () async {
      final running = StreamController<ModelResponse>();
      final hooks = _ReportingHooks([
        () => Stream.value(const TextResponse('one')),
        () => running.stream,
      ], end: TurnEnd.outputLimit);
      final chat = await hookedChat(hooks);
      final waiting = chat.generateChatResponseAsync();
      await chat.generateChatResponse();
      expect(chat.lastTurnEnd, TurnEnd.outputLimit);
      final drained = waiting.drain<void>();
      await pumpEventQueue();
      expect(chat.lastTurnEnd, isNull);
      await running.close();
      await drained;
    });

    test('an earlier stream that ends late does not overwrite the turn '
        'after it', () async {
      final first = StreamController<ModelResponse>();
      final hooks = _ReportingHooks([
        () => first.stream,
        () => Stream.value(const TextResponse('two')),
      ], end: TurnEnd.outputLimit);
      final chat = await hookedChat(hooks);
      final running = chat.generateChatResponseAsync().drain<void>();
      await pumpEventQueue();
      await chat.generateChatResponse();
      hooks.end = TurnEnd.closed;
      await first.close();
      await running;
      expect(chat.lastTurnEnd, TurnEnd.outputLimit);
    });
  });

  test('a report that arrives after its turn does not reach the next '
      'one', () async {
    _shortTimeout();
    final end = Completer<TurnEnd>();
    final metrics = Completer<TurnMetrics?>();
    final chat = await _chat([
      () => EngineTurn(
        text: Stream.value('one'),
        end: end.future,
        exactEnd: end.future,
        metrics: metrics.future,
      ),
      () => _turn(text: 'two'),
    ]);
    await chat.generateChatResponse();
    await chat.generateChatResponse();
    end.complete(TurnEnd.outputLimit);
    metrics.complete(_metrics);
    await pumpEventQueue();
    expect(chat.lastTurnEnd, isNull);
    expect(chat.lastTurnMetrics, isNull);
  });

  test('after a tool loop both are the last round\'s', () async {
    const first = TurnMetrics(outputTokens: 1);
    final chat = await _chat([
      () => _turn(
        text: '{"name": "get_time", "parameters": {}}',
        end: TurnEnd.endOfSequence,
        exact: true,
        metrics: Future.value(first),
      ),
      () => _turn(
        text: 'Noon',
        end: TurnEnd.outputLimit,
        exact: true,
        metrics: Future.value(_metrics),
      ),
    ], tools: true);
    final duringTool = <Object?>[];
    await chat
        .generateChatResponseWithTools(
          onToolCall: (_) {
            duringTool.addAll([chat.lastTurnEnd, chat.lastTurnMetrics]);
            return const {'time': 'noon'};
          },
        )
        .drain<void>();
    expect(duringTool, [TurnEnd.endOfSequence, first]);
    expect(chat.lastTurnEnd, TurnEnd.outputLimit);
    expect(chat.lastTurnMetrics, same(_metrics));
  });
}

/// Runs every turn itself, as llama's hooks do, and reports as scripted.
/// [asked] holds whether the stream had ended at each question.
final class _ReportingHooks extends ChatTurnHooks {
  _ReportingHooks(this.streams, {this.end, this.metrics});

  final List<Stream<ModelResponse> Function()> streams;
  TurnEnd? end;
  TurnMetrics? metrics;
  var ended = false;
  final asked = <bool>[];

  @override
  Stream<ModelResponse> responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) async* {
    ended = false;
    try {
      yield* streams.removeAt(0)();
    } finally {
      ended = true;
    }
  }

  @override
  TurnEnd? lastTurnEnd(InferenceModelSession session) {
    asked.add(ended);
    return end;
  }

  @override
  TurnMetrics? lastTurnMetrics(InferenceModelSession session) {
    asked.add(ended);
    return metrics;
  }
}

/// Core's turns until [hooked] answers true, then a scripted one.
final class _SwitchedHooks extends ChatTurnHooks {
  _SwitchedHooks(this.hooked);

  final bool Function() hooked;

  @override
  Stream<ModelResponse>? responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) => hooked() ? Stream.value(const TextResponse('hooked')) : null;
}
