// Conversation over a fake handle: what it sends, how a reply streams and
// ends, the two ways to stop it, and the errors it ends with.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

import '../scripted_handle_fixture.dart';

/// [stats] as a reply's `executor_stats` is read.
ExecutorStats _statsOf(Map<String, Object?> stats) =>
    messageFromJson({'executor_stats': stats}).executorStats!;

void main() {
  test('a tool response on a conversation that declares no tools is refused '
      'before anything is sent; with tools it goes', () async {
    final handle = ScriptedHandle();
    final bare = conversationForTest(handle);
    for (final message in [
      Message.tool([
        Content.toolResponse('f', {'ok': true}),
      ]),
      Message(
        role: Role.user,
        contents: [
          Content.toolResponse('f', {'ok': true}),
        ],
      ),
    ]) {
      await expectLater(
        bare.sendMessageStream(message).drain<void>(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('declares no tools'),
          ),
        ),
      );
    }
    expect(handle.messages, isEmpty);
    final withTools = conversationForTest(
      handle,
      config: ConversationConfig(tools: [Tool(name: 'f')]),
    );
    final reply = withTools
        .sendMessageStream(
          Message.tool([
            Content.toolResponse('f', {'ok': true}),
          ]),
        )
        .drain<void>();
    await Future<void>.delayed(Duration.zero);
    expect(handle.messages, hasLength(1));
    handle.sends.single.finished();
    await reply;
  });

  test('an image or audio part on an engine that loaded no encoder for it is '
      'refused before anything is sent; with the encoder it goes', () async {
    final handle = ScriptedHandle();
    final image = Content.imageBytes(Uint8List.fromList([1, 2, 3]));
    final audio = Content.audioBytes(Uint8List.fromList([4, 5, 6]));
    final cases = [
      (
        'vision encoder',
        Message(role: Role.user, contents: [image, const Content.text('?')]),
        conversationForTest(handle, visionLoaded: false),
      ),
      (
        'audio encoder',
        Message(role: Role.user, contents: [audio, const Content.text('?')]),
        conversationForTest(handle, audioLoaded: false),
      ),
      (
        'vision encoder',
        Message(role: Role.user, contents: [const Content.imageFile('/x.jpg')]),
        conversationForTest(handle, visionLoaded: false),
      ),
      (
        'audio encoder',
        Message(role: Role.user, contents: [const Content.audioFile('/x.wav')]),
        conversationForTest(handle, audioLoaded: false),
      ),
    ];
    for (final (encoder, message, conversation) in cases) {
      await expectLater(
        conversation.sendMessageStream(message).drain<void>(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => '${e.message}',
            'message',
            contains('This engine loaded no $encoder'),
          ),
        ),
      );
      await expectLater(
        conversation.sendMessage(message),
        throwsA(isA<UnsupportedError>()),
      );
    }
    expect(handle.messages, isEmpty);
    final loaded = conversationForTest(handle);
    final reply = loaded
        .sendMessageStream(Message(role: Role.user, contents: [image, audio]))
        .drain<void>();
    await Future<void>.delayed(Duration.zero);
    expect(handle.messages, hasLength(1));
    handle.sends.single.finished();
    await reply;
  });

  test('a reply streams as messages and ends when native ends it', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final reply = conversation.sendMessageStream(Message.user('hi')).toList();
    await pumpEventQueue();
    handle.sends.single
      ..chunk(assistantText('Hel'))
      ..chunk(
        jsonEncode({
          'role': 'assistant',
          'channels': {'thought': 'think'},
        }),
      )
      ..chunk(assistantText('lo'))
      ..finished();
    final pieces = await reply;
    expect(pieces.map((m) => m.text).join(), 'Hello');
    expect(pieces[1].channels, {'thought': 'think'});
    expect(handle.messages.single, {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': 'hi'},
      ],
    });
    expect(handle.cancels, 0, reason: 'a turn that ended is not stopped');
  });

  test('sendMessage gathers the reply into one message', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final reply = conversation.sendMessage(Message.user('hi'));
    await pumpEventQueue();
    handle.sends.single
      ..chunk(
        jsonEncode({
          'role': 'assistant',
          'channels': {'thought': 'a'},
        }),
      )
      ..chunk(assistantText('ok'))
      ..chunk(
        jsonEncode({
          'role': 'assistant',
          'tool_calls': [
            {
              'function': {'name': 'f', 'arguments': <String, Object?>{}},
            },
          ],
        }),
      )
      ..finished();
    final message = await reply;
    expect(message.text, 'ok');
    expect(message.channels, {'thought': 'a'});
    expect(message.toolCalls.single.name, 'f');
  });

  test('a cancelled reply that ends late does not free the reply after it: '
      'one reply at a time still holds', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final a = conversation.sendMessageStream(Message.user('a')).toList();
    await pumpEventQueue();
    conversation.cancel();
    final b = conversation.sendMessageStream(Message.user('b')).toList();
    await pumpEventQueue();
    expect(handle.sends, hasLength(2));
    // A ends only now, while B streams.
    handle.sends.first.cancelled();
    await a;
    expect(
      () => conversation.sendMessageStream(Message.user('c')),
      throwsStateError,
    );
    handle.sends.last.finished();
    await b;
    // B over: the next message goes.
    final c = conversation.sendMessageStream(Message.user('c')).toList();
    await pumpEventQueue();
    handle.sends.last.finished();
    await c;
    expect(handle.sends, hasLength(3));
  });

  test('a cancelled reply whose subscription is cancelled while the next '
      'reply streams does not free that reply', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final a = conversation.sendMessageStream(Message.user('a')).listen((_) {});
    await pumpEventQueue();
    conversation.cancel();
    final b = conversation.sendMessageStream(Message.user('b')).toList();
    await pumpEventQueue();
    final cancelsBefore = handle.cancels;
    final aCancelled = a.cancel();
    handle.sends.first.cancelled();
    await aCancelled;
    // A was already let go by cancel(): dropping its subscription asks
    // native for nothing more, so no stop lands on B.
    expect(handle.cancels, cancelsBefore);
    expect(
      () => conversation.sendMessageStream(Message.user('c')),
      throwsStateError,
    );
    handle.sends.last.chunk(assistantText('B'));
    handle.sends.last.finished();
    expect((await b).map((m) => m.text), ['B']);
  });

  test('the engine closed between the call and the listen: '
      'ConversationClosedException', () async {
    var engineClosed = false;
    final conversation = conversationForTest(
      ScriptedHandle(),
      engineClosed: () => engineClosed,
    );
    final stream = conversation.sendMessageStream(Message.user('x'));
    engineClosed = true;
    await expectLater(stream, emitsError(isA<ConversationClosedException>()));
  });

  test('cancel() stops native and keeps what was generated', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final reply = conversation.sendMessageStream(Message.user('hi')).toList();
    await pumpEventQueue();
    handle.sends.single.chunk(assistantText('Par'));
    conversation.cancel();
    handle.sends.single.cancelled();
    expect((await reply).map((m) => m.text), ['Par']);
    expect(handle.cancels, 1);
  });

  test('cancelling the subscription stops native, and its future completes '
      'once native has ended the turn', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final seen = <String>[];
    final subscription = conversation
        .sendMessageStream(Message.user('hi'))
        .listen((m) => seen.add(m.text));
    await pumpEventQueue();
    handle.sends.single.chunk(assistantText('Par'));
    await pumpEventQueue();
    var cancelDone = false;
    final cancelled = subscription.cancel().then((_) => cancelDone = true);
    await pumpEventQueue();
    expect(handle.cancels, 1);
    expect(cancelDone, isFalse, reason: 'native has not ended the turn yet');
    handle.sends.single.cancelled();
    await cancelled;
    expect(seen, ['Par']);
  });

  test('one reply at a time; a cancelled one does not hold the next', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final first = conversation
        .sendMessageStream(Message.user('a'))
        .listen((_) {});
    await pumpEventQueue();
    expect(
      () => conversation.sendMessageStream(Message.user('b')),
      throwsStateError,
    );
    unawaited(first.cancel());
    // Allowed at once: the handle makes it wait for the stopped turn.
    conversation.sendMessageStream(Message.user('b')).listen((_) {});
    handle.sends.first.cancelled();
    await pumpEventQueue();
    expect(handle.messages, hasLength(2));
  });

  test("the message's options reach the send; extraContext merges over the "
      "conversation's", () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(
      handle,
      config: ConversationConfig(
        extraContext: const {'a': 1, 'b': 1},
        thinkingConfig: ThinkingConfig(thinkingTokenBudget: 64),
      ),
    );
    final penalty = RepetitionPenaltyConfig(repetitionPenalty: 1.3);
    final ngram = NoRepeatNgramConfig(noRepeatNgramSize: 3);
    conversation
        .sendMessageStream(
          Message.user('x'),
          extraContext: const {'b': 2},
          repetitionPenaltyConfig: penalty,
          noRepeatNgramConfig: ngram,
          suppressTokens: const [5, 6],
        )
        .listen((_) {});
    await pumpEventQueue();
    final sent = handle.options.single;
    expect(sent.extraContext, {'a': 1, 'b': 2});
    expect(sent.repetitionPenalty, same(penalty));
    expect(sent.noRepeatNgram, same(ngram));
    expect(sent.suppressTokens, [5, 6]);
    expect(sent.thinkingTokenBudget, 64);
    expect(handle.thinking.single, isTrue);
  });

  test(
    'a message overrides the thinking config; off sends no budget',
    () async {
      final handle = ScriptedHandle();
      final conversation = conversationForTest(
        handle,
        config: ConversationConfig(
          thinkingConfig: ThinkingConfig(thinkingTokenBudget: 64),
        ),
      );
      conversation
          .sendMessageStream(
            Message.user('x'),
            thinkingConfig: ThinkingConfig(enableThinking: false),
          )
          .listen((_) {});
      await pumpEventQueue();
      expect(handle.thinking.single, isFalse);
      expect(handle.options.single.thinkingTokenBudget, isNull);
    },
  );

  test('a response format with a thinking budget ends the stream with the '
      'refusal, before a send', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(
      handle,
      config: ConversationConfig(
        responseFormat: ResponseFormat.json(const {'type': 'string'}),
        thinkingConfig: ThinkingConfig(thinkingTokenBudget: 64),
      ),
    );
    await expectLater(
      conversation.sendMessageStream(Message.user('x')),
      emitsError(isA<ConstraintUnsupportedException>()),
    );
    expect(handle.messages, isEmpty);
  });

  test('an extraContext that is not JSON is refused at the call', () {
    final conversation = conversationForTest(ScriptedHandle());
    expect(
      () => conversation.sendMessageStream(
        Message.user('x'),
        extraContext: {'now': Object()},
      ),
      throwsArgumentError,
    );
  });

  test('a stream nobody listens to sends nothing and blocks nothing', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    conversation.sendMessageStream(Message.user('dropped'));
    conversation.sendMessageStream(Message.user('kept')).listen((_) {});
    await pumpEventQueue();
    expect(handle.messages.single['content'], [
      {'type': 'text', 'text': 'kept'},
    ]);
  });

  test(
    'closed before it is listened to: ConversationClosedException',
    () async {
      final handle = ScriptedHandle();
      final conversation = conversationForTest(handle);
      final stream = conversation.sendMessageStream(Message.user('x'));
      await conversation.close();
      await expectLater(stream, emitsError(isA<ConversationClosedException>()));
      expect(handle.messages, isEmpty);
    },
  );

  test('cancel() lets the next message be sent at once', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    conversation.sendMessageStream(Message.user('a')).listen((_) {});
    await pumpEventQueue();
    conversation.cancel();
    conversation.sendMessageStream(Message.user('b')).listen((_) {});
    await pumpEventQueue();
    expect(handle.messages, hasLength(2));
  });

  test('a reply native wrote in a shape this release cannot read is a '
      'TurnFailedException on the stream, not a lost chunk', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    final errors = <Object>[];
    final texts = <String>[];
    final done = Completer<void>();
    conversation
        .sendMessageStream(Message.user('x'))
        .listen(
          (m) => texts.add(m.text),
          onError: errors.add,
          onDone: done.complete,
        );
    await pumpEventQueue();
    handle.sends.single
      ..chunk('{"role":"assistant","content":5}')
      ..chunk(assistantText('ok'))
      ..finished();
    await done.future;
    expect(errors.single, isA<TurnFailedException>());
    expect(texts, ['ok']);
  });

  group('how a send ends', () {
    Future<Object?> errorOf(
      void Function(ScriptedHandle handle, NativeTurnStream<String> send) end,
    ) async {
      final handle = ScriptedHandle();
      final conversation = conversationForTest(handle);
      final reply = conversation.sendMessageStream(Message.user('x')).toList();
      await pumpEventQueue();
      end(handle, handle.sends.single);
      try {
        await reply;
        return null;
      } catch (e) {
        return e;
      }
    }

    test('closed while streaming: ConversationClosedException', () async {
      expect(
        await errorOf((handle, send) {
          handle.close();
          send.cancelled();
        }),
        isA<ConversationClosedException>(),
      );
    });

    test('cancelled by nobody: TurnFailedException', () async {
      expect(
        await errorOf((_, send) => send.cancelled()),
        isA<TurnFailedException>(),
      );
    });

    test('a message that did not fit: ContextFullException', () async {
      expect(
        await errorOf((handle, send) {
          handle.turnEnd = NativeLastTurnEnd.contextFull;
          send.failed(Exception('native token counts'));
        }),
        isA<ContextFullException>().having(
          (e) => e.message,
          'message',
          contains('native token counts'),
        ),
      );
    });

    test('without a turn-end record (Google\'s GPU_ARTISAN library), '
        'LiteRT-LM\'s full-window errors are a ContextFullException; any '
        'other failure is not', () async {
      for (final native in [
        'Stream error: RESOURCE_EXHAUSTED: Max number of tokens reached, the '
            'context window is full.',
        'Stream error: INVALID_ARGUMENT: Input token ids are too long. '
            'Exceeding the maximum number of tokens allowed: 1037 >= 1024',
      ]) {
        expect(
          await errorOf((_, send) => send.failed(Exception(native))),
          isA<ContextFullException>().having(
            (e) => e.message,
            'message',
            contains(native),
          ),
          reason: native,
        );
      }
      expect(
        await errorOf(
          (_, send) => send.failed(Exception('Stream error: INTERNAL: x')),
        ),
        isA<TurnFailedException>(),
      );
      // With a record, the record decides: this one says the turn failed.
      expect(
        await errorOf((handle, send) {
          handle.turnEnd = NativeLastTurnEnd.failed;
          send.failed(
            Exception(
              'Stream error: RESOURCE_EXHAUSTED: Max number of tokens '
              'reached, the context window is full.',
            ),
          );
        }),
        isA<TurnFailedException>(),
      );
    });

    test('any other failure: TurnFailedException with its cause', () async {
      expect(
        await errorOf((_, send) => send.failed(const FormatException('x'))),
        isA<TurnFailedException>().having(
          (e) => turnFailureCause(e),
          'cause',
          isA<FormatException>(),
        ),
      );
    });

    test('a native failure mid-turn (a rebuild that could not reopen the '
        'conversation): TurnFailedException with it as the cause', () async {
      expect(
        await errorOf(
          (_, send) => send.failed(
            const LiteRtLmNativeException('Failed to create conversation'),
          ),
        ),
        isA<TurnFailedException>().having(
          (e) => turnFailureCause(e),
          'cause',
          isA<LiteRtLmNativeException>(),
        ),
      );
    });

    test(
      "a turn that failed is not stopped again: no cancel reaches native",
      () async {
        for (final end
            in <void Function(ScriptedHandle, NativeTurnStream<String>)>[
              (_, send) => send.failed(Exception('native')),
              (handle, send) {
                handle.turnEnd = NativeLastTurnEnd.contextFull;
                send.failed(Exception('counts'));
              },
              (_, send) => send.cancelled(),
            ]) {
          final handle = ScriptedHandle();
          final conversation = conversationForTest(handle);
          final reply = conversation
              .sendMessageStream(Message.user('x'))
              .toList();
          await pumpEventQueue();
          end(handle, handle.sends.single);
          await expectLater(reply, throwsA(isA<LiteRtLmException>()));
          expect(handle.cancels, 0);
        }
      },
    );
  });

  test('metrics, token count and close', () async {
    final handle = ScriptedHandle();
    final conversation = conversationForTest(handle);
    expect(conversation.getBenchmarkInfo().outputTokens, 3);
    expect(await conversationTokenCount(conversation, 'four'), 4);
    await conversation.close();
    expect(handle.closed, isTrue);
    expect(
      () => conversation.sendMessageStream(Message.user('x')),
      throwsStateError,
    );
  });

  test('the stats JSON is read leniently, with equality and hashCode', () {
    final a = _statsOf({
      'module_name': 'llm',
      'metrics': {
        'plain_steps': 5,
        'bad_nan': double.nan,
        'bad_inf': double.infinity,
        'bad_str': 'nope',
        'ratio': 1.5,
      },
      'latencies_us': {'prefill': 1200, 'bad_float': 1.5, 'bad': 'x'},
      'substats': [
        {
          'module_name': 'sub',
          'metrics': {'n': 2},
        },
        'ignored',
      ],
    });
    final b = ExecutorStats(
      moduleName: 'llm',
      metrics: {'plain_steps': 5.0, 'ratio': 1.5},
      latenciesInMicroseconds: {'prefill': 1200},
      substats: [
        ExecutorStats(moduleName: 'sub', metrics: {'n': 2.0}),
      ],
    );
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a.metrics.containsKey('bad_nan'), isFalse);
    expect(a.metrics.containsKey('bad_inf'), isFalse);
    expect(a.latenciesInMicroseconds.containsKey('bad_float'), isFalse);
    expect(a.substats.single.moduleName, 'sub');
  });

  test('isEndOfTurn and messageJson omits end-of-turn fields', () {
    final stats = ExecutorStats(moduleName: 'm');
    final marker = Message(
      role: Role.model,
      finishReason: 'stop',
      executorStats: stats,
    );
    expect(isEndOfTurn(marker), isTrue);

    final withText = Message(
      role: Role.model,
      contents: [Content.text('hi')],
      finishReason: 'stop',
      executorStats: stats,
    );
    expect(isEndOfTurn(withText), isFalse);

    final statsOnly = Message(role: Role.model, executorStats: stats);
    expect(isEndOfTurn(statsOnly), isTrue);

    final withDynamicSubstat = _statsOf({
      'module_name': 'llm',
      'substats': [
        <Object?, Object?>{
          'module_name': 'nested',
          'metrics': {'a': 1},
        },
      ],
    });
    expect(withDynamicSubstat.substats.single.moduleName, 'nested');

    final wire = messageJson(withText);
    expect(wire.containsKey('finish_reason'), isFalse);
    expect(wire.containsKey('executor_stats'), isFalse);

    final parsed = messageFromChunk(
      jsonEncode({
        'role': 'assistant',
        'finish_reason': 'max_tokens',
        'executor_stats': {
          'module_name': 'decode',
          'metrics': {'steps': 4},
        },
      }),
    );
    expect(isEndOfTurn(parsed), isTrue);
    expect(parsed.finishReason, 'max_tokens');
    expect(parsed.executorStats?.moduleName, 'decode');
    expect(parsed.executorStats?.metrics, {'steps': 4.0});
  });

  test('Conversation withholds intermediate end-of-turn on automatic tools '
      'and preserves final end-of-turn on sendMessage', () async {
    final handle = CannedHandle([
      [
        jsonEncode({
          'role': 'assistant',
          'tool_calls': [
            {
              'type': 'function',
              'function': {'name': 'ping', 'arguments': {}},
            },
          ],
        }),
        jsonEncode({
          'role': 'assistant',
          'finish_reason': 'stop',
          'executor_stats': {'module_name': 'round1'},
        }),
      ],
      [
        jsonEncode({'role': 'assistant', 'content': 'pong'}),
        jsonEncode({
          'role': 'assistant',
          'finish_reason': 'stop',
          'executor_stats': {'module_name': 'round2'},
        }),
      ],
    ]);
    final conv = conversationForTest(
      handle,
      config: ConversationConfig(
        tools: [
          Tool(name: 'ping', execute: (_) => {'ok': true}),
        ],
      ),
    );
    final chunks = await conv.sendMessageStream(Message.user('go')).toList();
    expect(chunks.where(isEndOfTurn).length, 1);
    expect(isEndOfTurn(chunks.last), isTrue);
    expect(chunks.last.executorStats?.moduleName, 'round2');
    expect(chunks.map((m) => m.text).join(), 'pong');

    final handle2 = CannedHandle([
      [
        jsonEncode({'role': 'assistant', 'content': 'done'}),
        jsonEncode({
          'role': 'assistant',
          'finish_reason': 'max_tokens',
          'executor_stats': {'module_name': 'final'},
        }),
      ],
    ]);
    final conv2 = conversationForTest(handle2);
    final reply = await conv2.sendMessage(Message.user('hi'));
    expect(reply.text, 'done');
    expect(reply.finishReason, 'max_tokens');
    expect(reply.executorStats?.moduleName, 'final');
  });
}
