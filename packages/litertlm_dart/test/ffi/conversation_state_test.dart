// The calls that read a conversation's own state (Kotlin's and Swift's
// getTokenCount, renderMessageIntoString, renderPrefaceIntoString, clone),
// down to the C API through fake bindings, and through the recovering and
// virtual handles above it.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'dart:io';

import 'package:litertlm_dart/bindings.dart'
    show LiteRtLmBenchmarkInfo, LiteRtLmBindings, LiteRtLmConversation;
import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart' show Backend, Engine;
import 'package:test/test.dart';

/// A client with an engine and fake conversation calls: the token count is
/// the conversation's address, rendering echoes what it was given, a clone
/// is the address plus 0x100, waiting for the conversation returns
/// [waitStatus], and there is no benchmark record.
({LiteRtLmFfiClient client, List<String> calls}) _client({
  int Function() waitStatus = _ok,
}) {
  final calls = <String>[];
  final keep = <Pointer<Utf8>>[];
  final callables = <NativeCallable<Function>>[];
  final symbols = <String, Pointer<Void>>{};
  void add<T extends Function>(String name, NativeCallable<T> callable) {
    callables.add(callable);
    symbols[name] = callable.nativeFunction.cast();
  }

  Pointer<Char> text(String s) {
    final p = s.toNativeUtf8();
    keep.add(p);
    return p.cast();
  }

  add(
    'litert_lm_conversation_get_token_count',
    NativeCallable<
      UnsignedInt Function(Pointer<LiteRtLmConversation>, Pointer<Size>)
    >.isolateLocal((Pointer<LiteRtLmConversation> c, Pointer<Size> out) {
      calls.add('count(${c.address})');
      out.value = c.address;
      return 0;
    }, exceptionalReturn: 1),
  );
  add(
    'litert_lm_conversation_wait_until_done',
    NativeCallable<
      UnsignedInt Function(Pointer<LiteRtLmConversation>)
    >.isolateLocal((Pointer<LiteRtLmConversation> c) {
      calls.add('wait(${c.address})');
      return waitStatus();
    }, exceptionalReturn: 1),
  );
  add(
    'litert_lm_conversation_get_benchmark_info',
    NativeCallable<
      UnsignedInt Function(
        Pointer<LiteRtLmConversation>,
        Pointer<Pointer<LiteRtLmBenchmarkInfo>>,
      )
    >.isolateLocal((
      Pointer<LiteRtLmConversation> c,
      Pointer<Pointer<LiteRtLmBenchmarkInfo>> out,
    ) {
      calls.add('benchmark(${c.address})');
      out.value = nullptr;
      return 1;
    }, exceptionalReturn: 1),
  );
  add(
    'litert_lm_conversation_render_message_to_string',
    NativeCallable<
      UnsignedInt Function(
        Pointer<LiteRtLmConversation>,
        Pointer<Char>,
        Pointer<Pointer<Char>>,
      )
    >.isolateLocal((
      Pointer<LiteRtLmConversation> c,
      Pointer<Char> json,
      Pointer<Pointer<Char>> out,
    ) {
      final message = json.cast<Utf8>().toDartString();
      calls.add('render(${c.address}, $message)');
      out.value = text('<turn>$message');
      return 0;
    }, exceptionalReturn: 1),
  );
  add(
    'litert_lm_conversation_render_preface_to_string',
    NativeCallable<
      UnsignedInt Function(
        Pointer<LiteRtLmConversation>,
        Pointer<Pointer<Char>>,
      )
    >.isolateLocal((
      Pointer<LiteRtLmConversation> c,
      Pointer<Pointer<Char>> out,
    ) {
      calls.add('preface(${c.address})');
      out.value = text('<preface>');
      return 0;
    }, exceptionalReturn: 1),
  );
  add(
    'litert_lm_conversation_clone',
    NativeCallable<
      UnsignedInt Function(
        Pointer<LiteRtLmConversation>,
        Pointer<Pointer<LiteRtLmConversation>>,
      )
    >.isolateLocal((
      Pointer<LiteRtLmConversation> c,
      Pointer<Pointer<LiteRtLmConversation>> out,
    ) {
      calls.add('clone(${c.address})');
      out.value = Pointer.fromAddress(c.address + 0x100);
      return 0;
    }, exceptionalReturn: 1),
  );
  add(
    'litert_lm_conversation_delete',
    NativeCallable<Void Function(Pointer<LiteRtLmConversation>)>.isolateLocal(
      (Pointer<LiteRtLmConversation> c) => calls.add('delete(${c.address})'),
    ),
  );
  add(
    'litert_lm_clear_last_error',
    NativeCallable<Void Function()>.isolateLocal(() {}),
  );
  add(
    'litert_lm_get_last_error_message',
    NativeCallable<Pointer<Char> Function()>.isolateLocal(() => nullptr),
  );
  addTearDown(() {
    for (final c in callables) {
      c.close();
    }
    keep.forEach(malloc.free);
  });
  final client = LiteRtLmFfiClient()
    ..streamForTest(freeString: (_) {}, destroyProxy: (_) {})
    ..bindingsForTest = LiteRtLmBindings.fromLookup(
      <T extends NativeType>(String name) => symbols[name]!.cast<T>(),
    );
  return (client: client, calls: calls);
}

int _ok() => 0;

/// A live conversation whose state calls answer at once, and whose turn the
/// test ends.
class _Live implements ConversationHandle, ConversationStateAccess {
  _Live(this.id);

  final int id;
  final turnEnd = Completer<void>();
  final clones = <_Live>[];

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) async* {
    await turnEnd.future;
    yield '{"role":"assistant","content":[{"type":"text","text":"ok"}]}';
  }

  @override
  Future<int> kvTokenCount() async => id;

  @override
  Future<String> renderMessage(String messageJson) async => 'r$id';

  @override
  Future<String> renderPreface() async => 'p$id';

  @override
  Future<ConversationHandle> cloneHandle() async {
    final clone = _Live(id + 1);
    clones.add(clone);
    return clone;
  }

  @override
  NativeLastTurnEnd? get lastTurnEnd => NativeLastTurnEnd.completed;

  @override
  int? get lastTurnCode => 0;

  @override
  void cancelGeneration() {}

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A live conversation that records its close.
class _Closable extends _Live {
  _Closable(super.id);

  bool closed = false;

  @override
  Future<void> close() async => closed = true;
}

void main() {
  test('a native conversation counts, renders and clones through the C '
      'API; the clone is a conversation of the client', () async {
    final (:client, :calls) = _client();
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x7000);
    client.registerLiveForTest(conv);
    final handle = LiteRtLmConversationHandle.forTest(
      client,
      conversation: conv,
    );
    expect(await handle.kvTokenCount(), 0x7000);
    expect(await handle.renderPreface(), '<preface>');
    expect(
      await handle.renderMessage('{"role":"user"}'),
      '<turn>{"role":"user"}',
    );
    final clone = await handle.cloneHandle();
    expect(await clone.kvTokenCount(), 0x7100);
    expect(calls, [
      'count(${0x7000})',
      'preface(${0x7000})',
      'render(${0x7000}, {"role":"user"})',
      'clone(${0x7000})',
      'count(${0x7100})',
    ]);
    // A conversation the client no longer holds is refused before native.
    client.deleteConversationForTest(conv);
    expect(handle.kvTokenCount(), throwsStateError);
  });

  // A completed turn ends settled (turn_end_settle_test.dart): no read
  // waits, before a turn, during one or after it, and none throws because a
  // wait would fail (B155, B158).
  test('the count and the benchmark record never wait, nor fail for a '
      'wait', () async {
    final (:client, :calls) = _client(waitStatus: () => 4);
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0x7000);
    client.registerLiveForTest(conv, filtersChannelContent: true);
    final handle = LiteRtLmConversationHandle.forTest(
      client,
      conversation: conv,
    );
    expect(await handle.kvTokenCount(), 0x7000);
    expect(handle.getNativeBenchmark(), isNull);
    expect(handle.getSessionMetrics().inputTokens, 0);
    final turn = client.newTurnForTest(conv);
    expect(handle.getNativeBenchmark(), isNull);
    turn.finished();
    expect(handle.getNativeBenchmark(), isNull);
    expect(calls, [
      'count(${0x7000})',
      'benchmark(${0x7000})',
      'benchmark(${0x7000})',
      'benchmark(${0x7000})',
      'benchmark(${0x7000})',
    ]);

    // A conversation no longer live is not read at all.
    calls.clear();
    client.deleteConversationForTest(conv);
    expect(handle.getNativeBenchmark(), isNull);
    expect(handle.getSessionMetrics().inputTokens, 0);
    expect(calls, ['delete(${0x7000})']);
  });

  final gemma = Platform.environment['GEMMA4_E2B_LITERTLM'];
  test(
    'the prefill room is read without a wait',
    skip: gemma == null || !File(gemma).existsSync()
        ? 'GEMMA4_E2B_LITERTLM (its prefill signatures; no engine)'
        : null,
    () async {
      final (:client, :calls) = _client();
      client.loadedModelForTest(backend: 'cpu', modelPath: gemma);
      final conv = Pointer<LiteRtLmConversation>.fromAddress(0x7000);
      client.registerLiveForTest(conv);
      final handle = LiteRtLmConversationHandle.forTest(
        client,
        conversation: conv,
      );
      // No window: neither the record nor a maxTokens gives one.
      expect(await handle.hasPrefillRoom(), isNull);
      expect(calls, ['count(${0x7000})', 'benchmark(${0x7000})']);
    },
  );

  test('a recovering handle reads its state after the turn in flight, and '
      'its clone records the same history over the native clone', () async {
    final live = _Live(1);
    final handle = RecoveringConversationHandle(
      live,
      reopen: (_) async => _Live(99),
      toolCallsOf: nativeToolCalls,
    );
    final turn = handle.chatRawMessage('{"role":"user","content":[]}').toList();
    // The turn has taken the conversation.
    await pumpEventQueue();
    var counted = false;
    final count = handle.kvTokenCount().then((n) {
      counted = true;
      return n;
    });
    await pumpEventQueue();
    expect(counted, isFalse, reason: 'the turn has not ended');
    live.turnEnd.complete();
    await turn;
    expect(await count, 1);
    expect(await handle.renderPreface(), 'p1');
    final clone = await handle.cloneHandle();
    expect(clone, isA<RecoveringConversationHandle>());
    expect(await (clone as ConversationStateAccess).kvTokenCount(), 2);
    expect(live.clones, hasLength(1));
  });

  // A model with linear attention state: after LiteRT-LM's native clone the
  // second of the pair to send answered from the state the first one's turn
  // left (Qwen3.5, LFM2.5; test/api/clone_native_test.dart).
  test('a recovering handle that clones by replay opens a new conversation '
      'with its history, never the native clone', () async {
    final live = _Live(1);
    final reopened = <String?>[];
    final handle = RecoveringConversationHandle(
      live,
      reopen: (json) async {
        reopened.add(json);
        return _Live(50 + reopened.length);
      },
      toolCallsOf: nativeToolCalls,
      noRewindReason: 'linear attention state',
      cloneByReplay: true,
    );
    live.turnEnd.complete();
    await handle
        .chatRawMessage(
          '{"role":"user","content":[{"type":"text","text":"hi"}]}',
        )
        .toList();
    final clone = await handle.cloneHandle();
    expect(live.clones, isEmpty, reason: 'no native clone');
    expect(reopened, hasLength(1));
    final replayed = jsonDecode(reopened.single!) as List<Object?>;
    expect(replayed, hasLength(2), reason: 'the user turn and the reply');
    expect(jsonEncode(replayed[0]), contains('"hi"'));
    expect(jsonEncode(replayed[1]), contains('"ok"'));
    expect(clone, isA<RecoveringConversationHandle>());
    expect(await (clone as ConversationStateAccess).kvTokenCount(), 51);
    // The source keeps its own conversation, and so does a clone of the
    // clone.
    expect(await handle.kvTokenCount(), 1);
    final second = await (clone as ConversationStateAccess).cloneHandle();
    expect(reopened, hasLength(2));
    expect(await (second as ConversationStateAccess).kvTokenCount(), 52);
  });

  test('a clone by replay is a conversation that has sent nothing: with a '
      'fresh conversation each turn its first turn runs on it', () async {
    final live = _Live(1)..turnEnd.complete();
    var reopens = 0;
    final handle = RecoveringConversationHandle(
      live,
      reopen: (_) async {
        reopens++;
        return _Live(50 + reopens)..turnEnd.complete();
      },
      toolCallsOf: nativeToolCalls,
      cloneByReplay: true,
      freshConversationEachTurn: true,
    );
    await handle.chatRawMessage('{"role":"user","content":[]}').toList();
    final clone = await handle.cloneHandle() as RecoveringConversationHandle;
    expect(reopens, 1);
    await clone.chatRawMessage('{"role":"user","content":[]}').toList();
    expect(reopens, 1, reason: 'the clone itself takes the first turn');
    await clone.chatRawMessage('{"role":"user","content":[]}').toList();
    expect(reopens, 2, reason: 'its second turn is fresh');
  });

  test('a clone by replay whose source closes during the reopen is closed '
      'and refused', () async {
    final live = _Live(1)..turnEnd.complete();
    final reopening = Completer<void>();
    final opened = _Closable(7);
    final handle = RecoveringConversationHandle(
      live,
      reopen: (_) async {
        await reopening.future;
        return opened;
      },
      toolCallsOf: nativeToolCalls,
      cloneByReplay: true,
    );
    final clone = handle.cloneHandle();
    await pumpEventQueue();
    await handle.close();
    reopening.complete();
    await expectLater(clone, throwsStateError);
    expect(opened.closed, isTrue, reason: 'the new conversation is freed');
  });

  test(
    'a clone by replay whose reopen fails leaves the source as it was',
    () async {
      final live = _Live(1)..turnEnd.complete();
      final handle = RecoveringConversationHandle(
        live,
        reopen: (_) async => throw StateError('no room'),
        toolCallsOf: nativeToolCalls,
        cloneByReplay: true,
      );
      await handle.chatRawMessage('{"role":"user","content":[]}').toList();
      await expectLater(handle.cloneHandle(), throwsStateError);
      expect(await handle.kvTokenCount(), 1);
      expect(
        await handle.chatRawMessage('{"role":"user","content":[]}').toList(),
        isNotEmpty,
      );
    },
  );

  test('an engine clones by replay unless its model is known to keep no '
      'linear attention state', () {
    Engine engine(bool? state, {Backend backend = const Backend.cpu()}) =>
        engineForTest(
          LiteRtLmFfiClient(),
          linearAttentionState: state,
          backend: backend,
        );
    expect(engineCloneByReplay(engine(true)), isTrue);
    expect(engineCloneByReplay(engine(null)), isTrue, reason: 'unread');
    expect(engineCloneByReplay(engine(false)), isFalse);
    // The NPU rebuilds instead of rewinding, but keeps the native clone.
    final npu = engine(false, backend: const Backend.npu());
    expect(engineNoRewindReason(npu), isNotNull);
    expect(engineCloneByReplay(npu), isFalse);
  });

  test('a virtual session clones as a new session with its history, and '
      'has no state of its own to count or render', () async {
    final history = [
      {'role': 'user', 'content': 'hi'},
      {'role': 'assistant', 'content': 'hello'},
    ];
    final handle = VirtualConversationHandle(
      client: LiteRtLmFfiClient(),
      systemMessage: 'be brief',
      toolsJson: null,
      sampling: const Sampler(temperature: 1, topK: 1, topP: 1, randomSeed: 0),
      samplingExplicit: false,
      multimodalOrder: MediaOrder.imagesAudioText,
      filterChannelContent: true,
      toolCallsOf: nativeToolCalls,
      extras: const ConversationExtras(chatTemplate: 't'),
      initialHistory: history,
    );
    final clone = await handle.cloneHandle() as VirtualConversationHandle;
    expect(virtualConversationHistoryForTest(clone), history);
    expect(clone.systemMessage, 'be brief');
    expect(clone.extras.chatTemplate, 't');
    expect(
      identical(
        virtualConversationTokenForTest(clone),
        virtualConversationTokenForTest(handle),
      ),
      isFalse,
    );
    expect(handle.kvTokenCount(), throwsUnsupportedError);
    expect(handle.renderPreface(), throwsUnsupportedError);
  });

  // #379: a late cancel of a deleted conversation must find it dead and
  // no-op instead of reaching the freed native conversation.
  test('a deleted conversation leaves the live registry', () {
    final client = LiteRtLmFfiClient();
    final conv = Pointer<LiteRtLmConversation>.fromAddress(0xC0FFEE);
    client.registerLiveForTest(conv);
    expect(client.isConversationLiveForTest(conv), isTrue);
    client.deleteConversationForTest(conv);
    expect(client.isConversationLiveForTest(conv), isFalse);
  });
}
