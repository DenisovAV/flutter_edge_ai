// Every send runs its native start call on a spawned isolate because LiteRT-LM
// performs prefill synchronously there; a send to another conversation also
// switches executor state (doc/research/litertlm-l3-switch-send.md). Which
// sends switch (ExecutorConversation), and what may happen while a call is
// still inside native
// (SendCallGate): nothing that ends the turn — the engine lock, a deferred
// delete, a shutdown — and no free of the strings the call reads.
import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:litertlm_dart/src/ffi/native_turns.dart';
import 'package:litertlm_dart/src/runtime/send_options.dart';
import 'package:test/test.dart';

void main() {
  group('ExecutorConversation', () {
    test('a send switches unless the same conversation ran last', () {
      final executor = ExecutorConversation<String>();
      expect(executor.send('a'), isTrue, reason: 'nothing known yet');
      expect(executor.send('a'), isFalse);
      expect(executor.send('b'), isTrue);
      expect(executor.send('b'), isFalse);
    });

    test('anything else on the executor makes the next send a switch; a '
        'rewind makes its conversation the last', () {
      final executor = ExecutorConversation<String>()..send('a');
      executor.unknown();
      expect(executor.send('a'), isTrue);
      executor.ranOn('b');
      expect(executor.send('b'), isFalse);
    });

    test('forgetting the last conversation forgets it; another is kept', () {
      final executor = ExecutorConversation<String>()..send('a');
      executor.forget('b');
      expect(executor.last, 'a');
      executor.forget('a');
      expect(executor.last, isNull);
    });
  });

  group('SendCallGate', () {
    test('an end native calls back with while the call is inside native is '
        'held: the turn, the deferred delete of a close and the strings all '
        'wait for the call to return', () async {
      final deleted = <String>[];
      final turns = NativeTurns<String>(
        cancelNative: (_) {},
        deleteNative: deleted.add,
      );
      final send = NativeTurnStream(turns, 'c');
      var freed = 0;
      final gate = SendCallGate(freeStrings: () => freed++)..callStarted();
      final text = send.stream.toList();

      // The final callback arrives before the call has returned.
      send.chunk('Hi');
      gate
        ..end(send.finished)
        ..release();
      // A close meanwhile.
      turns.release('c');
      await pumpEventQueue();
      expect(send.turn.hasEnded, isFalse);
      expect(deleted, isEmpty, reason: 'the call still uses the conversation');
      expect(freed, 0, reason: 'the call still reads the strings');

      gate.callReturned();
      expect(freed, 1);
      expect(send.turn.hasEnded, isFalse, reason: 'the result comes first');
      gate.flushEnd();
      expect(await text, ['Hi']);
      await pumpEventQueue();
      expect(send.turn.hasEnded, isTrue);
      expect(deleted, ['c']);
      expect(freed, 1, reason: 'once');
    });

    test('without a call in flight an end applies at once and the strings '
        'go when the stream is done with them', () async {
      final turns = NativeTurns<String>(
        cancelNative: (_) {},
        deleteNative: (_) {},
      );
      final send = NativeTurnStream(turns, 'c');
      var freed = 0;
      final gate = SendCallGate(freeStrings: () => freed++);
      final text = send.stream.toList();
      gate
        ..end(send.finished)
        ..release();
      await text;
      expect(send.turn.hasEnded, isTrue);
      expect(freed, 1);
    });

    test('the first end wins', () async {
      final turns = NativeTurns<String>(
        cancelNative: (_) {},
        deleteNative: (_) {},
      );
      final send = NativeTurnStream(turns, 'c');
      final gate = SendCallGate(freeStrings: () {})..callStarted();
      final text = send.stream.toList();
      gate
        ..end(() => send.failed(StateError('first')))
        ..end(send.finished)
        ..callReturned()
        ..flushEnd();
      await expectLater(text, throwsStateError);
    });
  });

  group('the client', () {
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x4000);

    test('deleting the conversation the executor ran last forgets it', () {
      final client = LiteRtLmFfiClient()..registerLiveForTest(conv);
      client.executorForTest.ranOn(conv);
      client.deleteConversationForTest(conv);
      expect(client.executorForTest.last, isNull);
    });

    test('a rewind runs on its conversation, which is then the executor\'s '
        'last: the next send to it does not switch', () async {
      final saved = rewindOffMainIsolate;
      addTearDown(() => rewindOffMainIsolate = saved);
      rewindOffMainIsolate =
          ({
            required int conversationAddr,
            required StoppedExchange exchange,
            required library,
          }) async => (
            code: 0,
            lastTurnEnd: NativeLastTurnEnd.cancelled.index,
            message: null,
          );
      final client = LiteRtLmFfiClient()
        ..registerLiveForTest(conv)
        ..hasTurnRewindForTest = true;
      client.executorForTest.unknown();
      expect(await client.rewindForTest(conv), StoppedTurnRewind.rewound);
      expect(client.executorForTest.last, conv);
    });

    test("a stopped send's rewind gets its extra context and visual token "
        'budget, so its image comes back at that budget', () async {
      final saved = rewindOffMainIsolate;
      addTearDown(() => rewindOffMainIsolate = saved);
      StoppedExchange? rewound;
      rewindOffMainIsolate =
          ({
            required int conversationAddr,
            required StoppedExchange exchange,
            required library,
          }) async {
            rewound = exchange;
            return (
              code: 0,
              lastTurnEnd: NativeLastTurnEnd.cancelled.index,
              message: null,
            );
          };
      late NativeTurnStream<Pointer<LiteRtLmConversation>> send;
      final client = LiteRtLmFfiClient();
      client
        ..registerLiveForTest(conv)
        ..hasTurnRewindForTest = true
        ..structuredSendForTest = (c, _) => send = client.newTurnForTest(c);
      final handle = LiteRtLmConversationHandle.forTest(
        client,
        conversation: conv,
      );
      final reply = handle
          .chatRawMessage(
            '{"role":"user"}',
            options: const SendOptions(
              extraContext: {'k': 1},
              visualTokenBudget: 70,
            ),
          )
          .toList();
      await pumpEventQueue();
      handle.cancelGeneration();
      send.cancelled();
      await reply;
      expect(
        await handle.rewindStoppedTurn({'role': 'assistant'}),
        StoppedTurnRewind.rewound,
      );
      expect(rewound!.json, '[{"role":"user"},{"role":"assistant"}]');
      expect(rewound!.extraContext, contains('"k":1'));
      expect(rewound!.visualTokenBudget, 70);
    });

    test('through the same-conversation send path: the final chunk arrives '
        'while the spawned call is still inside native, and a close comes '
        'before it returns; '
        'the turn ends, the conversation is deleted and the strings are '
        'freed only after the call has returned', () async {
      final deletes = <int>[];
      var turnEndReads = 0;
      final optionalArgs = calloc<Int64>();
      addTearDown(() => calloc.free(optionalArgs));
      final callables = <NativeCallable<Function>>[];
      Pointer<NativeFunction<T>> keep<T extends Function>(NativeCallable<T> c) {
        callables.add(c);
        return c.nativeFunction;
      }

      addTearDown(() {
        for (final c in callables) {
          c.close();
        }
      });
      final symbols = <String, Pointer<NativeType>>{
        'litert_lm_conversation_optional_args_create': keep(
          NativeCallable<
            UnsignedInt Function(
              Pointer<Pointer<LiteRtLmConversationOptionalArgs>>,
            )
          >.isolateLocal((
            Pointer<Pointer<LiteRtLmConversationOptionalArgs>> out,
          ) {
            out.value = optionalArgs.cast();
            return 0;
          }, exceptionalReturn: 1),
        ),
        'litert_lm_conversation_optional_args_delete': keep(
          NativeCallable<
            Void Function(Pointer<LiteRtLmConversationOptionalArgs>)
          >.isolateLocal((Pointer<LiteRtLmConversationOptionalArgs> _) {}),
        ),
        'litert_lm_conversation_delete': keep(
          NativeCallable<
            Void Function(Pointer<LiteRtLmConversation>)
          >.isolateLocal(
            (Pointer<LiteRtLmConversation> c) => deletes.add(c.address),
          ),
        ),
        'litert_lm_conversation_cancel_process': keep(
          NativeCallable<
            UnsignedInt Function(Pointer<LiteRtLmConversation>)
          >.isolateLocal(
            (Pointer<LiteRtLmConversation> _) => 0,
            exceptionalReturn: 1,
          ),
        ),
        'litert_lm_conversation_get_last_turn_end': keep(
          NativeCallable<
            UnsignedInt Function(
              Pointer<LiteRtLmConversation>,
              Pointer<Int>,
              Pointer<Int>,
            )
          >.isolateLocal((
            Pointer<LiteRtLmConversation> _,
            Pointer<Int> outEnd,
            Pointer<Int> outCode,
          ) {
            turnEndReads++;
            outEnd.value = NativeLastTurnEnd.completed.index;
            outCode.value = 0;
            return 0;
          }, exceptionalReturn: 1),
        ),
      };
      final client = LiteRtLmFfiClient()
        ..bindingsForTest = LiteRtLmBindings.fromLookup(
          <T extends NativeType>(String name) =>
              (symbols[name] ?? (throw ArgumentError('no fake for $name')))
                  .cast<T>(),
        );
      Pointer<NativeFunction<StreamCallbackV2Native>>? callback;
      client.streamForTest(
        createProxy: (dartCallback, _, _, _, _, _, _, outProxyFn) {
          callback = dartCallback;
          outProxyFn.value = dartCallback.cast();
          return Pointer.fromAddress(0x20);
        },
        freeString: calloc.free,
        destroyProxy: (_) {},
      );
      client.hasTurnEndRecordForTest = true;
      client.registerLiveForTest(conv);

      final saved = sendOffMainIsolate;
      addTearDown(() => sendOffMainIsolate = saved);
      final callReturns = Completer<void>();
      var callStarted = false;
      sendOffMainIsolate = (_) async {
        callStarted = true;
        // Native calls back with the whole reply before the call returns.
        callback!
            .asFunction<
              void Function(
                Pointer<Void>,
                Pointer<Char>,
                int,
                Pointer<Char>,
                Pointer<Char>,
                Pointer<Char>,
              )
            >()(
          nullptr,
          'Hi'.toNativeUtf8().cast(),
          1,
          nullptr,
          nullptr,
          nullptr,
        );
        await callReturns.future;
        return (code: 0, message: null, micros: 0);
      };

      // Model a follow-up whose prefill would block the calling isolate if
      // only executor switches were spawned. A stop/close must remain able to
      // run while this same-conversation native call is still in prefill.
      client.executorForTest.ranOn(conv);
      final text = client.sendForTest(conv, '{}').toList();
      await pumpEventQueue();
      expect(
        callStarted,
        isTrue,
        reason: 'a same-conversation follow-up must also run off-main',
      );
      client.releaseConversationForTest(conv);
      await pumpEventQueue();
      expect(deletes, isEmpty, reason: 'the call still runs on it');
      expect(
        turnEndReads,
        0,
        reason: 'C API getters must not overlap the spawned send call',
      );
      var done = false;
      unawaited(text.then((_) => done = true));
      await pumpEventQueue();
      expect(done, isFalse, reason: 'the turn has not ended');

      callReturns.complete();
      expect(await text, ['Hi']);
      expect(turnEndReads, 1);
      await pumpEventQueue();
      expect(deletes, [conv.address]);
      // The call's result came before the turn's end, so it could not mark a
      // conversation already deleted as sent.
      expect(client.hasSentForTest(conv), isFalse);
    });

    test(
      'the real isolate boundary retains stops before spawn, before native '
      'entry and during synchronous prefill without overlapping the call',
      () async {
        for (final point in _StopPoint.values) {
          final harness = _SpawnedSendHarness(
            0x5000 + point.index * 0x100,
            serializeCancelWithSend: true,
          );
          final stopwatch = Stopwatch()..start();
          late Future<List<String>> chunks;
          var stopped = false;
          int? stoppedAtMillis;

          void stop() {
            if (stopped) return;
            stopped = true;
            stoppedAtMillis = stopwatch.elapsedMilliseconds;
            harness.client.cancelConversationForTest(harness.conv);
          }

          switch (point) {
            case _StopPoint.beforeSpawn:
              harness.client.beforeSendSpawnForTest = stop;
              harness.client.spawnedSendPrefillDelayForTest = const Duration(
                milliseconds: 300,
              );
            case _StopPoint.afterSpawnBeforeEntry:
              harness.client.afterSendSpawnForTest = stop;
              harness.client.spawnedSendBeforeEntryDelayForTest =
                  const Duration(milliseconds: 250);
              harness.client.spawnedSendPrefillDelayForTest = const Duration(
                milliseconds: 300,
              );
            case _StopPoint.duringPrefill:
              harness.client.nativeSendEnteredForTest = () {
                Future<void>.delayed(const Duration(milliseconds: 20), () {
                  stop();
                });
              };
              harness.client.spawnedSendPrefillDelayForTest = const Duration(
                milliseconds: 300,
              );
          }

          try {
            chunks = harness.client.sendForTest(harness.conv, '{}').toList();
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(
              harness.nativeCancels,
              0,
              reason:
                  '$point must not overlap cancel_process with the send call',
            );
            await harness.cancelObserved.future.timeout(
              const Duration(seconds: 2),
            );
            expect(
              stoppedAtMillis,
              lessThan(200),
              reason:
                  '$point stop must run while the spawned fake native send is '
                  'still before/in prefill',
            );
            expect(harness.nativeCancels, 1);
            harness.emitCancelled();
            expect(await chunks, isEmpty, reason: '$point decoded no text');
            await pumpEventQueue();
            expect(
              harness.nativeCancels,
              1,
              reason: '$point must cancel the native turn exactly once',
            );
          } finally {
            await harness.dispose();
          }
        }
      },
    );

    test(
      'the production stop interrupts a slow prefill at every boundary and a '
      'follow-up send starts',
      () async {
        for (final point in _StopPoint.values) {
          final harness = _SpawnedSendHarness(
            0x6000 + point.index * 0x100,
            serializeCancelWithSend: false,
          );
          late Future<List<String>> chunks;

          void stop() => harness.client.cancelConversationForTest(harness.conv);

          switch (point) {
            case _StopPoint.beforeSpawn:
              harness.client.beforeSendSpawnForTest = stop;
              harness.client.spawnedSendPrefillDelayForTest = const Duration(
                milliseconds: 300,
              );
            case _StopPoint.afterSpawnBeforeEntry:
              harness.client.afterSendSpawnForTest = stop;
              harness.client.spawnedSendBeforeEntryDelayForTest =
                  const Duration(milliseconds: 250);
              harness.client.spawnedSendPrefillDelayForTest = const Duration(
                milliseconds: 300,
              );
            case _StopPoint.duringPrefill:
              harness.client.nativeSendEnteredForTest = () {
                Future<void>.delayed(const Duration(milliseconds: 20), stop);
              };
              harness.client.spawnedSendPrefillDelayForTest = const Duration(
                milliseconds: 300,
              );
          }

          try {
            chunks = harness.client.sendForTest(harness.conv, '{}').toList();
            await harness.cancelObserved.future.timeout(
              const Duration(seconds: 2),
            );
            expect(
              harness.nativeCancels,
              greaterThanOrEqualTo(1),
              reason: '$point must interrupt the synchronous prefill',
            );
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(
              harness.nativeCancels,
              greaterThan(1),
              reason:
                  '$point must cover prefill tasks created after the first '
                  'cancel',
            );
            await Future<void>.delayed(const Duration(milliseconds: 350));
            harness.emitCancelled();
            expect(await chunks, isEmpty);

            harness.client
              ..beforeSendSpawnForTest = null
              ..afterSendSpawnForTest = null
              ..nativeSendEnteredForTest = null
              ..spawnedSendBeforeEntryDelayForTest = Duration.zero
              // Keep the fake-send branch; zero would open the real framework.
              ..spawnedSendPrefillDelayForTest = const Duration(
                milliseconds: 1,
              );
            final followUp = harness.client
                .sendForTest(harness.conv, '{"text":"follow-up"}')
                .toList();
            await Future<void>.delayed(const Duration(milliseconds: 20));
            harness.emitFinal('OK');
            expect(await followUp, ['OK'], reason: '$point follow-up');
          } finally {
            await harness.dispose();
          }
        }
      },
    );

    test('the final chunk\'s finish reason and executor stats arrive as one '
        'message after the text, and every copied string is freed', () async {
      final harness = _SpawnedSendHarness(
        0x7100,
        serializeCancelWithSend: false,
      );
      harness.client.spawnedSendPrefillDelayForTest = const Duration(
        milliseconds: 1,
      );
      Future<List<String>> send(void Function() callbacks) async {
        final chunks = harness.client.sendForTest(harness.conv, '{}').toList();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        callbacks();
        return chunks;
      }

      try {
        final chunks = await send(
          () => harness
            ..emit(chunk: 'Hi')
            ..emit(
              chunk: '',
              isFinal: true,
              finishReason: 'stop',
              executorStats: '{"module_name":"m"}',
            ),
        );
        expect(chunks, [
          'Hi',
          '{"role":"assistant","finish_reason":"stop",'
              '"executor_stats":{"module_name":"m"}}',
        ]);
        expect(
          await send(
            () => harness.emit(
              chunk: 'end',
              isFinal: true,
              finishReason: 'stop',
              executorStats: 'not json',
            ),
          ),
          ['end', '{"role":"assistant","finish_reason":"stop"}'],
        );
        await expectLater(
          send(
            () => harness.emit(
              chunk: 'x',
              error: 'INTERNAL: boom',
              finishReason: 'stop',
              executorStats: '{}',
            ),
          ),
          throwsA(predicate((e) => '$e'.contains('INTERNAL: boom'))),
        );
        expect(harness.copies, 0);
      } finally {
        await harness.dispose();
      }
    });

    test('a cancelled native turn that never ends fails loudly and queued '
        'sends fail instead of waiting forever', () async {
      final harness = _SpawnedSendHarness(
        0x7000,
        serializeCancelWithSend: false,
        cancelEndTimeout: const Duration(milliseconds: 50),
      );
      harness.client.nativeSendEnteredForTest = () {
        harness.client.cancelConversationForTest(harness.conv);
      };
      harness.client.spawnedSendPrefillDelayForTest = const Duration(
        milliseconds: 300,
      );

      try {
        final stalled = harness.client.sendForTest(harness.conv, '{}').toList();
        await expectLater(stalled, throwsA(isA<TimeoutException>()));
        await expectLater(
          harness.client.sendForTest(harness.conv, '{}').toList(),
          throwsA(isA<TimeoutException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 350));
        harness.emitCancelled();
      } finally {
        await harness.dispose();
      }
    });
  });
}

enum _StopPoint { beforeSpawn, afterSpawnBeforeEntry, duringPrefill }

final class _SpawnedSendHarness {
  _SpawnedSendHarness(
    int address, {
    required bool serializeCancelWithSend,
    Duration cancelEndTimeout = const Duration(seconds: 5),
  }) : conv = Pointer<LiteRtLmConversation>.fromAddress(address) {
    final symbols = <String, Pointer<NativeType>>{
      'litert_lm_conversation_optional_args_create': _keep(
        NativeCallable<
          UnsignedInt Function(
            Pointer<Pointer<LiteRtLmConversationOptionalArgs>>,
          )
        >.isolateLocal((
          Pointer<Pointer<LiteRtLmConversationOptionalArgs>> out,
        ) {
          out.value = _optionalArgs.cast();
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_optional_args_delete': _keep(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversationOptionalArgs>)
        >.isolateLocal((Pointer<LiteRtLmConversationOptionalArgs> _) {}),
      ),
      'litert_lm_conversation_cancel_process': _keep(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> _) {
          nativeCancels++;
          if (!cancelObserved.isCompleted) {
            cancelObserved.complete();
          }
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_delete': _keep(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> _) {}),
      ),
    };
    client = LiteRtLmFfiClient()
      ..serializeNativeCancelWithSendForTest = serializeCancelWithSend
      ..nativeCancelEndTimeoutForTest = cancelEndTimeout
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) =>
            (symbols[name] ?? (throw ArgumentError('no fake for $name')))
                .cast<T>(),
      );
    client.streamForTest(
      createProxy: (dartCallback, _, _, _, _, _, _, outProxyFn) {
        _callback = dartCallback;
        outProxyFn.value = dartCallback.cast();
        return Pointer.fromAddress(0x20);
      },
      freeString: (p) {
        copies--;
        calloc.free(p);
      },
      destroyProxy: (_) {},
    );
    client.registerLiveForTest(conv);
  }

  final Pointer<LiteRtLmConversation> conv;
  final Pointer<Int64> _optionalArgs = calloc<Int64>();
  final List<NativeCallable<Function>> _callables = [];
  final Completer<void> cancelObserved = Completer<void>();
  late final LiteRtLmFfiClient client;
  late Pointer<NativeFunction<StreamCallbackV2Native>> _callback;
  int nativeCancels = 0;

  /// The strings handed to the client and not freed yet.
  int copies = 0;
  Pointer<NativeFunction<T>> _keep<T extends Function>(NativeCallable<T> c) {
    _callables.add(c);
    return c.nativeFunction;
  }

  /// Calls the client back as the v2 stream proxy does, with copies the
  /// client frees.
  void emit({
    String? chunk,
    bool isFinal = false,
    String? error,
    String? finishReason,
    String? executorStats,
  }) {
    Pointer<Char> copy(String? text) {
      if (text == null) return nullptr;
      copies++;
      return text.toNativeUtf8().cast();
    }

    _callback
        .asFunction<
          void Function(
            Pointer<Void>,
            Pointer<Char>,
            int,
            Pointer<Char>,
            Pointer<Char>,
            Pointer<Char>,
          )
        >()(
      nullptr,
      copy(chunk),
      isFinal ? 1 : 0,
      copy(error),
      copy(finishReason),
      copy(executorStats),
    );
  }

  void emitCancelled() => emit(error: 'CANCELLED');

  void emitFinal(String text) => emit(chunk: text, isFinal: true);

  Future<void> dispose() async {
    await pumpEventQueue();
    for (final callable in _callables) {
      callable.close();
    }
    calloc.free(_optionalArgs);
  }
}
