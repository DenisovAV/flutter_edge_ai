// A completed streamed turn ends settled: on a conversation with LiteRT-LM's
// channel filter on, native puts a reply with a thought back into the KV
// cache without it in the background after the reply's final chunk, so the
// turn waits for that (litert_lm_conversation_wait_until_done, on a spawned
// isolate) before its stream ends, still holding the lock. Reads never wait
// (B155, B158). A stop in that window is not a stop: it would cancel the
// refill and leave the KV cache without the reply; only a close cancels it.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/src/ffi/conversation_handles.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_library.dart';
import 'package:litertlm_dart/src/runtime/types.dart';
import 'package:test/test.dart';

const _conv = 0x9000;

/// Thrown by the opener this isolate installs: the call opened the library
/// here, not on a spawned isolate.
class _OpenedHere implements Exception {
  const _OpenedHere();
}

typedef _Callback =
    void Function(
      Pointer<Void>,
      Pointer<Char>,
      int,
      Pointer<Char>,
      Pointer<Char>,
      Pointer<Char>,
    );

typedef _Settle = Future<({int code, String? message})> Function();

/// A client over fake bindings whose sends run [_Fake.reply] and whose
/// settle is [_Fake.settle]: every native call is in [calls].
final class _Fake {
  _Fake({bool serializeCancel = false, bool benchmarkRecord = false}) {
    final optionalArgs = calloc<Int64>();
    addTearDown(() => calloc.free(optionalArgs));
    Pointer<NativeFunction<T>> keep<T extends Function>(NativeCallable<T> c) {
      _callables.add(c);
      return c.nativeFunction;
    }

    addTearDown(() {
      for (final c in _callables) {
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
      // On this isolate: no read may call it.
      'litert_lm_conversation_wait_until_done': keep(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> _) {
          calls.add('wait on this isolate');
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_cancel_process': keep(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal((Pointer<LiteRtLmConversation> _) {
          calls.add('cancel');
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_delete': keep(
        NativeCallable<
          Void Function(Pointer<LiteRtLmConversation>)
        >.isolateLocal(
          (Pointer<LiteRtLmConversation> _) => calls.add('delete'),
        ),
      ),
      'litert_lm_conversation_get_token_count': keep(
        NativeCallable<
          UnsignedInt Function(Pointer<LiteRtLmConversation>, Pointer<Size>)
        >.isolateLocal((Pointer<LiteRtLmConversation> _, Pointer<Size> out) {
          calls.add('count');
          out.value = 7;
          return 0;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_conversation_get_benchmark_info': keep(
        NativeCallable<
          UnsignedInt Function(
            Pointer<LiteRtLmConversation>,
            Pointer<Pointer<LiteRtLmBenchmarkInfo>>,
          )
        >.isolateLocal((
          Pointer<LiteRtLmConversation> _,
          Pointer<Pointer<LiteRtLmBenchmarkInfo>> out,
        ) {
          calls.add('benchmark');
          // A record whose getters (and its delete) the library lacks: each
          // is an ArgumentError at its lazy lookup.
          out.value = benchmarkRecord ? Pointer.fromAddress(0x30) : nullptr;
          return benchmarkRecord ? 0 : 1;
        }, exceptionalReturn: 1),
      ),
      'litert_lm_engine_delete': keep(
        NativeCallable<Void Function(Pointer<LiteRtLmEngine>)>.isolateLocal(
          (Pointer<LiteRtLmEngine> _) => calls.add('engine delete'),
        ),
      ),
      'litert_lm_clear_last_error': keep(
        NativeCallable<Void Function()>.isolateLocal(() {}),
      ),
      'litert_lm_get_last_error_message': keep(
        NativeCallable<Pointer<Char> Function()>.isolateLocal(() => nullptr),
      ),
    };
    client
      ..serializeNativeCancelWithSendForTest = serializeCancel
      ..nativeCancelEndTimeoutForTest = const Duration(milliseconds: 20)
      ..bindingsForTest = LiteRtLmBindings.fromLookup(
        <T extends NativeType>(String name) =>
            (symbols[name] ?? (throw ArgumentError('no fake for $name')))
                .cast<T>(),
      )
      ..streamForTest(
        createProxy: (dartCallback, _, _, _, _, _, _, outProxyFn) {
          _callback = dartCallback;
          outProxyFn.value = dartCallback.cast();
          return Pointer.fromAddress(0x20);
        },
        freeString: calloc.free,
        destroyProxy: (_) {},
      );

    final savedSend = sendOffMainIsolate;
    final savedWait = waitUntilDoneOff;
    addTearDown(() {
      sendOffMainIsolate = savedSend;
      waitUntilDoneOff = savedWait;
    });
    // The spawned call's work, as far as it goes without a library: it
    // tells the client the native call was entered, then returns.
    client.spawnedSendPrefillDelayForTest = const Duration(microseconds: 1);
    sendOffMainIsolate = (work) async {
      calls.add('send');
      work();
      await reply();
      return (code: 0, message: null, micros: 0);
    };
    waitUntilDoneOff = ({required conversationAddr, required library}) {
      calls.add('wait');
      return settle();
    };
  }

  final client = LiteRtLmFfiClient();
  final calls = <String>[];
  final _callables = <NativeCallable<Function>>[];
  Pointer<NativeFunction<StreamCallbackV2Native>>? _callback;

  /// What the send's native call does: by default the whole reply, final
  /// chunk included, before the call returns.
  late Future<void> Function() reply = () async => chunk('Hi', isFinal: true);

  /// The settle's result; at once and OK by default.
  _Settle settle = () async => (code: 0, message: null);

  void chunk(String text, {bool isFinal = false, String? error}) =>
      _callback!.asFunction<_Callback>()(
        nullptr,
        text.toNativeUtf8().cast(),
        isFinal ? 1 : 0,
        error == null ? nullptr : error.toNativeUtf8().cast(),
        nullptr,
        nullptr,
      );

  Pointer<LiteRtLmConversation> conversation({bool filters = true}) {
    final conv = Pointer<LiteRtLmConversation>.fromAddress(_conv);
    client.registerLiveForTest(conv, filtersChannelContent: filters);
    return conv;
  }

  int get cancels => calls.where((c) => c == 'cancel').length;
}

/// What [body] printed.
Future<List<String>> _printsOf(Future<void> Function() body) async {
  final printed = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => printed.add(line),
    ),
  );
  return printed;
}

Stream<String> _virtualTurn(LiteRtLmFfiClient client, Object token) =>
    client.startVirtualTurn(
      conversationToken: token,
      messageJson: '{"role":"user"}',
      history: const [],
      sampling: const Sampler(
        temperature: 1,
        topK: 40,
        topP: 0.95,
        randomSeed: 1,
      ),
      samplingExplicit: false,
      thinking: false,
      filterChannelContent: true,
    );

void main() {
  test('a completed turn on a conversation with the filter on waits once, '
      'off this isolate, before its stream ends; reads after it never '
      'wait', () async {
    final f = _Fake();
    final conv = f.conversation();
    final settled = Completer<({int code, String? message})>();
    f.settle = () => settled.future;
    var done = false;
    final texts = <String>[];
    final finished = f.client
        .sendForTest(conv, '{}')
        .listen(texts.add)
        .asFuture<void>()
        .then((_) => done = true);
    await pumpEventQueue();
    expect(f.calls, ['send', 'wait']);
    expect(texts, ['Hi']);
    expect(done, isFalse, reason: 'the stream ends once the turn settled');

    settled.complete((code: 0, message: null));
    await finished;
    expect(done, isTrue);

    final handle = LiteRtLmConversationHandle.forTest(
      f.client,
      conversation: conv,
    );
    handle.getNativeBenchmark();
    handle.getSessionMetrics();
    expect(await handle.kvTokenCount(), 7);
    expect(f.calls, ['send', 'wait', 'benchmark', 'benchmark', 'count']);
  });

  test('a conversation with the filter off ends its turn with no '
      'settle', () async {
    final f = _Fake();
    final conv = f.conversation(filters: false);
    expect(await f.client.sendForTest(conv, '{}').toList(), ['Hi']);
    expect(f.calls, ['send']);
  });

  test('a turn that ends with an error does not settle', () async {
    final f = _Fake();
    final conv = f.conversation();
    f.reply = () async => f.chunk('', isFinal: true, error: 'INTERNAL: boom');
    await expectLater(
      f.client.sendForTest(conv, '{}'),
      emitsError(isA<Exception>()),
    );
    expect(f.calls, ['send']);
  });

  group('while a turn settles', () {
    test('a stop and a consumer cancel make no native cancel and no '
        'stall', () async {
      final f = _Fake();
      final conv = f.conversation();
      final settled = Completer<({int code, String? message})>();
      f.settle = () => settled.future;
      final handle = LiteRtLmConversationHandle.forTest(
        f.client,
        conversation: conv,
      );
      final sub = f.client.sendForTest(conv, '{}').listen(null);
      await pumpEventQueue();
      expect(f.calls, ['send', 'wait']);
      handle.cancelGeneration();
      // Returns at once: a settling turn has nothing to stop.
      await sub.cancel().timeout(const Duration(milliseconds: 500));
      // Past the stall bound (20 ms here).
      await Future<void>.delayed(const Duration(milliseconds: 100));
      settled.complete((code: 0, message: null));
      await pumpEventQueue();
      expect(f.calls, ['send', 'wait']);
      // Not stalled: the lock is free and takes the next operation.
      expect(await handle.kvTokenCount(), 7);
    });

    test('a stop retained from before the end-of-turn chunk is not issued '
        'when the call returns', () async {
      final f = _Fake(serializeCancel: true);
      final conv = f.conversation();
      final handle = LiteRtLmConversationHandle.forTest(
        f.client,
        conversation: conv,
      );
      f.reply = () async {
        f.chunk('H');
        await pumpEventQueue();
        handle.cancelGeneration();
        f.chunk('i', isFinal: true);
        await pumpEventQueue();
      };
      expect(await f.client.sendForTest(conv, '{}').toList(), ['H', 'i']);
      expect(f.calls, ['send', 'wait']);
    });

    test('a stop issued before the end-of-turn chunk is not repeated after '
        'it and does not stall the settle', () async {
      final f = _Fake();
      final conv = f.conversation();
      final handle = LiteRtLmConversationHandle.forTest(
        f.client,
        conversation: conv,
      );
      final settled = Completer<({int code, String? message})>();
      f.settle = () => settled.future;
      var cancelsBeforeEnd = -1;
      f.reply = () async {
        f.chunk('H');
        await pumpEventQueue();
        handle.cancelGeneration();
        cancelsBeforeEnd = f.cancels;
        f.chunk('i', isFinal: true);
        await pumpEventQueue();
      };
      final texts = <String>[];
      Object? error;
      final finished = f.client
          .sendForTest(conv, '{}')
          .listen(texts.add, onError: (Object e) => error = e)
          .asFuture<void>();
      await pumpEventQueue();
      // The stall bound (20 ms) runs out while the turn settles.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      settled.complete((code: 0, message: null));
      await finished;
      expect(error, isNull);
      expect(texts, ['H', 'i']);
      expect(cancelsBeforeEnd, greaterThan(0));
      expect(
        f.cancels,
        cancelsBeforeEnd,
        reason: 'no cancel after the end-of-turn chunk',
      );
      expect(await handle.kvTokenCount(), 7);
    });

    test('a stop does not mark the shared virtual conversation '
        'stopped', () async {
      final f = _Fake();
      final settled = Completer<({int code, String? message})>();
      f.settle = () => settled.future;
      final token = Object();
      f.client.virtualCreateForTest = (_) async => f.conversation();
      final turn = _virtualTurn(f.client, token).toList();
      await pumpEventQueue();
      expect(f.calls, ['send', 'wait']);
      f.client.cancelVirtualTurn(token);
      settled.complete((code: 0, message: null));
      expect(await turn, ['Hi']);
      expect(f.calls, ['send', 'wait', 'benchmark']);
      expect(f.client.virtualConversationNeedsRebuildForTest, isFalse);
    });

    test('closing its session cancels it, with no warning when the refill '
        'ends cancelled', () async {
      final f = _Fake();
      final settled = Completer<({int code, String? message})>();
      f.settle = () => settled.future;
      f.client.virtualCreateForTest = (_) async => f.conversation();
      final token = Object();
      final turn = _virtualTurn(f.client, token).toList();
      await pumpEventQueue();
      final printed = await _printsOf(() async {
        f.client.releaseVirtualConversation(token);
        expect(f.calls, ['send', 'wait', 'cancel']);
        settled.complete((code: 1, message: 'CANCELLED'));
        expect(await turn, ['Hi']);
      });
      expect(printed.where((p) => p.contains('WARNING')), isEmpty);
      expect(f.calls, ['send', 'wait', 'cancel', 'benchmark', 'delete']);
      expect(f.client.virtualConversationNeedsRebuildForTest, isFalse);
    });

    test('a shutdown cancels it, reads the turn before the conversation is '
        'deleted, and nothing reads it after', () async {
      final f = _Fake();
      final settled = Completer<({int code, String? message})>();
      f.settle = () => settled.future;
      f.client.virtualCreateForTest = (_) async => f.conversation();
      final token = Object();
      final turn = _virtualTurn(f.client, token).toList();
      await pumpEventQueue();
      expect(f.calls, ['send', 'wait']);
      final printed = await _printsOf(() async {
        final shutdown = f.client.shutdown();
        await pumpEventQueue();
        expect(f.calls, ['send', 'wait', 'cancel']);
        // A cancelled refill: the close's, not a warning.
        settled.complete((code: 1, message: 'CANCELLED'));
        await shutdown;
        await turn;
      });
      expect(printed.where((p) => p.contains('WARNING')), isEmpty);
      expect(f.calls.take(5), [
        'send',
        'wait',
        'cancel',
        'benchmark',
        'delete',
      ]);
      expect(
        f.calls.skip(5),
        everyElement(isNot(anyOf('wait', 'benchmark', 'count'))),
      );
    });
  });

  test('the settle runs on a spawned isolate by default', () async {
    expect(waitUntilDoneOff, waitUntilDoneOffMainIsolate);
    debugLiteRtLmLibraryOpener = (_) => throw const _OpenedHere();
    addTearDown(() => debugLiteRtLmLibraryOpener = null);
    // The spawned isolate has no test opener and this test no GPU_ARTISAN
    // library, so the open fails there; a wait on this isolate would hit the
    // opener above instead.
    Object? error;
    try {
      await waitUntilDoneOff(
        conversationAddr: _conv,
        library: LiteRtLmLibrary.gpuArtisan,
      );
    } on Object catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    expect(error, isNot(isA<_OpenedHere>()));
  });

  test('a stop that reached native just before the end-of-turn chunk '
      'rebuilds the conversation at its next turn', () async {
    final f = _Fake();
    final conv = f.conversation();
    // Native reports the turn completed, as it does when the cancel landed
    // on the refill: a rewind would keep the conversation as it is.
    f.client.hasTurnRewindForTest = true;
    f.client.virtualRewindForTest = (_, _) async {
      f.calls.add('rewind');
      return StoppedTurnRewind.notCancelled;
    };
    final reopened = <String?>[];
    final handle = RecoveringConversationHandle(
      LiteRtLmConversationHandle.forTest(f.client, conversation: conv),
      reopen: (json) async {
        reopened.add(json);
        return LiteRtLmConversationHandle.forTest(f.client, conversation: conv);
      },
      toolCallsOf: nativeToolCalls,
    );
    f.reply = () async {
      f.chunk('H');
      await pumpEventQueue();
      // Native may have scheduled the refill already: this cancel can
      // cancel it, and the wait would still return OK.
      handle.cancelGeneration();
      f.chunk('i', isFinal: true);
      await pumpEventQueue();
    };
    expect(await handle.chatRawMessage('{"role":"user"}').toList(), ['H', 'i']);
    expect(f.cancels, greaterThan(0));
    f.reply = () async => f.chunk('Hi', isFinal: true);
    expect(await handle.chatRawMessage('{"role":"user"}').toList(), ['Hi']);
    expect(reopened, hasLength(1), reason: 'rebuilt, not rewound');
    expect(f.calls, isNot(contains('rewind')));
  });

  test('a stop that reached native just before the end-of-turn chunk '
      'rebuilds the shared virtual conversation at the next virtual turn, '
      'whatever a rewind would say', () async {
    final f = _Fake();
    f.client.hasTurnRewindForTest = true;
    f.client.virtualRewindForTest = (_, _) async {
      f.calls.add('rewind');
      return StoppedTurnRewind.notCancelled;
    };
    var creates = 0;
    f.client.virtualCreateForTest = (_) async {
      creates++;
      return f.conversation();
    };
    final token = Object();
    f.reply = () async {
      f.chunk('H');
      await pumpEventQueue();
      f.client.cancelVirtualTurn(token);
      f.chunk('i', isFinal: true);
      await pumpEventQueue();
    };
    expect(await _virtualTurn(f.client, token).toList(), ['H', 'i']);
    expect(f.cancels, greaterThan(0));
    // The handle records the stopped exchange once its stream has drained.
    f.client.finishVirtualStoppedTurn(
      token,
      messageJson: '{"role":"user"}',
      partialReply: const {'role': 'assistant', 'content': 'Hi'},
    );
    await pumpEventQueue();
    expect(f.client.virtualConversationNeedsRebuildForTest, isTrue);

    f.reply = () async => f.chunk('Hi', isFinal: true);
    expect(await _virtualTurn(f.client, token).toList(), ['Hi']);
    expect(creates, 2, reason: 'rebuilt, not reused');
    expect(f.calls, isNot(contains('rewind')));
    expect(f.client.virtualConversationNeedsRebuildForTest, isFalse);
  });

  test('a benchmark read whose getters the library lacks is no record, '
      'never a throw', () async {
    final f = _Fake(benchmarkRecord: true);
    final conv = f.conversation(filters: false);
    expect(await f.client.sendForTest(conv, '{}').toList(), ['Hi']);
    final handle = LiteRtLmConversationHandle.forTest(
      f.client,
      conversation: conv,
    );
    expect(handle.getNativeBenchmark(), isNull);
    expect(handle.getSessionMetrics, returnsNormally);
    expect(f.calls.where((c) => c == 'benchmark'), hasLength(2));
  });

  group('a settle that fails', () {
    for (final (what, _Settle settle) in [
      ('DEADLINE_EXCEEDED', () async => (code: 4, message: 'too slow')),
      ('throws', () async => throw ArgumentError('no wait_until_done')),
    ]) {
      test('($what) warns, ends the turn, and rebuilds a native '
          'conversation at its next turn', () async {
        final f = _Fake();
        final conv = f.conversation();
        f.settle = settle;
        final live = LiteRtLmConversationHandle.forTest(
          f.client,
          conversation: conv,
        );
        final reopened = <String?>[];
        final handle = RecoveringConversationHandle(
          live,
          reopen: (json) async {
            reopened.add(json);
            return LiteRtLmConversationHandle.forTest(
              f.client,
              conversation: conv,
            );
          },
          toolCallsOf: nativeToolCalls,
        );
        late List<String> chunks;
        final printed = await _printsOf(() async {
          chunks = await handle.chatRawMessage('{"role":"user"}').toList();
        });
        expect(chunks, ['Hi']);
        expect(printed, [
          allOf(
            contains(
              '[litertlm_dart] WARNING: a completed reply did not settle',
            ),
            contains(what == 'throws' ? 'no wait_until_done' : 'too slow'),
          ),
        ]);
        f.settle = () async => (code: 0, message: null);
        await _printsOf(
          () => handle.chatRawMessage('{"role":"user"}').toList(),
        );
        expect(reopened, hasLength(1), reason: 'rebuilt before the 2nd turn');
        expect(reopened.single, contains('"role":"user"'));
      });
    }

    test('marks the shared virtual conversation for a rebuild', () async {
      final f = _Fake();
      f.settle = () async => (code: 4, message: null);
      var creates = 0;
      f.client.virtualCreateForTest = (_) async {
        creates++;
        return f.conversation();
      };
      final token = Object();
      final printed = await _printsOf(
        () => _virtualTurn(f.client, token).toList(),
      );
      expect(printed.single, contains('WARNING'));
      expect(f.client.virtualConversationNeedsRebuildForTest, isTrue);
      f.settle = () async => (code: 0, message: null);
      expect(await _virtualTurn(f.client, token).toList(), ['Hi']);
      expect(creates, 2, reason: 'rebuilt at the next turn, not reused');
      expect(f.client.virtualConversationNeedsRebuildForTest, isFalse);
    });

    test('with FAILED_PRECONDITION (the engine closing) says nothing and '
        'rebuilds nothing', () async {
      final f = _Fake();
      final conv = f.conversation();
      f.settle = () async =>
          (code: 9, message: 'execution manager not available');
      final handle = LiteRtLmConversationHandle.forTest(
        f.client,
        conversation: conv,
      );
      final printed = await _printsOf(
        () => f.client.sendForTest(conv, '{}').toList(),
      );
      expect(printed.where((p) => p.contains('WARNING')), isEmpty);
      expect(handle.takeNeedsRebuild(), isFalse);
    });
  });
}
