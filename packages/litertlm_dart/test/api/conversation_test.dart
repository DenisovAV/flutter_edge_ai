// Conversation over a fake handle: what it sends, how a reply streams and
// ends, the two ways to stop it, and the errors it ends with.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

/// A handle whose native side the test plays: each send is a real
/// [NativeTurnStream], and the test posts its chunks and its end.
class _Handle implements ConversationHandle {
  final turns = NativeTurns<String>(cancelNative: (_) {}, deleteNative: (_) {});
  final sends = <NativeTurnStream<String>>[];
  final messages = <Map<String, Object?>>[];
  final thinking = <bool>[];
  final options = <SendOptions>[];
  int cancels = 0;
  bool closed = false;
  NativeLastTurnEnd? turnEnd;

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) {
    messages.add(jsonDecode(messageJson) as Map<String, Object?>);
    thinking.add(enableThinking);
    this.options.add(options);
    final send = NativeTurnStream(turns, 'c${sends.length}');
    sends.add(send);
    return send.stream;
  }

  @override
  void cancelGeneration() {
    cancels++;
    if (sends.isNotEmpty) turns.cancel('c${sends.length - 1}');
  }

  @override
  Future<void> close() async {
    closed = true;
    for (var i = 0; i < sends.length; i++) {
      turns.release('c$i');
    }
  }

  @override
  Future<int?> tokenCount(String text) async => text.length;

  @override
  BenchmarkInfo getSessionMetrics() => const BenchmarkInfo(outputTokens: 3);

  @override
  NativeBenchmark? getNativeBenchmark() => null;

  @override
  NativeLastTurnEnd? get lastTurnEnd => turnEnd;

  @override
  int? get lastTurnCode => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _text(String t) => jsonEncode({
  'role': 'assistant',
  'content': [
    {'type': 'text', 'text': t},
  ],
});

void main() {
  test('a tool response on a conversation that declares no tools is refused '
      'before anything is sent; with tools it goes', () async {
    final handle = _Handle();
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
    final handle = _Handle();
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
    final handle = _Handle();
    final conversation = conversationForTest(handle);
    final reply = conversation.sendMessageStream(Message.user('hi')).toList();
    await pumpEventQueue();
    handle.sends.single
      ..chunk(_text('Hel'))
      ..chunk(
        jsonEncode({
          'role': 'assistant',
          'channels': {'thought': 'think'},
        }),
      )
      ..chunk(_text('lo'))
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
    final handle = _Handle();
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
      ..chunk(_text('ok'))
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
    final handle = _Handle();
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
    final handle = _Handle();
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
    handle.sends.last.chunk(_text('B'));
    handle.sends.last.finished();
    expect((await b).map((m) => m.text), ['B']);
  });

  test('the engine closed between the call and the listen: '
      'ConversationClosedException', () async {
    var engineClosed = false;
    final conversation = conversationForTest(
      _Handle(),
      engineClosed: () => engineClosed,
    );
    final stream = conversation.sendMessageStream(Message.user('x'));
    engineClosed = true;
    await expectLater(stream, emitsError(isA<ConversationClosedException>()));
  });

  test('cancel() stops native and keeps what was generated', () async {
    final handle = _Handle();
    final conversation = conversationForTest(handle);
    final reply = conversation.sendMessageStream(Message.user('hi')).toList();
    await pumpEventQueue();
    handle.sends.single.chunk(_text('Par'));
    conversation.cancel();
    handle.sends.single.cancelled();
    expect((await reply).map((m) => m.text), ['Par']);
    expect(handle.cancels, 1);
  });

  test('cancelling the subscription stops native, and its future completes '
      'once native has ended the turn', () async {
    final handle = _Handle();
    final conversation = conversationForTest(handle);
    final seen = <String>[];
    final subscription = conversation
        .sendMessageStream(Message.user('hi'))
        .listen((m) => seen.add(m.text));
    await pumpEventQueue();
    handle.sends.single.chunk(_text('Par'));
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
    final handle = _Handle();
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
    final handle = _Handle();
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
      final handle = _Handle();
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
    final handle = _Handle();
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
    final conversation = conversationForTest(_Handle());
    expect(
      () => conversation.sendMessageStream(
        Message.user('x'),
        extraContext: {'now': Object()},
      ),
      throwsArgumentError,
    );
  });

  test('a stream nobody listens to sends nothing and blocks nothing', () async {
    final handle = _Handle();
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
      final handle = _Handle();
      final conversation = conversationForTest(handle);
      final stream = conversation.sendMessageStream(Message.user('x'));
      await conversation.close();
      await expectLater(stream, emitsError(isA<ConversationClosedException>()));
      expect(handle.messages, isEmpty);
    },
  );

  test('cancel() lets the next message be sent at once', () async {
    final handle = _Handle();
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
    final handle = _Handle();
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
      ..chunk(_text('ok'))
      ..finished();
    await done.future;
    expect(errors.single, isA<TurnFailedException>());
    expect(texts, ['ok']);
  });

  group('how a send ends', () {
    Future<Object?> errorOf(
      void Function(_Handle handle, NativeTurnStream<String> send) end,
    ) async {
      final handle = _Handle();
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
        for (final end in <void Function(_Handle, NativeTurnStream<String>)>[
          (_, send) => send.failed(Exception('native')),
          (handle, send) {
            handle.turnEnd = NativeLastTurnEnd.contextFull;
            send.failed(Exception('counts'));
          },
          (_, send) => send.cancelled(),
        ]) {
          final handle = _Handle();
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
    final handle = _Handle();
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
}
