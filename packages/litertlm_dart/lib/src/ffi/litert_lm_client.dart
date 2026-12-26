import 'dart:async';

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show immutable, internal, visibleForTesting;
import 'package:mutex/mutex.dart';

import '../bundle/litertlm_bundle_info.dart' show LiteRtLmBundleException;
import '../bundle/litertlm_bundle_reader.dart'
    show
        liteRtLmPrefillFits,
        readLiteRtLmHasLinearAttentionState,
        readLiteRtLmPrefillSignatureLengths;
import 'litert_default_scope.dart';
import 'channel_content_filter.dart';
import 'litert_lm_bindings.dart';
import 'litert_lm_library.dart';
import 'litert_lm_runtime_check.dart';
import 'litert_lm_status.dart';
import 'native_asset_dir.dart';
import 'macos_load_error.dart';
import 'native_turns.dart';
import 'stream_start_failure.dart';
import '../runtime/build_mode.dart';
import '../runtime/conversation_handle.dart';
import '../runtime/errors.dart';
import '../runtime/gemma4_chat_template.dart';
import '../runtime/gpu_artisan.dart' show noteGpuArtisanLimitsOnce;
import '../runtime/preserve_thinking.dart' show conversationCreateContext;
import '../runtime/response_text.dart';
import '../runtime/runtime_log.dart';
import '../runtime/types.dart';
import 'engine_create_failure.dart';
import 'npu_vendor_host.dart';
import 'option_scoring_ffi.dart';
import '../bundle/litertlm_bundle_activation.dart' show GpuActivationReason;
import '../bundle/litertlm_bundle_sampler.dart';
import 'intel_weight_banks.dart';
import 'sigprof_mask.dart';
import 'stderr_redirect.dart';
import 'windows_std_handles.dart';
import 'thinking_context.dart';
import 'send_options.dart';
import 'session_ffi.dart';
import '../api/backend.dart' show SpeculativeDecodingConfig;
import '../runtime/load_errors.dart';
import '../runtime/litert_lm_log_level.dart';

export '../runtime/conversation_handle.dart';
export '../runtime/load_errors.dart'
    show LiteRtLmEngineCreateException, NpuDispatchUnavailableException;

const _llGuidanceConstraintFailure = 'Failed to create LLGuidance constraint';

/// The one native send failure that means the schema, rather than inference,
/// was refused. CreateConstraint runs only when this send carries a schema;
/// every other INTERNAL remains the native inference failure it is.
@visibleForTesting
ConstraintUnsupportedException? liteRtLmConstraintFailure(
  String? jsonSchema,
  String? nativeError,
) =>
    jsonSchema != null &&
        nativeError != null &&
        (nativeError.startsWith(_llGuidanceConstraintFailure) ||
            nativeError.startsWith('INTERNAL: $_llGuidanceConstraintFailure'))
    ? ConstraintUnsupportedException(
        'LiteRT-LM LLGuidance rejected this JSON schema: $nativeError',
      )
    : null;

const _virtualStoppedExchangeTimeout = Duration(seconds: 5);
const _nativeCancelEndTimeout = Duration(seconds: 5);

/// `kLiteRtLmStatusFailedPrecondition`: what
/// `litert_lm_conversation_wait_until_done` returns once the engine's
/// execution manager is gone (the engine closing).
const _liteRtLmStatusFailedPrecondition = 9;

/// LiteRT-LM's thread-local last error, read on the calling thread.
extension LiteRtLmLastErrorRead on LiteRtLmBindings {
  String? lastError() => lastErrorFrom(litert_lm_get_last_error_message);
}

/// The per-turn `extra_context` JSON that sets thinking for this turn; see
/// [thinkingContext].
String thinkingExtraContext(bool enableThinking) =>
    jsonEncode(thinkingContext(enableThinking));

/// Gives one send's [optionalArgs] a thinking token budget of [budget] when
/// the send [thinking]s and a budget is set; otherwise touches nothing, so a
/// send without a budget reaches LiteRT-LM exactly as before.
///
/// LiteRT-LM applies the budget at decode time to the conversation's first
/// channel (`thought` on the Gemma 4 bundles); a bundle without that channel
/// ignores it. The args keep a copy of the config, which is deleted here.
@visibleForTesting
void applyThinkingTokenBudget(
  LiteRtLmBindings b,
  Pointer<LiteRtLmConversationOptionalArgs> optionalArgs, {
  required bool thinking,
  required int? budget,
}) {
  if (!thinking || budget == null) return;
  // A failure here throws before any generation starts.
  final config = createLiteRtLm(
    'litert_lm_thinking_config_create',
    b.litert_lm_thinking_config_create,
    b.lastError,
  );
  try {
    checkLiteRtLmSetter(
      'litert_lm_thinking_config_set_enable_thinking',
      b.litert_lm_thinking_config_set_enable_thinking(config, true),
      b.lastError,
    );
    checkLiteRtLmSetter(
      'litert_lm_thinking_config_set_thinking_token_budget',
      b.litert_lm_thinking_config_set_thinking_token_budget(config, budget),
      b.lastError,
    );
    checkLiteRtLmSetter(
      'litert_lm_conversation_optional_args_set_thinking_config',
      b.litert_lm_conversation_optional_args_set_thinking_config(
        optionalArgs,
        config,
      ),
      b.lastError,
    );
  } finally {
    b.litert_lm_thinking_config_delete(config);
  }
}

/// The warning for a thinking [budget] that caps nothing on the bundle at
/// [modelPath], or null. LiteRT-LM caps the first channel a bundle declares;
/// when [read] found none, a turn with thinking on can still think until
/// `maxOutputTokens`. Null with no budget, and when the read failed: that read
/// prints its own warning.
@visibleForTesting
String? thinkingBudgetChannelWarning(
  int? budget,
  BundleSamplerRead read,
  String modelPath,
) {
  if (budget == null || read.declaresChannel != false) return null;
  return '[litertlm_dart] WARNING: '
      'LiteRtLmEngine(thinkingTokenBudget: $budget) caps nothing on '
      '${modelPath.split(RegExp(r'[/\\]')).last}: the file declares no '
      'output channel (LlmMetadata.channels), so a turn with thinking on can '
      'still think until maxOutputTokens.';
}

/// Whether this device exposes Qualcomm's KGSL GPU node.
bool _deviceHasAdrenoGpu() => File('/dev/kgsl-3d0').existsSync();

/// The `hint_kernel_batch_size` a load on [backend] hands LiteRT-LM, or null
/// to leave the engine's own default.
///
/// #364 measured that Adreno needs a flush every two operations to keep the
/// Flutter compositor responsive. #763 measured that applying the same hint
/// to Mali slows decoding substantially without improving its already-smooth
/// UI, so the hint is restricted to Android devices exposing Qualcomm's KGSL
/// node. Other platforms and backends leave the native default untouched.
@visibleForTesting
int? kernelBatchSizeFor(
  String backend, {
  required bool isAndroid,
  bool Function() isAdreno = _deviceHasAdrenoGpu,
}) {
  if (!isAndroid || backend != 'gpu') return null;
  if (isAdreno()) {
    runtimeLog(
      '[LiteRtLmFfi] Android GPU (Adreno): hint_kernel_batch_size=2 '
      '(#364 smooth UI)',
    );
    return 2;
  }
  runtimeLog(
    '[LiteRtLmFfi] Android GPU (not Adreno: no /dev/kgsl-3d0): '
    "hint_kernel_batch_size not set, the engine's default (#763)",
  );
  return null;
}

/// Whether a conversation keeps the last message it sent once that send has
/// ended as [how], with native's turn-end record [end]: after a cancelled
/// send, the one a rewind puts back, and after one native ended context_full
/// (section 23), which L3 rewinds to before (core 2.6.0 design §6.4b).
@visibleForTesting
bool keepLastSendAfter(NativeTurnEnd how, NativeLastTurnEnd? end) =>
    how == NativeTurnEnd.cancelled || end == NativeLastTurnEnd.contextFull;

/// The turn end to expose when `send_message_stream` itself returned an
/// error. Preserve native's record: LiteRT-LM 0.19 can append a message to its
/// history before media conversion fails, so a `failed` start must rebuild the
/// conversation even though no stream task was started. A failure with no
/// record is a refusal before native accepted a turn.
@visibleForTesting
NativeLastTurnEnd streamStartFailureTurnEnd(NativeLastTurnEnd? recorded) =>
    recorded ?? NativeLastTurnEnd.refused;

/// The absl status code `RESOURCE_EXHAUSTED`.
const absResourceExhausted = 8;

/// What an NPU engine says, once, when the context window its executor runs
/// with ([window], read after the first turn) is not the `maxTokens` it was
/// [asked] for; null when they agree. An NPU bundle has one compiled KV cache,
/// and LiteRT-LM lowers `max_num_tokens` to the bundle's metadata (or, without
/// it, to the cache). When the metadata is above the cache (upstream #4184)
/// the window read here is the metadata's, and a context past the cache fails
/// natively; this note cannot see that case.
@visibleForTesting
String? npuContextWindowNote({required int asked, required int window}) =>
    window == asked
    ? null
    : '[litertlm_dart] this NPU bundle runs with a context window '
          'of $window tokens, not the maxTokens $asked asked for: it is '
          'compiled for one KV cache size. Shown once per engine.';

/// The prompt a turn prefilled, by LiteRT-LM's benchmark record of its
/// conversation ([turns]): every prefill turn summed. Fresh conversations
/// (the MediaTek NPU) hold one turn only, so this is that turn's prompt. Null
/// when native gave no record or a record with no prefill turn.
@visibleForTesting
int? freshConversationPromptTokens(NativeBenchmark? turns) {
  if (turns == null || turns.prefill.isEmpty) return null;
  return turns.prefill.fold<int>(0, (sum, t) => sum + t.tokens);
}

/// What an engine on the MediaTek NPU says after a turn whose benchmark
/// record is [turns], its bundle prefilling [chunk] tokens at a time
/// ([assumed]: the default, the bundle names none): on MediaTek every
/// prefill chunk after the first attends to its KV history wrongly
/// (LiteRT-LM #4256, measured on MT6989 Gemma 3 1B), and each turn replays
/// the whole conversation in a fresh one. Null for a prompt of at most
/// [chunk] tokens; a note that the length is unreadable when native gave no
/// record, or a [completed] turn's record holds no prefill turn. A turn
/// cancelled or failed before its prefill was recorded is skipped (null), so
/// it does not end the checks of the turns after it. MediaTek only: no other
/// NPU runs turns in fresh conversations.
@visibleForTesting
String? freshConversationTurnNote(
  NativeBenchmark? turns, {
  required int chunk,
  required bool assumed,
  required bool completed,
}) {
  if (turns != null && turns.prefill.isEmpty && !completed) return null;
  final tokens = freshConversationPromptTokens(turns);
  final size = assumed
      ? '$chunk tokens at a time (assumed: the bundle names no prefill '
            'signature)'
      : '$chunk tokens at a time';
  if (tokens == null) {
    return '[litertlm_dart] WARNING: the prompt length of a turn on the '
        'MediaTek NPU could not be read (no benchmark record of its '
        'prefill), so no turn is checked. This NPU prefills $size, and a '
        'prompt longer than $chunk tokens may be answered wrongly '
        '(LiteRT-LM #4256). Shown once per engine.';
  }
  if (tokens <= chunk) return null;
  return '[litertlm_dart] WARNING: a prompt of $tokens tokens ran on the '
      'MediaTek NPU, which prefills $size: answers to prompts longer than '
      '$chunk tokens on this NPU may ignore the question (LiteRT-LM #4256; '
      'every turn replays the whole conversation). Keep the context shorter, '
      'or use a generic (non-NPU) build of the model on the CPU or the GPU. '
      'Shown once per engine.';
}

/// What an engine on the MediaTek NPU says when its bundle's prefill chunk
/// could not be read ([why]), so the turn warning assumes [chunk].
@visibleForTesting
String freshConversationChunkAssumedNote(int chunk, String why) =>
    '[litertlm_dart] WARNING: the prefill chunk of this MediaTek NPU bundle '
    'could not be read ($why), so $chunk tokens is assumed: a turn whose '
    'prompt is longer than one chunk may be answered wrongly (LiteRT-LM '
    '#4256), and the warning for it rests on that assumption.';

/// The StreamProxy entries the client binds; a StreamProxy without one of
/// them is refused by name. Kept equal to the release gate's
/// `STREAM_PROXY_SYMBOLS` minus `stream_proxy_free_string` (a test compares).
const streamProxyV1Entries = [
  'stream_proxy_create_v1',
  'stream_proxy_destroy_v1',
  'stream_proxy_create_v2',
  'stream_proxy_destroy_v2',
  'stream_proxy_model_sync_bridge_create',
  'stream_proxy_model_sync_bridge_complete',
  'stream_proxy_model_sync_bridge_destroy',
];

/// Frees the proxy of a send `litert_lm_conversation_send_message_stream`
/// refused ([sendStatus] not OK): LiteRT-LM never calls it back, so the
/// shim's final chunk, which frees it otherwise, never comes. An accepted
/// send's proxy is left alone.
@visibleForTesting
void releaseRefusedStreamProxy(
  int sendStatus,
  Pointer<Void> proxy,
  void Function(Pointer<Void> proxy) destroy,
) {
  if (sendStatus != liteRtLmStatusOk && proxy != nullptr) destroy(proxy);
}

/// What the Windows client loads into the process, in order, before it opens
/// LiteRtLm.dll: every one a file of the Windows native archive.
@visibleForTesting
const windowsPreloadLibraries = [
  'LiteRt.dll',
  'libLiteRtWebGpuAccelerator.dll',
  'LiteRtLm.dll',
];

/// What the Linux client loads with RTLD_GLOBAL, in order, before it opens
/// libLiteRtLm.so, in a Flutter app and in a plain Dart program alike.
@visibleForTesting
const linuxGlobalLibraries = [
  'libLiteRt.so',
  'libLiteRtWebGpuAccelerator.so',
  'libLiteRtLm.so',
];

/// Callback typedef with Uint8 for bool (C _Bool = 1 byte)
typedef StreamCallbackNative =
    Void Function(
      Pointer<Void> callbackData,
      Pointer<Char> chunk,
      Uint8 isFinal,
      Pointer<Char> errorMsg,
    );

/// stream_proxy_create_v1: creates a proxy that strdup's strings before
/// forwarding to the Dart callback (prevents use-after-free), reading each
/// chunk through the three C API 1.0 stream-chunk accessors (status +
/// out-parameter) the caller resolved on the libLiteRtLm it drives. An
/// accessor that fails ends the stream with an error chunk naming it. Returns
/// null, with the out-param null, when one is missing.
typedef _ProxyCreateNative =
    Pointer<Void> Function(
      Pointer<NativeFunction<StreamCallbackNative>> dartCallback,
      Pointer<Void> dartData,
      Pointer<Void> getText,
      Pointer<Void> getError,
      Pointer<Void> isFinal,
      Pointer<Pointer<NativeFunction<StreamCallbackNative>>> outProxyFn,
    );
typedef _ProxyCreateDart = _ProxyCreateNative;

/// Callback typedef with Uint8 for bool (C _Bool = 1 byte), C API 1.2.0
/// variant carrying optional final-chunk `finish_reason` and
/// `executor_stats_json`.
typedef StreamCallbackV2Native =
    Void Function(
      Pointer<Void> callbackData,
      Pointer<Char> chunk,
      Uint8 isFinal,
      Pointer<Char> errorMsg,
      Pointer<Char> finishReason,
      Pointer<Char> executorStatsJson,
    );

typedef _ProxyCreateV2Native =
    Pointer<Void> Function(
      Pointer<NativeFunction<StreamCallbackV2Native>> dartCallback,
      Pointer<Void> dartData,
      Pointer<Void> getText,
      Pointer<Void> getError,
      Pointer<Void> isFinal,
      Pointer<Void> getFinishReason,
      Pointer<Void> getExecutorStatsJson,
      Pointer<Pointer<NativeFunction<StreamCallbackNative>>> outProxyFn,
    );
typedef _ProxyCreateV2Dart = _ProxyCreateV2Native;

/// Free a strdup'd string from the proxy callback.
typedef _ProxyFreeStringNative = Void Function(Pointer<Char> str);
typedef _ProxyFreeStringDart = void Function(Pointer<Char> str);

/// Decode a NUL-terminated native string without throwing on malformed bytes.
///
/// `Utf8Pointer.toDartString` throws [FormatException] the moment the buffer
/// isn't valid UTF-8, which is the worst possible behaviour on the error path:
/// a native failure then surfaces as a complaint about character encoding, and
/// the actual message — the only thing that would explain the failure — is
/// lost. That misdirection cost real debugging time when LiteRT-LM v0.15.0
/// changed the stream-callback ABI and this path started receiving register
/// garbage. Decoding leniently keeps whatever the native layer did send
/// readable, with U+FFFD standing in for the unreadable bytes.
///
/// [maxBytes] bounds an error message only (a broken one might lack its NUL).
/// Generated text and a `send_message` reply are read to their NUL: a cap
/// there would cut a long reply silently.
@visibleForTesting
String decodeNativeString(Pointer<Char> ptr, {int? maxBytes}) {
  final bytes = ptr.cast<Uint8>();
  var length = 0;
  while ((maxBytes == null || length < maxBytes) && bytes[length] != 0) {
    length++;
  }
  return utf8.decode(bytes.asTypedList(length), allowMalformed: true);
}

/// The bound [decodeNativeString] puts on an error message.
const _maxErrorBytes = 64 * 1024;

/// What `litert_lm_conversation_rewind_cancelled_turn` returning [code], with
/// the last send having ended as [lastTurnEnd] (a `LiteRtLmTurnEnd`; -1 when
/// native wrote none), means: 0 with that send cancelled is a rewind, 0 with it
/// completed (or none sent) an untouched conversation. Anything else — any
/// non-zero code, or 0 with an end that native never pairs with it, as a
/// library built before the contract would give — is a conversation to
/// rebuild.
@visibleForTesting
StoppedTurnRewind stoppedTurnRewindOutcome(
  int code,
  int lastTurnEnd,
  String? message,
) {
  final end = NativeLastTurnEnd.fromCode(lastTurnEnd);
  if (code == 0) {
    switch (end) {
      case NativeLastTurnEnd.cancelled:
      // §23: the input never reached the history; the rewind undid the
      // failed prefill and the conversation answers again.
      case NativeLastTurnEnd.contextFull:
        return StoppedTurnRewind.rewound;
      case NativeLastTurnEnd.none:
      case NativeLastTurnEnd.completed:
      case NativeLastTurnEnd.outputLimit:
      case NativeLastTurnEnd.contextLimit:
        return StoppedTurnRewind.notCancelled;
      case NativeLastTurnEnd.failed:
      case NativeLastTurnEnd.running:
      // A rewind reports the last send that started, never a refusal.
      case NativeLastTurnEnd.refused:
      case null:
        throw StoppedTurnRewindException(
          0,
          'native reported success with last turn end $lastTurnEnd',
          lastTurnEnd: end,
        );
    }
  }
  throw StoppedTurnRewindException(
    code,
    message,
    lastTurnEnd: end ?? NativeLastTurnEnd.running,
  );
}

/// One conversation owned by a [LiteRtLmFfiClient]. Each call to
/// [LiteRtLmFfiClient.createConversationHandle] returns a fresh handle:
/// the engine pointer is shared across handles, the conversation pointer
/// is private to this handle. The handle owns that pointer's lifetime and
/// routes every per-conversation native call through the client's private
/// `_…On(conv, …)` methods.
///
/// Several handles can be live on one engine (LiteRT-LM 0.19 lifts
/// upstream #966; on the NPU with every KV buffer saved at a switch: our
/// §22 on 0.19, upstream 9738e180 since v0.20.0), and native generation is
/// serialized by the client's lock. Where several live conversations were
/// not verified, `openSession` sessions use the virtual-session multiplexer
/// instead, which rebuilds one shared conversation seeded with the active
/// session's history.
///
/// Lifetime contract: the caller must call [close] when done. The owning
/// client closes any remaining handles on [LiteRtLmFfiClient.shutdown].
class LiteRtLmConversationHandle
    implements ConversationHandle, ConversationStateAccess {
  LiteRtLmConversationHandle._(
    this._client,
    this._conversation,
    this._multimodalOrder,
    this._constraint, [
    this._releaseOnClose = true,
  ]);

  /// A handle with no native conversation (already closed), for a test
  /// client's `createConversationHandle`.
  @visibleForTesting
  LiteRtLmConversationHandle.forTest(
    LiteRtLmFfiClient client, {
    Pointer<LiteRtLmConversation>? conversation,
    String? jsonSchema,
  }) : this._(
         client,
         conversation,
         MediaOrder.imagesAudioText,
         jsonSchema == null ? null : Constraint.jsonSchema(jsonSchema),
         false,
       );

  final LiteRtLmFfiClient _client;
  Pointer<LiteRtLmConversation>? _conversation;

  /// Where [chat] and [chatRaw] put a message's media around its text.
  final MediaOrder _multimodalOrder;
  final Constraint? _constraint;
  final bool _releaseOnClose;

  bool get isClosed => _conversation == null;

  /// Token count from the model's own tokenizer, or null when unavailable.
  /// Engine-level, so it works on a closed conversation too.
  @override
  Future<int?> tokenCount(String text) => _client.tokenCount(text);

  void _assertOpen() {
    if (_conversation == null) {
      throw StateError('Conversation handle is closed');
    }
  }

  /// The last message sent on this conversation with its `extra_context` and
  /// visual token budget, as handed to native, so [rewindStoppedTurn] can put
  /// a stopped turn back. It can hold megabytes of base64 media, so it is
  /// kept only while it may be needed: dropped when native ends the send by itself, and by a rewind.
  /// Null after a send that ended by itself, which needs no rewind; kept after
  /// a context_full one.
  ({String messageJson, String? extraContext, int? visualTokenBudget})?
  _lastSend;

  Stream<String> _send(
    String messageJson,
    String? extraContext, {
    required bool thinking,
    SendOptions options = SendOptions.none,
  }) {
    final record = (
      messageJson: messageJson,
      extraContext: extraContext,
      visualTokenBudget: options.visualTokenBudget,
    );
    _lastSend = _client._hasTurnRewind ? record : null;
    return _client._sendMessageStreamRawOn(
      _conversation!,
      messageJson,
      extraContext: extraContext,
      thinking: thinking,
      constraint: _constraint,
      options: options,
      onEnded: (how) {
        // Kept only after a cancelled send, the one a rewind puts back, and
        // after one native ended context_full (section 23): its input never
        // reached the history, and L3 rewinds to before it (core 2.6.0 design
        // §6.4b). This change keeps it; it does not recover yet.
        if (!keepLastSendAfter(how, lastTurnEnd) &&
            identical(_lastSend, record)) {
          _lastSend = null;
        }
      },
    );
  }

  @override
  Stream<String> chat(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) => chatRaw(
    text,
    imageBytes: imageBytes,
    audioBytes: audioBytes,
    enableThinking: enableThinking,
  ).map(LiteRtLmFfiClient.extractTextFromResponse);

  /// Same as [chat] but yields raw SDK JSON chunks, so a caller can read the
  /// structured `tool_calls` field.
  @override
  Stream<String> chatRaw(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) {
    _assertOpen();
    return _send(
      LiteRtLmFfiClient.buildMessageJson(
        text,
        imagesBytes: imageBytes,
        audioBytes: audioBytes,
        order: _multimodalOrder,
      ),
      thinkingExtraContext(enableThinking),
      thinking: enableThinking,
    );
  }

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) {
    _assertOpen();
    return _send(
      messageJson,
      sendExtraContext(enableThinking, options.extraContext),
      thinking: enableThinking,
      options: options,
    );
  }

  Future<String> sendMessage(String messageJson, {String? extraContext}) {
    _assertOpen();
    // Synchronous: it cannot be stopped half-way, so there is nothing to
    // rewind after it.
    _lastSend = null;
    return _client._sendMessageOn(
      _conversation!,
      messageJson,
      extraContext: extraContext,
    );
  }

  Stream<String> sendMessageStreamRaw(
    String messageJson, {
    String? extraContext,
  }) {
    _assertOpen();
    // The caller writes its own extra_context, so no budget goes with it.
    return _send(messageJson, extraContext, thinking: false);
  }

  @override
  void cancelGeneration() {
    if (_conversation == null) return;
    _client._cancelOn(_conversation!);
  }

  @override
  Future<StoppedTurnRewind> rewindStoppedTurn(
    Map<String, Object?>? partialReply,
  ) async {
    _assertOpen();
    if (!_client._hasTurnRewind) return StoppedTurnRewind.unsupported;
    final last = _lastSend;
    // The last send ended by itself (or nothing was sent): nothing to rewind.
    if (last == null) return StoppedTurnRewind.notCancelled;
    // The sent message is spliced in as text: it can carry megabytes of base64
    // media, and decoding it only to encode it again buys nothing.
    final exchange = (
      json: partialReply == null
          ? null
          : '[${last.messageJson},${jsonEncode(partialReply)}]',
      extraContext: last.extraContext,
      visualTokenBudget: last.visualTokenBudget,
    );
    _lastSend = null;
    return _client._rewindStoppedTurnOn(_conversation!, exchange);
  }

  @override
  BenchmarkInfo getSessionMetrics() {
    if (_conversation == null) return const BenchmarkInfo();
    return _client._getMetricsOn(_conversation!);
  }

  @override
  NativeBenchmark? getNativeBenchmark() => switch (_conversation) {
    final conv? => _client._readBenchmarkOn(conv),
    null => null,
  };

  /// Whether this conversation's last completed turn did not settle (native
  /// may still run on it, or its KV cache lack the reply), so it must be
  /// rebuilt from history before its next message. Reading it clears it.
  bool takeNeedsRebuild() => switch (_conversation) {
    final conv? => _client._takeNeedsRebuild(conv),
    null => false,
  };

  @override
  NativeLastTurnEnd? get lastTurnEnd {
    final conv = _conversation;
    return conv == null ? null : _client._lastTurnEnds[conv]?.end;
  }

  @override
  int? get lastTurnCode {
    final conv = _conversation;
    return conv == null ? null : _client._lastTurnEnds[conv]?.code;
  }

  @override
  Future<int> kvTokenCount() {
    _assertOpen();
    return _client._kvTokenCountOn(_conversation!);
  }

  @override
  Future<String> renderMessage(String messageJson) {
    _assertOpen();
    return _client._renderOn(_conversation!, messageJson);
  }

  @override
  Future<String> renderPreface() {
    _assertOpen();
    return _client._renderOn(_conversation!, null);
  }

  @override
  Future<LiteRtLmConversationHandle> cloneHandle() {
    _assertOpen();
    return _client._cloneOn(this);
  }

  /// Whether this conversation can still take an input, or null when that
  /// cannot be told; see `LiteRtLmFfiClient._prefillRoomOn`.
  Future<bool?> hasPrefillRoom() async {
    final conv = _conversation;
    return conv == null ? null : _client._prefillRoomOn(conv);
  }

  @override
  Future<void> close() async {
    final conv = _conversation;
    if (conv == null) return;
    _conversation = null;
    _lastSend = null;
    _client._handles.remove(this);
    // An operation still running on the conversation (a generation, a rewind)
    // is cancelled, and the delete waits for its native end: deleting under a
    // running prefill crashes (LiteRT-LM #3771), and an uncancelled delete
    // blocks the platform thread until the generation drains (#364).
    if (_releaseOnClose) _client._turns.release(conv);
  }
}

/// Calls native `litert_lm_conversation_create` on a spawned isolate.
///
/// For multimodal models this compiles the vision encoder's OpenCL kernels
/// (`clBuildProgram`), which costs ~8s on a mid-range mobile GPU. Recent
/// Flutter runs the Dart UI thread on Android's platform thread, so calling
/// this inline blocks input dispatch and the OS raises an
/// "Input dispatching timed out" ANR.
///
/// Native pointers are process-wide, so the conversation can be built on any
/// isolate and used from this one. This mirrors what `litert_lm_engine_create`
/// already does.
///
/// Returns the conversation's address (0 when the create failed) with the
/// status and, on failure, LiteRT-LM's last error, which is thread-local and
/// so is read on the same isolate.
Future<({int address, int code, String? message})>
_createConversationOffMainIsolate({
  required int engineAddr,
  required int configAddr,
  required LiteRtLmLibrary library,
}) {
  final isolateLogLevel = currentRuntimeLogLevel();
  return libraryCallOffMainIsolate(() {
    runtimeLogLevel = isolateLogLevel;
    // Plain open (litert_lm_library.dart), safe only because this runs inside
    // `initialize()`, after `_ensureBindings()` opened the library with the
    // preloads the LLM path needs and, on Android, the strict default scope
    // (#447). A caller that can come first must not rely on it.
    final b = LiteRtLmBindings(openLiteRtLmLibrary(library));
    final out = calloc<Pointer<LiteRtLmConversation>>();
    try {
      // Success never resets the thread-local last error: clear it, so a
      // failure is never reported with an older one's message.
      b.litert_lm_clear_last_error();
      final code = b.litert_lm_conversation_create(
        Pointer.fromAddress(engineAddr),
        Pointer.fromAddress(configAddr),
        out,
      );
      final address = code == liteRtLmStatusOk ? out.value.address : 0;
      return (
        address: address,
        code: code,
        message: address == 0 ? b.lastError() : null,
      );
    } finally {
      calloc.free(out);
    }
  });
}

/// What a LoRA activation counts its throwaway conversation's tokens with:
/// [conversationTokenCountOffMainIsolate], which runs the count on a spawned
/// isolate; tests, which have no native library behind the call, replace it.
@visibleForTesting
Future<String?> Function({
  required int conversationAddr,
  required LiteRtLmLibrary library,
})
conversationTokenCountOff = conversationTokenCountOffMainIsolate;

/// Calls `litert_lm_conversation_get_token_count` on a spawned isolate and
/// returns its failure, or null; see `LiteRtLmFfiClient.activateLora`.
Future<String?> conversationTokenCountOffMainIsolate({
  required int conversationAddr,
  required LiteRtLmLibrary library,
}) {
  final isolateLogLevel = currentRuntimeLogLevel();
  return libraryCallOffMainIsolate(() {
    runtimeLogLevel = isolateLogLevel;
    // Plain open: only called on a client whose engine is loaded.
    final b = LiteRtLmBindings(openLiteRtLmLibrary(library));
    b.litert_lm_clear_last_error();
    try {
      readLiteRtLmSize(
        'litert_lm_conversation_get_token_count',
        (out) => b.litert_lm_conversation_get_token_count(
          Pointer.fromAddress(conversationAddr),
          out,
        ),
        b.lastError,
      );
      return null;
    } on LiteRtLmCallException catch (e) {
      return '$e';
    }
  });
}

/// Calls `litert_lm_conversation_rewind_cancelled_turn` on a spawned isolate,
/// for the reason given at [_createConversationOffMainIsolate]: it waits until
/// the stopped send has ended and then prefills the stopped exchange. Returns
/// the status code, how native's last send ended (a `LiteRtLmTurnEnd`) and,
/// on failure, LiteRT-LM's last error, which is thread-local and so is read on
/// the same isolate.
Future<({int code, int lastTurnEnd, String? message})>
_rewindCancelledTurnOffMainIsolate({
  required int conversationAddr,
  required StoppedExchange exchange,
  required LiteRtLmLibrary library,
}) {
  final isolateLogLevel = currentRuntimeLogLevel();
  return libraryCallOffMainIsolate(() {
    runtimeLogLevel = isolateLogLevel;
    // Plain open, as above: only called on a client with a loaded engine.
    return rewindCancelledTurn(
      LiteRtLmBindings(openLiteRtLmLibrary(library)),
      Pointer.fromAddress(conversationAddr),
      exchange,
    );
  });
}

/// What a rewind puts back in place of a stopped send: [json], a JSON array of
/// messages (null takes the send out and puts nothing back), rendered with the
/// stopped send's extra context and its images encoded at its visual token
/// budget.
typedef StoppedExchange = ({
  String? json,
  String? extraContext,
  int? visualTokenBudget,
});

/// The native call of [_rewindCancelledTurnOffMainIsolate].
@visibleForTesting
({int code, int lastTurnEnd, String? message}) rewindCancelledTurn(
  LiteRtLmBindings b,
  Pointer<LiteRtLmConversation> conversation,
  StoppedExchange exchange,
) => using((arena) {
  // -1 until native writes it: a library that never does is not taken for
  // one that reported "nothing was sent".
  final lastTurnEnd = arena<Int>()..value = -1;
  Pointer<LiteRtLmConversationOptionalArgs> args = nullptr;
  try {
    // The budget alone: the rewind prefills without decoding, so nothing else
    // a send sets has an effect on it.
    if (exchange.visualTokenBudget case final budget?) {
      args = createLiteRtLm(
        'litert_lm_conversation_optional_args_create',
        b.litert_lm_conversation_optional_args_create,
        b.lastError,
      );
      applySendOptions(b, args, SendOptions(visualTokenBudget: budget));
    }
    b.litert_lm_clear_last_error();
    final code = b.litert_lm_conversation_rewind_cancelled_turn(
      conversation,
      exchange.json?.toNativeUtf8(allocator: arena).cast() ?? nullptr,
      exchange.extraContext?.toNativeUtf8(allocator: arena).cast() ?? nullptr,
      args,
      lastTurnEnd,
    );
    return (
      code: code,
      lastTurnEnd: lastTurnEnd.value,
      message: code == liteRtLmStatusOk ? null : b.lastError(),
    );
  } finally {
    if (args != nullptr) b.litert_lm_conversation_optional_args_delete(args);
  }
});

/// Which conversation's turn LiteRT-LM's executor ran last, as far as the
/// client knows. A send to any other (or when it is not known) switches KV
/// caches inside the native send call, which then runs off the calling
/// isolate.
@visibleForTesting
final class ExecutorConversation<C extends Object> {
  C? _last;

  /// The conversation the executor ran last, or null when not known.
  C? get last => _last;

  /// Records a send on [conv]; returns whether it switches.
  bool send(C conv) {
    final switching = _last != conv;
    _last = conv;
    return switching;
  }

  /// [conv] ran on the executor (a rewind).
  void ranOn(C conv) => _last = conv;

  /// [conv] is gone (deleted).
  void forget(C conv) {
    if (_last == conv) _last = null;
  }

  /// Something else ran on the executor (a create, a scoring run, a render).
  void unknown() => _last = null;
}

/// One streamed send whose native call may run on another isolate. While
/// that call is inside native, LiteRT-LM may already have called back with
/// the turn's end (a prefill refused at once): ending the turn then would
/// hand the engine lock on, let a close delete the conversation or a
/// shutdown delete the engine, under a call still running on them. So an
/// end that arrives during the call is held and applied once the call has
/// returned ([flushEnd]); and the message strings the call reads are freed
/// only when both the stream is done with them ([release]) and the call has
/// returned.
@visibleForTesting
final class SendCallGate {
  SendCallGate({required this.freeStrings});

  /// Frees the message strings; called once.
  final void Function() freeStrings;

  bool _inFlight = false;
  bool _released = false;
  bool _freed = false;
  void Function()? _pendingEnd;

  /// The native call is running on another isolate.
  bool get callInFlight => _inFlight;

  void callStarted() => _inFlight = true;

  /// Ends the turn with [end] now, or, while the call runs, once it has
  /// returned. The first end wins.
  void end(void Function() end) {
    if (_inFlight) {
      _pendingEnd ??= end;
    } else {
      end();
    }
  }

  /// The stream is done with the strings.
  void release() {
    _released = true;
    _free();
  }

  /// The call returned: frees the strings if the stream is done with them.
  /// The held end is applied by [flushEnd], after the call's own result.
  void callReturned() {
    _inFlight = false;
    if (_released) _free();
  }

  /// Applies an end held during the call.
  void flushEnd() {
    final end = _pendingEnd;
    _pendingEnd = null;
    end?.call();
  }

  void _free() {
    if (_freed || _inFlight) return;
    _freed = true;
    freeStrings();
  }
}

/// Calls `litert_lm_conversation_send_message_stream` on a spawned isolate, for
/// a send to another conversation than the one the executor ran last: inside
/// that call LiteRT-LM saves the outgoing conversation's KV cache and restores
/// this one's (`Conversation::SendMessageAsync` → `SaveCheckpoint` →
/// `AcquireExecutorWithContextHandler`), about 135 ms on Metal at a 4096-token
/// window, which on the calling isolate would block the UI
/// (doc/research/litertlm-l3-switch-send.md). Every pointer is an address the
/// calling isolate owns and keeps alive until this returns; the stream
/// callback is the caller's `NativeCallable.listener`, so the chunks still
/// arrive on the caller's isolate. Returns the status, LiteRT-LM's last error
/// on a refusal (thread-local, so read here), and how long the call took.
Future<({int code, String? message, int micros})>
_sendMessageStreamOffMainIsolate({
  required int conversationAddr,
  required int messageAddr,
  required int extraAddr,
  required int optionalArgsAddr,
  required int callbackAddr,
  required int proxyDataAddr,
  required SendPort nativeEntryPort,
  required LiteRtLmLibrary library,
  int testBeforeEntryMicros = 0,
  int testPrefillMicros = 0,
}) {
  final isolateLogLevel = currentRuntimeLogLevel();
  return sendOffMainIsolate(() {
    runtimeLogLevel = isolateLogLevel;
    if (testBeforeEntryMicros > 0) {
      sleep(Duration(microseconds: testBeforeEntryMicros));
    }
    if (testPrefillMicros > 0) {
      nativeEntryPort.send(null);
      sleep(Duration(microseconds: testPrefillMicros));
      return (code: liteRtLmStatusOk, message: null, micros: testPrefillMicros);
    }
    // Plain open, as for the create: only called on a client whose engine is
    // loaded, so the library and its preloads are already in the process.
    final b = LiteRtLmBindings(openLiteRtLmLibrary(library));
    final sw = Stopwatch()..start();
    b.litert_lm_clear_last_error();
    nativeEntryPort.send(null);
    final code = b.litert_lm_conversation_send_message_stream(
      Pointer.fromAddress(conversationAddr),
      Pointer.fromAddress(messageAddr),
      Pointer.fromAddress(extraAddr),
      Pointer.fromAddress(optionalArgsAddr),
      Pointer.fromAddress(callbackAddr),
      Pointer.fromAddress(proxyDataAddr),
    );
    final message = code == liteRtLmStatusOk ? null : b.lastError();
    return (code: code, message: message, micros: sw.elapsedMicroseconds);
  });
}

/// How a switching send reaches a spawned isolate: `Isolate.run`, replaced
/// by tests.
@visibleForTesting
Future<({int code, String? message, int micros})> Function(
  ({int code, String? message, int micros}) Function() work,
)
sendOffMainIsolate = Isolate.run;

/// Test seams: the spawned conversation create and send, which a routing
/// test calls with a library to see the one each opens.
@visibleForTesting
const createConversationOffMainIsolateForTest =
    _createConversationOffMainIsolate;
@visibleForTesting
const sendMessageStreamOffMainIsolateForTest = _sendMessageStreamOffMainIsolate;

/// `litert_lm_conversation_wait_until_done` on a spawned isolate: it returns
/// once native has ended every task it still runs on the conversation, which
/// after a reply with a thought is the prefill that puts the reply back into
/// the KV cache without it (LiteRT-LM v0.20.0 and later), so on the calling
/// isolate it would block the UI for as long as that prefill. The conversation
/// is the caller's, kept alive until this returns. Returns the status and
/// LiteRT-LM's last error on a failure (thread-local, so read here).
Future<({int code, String? message})> waitUntilDoneOffMainIsolate({
  required int conversationAddr,
  required LiteRtLmLibrary library,
}) {
  final isolateLogLevel = currentRuntimeLogLevel();
  return Isolate.run(() {
    runtimeLogLevel = isolateLogLevel;
    // Plain open, as for the send: the engine's library is already loaded.
    final b = LiteRtLmBindings(openLiteRtLmLibrary(library));
    b.litert_lm_clear_last_error();
    final code = b.litert_lm_conversation_wait_until_done(
      Pointer.fromAddress(conversationAddr),
    );
    return (
      code: code,
      message: code == liteRtLmStatusOk ? null : b.lastError(),
    );
  });
}

/// How a completed turn's settle reaches its spawned isolate:
/// [waitUntilDoneOffMainIsolate], replaced by tests, which have no native
/// library behind the call.
@visibleForTesting
Future<({int code, String? message})> Function({
  required int conversationAddr,
  required LiteRtLmLibrary library,
})
waitUntilDoneOff = waitUntilDoneOffMainIsolate;

/// How a session clone reaches its spawned isolate:
/// [sessionCloneOffMainIsolate], replaced by tests, which have no native
/// library behind the call.
@visibleForTesting
Future<SessionCallResult> Function({
  required int sessionAddr,
  required LiteRtLmLibrary library,
})
sessionCloneOff = sessionCloneOffMainIsolate;

/// How a session's streamed generation reaches its spawned isolate:
/// [sessionGenerateStreamOffMainIsolate], replaced by tests.
@visibleForTesting
Future<SessionCallResult> Function({
  required int sessionAddr,
  required List<SessionInput> inputs,
  required int callbackAddr,
  required int callbackDataAddr,
  required LiteRtLmLibrary library,
})
sessionStreamOff = sessionGenerateStreamOffMainIsolate;

/// How a rewind reaches its spawned isolate: [_rewindCancelledTurnOffMainIsolate],
/// replaced by tests, which have no native library behind the call.
@visibleForTesting
Future<({int code, int lastTurnEnd, String? message})> Function({
  required int conversationAddr,
  required StoppedExchange exchange,
  required LiteRtLmLibrary library,
})
rewindOffMainIsolate = _rewindCancelledTurnOffMainIsolate;

/// How the library load reaches a spawned isolate. Always `Isolate.run` in
/// production; replaced by tests, which have no native library behind the
/// call.
@visibleForTesting
Future<void> Function(void Function() work) offMainIsolate = Isolate.run;

/// How the library warm-up loads each library before `DynamicLibrary.open`
/// does: [loadWithSystemLoader], best effort, returning the loader's handle
/// or null. Replaced by tests. Read on the calling isolate and handed to the
/// warm-up isolate, which would otherwise start from this default.
@visibleForTesting
Pointer<Void>? Function(String path) preloadNativeLibrary =
    _preloadWithSystemLoader;

Pointer<Void>? _preloadWithSystemLoader(String path) {
  try {
    return loadWithSystemLoader(path);
  } on ArgumentError catch (e) {
    // The loader returned no library. The `DynamicLibrary.open` that follows
    // loads it instead, and reports a failure in its own words.
    runtimeLog(
      '[LiteRtLmFfi] the system loader did not load $path: ${e.message}',
      verbose: true,
    );
    return null;
  }
}

/// `dlerror`, looked up before the load it reports on: a lookup is itself a
/// `dlsym`, which clears the reason a failed `dlopen` leaves. Null when it
/// cannot be found (glibc before 2.34 keeps it in libdl): the reason is
/// extra, and never in the way of a load.
Pointer<Utf8> Function()? _dlerrorFunction() {
  try {
    final process = DynamicLibrary.process();
    final lib = process.providesSymbol('dlerror')
        ? process
        : DynamicLibrary.open('libdl.so.2');
    return lib
        .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
          'dlerror',
        );
  } on Object {
    return null;
  }
}

/// `: <reason>` from [dlerror] after a failed `stream_proxy_load_global`,
/// best effort: the reason is per thread, and '' without [dlerror].
String _dlerrorSuffix(Pointer<Utf8> Function()? dlerror) {
  if (dlerror == null) return '';
  try {
    final reason = dlerror();
    return reason == nullptr ? '' : ': ${reason.toDartString()}';
  } on Object {
    return '';
  }
}

/// `RTLD_LAZY`, the flag `DynamicLibrary.open` passes, on every platform that
/// has `dlopen`.
const _rtldLazy = 1;

/// Loads [path] with the platform's own loader, `dlopen` (`LoadLibraryW` on
/// Windows), called as a non-leaf FFI function, leaves it loaded and returns
/// the loader's handle. Unlike `DynamicLibrary.open`, which runs the loader in
/// the VM's own state, a non-leaf FFI call marks its isolate as at a safepoint
/// while the loader runs, so a garbage collection elsewhere in the isolate
/// group does not wait for the load. Throws an [ArgumentError] when the
/// loader returns no library, with `dlerror`'s reason on the platforms that
/// have it.
@visibleForTesting
Pointer<Void> loadWithSystemLoader(String path) {
  if (Platform.isWindows) {
    final loadLibrary = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          Pointer<Void> Function(Pointer<Utf16>),
          Pointer<Void> Function(Pointer<Utf16>)
        >('LoadLibraryW');
    final name = path.toNativeUtf16();
    try {
      final handle = loadLibrary(name);
      if (handle == nullptr) {
        throw ArgumentError('LoadLibraryW could not load $path');
      }
      return handle;
    } finally {
      malloc.free(name);
    }
  }
  final process = DynamicLibrary.process();
  final dlopen = process
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>, Int32),
        Pointer<Void> Function(Pointer<Utf8>, int)
      >('dlopen');
  // Looked up before the dlopen: a lookup is itself a dlsym, which clears
  // the reason a failed dlopen leaves for dlerror.
  final dlerror = process
      .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
        'dlerror',
      );
  final name = path.toNativeUtf8();
  try {
    final handle = dlopen(name, _rtldLazy);
    if (handle == nullptr) {
      final reason = dlerror();
      throw ArgumentError(
        'dlopen could not load $path: '
        '${reason == nullptr ? 'no reason given' : reason.toDartString()}',
      );
    }
    return handle;
  } finally {
    malloc.free(name);
  }
}

/// Throws a [StateError] when the system loader's [preloaded] handle for
/// [path] is not the library `DynamicLibrary.open` then returned as
/// [opened]: two copies of one library are in the process. On macOS the
/// preload's relative framework path is resolved through its caller's and
/// the main executable's rpaths, the open's through FlutterMacOS's, which
/// list `/usr/local/lib` before the app's Frameworks; a stray framework there
/// would be the one bound, while the bundled copy's static registries also
/// run. Null [preloaded] (no preload, or one that failed) is not checked.
@visibleForTesting
void requireSameLoadedLibrary(
  Pointer<Void>? preloaded,
  DynamicLibrary opened,
  String path,
) {
  if (preloaded == null || preloaded == opened.handle) return;
  throw StateError(
    '$path is loaded twice: the system loader returned '
    '0x${preloaded.address.toRadixString(16)} and DynamicLibrary.open '
    '0x${opened.handle.address.toRadixString(16)}. Another copy of the '
    'library is on the loader\'s search path (for example in '
    '/usr/local/lib); remove it.',
  );
}

/// Everything `litert_lm_engine_create` is made from, decided on the calling
/// isolate. Plain values only, so it crosses to the isolate that builds the
/// engine by copy: the settings are created, used and freed there
/// ([createEngineOffMainIsolate]), and no settings pointer is ever valid on
/// two isolates.
@visibleForTesting
@immutable
class EngineCreateRequest {
  const EngineCreateRequest({
    required this.modelPath,
    required this.backend,
    required this.maxTokens,
    required this.logLevel,
    this.visionBackend,
    this.audioBackend,
    this.cacheDir,
    this.maxNumImages = 0,
    this.enableSpeculativeDecoding,
    this.speculativeDecodingMode,
    this.speculativeDecodingLenience,
    this.selectedSignatures,
    this.loraRank,
    this.audioLoraRank,
    this.numThreads,
    this.activationDataType,
    this.nativeLogLevel,
    this.dispatchLibDir,
    this.useHwMaskingForNpu,
    this.npuExecutorFlags,
    this.kernelBatchSize,
    this.blockSigprof = false,
    this.listWeightBanks = false,
    this.benchmarkPrefillTokens,
    this.benchmarkDecodeTokens,
    this.maxVisionTokensPerImage,
    this.library = LiteRtLmLibrary.own,
  });

  final String modelPath;

  /// The library the engine is created in; every later call on the engine
  /// goes to it.
  final LiteRtLmLibrary library;

  /// Text backend wire name: 'cpu', 'gpu' or 'npu'.
  final String backend;

  /// `max_num_tokens`; null leaves it to LiteRT-LM, which takes the bundle's
  /// `LlmMetadata.max_num_tokens`, else 4096.
  final int? maxTokens;

  /// The caller's [currentRuntimeLogLevel]: a spawned isolate starts with its own
  /// copy at the default level.
  final RuntimeLogLevel logLevel;

  /// Null builds the engine without a vision encoder.
  final String? visionBackend;

  /// Null builds the engine without an audio encoder.
  final String? audioBackend;

  final String? cacheDir;

  /// Applied only when positive.
  final int maxNumImages;

  /// Null leaves the model's own default.
  final bool? enableSpeculativeDecoding;

  /// `LiteRtLmSpeculativeDecodingMode` set through a speculative decoding
  /// config (adaptive has no boolean); null sets none.
  final int? speculativeDecodingMode;

  /// The speculative decoding config's lenience, set through a speculative
  /// decoding config (with [speculativeDecodingMode] when that is set too);
  /// null leaves LiteRT-LM's.
  final double? speculativeDecodingLenience;

  /// `engine_settings_set_selected_signatures`; null runs every signature.
  final List<String>? selectedSignatures;

  /// `engine_settings_set_lora_rank`, with `set_supported_lora_ranks([rank])`
  /// when above 0, as Swift does; null sets none.
  final int? loraRank;

  /// The audio setters' counterpart of [loraRank].
  final int? audioLoraRank;

  /// The CPU executor's threads; null leaves LiteRT-LM's default.
  final int? numThreads;

  /// `engine_settings_set_max_vision_tokens_per_image`
  /// (`EngineConfig.visualTokenBudget`); null leaves the bundle's.
  final int? maxVisionTokensPerImage;

  /// The C API's number; null leaves the engine's own choice.
  final int? activationDataType;

  /// Applied with `litert_lm_set_min_log_level` before the settings are made;
  /// null leaves the level as it is.
  final LiteRtLmLogLevel? nativeLogLevel;

  /// Where LiteRT loads the NPU dispatch from; null off the NPU.
  final String? dispatchLibDir;

  /// What `use_hw_masking_for_npu` is set to (`npuHwMasking` decides); null
  /// leaves LiteRT-LM's resolution (bundle metadata, else off).
  final bool? useHwMaskingForNpu;

  /// The other three NPU executor flags (`npuExecutorFlagsFor` the vendor on
  /// an NPU load); null off the NPU and for a vendor that leaves LiteRT-LM's
  /// resolution.
  final ({bool neonGreedySampling, bool hwCacheUpdate, bool hwPle})?
  npuExecutorFlags;

  /// Flushes the GPU command queue every N ops (#364); null leaves the
  /// engine's default.
  final int? kernelBatchSize;

  /// Runs the create with SIGPROF blocked (see withSigprofBlocked).
  final bool blockSigprof;

  /// Lists the Intel NPU weight banks before and after the create, so the
  /// caller can claim the ones it wrote.
  final bool listWeightBanks;

  /// LiteRT-LM's benchmark mode: every prefill is cut or padded with token 0
  /// to this many tokens. Null (as for every engine but a benchmark's) sets
  /// nothing. The engine is then for benchmarking only.
  final int? benchmarkPrefillTokens;

  /// LiteRT-LM's benchmark mode: every decode runs this many tokens, past the
  /// end-of-turn token. Null sets nothing.
  final int? benchmarkDecodeTokens;
}

/// The token counts of LiteRT-LM's benchmark mode, for an engine created
/// only to be benchmarked.
typedef BenchmarkTokens = ({int prefill, int decode});

/// What the engine's isolate hands back: the engine's address (0 when
/// `litert_lm_engine_create` returned NULL), LiteRT-LM's last error for a
/// failed create, and the weight banks listed around a successful one.
typedef EngineCreateResult = ({
  int address,
  int code,
  String? message,
  ({Set<String>? before, Set<String>? after})? banks,
});

/// How `initialize` reaches the isolate that makes the engine settings and
/// the engine. Always a spawned isolate in production; replaced by tests,
/// which have no native library behind the call.
@visibleForTesting
Future<EngineCreateResult> Function(EngineCreateRequest request)
createEngineOffMainIsolate = (request) =>
    libraryCallOffMainIsolate(() => _createEngine(request));

/// Opens the library on the isolate this runs on, then makes the engine
/// settings and the engine there ([createEngineWith]).
EngineCreateResult _createEngine(EngineCreateRequest r) {
  runtimeLogLevel = r.logLevel;
  final openSw = Stopwatch()..start();
  // Plain open (litert_lm_library.dart): `initialize` already loaded it with
  // the preloads and, on Android, the strict default scope this path needs
  // (#447).
  final lib = openLiteRtLmLibrary(r.library);
  runtimeLog(
    '[LiteRtLmFfi/perf]   isolate: DynamicLibrary.open: ${openSw.elapsedMilliseconds}ms',
    verbose: true,
  );
  return createEngineWith(r, LiteRtLmBindings(lib));
}

/// Makes the engine settings from [r] through [b], creates the engine from
/// them and frees them, all on the isolate this runs on. The settings are
/// freed whether or not a setter or the create throws. On an S25 Ultra a frame
/// started 98 ms late around `litert_lm_engine_settings_create` when it ran on
/// the calling isolate (81 ms of that isolate's wall time, which LiteRT-LM's
/// source does not explain as the call's own work).
///
/// A failed settings create throws a [LiteRtLmEngineCreateException] with
/// its status and LiteRT-LM's thread-local last error; a failed engine create
/// returns them. A failed setter is a [StateError] ([checkLiteRtLmSetter]).
/// [blockingSigprof] runs the create when [EngineCreateRequest.blockSigprof]
/// is set. Called directly by tests, with fake bindings.
@visibleForTesting
EngineCreateResult createEngineWith(
  EngineCreateRequest r,
  LiteRtLmBindings b, {
  T Function<T>(T Function() body) blockingSigprof = withSigprofBlocked,
}) {
  final banksBefore = r.listWeightBanks ? listIntelWeightBanks() : null;
  final isolateSw = Stopwatch()..start();
  void setter(String call, int code) =>
      checkLiteRtLmSetter(call, code, b.lastError);
  final nativeLogLevel = r.nativeLogLevel;
  if (nativeLogLevel != null) {
    setter(
      'litert_lm_set_min_log_level',
      b.litert_lm_set_min_log_level(
        LiteRtLmLogSeverity.fromValue(nativeLogLevel.nativeValue),
      ),
    );
  }

  // LiteRT-LM keeps a failed call's message in a thread-local last error
  // (`c/error_reporter.h`), on every platform and in release builds, unlike
  // its log, which this package captures in debug builds on three platforms
  // only. Cleared before each of the two creates, because success never
  // resets it, and read on this thread right after the one that failed.
  final modelPathPtr = r.modelPath.toNativeUtf8();
  final backendPtr = r.backend.toNativeUtf8();
  final visionBackendPtr = r.visionBackend?.toNativeUtf8();
  final audioBackendPtr = r.audioBackend?.toNativeUtf8();
  final settingsOut = calloc<Pointer<LiteRtLmEngineSettings>>();
  final engineOut = calloc<Pointer<LiteRtLmEngine>>();
  try {
    final settingsCreateStart = isolateSw.elapsedMilliseconds;
    b.litert_lm_clear_last_error();
    final settingsCode = b.litert_lm_engine_settings_create(
      modelPathPtr.cast(),
      backendPtr.cast(),
      visionBackendPtr?.cast<Char>() ?? nullptr,
      audioBackendPtr?.cast<Char>() ?? nullptr,
      settingsOut,
    );
    final settings = settingsCode == liteRtLmStatusOk
        ? settingsOut.value
        : nullptr.cast<LiteRtLmEngineSettings>();
    runtimeLog(
      '[LiteRtLmFfi/perf]   isolate: settings_create: ${isolateSw.elapsedMilliseconds - settingsCreateStart}ms',
    );
    if (settings == nullptr) {
      // A bad model path or backend name, or a header the GPU path could not
      // read: LiteRT-LM says which.
      final message = b.lastError();
      throw LiteRtLmEngineCreateException(
        'Failed to create engine settings on ${r.backend} '
        '(${liteRtLmStatusName(settingsCode)})'
        '${message == null ? '' : ': $message'}. Model: ${r.modelPath}',
        nativeCode: settingsCode == liteRtLmStatusOk ? null : settingsCode,
        nativeMessage: message,
      );
    }

    try {
      // Unset, LiteRT-LM takes the bundle's own context (its Kotlin API's
      // behaviour for a null maxNumTokens).
      if (r.maxTokens case final maxTokens?) {
        setter(
          'litert_lm_engine_settings_set_max_num_tokens',
          b.litert_lm_engine_settings_set_max_num_tokens(settings, maxTokens),
        );
      }

      // Enable benchmarking for session metrics (token counts, timing)
      setter(
        'litert_lm_engine_settings_enable_benchmark',
        b.litert_lm_engine_settings_enable_benchmark(settings),
      );
      if (r.benchmarkPrefillTokens case final tokens?) {
        setter(
          'litert_lm_engine_settings_set_num_prefill_tokens',
          b.litert_lm_engine_settings_set_num_prefill_tokens(settings, tokens),
        );
      }
      if (r.benchmarkDecodeTokens case final tokens?) {
        setter(
          'litert_lm_engine_settings_set_num_decode_tokens',
          b.litert_lm_engine_settings_set_num_decode_tokens(settings, tokens),
        );
      }

      final cacheDir = r.cacheDir;
      if (cacheDir != null) {
        final cacheDirPtr = cacheDir.toNativeUtf8();
        try {
          // Sets cache dir on main, vision, and audio executors (C API
          // patched)
          setter(
            'litert_lm_engine_settings_set_cache_dir',
            b.litert_lm_engine_settings_set_cache_dir(
              settings,
              cacheDirPtr.cast(),
            ),
          );
        } finally {
          calloc.free(cacheDirPtr);
        }
      }

      if (r.maxNumImages > 0) {
        setter(
          'litert_lm_engine_settings_set_max_num_images',
          b.litert_lm_engine_settings_set_max_num_images(
            settings,
            r.maxNumImages,
          ),
        );
      }
      // EngineConfig.visualTokenBudget, as Swift's Engine.initializeInternal
      // sets ExperimentalFlags.visualTokenBudget.
      if (r.maxVisionTokensPerImage case final budget?) {
        setter(
          'litert_lm_engine_settings_set_max_vision_tokens_per_image',
          b.litert_lm_engine_settings_set_max_vision_tokens_per_image(
            settings,
            budget,
          ),
        );
      }

      // MTP / speculative decoding (LiteRT-LM v0.11.0+). Skip when null so
      // the SDK uses the model's default; only call when caller explicitly
      // forces on/off.
      final enableSpeculativeDecoding = r.enableSpeculativeDecoding;
      if (enableSpeculativeDecoding != null) {
        setter(
          'litert_lm_engine_settings_set_enable_speculative_decoding',
          b.litert_lm_engine_settings_set_enable_speculative_decoding(
            settings,
            enableSpeculativeDecoding,
          ),
        );
      }
      final speculativeMode = r.speculativeDecodingMode;
      if (speculativeMode != null || r.speculativeDecodingLenience != null) {
        final config = createLiteRtLm(
          'litert_lm_speculative_decoding_config_create',
          b.litert_lm_speculative_decoding_config_create,
          b.lastError,
        );
        try {
          applySpeculativeDecodingFields(
            b,
            config,
            mode: speculativeMode,
            lenience: r.speculativeDecodingLenience,
          );
          setter(
            'litert_lm_engine_settings_set_speculative_decoding_config',
            b.litert_lm_engine_settings_set_speculative_decoding_config(
              settings,
              config,
            ),
          );
        } finally {
          b.litert_lm_speculative_decoding_config_delete(config);
        }
      }
      final selected = r.selectedSignatures;
      if (selected != null && selected.isNotEmpty) {
        final names = calloc<Pointer<Char>>(selected.length);
        try {
          for (var i = 0; i < selected.length; i++) {
            names[i] = selected[i].toNativeUtf8(allocator: calloc).cast();
          }
          setter(
            'litert_lm_engine_settings_set_selected_signatures',
            b.litert_lm_engine_settings_set_selected_signatures(
              settings,
              names,
              selected.length,
            ),
          );
        } finally {
          for (var i = 0; i < selected.length; i++) {
            if (names[i] != nullptr) calloc.free(names[i]);
          }
          calloc.free(names);
        }
      }
      // LoRA ranks as Swift sets them (Engine.swift): the rank, and above 0
      // the one-rank supported list. LiteRT-LM keeps that list only for
      // GPU_ARTISAN and logs an ERROR line on every other backend.
      for (final (rank, setRank, rankName, setSupported, supportedName) in [
        (
          r.loraRank,
          b.litert_lm_engine_settings_set_lora_rank,
          'litert_lm_engine_settings_set_lora_rank',
          b.litert_lm_engine_settings_set_supported_lora_ranks,
          'litert_lm_engine_settings_set_supported_lora_ranks',
        ),
        (
          r.audioLoraRank,
          b.litert_lm_engine_settings_set_audio_lora_rank,
          'litert_lm_engine_settings_set_audio_lora_rank',
          b.litert_lm_engine_settings_set_supported_audio_lora_ranks,
          'litert_lm_engine_settings_set_supported_audio_lora_ranks',
        ),
      ]) {
        if (rank == null) continue;
        setter(rankName, setRank(settings, rank));
        if (rank > 0) {
          final ranks = calloc<Int>(1);
          try {
            ranks[0] = rank;
            setter(supportedName, setSupported(settings, ranks, 1));
          } finally {
            calloc.free(ranks);
          }
        }
      }
      final numThreads = r.numThreads;
      if (numThreads != null) {
        setter(
          'litert_lm_engine_settings_set_num_threads',
          b.litert_lm_engine_settings_set_num_threads(settings, numThreads),
        );
      }

      // Activation type (0 F32, 1 F16, 2 I16, 3 I8). Skip when null: the
      // engine then takes the model file's `prefer_activation_type`, else F16
      // on GPU. F16 on some GPUs copies digits wrongly from long prompts
      // (Adreno LiteRT-LM#3012, Metal #2814), and F32 fixes it at a slower
      // prefill. The setter is upstream C API, so every platform's
      // libLiteRtLm has it (and patch_c_api.sh's Windows .def exports it).
      final activationDataType = r.activationDataType;
      if (activationDataType != null) {
        setter(
          'litert_lm_engine_settings_set_activation_data_type',
          b.litert_lm_engine_settings_set_activation_data_type(
            settings,
            LiteRtLmActivationDataType.fromValue(activationDataType),
          ),
        );
      }

      final useHwMasking = r.useHwMaskingForNpu;
      if (useHwMasking != null) {
        setter(
          'litert_lm_engine_settings_set_use_hw_masking_for_npu',
          b.litert_lm_engine_settings_set_use_hw_masking_for_npu(
            settings,
            useHwMasking,
          ),
        );
      }
      final npuFlags = r.npuExecutorFlags;
      if (npuFlags != null) {
        setter(
          'litert_lm_engine_settings_set_enable_neon_for_npu_greedy_sampling',
          b.litert_lm_engine_settings_set_enable_neon_for_npu_greedy_sampling(
            settings,
            npuFlags.neonGreedySampling,
          ),
        );
        setter(
          'litert_lm_engine_settings_set_use_hw_cache_update_for_npu',
          b.litert_lm_engine_settings_set_use_hw_cache_update_for_npu(
            settings,
            npuFlags.hwCacheUpdate,
          ),
        );
        setter(
          'litert_lm_engine_settings_set_use_hw_ple_for_npu',
          b.litert_lm_engine_settings_set_use_hw_ple_for_npu(
            settings,
            npuFlags.hwPle,
          ),
        );
      }

      final dispatchLibDir = r.dispatchLibDir;
      if (dispatchLibDir != null) {
        final dirPtr = dispatchLibDir.toNativeUtf8();
        try {
          setter(
            'litert_lm_engine_settings_set_litert_dispatch_lib_dir',
            b.litert_lm_engine_settings_set_litert_dispatch_lib_dir(
              settings,
              dirPtr.cast(),
            ),
          );
        } finally {
          calloc.free(dirPtr);
        }
      }

      final kernelBatchSize = r.kernelBatchSize;
      if (kernelBatchSize != null) {
        setter(
          'litert_lm_engine_settings_set_kernel_batch_size',
          b.litert_lm_engine_settings_set_kernel_batch_size(
            settings,
            kernelBatchSize,
          ),
        );
      }

      b.litert_lm_clear_last_error();
      final createStart = isolateSw.elapsedMilliseconds;
      int createEngine() => b.litert_lm_engine_create(settings, engineOut);
      final code = r.blockSigprof
          ? blockingSigprof(createEngine)
          : createEngine();
      final ptr = code == liteRtLmStatusOk ? engineOut.value.address : 0;
      runtimeLog(
        '[LiteRtLmFfi/perf]   isolate: native litert_lm_engine_create: ${isolateSw.elapsedMilliseconds - createStart}ms',
        verbose: true,
      );
      if (ptr == 0) {
        return (
          address: 0,
          // OK with a NULL engine still reads as a failure.
          code: code,
          message: b.lastError(),
          banks: null,
        );
      }
      final banks = r.listWeightBanks
          ? (before: banksBefore, after: listIntelWeightBanks())
          : null;
      return (address: ptr, code: 0, message: null, banks: banks);
    } finally {
      // The engine keeps what it needs; the settings are done with either way.
      b.litert_lm_engine_settings_delete(settings);
    }
  } finally {
    calloc.free(settingsOut);
    calloc.free(engineOut);
    calloc.free(modelPathPtr);
    calloc.free(backendPtr);
    if (visionBackendPtr != null) calloc.free(visionBackendPtr);
    if (audioBackendPtr != null) calloc.free(audioBackendPtr);
  }
}

/// Whether loading the libraries moves native stderr to a log file
/// (`litertlm_native.log` in the system temp directory): in a Flutter debug
/// build on iOS, macOS and Linux, as before the runtime left the adapter;
/// never in a plain Dart program or a profile or release build.
bool get capturesNativeStderr =>
    isFlutterDebugBuild &&
    (Platform.isIOS || Platform.isLinux || Platform.isMacOS);

/// High-level Dart wrapper around the LiteRT-LM C API.
///
/// Provides a clean async interface over the native C functions,
/// managing memory and translating C callbacks into Dart Streams.
///
/// Conversation lifetime is owned by [LiteRtLmConversationHandle] —
/// the client holds the engine and tracks live handles for shutdown.
/// Legacy single-session methods ([createConversation], [chat],
/// [sendMessageStreamRaw], etc.) route through an internal
/// [_legacyHandle] for backward compatibility.
class LiteRtLmFfiClient {
  LiteRtLmBindings? _bindings;

  /// The LiteRT-LM library this client's engine runs on, set by [initialize]
  /// once that library has loaded. Every spawned isolate that calls into the
  /// engine opens this one.
  LiteRtLmLibrary get library => _library;
  LiteRtLmLibrary _library = LiteRtLmLibrary.own;

  /// Test seam: the library a client with [bindingsForTest] runs on.
  @visibleForTesting
  set libraryForTest(LiteRtLmLibrary library) => _library = library;

  /// The sampler the loaded `.litertlm` bundle ships, read once per engine.
  /// Empty when the bundle has none, when the read failed
  /// ([bundleSamplerError]), or when no engine is loaded.
  BundleSampler get bundleSampler => _bundleSamplerRead.sampler;

  /// Why the bundle's sampler could not be read, or null. When set, a session
  /// that sets no sampling gets its family's defaults, not the bundle's.
  String? get bundleSamplerError => _bundleSamplerRead.error;

  /// Whether the bundle declares an output channel, which a thinking budget
  /// caps; null when it was not read.
  bool? get bundleDeclaresChannel => _bundleSamplerRead.declaresChannel;
  BundleSamplerRead _bundleSamplerRead = const BundleSamplerRead.notRead();

  /// The prompt template every conversation of this engine renders instead
  /// of the bundle's own ([promptTemplateOverrideFor]); null keeps the
  /// bundle's.
  @visibleForTesting
  String? get promptTemplateOverride => _promptTemplateOverride;
  String? _promptTemplateOverride;

  /// How long starting the last `send_message_stream` call held the calling
  /// isolate, in microseconds. The native call itself always runs on a spawned
  /// isolate because it synchronously performs prefill before returning; this
  /// lets `stopGeneration()` reach native while prefill is still running.
  /// Read by the open-session suites.
  @visibleForTesting
  int? lastSendCallMicros;

  /// How long the last send's native call took on its spawned isolate.
  @visibleForTesting
  int? lastSendNativeMicros;

  /// The conversation whose turn the executor ran last, as far as this
  /// client knows (unknown after a create, a scoring run, a render, a delete
  /// of it). A send to any other conversation switches KV caches inside the
  /// native call.
  final _executor = ExecutorConversation<Pointer<LiteRtLmConversation>>();

  /// Test seam: a client that sends with [bindingsForTest] and these
  /// stream-proxy functions, with no native library loaded: [createProxy] for
  /// a conversation's sends, [createSessionProxy] for a session's streams.
  @visibleForTesting
  void streamForTest({
    Pointer<Void> Function(
      Pointer<NativeFunction<StreamCallbackV2Native>> dartCallback,
      Pointer<Void> dartData,
      Pointer<Void> getText,
      Pointer<Void> getError,
      Pointer<Void> isFinal,
      Pointer<Void> getFinishReason,
      Pointer<Void> getExecutorStatsJson,
      Pointer<Pointer<NativeFunction<StreamCallbackNative>>> outProxyFn,
    )?
    createProxy,
    Pointer<Void> Function(
      Pointer<NativeFunction<StreamCallbackNative>> dartCallback,
      Pointer<Void> dartData,
      Pointer<Void> getText,
      Pointer<Void> getError,
      Pointer<Void> isFinal,
      Pointer<Pointer<NativeFunction<StreamCallbackNative>>> outProxyFn,
    )?
    createSessionProxy,
    required void Function(Pointer<Char> str) freeString,
    required void Function(Pointer<Void> proxy) destroyProxy,
  }) {
    _isInitialized = true;
    _engine = Pointer.fromAddress(0x10);
    _proxyCreateV2 = createProxy;
    _proxyCreate = createSessionProxy;
    _proxyFreeString = freeString;
    _proxyDestroy = destroyProxy;
    _missingChunkAccessors = const [];
  }

  /// Test-only timing around the real [Isolate.run] send boundary. When the
  /// prefill delay is non-zero, the spawned isolate uses a synchronous sleep
  /// as a fake native send instead of opening LiteRT-LM.
  @visibleForTesting
  Duration spawnedSendBeforeEntryDelayForTest = Duration.zero;
  @visibleForTesting
  Duration spawnedSendPrefillDelayForTest = Duration.zero;
  @visibleForTesting
  void Function()? beforeSendSpawnForTest;
  @visibleForTesting
  void Function()? afterSendSpawnForTest;
  @visibleForTesting
  void Function()? nativeSendEnteredForTest;

  /// Test seam for the conservative policy that retains `cancel_process`
  /// until the synchronous send entry point returns. Production issues it
  /// during prefill on every host; the LNL Windows CPU run passed that path.
  @visibleForTesting
  bool serializeNativeCancelWithSendForTest = false;

  @visibleForTesting
  Duration nativeCancelEndTimeoutForTest = _nativeCancelEndTimeout;

  /// Test seam: a streamed send of [messageJson] on [conv], as a handle's
  /// `chatRawMessage` makes it.
  @visibleForTesting
  Stream<String> sendForTest(
    Pointer<LiteRtLmConversation> conv,
    String messageJson, {
    String? jsonSchema,
    Constraint? constraint,
    SendOptions options = SendOptions.none,
  }) => _sendMessageStreamRawOn(
    conv,
    messageJson,
    thinking: false,
    constraint:
        constraint ??
        (jsonSchema == null ? null : Constraint.jsonSchema(jsonSchema)),
    options: options,
  );

  /// Test seam at the native send boundary, shared by native handles and the
  /// virtual multiplexer. It observes the schema that would be installed on
  /// the optional args without loading a native library.
  @visibleForTesting
  NativeTurnStream<Pointer<LiteRtLmConversation>> Function(
    Pointer<LiteRtLmConversation> conv,
    String? jsonSchema,
  )?
  structuredSendForTest;

  /// Test seam: the optional args of the last send built through
  /// [structuredSendForTest], as a description of what native would get.
  @visibleForTesting
  SendOptions? lastSendOptionsForTest;

  /// Test seam at the raw conversation-create boundary. It is below every
  /// native and virtual rebuild caller, so tests observe the schema actually
  /// handed to conversation creation.
  @visibleForTesting
  Future<Pointer<LiteRtLmConversation>> Function(
    String? messagesJson,
    String? jsonSchema,
  )?
  structuredCreateForTest;

  /// Test seam: the `extra_context` JSON the last conversation create hands
  /// `litert_lm_conversation_config_set_extra_context` (null: none), also
  /// recorded under [structuredCreateForTest], which skips the setter itself.
  @visibleForTesting
  String? lastCreateExtraContextForTest;

  /// Test seam for virtual sessions' per-turn benchmark snapshot.
  @visibleForTesting
  BenchmarkInfo Function(Pointer<LiteRtLmConversation> conv)? metricsForTest;

  /// Test seam: whether a send on [conv] has started (`_sentConvs`).
  @visibleForTesting
  bool hasSentForTest(Pointer<LiteRtLmConversation> conv) =>
      _sentConvs.contains(conv);

  Object? _nativeTurnStallError;
  final Completer<Object> _nativeTurnStall = Completer<Object>();

  void _markNativeTurnStalled(Object error) {
    if (_nativeTurnStallError != null) return;
    _nativeTurnStallError = error;
    _nativeTurnStall.complete(error);
  }

  @visibleForTesting
  void markNativeTurnStalledForTest(Object error) =>
      _markNativeTurnStalled(error);

  Future<void> _acquireNativeMutex() async {
    final stalled = _nativeTurnStallError;
    if (stalled != null) throw stalled;
    await acquireUntilAbort(_nativeMutex, _nativeTurnStall.future);
    final stalledAfterWait = _nativeTurnStallError;
    if (stalledAfterWait != null) {
      _nativeMutex.release();
      throw stalledAfterWait;
    }
  }

  Future<T> _protectNativeMutex<T>(FutureOr<T> Function() body) async {
    await _acquireNativeMutex();
    try {
      return await body();
    } finally {
      _nativeMutex.release();
    }
  }

  /// Test seam: what a handle's `close` does to its conversation.
  @visibleForTesting
  void releaseConversationForTest(Pointer<LiteRtLmConversation> conv) =>
      _turns.release(conv);

  /// Test seam: what a handle's `cancel` does to its active native turn.
  @visibleForTesting
  void cancelConversationForTest(Pointer<LiteRtLmConversation> conv) =>
      _cancelOn(conv);

  /// Exercises the same provider guard and binding call used by conversation
  /// creation without requiring a native engine.
  @visibleForTesting
  void constraintProviderForTest(
    Pointer<LiteRtLmConversationConfig> config,
    String? jsonSchema,
  ) => _setConstraintProvider(
    config,
    jsonSchema == null ? null : Constraint.jsonSchema(jsonSchema),
  );

  /// Exercises the same per-send constraint guard and binding call as a real
  /// streamed send.
  @visibleForTesting
  void constraintForTest(
    Pointer<LiteRtLmConversationOptionalArgs> args,
    String? jsonSchema,
  ) => _setConstraint(
    args,
    jsonSchema == null ? null : Constraint.jsonSchema(jsonSchema),
  );

  /// Test seam: whether the loaded library has the section 16 rewind.
  @visibleForTesting
  set hasTurnRewindForTest(bool value) => _hasTurnRewind = value;

  /// Test seam: whether the loaded library has the section 23 turn-end record.
  @visibleForTesting
  set hasTurnEndRecordForTest(bool value) => _hasTurnEndRecord = value;

  /// Test seam: [_rewindStoppedTurnOn] on [conv].
  @visibleForTesting
  Future<StoppedTurnRewind> rewindForTest(Pointer<LiteRtLmConversation> conv) =>
      _rewindStoppedTurnOn(conv, (
        json: '[]',
        extraContext: null,
        visualTokenBudget: null,
      ));

  /// Test seam: [_executor].
  @visibleForTesting
  ExecutorConversation<Pointer<LiteRtLmConversation>> get executorForTest =>
      _executor;

  /// The loaded model's file and context window, for [_prefillRoomOn].
  String? _modelPath;
  int? _maxTokens;

  /// The loaded bundle's prefill lengths, read on first use.
  Future<List<int>>? _prefillLengths;

  /// The loaded bundle's linear attention state, read on first use by the
  /// legacy [createConversation].
  Future<bool?>? _linearAttentionState;

  /// Reads whether the model at a path keeps linear attention state; a test
  /// seam.
  @visibleForTesting
  Future<bool> Function(String path) linearAttentionStateReader =
      readLiteRtLmHasLinearAttentionState;

  /// Test seam: the backend and file of a loaded engine, without one.
  @visibleForTesting
  void loadedModelForTest({required String backend, String? modelPath}) {
    _backend = backend;
    _modelPath = modelPath;
    _linearAttentionState = null;
  }

  /// The thinking token budget each send with thinking on carries
  /// (`LiteRtLmEngine.thinkingTokenBudget`), set by [initialize]; null sends
  /// none.
  int? get thinkingTokenBudget => _thinkingTokenBudget;
  int? _thinkingTokenBudget;

  bool _warnedNpuSampling = false;
  // Holding a reference prevents the proxy DynamicLibrary from being GC'd
  // while function pointers obtained via lookupFunction are still in use.
  // ignore: unused_field
  DynamicLibrary? _proxyLib;

  /// `stream_proxy_create_v1` (a session's streams), `stream_proxy_create_v2`
  /// (a conversation's sends) and the accessors every stream is created with.
  _ProxyCreateDart? _proxyCreate;
  _ProxyCreateV2Dart? _proxyCreateV2;
  Pointer<Void> _chunkGetText = nullptr;
  Pointer<Void> _chunkGetError = nullptr;
  Pointer<Void> _chunkIsFinal = nullptr;
  Pointer<Void> _chunkGetFinishReason = nullptr;
  Pointer<Void> _chunkGetExecutorStatsJson = nullptr;
  List<String> _missingChunkAccessors = const [];

  /// The loaded libLiteRtLm exports
  /// `litert_lm_conversation_rewind_cancelled_turn` (`patch_c_api.sh` section
  /// 16); false on one built before it.
  bool _hasTurnRewind = false;

  /// The loaded libLiteRtLm exports `litert_lm_conversation_get_last_turn_end`
  /// (`patch_c_api.sh` section 23). The release gate requires it; a local
  /// build without it leaves [_lastTurnEnds] empty instead of failing turns.
  bool _hasTurnEndRecord = false;

  /// Bumped by [shutdown], so a check that awaited across a shutdown and a
  /// new engine does not take the new engine's conversation for its own.
  int _engineGeneration = 0;

  /// How the last send on each live conversation ended (§23's record, read
  /// when the send's final or error chunk arrives), with the absl status it
  /// ended with.
  final Map<Pointer<LiteRtLmConversation>, ({NativeLastTurnEnd end, int code})>
  _lastTurnEnds = {};

  /// Conversations on which a send has started, so that a refused send can
  /// say whether it was the first.
  final Set<Pointer<LiteRtLmConversation>> _sentConvs = {};
  _ProxyFreeStringDart? _proxyFreeString;

  /// `stream_proxy_destroy_v2`, for the proxies of both create entries: frees
  /// the proxy of a send LiteRT-LM refused (no callback ever comes for it).
  void Function(Pointer<Void> proxy)? _proxyDestroy;
  Pointer<LiteRtLmEngine>? _engine;

  /// The Intel NPU weight banks this engine's load wrote, held until
  /// [shutdown] deletes the engine (intel_weight_banks.dart).
  IntelWeightBankClaim? _intelBanks;
  bool _isInitialized = false;
  String? _nativeLogPath;

  /// Where this client's part of the shared native log starts: every client
  /// in the process writes to the one redirected file, so a client reads
  /// only what was written since it started its engine, and never truncates.
  int _nativeLogOffset = 0;

  /// The redirected native log, shared by every client in the isolate: the
  /// redirect is process-wide, so it runs once.
  static String? _sharedNativeLogPath;
  static bool _stderrRedirectTried = false;

  /// Backend the engine was initialised with, as the wire string ('cpu' /
  /// 'gpu' / 'npu'). Read only to warn that the NPU executor discards sampler
  /// params — it must never gate what we send again.
  String? _backend;

  /// The activation wire value this engine was created with (0 = float32;
  /// null: the bundle's own) and why the engine chose it, for a failed turn's
  /// message.
  int? _activationDataType;
  GpuActivationReason? _gpuActivationReason;

  /// The message of a streamed turn on this engine that native failed with
  /// [nativeError]: [streamFailureMessage] for the backend and activation the
  /// engine was created with.
  @visibleForTesting
  String streamFailureFor(String nativeError) => streamFailureMessage(
    nativeError: nativeError,
    backend: _backend,
    activationDataType: _activationDataType,
    gpuActivationReason: _gpuActivationReason,
    android: androidForTest ?? Platform.isAndroid,
  );

  /// Test seam: whether [streamFailureFor] words its hint for Android; null
  /// asks the platform.
  @visibleForTesting
  bool? androidForTest;

  /// Conversation creates, and rewinds of a stopped turn, currently suspended
  /// across an `await`.
  ///
  /// `litert_lm_conversation_create` and
  /// `litert_lm_conversation_rewind_cancelled_turn` run on a spawned isolate,
  /// so the calling isolate's event loop is free for the duration — long
  /// enough for [shutdown] to delete the conversation or run
  /// `litert_lm_engine_delete` while native code is still dereferencing them.
  /// [shutdown] waits for this to reach zero before it closes anything, and
  /// creates re-check [_isShuttingDown] before publishing anything.
  int _createsInFlight = 0;
  Completer<void>? _createsQuiescent;
  bool _isShuttingDown = false;

  void _enterCreate() => _createsInFlight++;

  void _exitCreate() {
    if (--_createsInFlight == 0) {
      _createsQuiescent?.complete();
      _createsQuiescent = null;
    }
  }

  /// Runs [body] while [shutdown] is held off. Everything the create publishes
  /// (the conversation pointer, its handle) must happen inside [body];
  /// [shutdown] may proceed the moment it returns.
  Future<T> _guardCreate<T>(Future<T> Function() body) async {
    if (_isShuttingDown) {
      throw StateError(
        'Client is shutting down; cannot create or rewind a conversation, '
        'or score options',
      );
    }
    _enterCreate();
    try {
      return await body();
    } finally {
      _exitCreate();
    }
  }

  /// All live conversation handles created on this client. Closed in bulk
  /// by [shutdown]. Each handle removes itself on its own [close].
  final Set<LiteRtLmConversationHandle> _handles = {};

  /// Every conversation pointer currently alive (minted by
  /// [_createRawConversation], removed by [_deleteConversation]). [_cancelOn]
  /// consults this before dereferencing a pointer: a raw-stream or virtual-turn
  /// onCancel can fire after model/handle/engine teardown already freed the
  /// conversation, and cancelling a dangling pointer is a use-after-free SIGSEGV
  /// in native `Conversation::CancelProcess` (#379). A freed conversation is not
  /// in this set, so the late cancel no-ops.
  ///
  /// ABA note — this is keyed on the raw pointer *address*, so it DOWNGRADES,
  /// not eliminates, the hazard: if the allocator re-mints a conversation at a
  /// just-freed address, a stale `_cancelOn` for the old one would cancel the
  /// NEW one (a wrong-target cancel, not a UAF). That window stays closed today
  /// only because every create and every raw-stream cancel is serialized under
  /// [_nativeMutex], and internal consumers use `await for` (no deferred
  /// `subscription.cancel()`). Keep that discipline. A generation-keyed map
  /// (`Map<Pointer,int>`, id captured per onCancel) would make it structural.
  final Set<Pointer<LiteRtLmConversation>> _liveConvs = {};

  /// Test seam (read-only): is this conversation currently tracked as live?
  @visibleForTesting
  bool isConversationLiveForTest(Pointer<LiteRtLmConversation> conv) =>
      _liveConvs.contains(conv);

  /// The live conversations created with LiteRT-LM's channel-content filter
  /// on ([liteRtLmFiltersChannelContent]): only there does native put a
  /// completed reply back into the KV cache after its last chunk, so only
  /// their turns settle ([_settleCompletedTurn]).
  final Set<Pointer<LiteRtLmConversation>> _filteringConvs = {};

  /// Live conversations whose last settle failed: native may still run on
  /// them, or their KV cache may lack the reply, so their handle rebuilds
  /// them from history at the next turn ([needsRebuildAfterSettle]).
  final Set<Pointer<LiteRtLmConversation>> _unsettledConvs = {};

  /// Test seam: seed a live conversation without a native engine — mirrors the
  /// registration [_createRawConversation] performs, the channel-content
  /// filter on when [filtersChannelContent].
  @visibleForTesting
  void registerLiveForTest(
    Pointer<LiteRtLmConversation> conv, {
    bool filtersChannelContent = false,
  }) {
    _liveConvs.add(conv);
    if (filtersChannelContent) _filteringConvs.add(conv);
  }

  /// Test seam: drive the real [_deleteConversation] without a native binding.
  @visibleForTesting
  void deleteConversationForTest(Pointer<LiteRtLmConversation> conv) =>
      _deleteConversation(conv);

  /// Test seam: stand in for the bindings [_ensureBindings] would load, so
  /// [initialize] runs on a host with no native library, and every native
  /// call the calling isolate makes resolves through [bindings]' lookup,
  /// where a test can see it.
  @visibleForTesting
  set bindingsForTest(LiteRtLmBindings bindings) => _bindings = bindings;

  /// Backing handle for the legacy single-conversation API
  /// ([createConversation] / [closeConversation] / [chat] / etc.). Kept so
  /// existing single-session call sites work unchanged while the new
  /// handle-based multi-session path is wired up.
  LiteRtLmConversationHandle? _legacyHandle;

  /// Serializes native send_message / send_message_stream calls across
  /// conversations. The LiteRT-LM C API is not documented as reentrant on
  /// one engine — two conversations generating at once could race inside
  /// liblitert_lm. The mutex makes concurrent sessions safe (each waits
  /// its turn); it is uncontended when only one session is active, so the
  /// single-session fast path pays only an acquire/release on an empty
  /// lock. Cancel does NOT take the lock — it must interrupt an in-flight
  /// streaming call.
  final Mutex _nativeMutex = Mutex();

  /// Reads back the native log file (set by stream_proxy_redirect_stderr) and
  /// pipes its contents through the runtime log in 800-char chunks. Surfaces
  /// absl/glog output (model load timing, accelerator init, sampler dlopen,
  /// KV-cache prefill, etc.) that's redirected to a file by
  /// [stream_proxy_redirect_stderr] and wouldn't otherwise reach the Flutter
  /// console / test harness.
  ///
  /// Called automatically after every successful and failed engine_create
  /// (debug builds only) so timing breakdowns are visible in `flutter run`.
  /// Also exposed publicly via [dumpNativeLog] for callers that want to dump
  /// at arbitrary points (e.g. after prefill, after a slow generate).
  ///
  /// Prints only what was written since this client's previous dump. The
  /// file is shared by every engine in the process and is never truncated,
  /// so with several engines open their lines can interleave.
  void dumpNativeLog() => _dumpNativeLog();

  /// The native log written since [_nativeLogOffset], and the file length it
  /// was read up to; null when there is no log.
  (String, int)? _readNativeLogSinceOffset() {
    final p = _nativeLogPath;
    if (p == null) return null;
    final f = File(p);
    if (!f.existsSync()) return null;
    final bytes = f.readAsBytesSync();
    final from = _nativeLogOffset <= bytes.length ? _nativeLogOffset : 0;
    return (
      utf8.decode(bytes.sublist(from), allowMalformed: true),
      bytes.length,
    );
  }

  void _dumpNativeLog() {
    final p = _nativeLogPath;
    if (p == null) return;
    try {
      final read = _readNativeLogSinceOffset();
      if (read == null) {
        runtimeLog('[LiteRtLmFfi/native] log file missing: $p');
        return;
      }
      final (content, end) = read;
      _nativeLogOffset = end;
      if (content.isEmpty) {
        runtimeLog('[LiteRtLmFfi/native] (no new native log output)');
        return;
      }
      runtimeLog(
        '[LiteRtLmFfi/native] === BEGIN native log ($p, ${content.length} bytes) ===',
      );
      const chunkSize = 800;
      for (var i = 0; i < content.length; i += chunkSize) {
        final end = (i + chunkSize < content.length)
            ? i + chunkSize
            : content.length;
        runtimeLog(content.substring(i, end), verbose: true);
      }
      runtimeLog('[LiteRtLmFfi/native] === END native log ===');
    } catch (e) {
      runtimeLog('[LiteRtLmFfi/native] failed to read $p: $e');
    }
  }

  /// Extracts the first `section_backend_constraint` value from the native SDK
  /// log this engine's create wrote (from [_nativeLogOffset]; another engine
  /// created at the same moment can still write into that window) — the
  /// value is the
  /// lowercase wire backend name (`gpu`/`cpu`/`npu`). Lets an opaque
  /// engine_create failure become an actionable "this model needs a specific
  /// backend" error — e.g. Gemma 4 12B is GPU-only. Returns null when the log
  /// is unavailable (release / Android / Windows, where stderr isn't wired) or
  /// the model declares no constraint.
  String? _backendConstraintFromNativeLog() {
    try {
      final read = _readNativeLogSinceOffset();
      if (read == null) return null;
      final match = RegExp(
        r'section_backend_constraint:\s*(\w+)',
      ).firstMatch(read.$1);
      return match?.group(1);
    } catch (_) {
      return null;
    }
  }

  bool get isInitialized => _isInitialized;

  /// Path to the redirected native stderr log (LiteRT-LM absl/glog output).
  /// Set after [_ensureBindings] runs the stderr redirect; null on platforms
  /// where redirection isn't wired (currently it works on macOS + iOS).
  String? get nativeLogPath => _nativeLogPath;

  /// Resolves the stream-chunk accessors on [lib], the libLiteRtLm this
  /// client drives, for the stream proxies. A name the library does not
  /// export is kept, so the first send can say which one (#453).
  ///
  /// Throws [StateError] for a StreamProxy without one of
  /// [streamProxyV1Entries]: the entries before them typed the accessors the pre-1.0 way, and through them
  /// a C API 1.0 status would read as a NULL text and `is_final` as false.
  void _resolveChunkAccessors(DynamicLibrary proxyLib, DynamicLibrary lib) {
    final missingEntry = streamProxyV1Entries.where(
      (name) => !proxyLib.providesSymbol(name),
    );
    if (missingEntry.isNotEmpty) {
      throw StateError(
        'StreamProxy does not export ${missingEntry.join(', ')}: this native '
        'bundle predates LiteRT-LM C API 1.2, which this '
        'litertlm_dart release needs. A stale local prebuilt under '
        'native/litert_lm/prebuilt/ or in the native cache is the usual cause.',
      );
    }
    Pointer<Void> find(String name, List<String> missing) {
      if (!lib.providesSymbol(name)) {
        missing.add(name);
        return nullptr;
      }
      return lib.lookup<Void>(name);
    }

    final missing = <String>[];
    _chunkGetText = find('litert_lm_stream_chunk_get_text', missing);
    _chunkGetError = find('litert_lm_stream_chunk_get_error', missing);
    _chunkIsFinal = find('litert_lm_stream_chunk_is_final', missing);
    _chunkGetFinishReason = find(
      'litert_lm_stream_chunk_get_finish_reason',
      missing,
    );
    _chunkGetExecutorStatsJson = find(
      'litert_lm_stream_chunk_get_executor_stats_json',
      missing,
    );
    _missingChunkAccessors = missing;
    _proxyCreate = proxyLib
        .lookupFunction<_ProxyCreateNative, _ProxyCreateDart>(
          'stream_proxy_create_v1',
        );
    _proxyCreateV2 = proxyLib
        .lookupFunction<_ProxyCreateV2Native, _ProxyCreateV2Dart>(
          'stream_proxy_create_v2',
        );
  }

  /// Opens every native library the client needs, in the order each platform
  /// requires, and returns the two it binds. Refuses another package's
  /// LiteRT-LM under our library's name with a [StateError]
  /// ([checkOwnLiteRtLmBuild]) before anything is bound to it.
  ///
  /// Static, so that the process's first load can run on a spawned isolate
  /// ([_warmNativeLibraries]), which passes [preload]: it gets every library
  /// right before `DynamicLibrary.open` does, except on Android. On macOS the
  /// handle it returns must be the one the open returns
  /// ([requireSameLoadedLibrary]).
  ///
  /// For [LiteRtLmLibrary.gpuArtisan] it opens this package's libraries as
  /// for any load (StreamProxy, and on Windows and Linux the GPU libraries
  /// Google's library finds already loaded: the shader compiler and Dawn),
  /// then returns Google's library as `lib` ([openGpuArtisanLibrary]).
  static ({DynamicLibrary lib, DynamicLibrary proxyLib}) _openNativeLibraries({
    Pointer<Void>? Function(String path) preload = _preloadNothing,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) {
    try {
      final opened = _openNativeLibrariesUnmarked(preload: preload);
      return switch (library) {
        LiteRtLmLibrary.own => opened,
        LiteRtLmLibrary.gpuArtisan => (
          lib: openGpuArtisanLibrary(),
          proxyLib: opened.proxyLib,
        ),
      };
    } catch (error, stack) {
      // What a failed load throws, marked so Engine.create reports it as a
      // LiteRtLmLibraryException; its type is unchanged for the adapter.
      Error.throwWithStackTrace(markLibraryLoadFailure(error), stack);
    }
  }

  /// Opens this package's own `libLiteRtLm` and `StreamProxy` libraries using
  /// the same loader and build check as engine initialization, for a caller
  /// with no engine (`ModelSync`). A failed load is the public
  /// [LiteRtLmLibraryException], as from `Engine.create`.
  @internal
  static ({DynamicLibrary lib, DynamicLibrary proxyLib})
  openOwnNativeLibraries({
    @visibleForTesting
    ({DynamicLibrary lib, DynamicLibrary proxyLib}) Function() open =
        _openNativeLibraries,
  }) {
    try {
      return open();
    } on LibraryLoadFailure catch (error, stack) {
      Error.throwWithStackTrace(
        LiteRtLmLibraryException(error.loadMessage),
        stack,
      );
    }
  }

  static ({DynamicLibrary lib, DynamicLibrary proxyLib})
  _openNativeLibrariesUnmarked({
    Pointer<Void>? Function(String path) preload = _preloadNothing,
  }) {
    final DynamicLibrary lib;
    final DynamicLibrary proxyLib;
    if (Platform.isIOS) {
      // On iOS, Native Assets bundles dylibs in Frameworks/ inside Runner.app.
      // The host app's Xcode project must also copy raw lib*.dylib files
      // alongside the .framework bundles (see "Setup LiteRT-LM iOS" build
      // phase in example/ios/Runner.xcodeproj/project.pbxproj) — needed
      // because gpu_registry.cc uses relative-basename dlopen which iOS
      // dyld 4 cannot resolve from .framework names alone.
      const libPath = '@executable_path/Frameworks/LiteRtLm.framework/LiteRtLm';
      preload(libPath);
      lib = requireOwnLiteRtLmBuild(DynamicLibrary.open(libPath), libPath);
      const proxyPath =
          '@executable_path/Frameworks/StreamProxy.framework/StreamProxy';
      preload(proxyPath);
      proxyLib = DynamicLibrary.open(proxyPath);
    } else if (Platform.isMacOS && liteRtLmOutsideFlutter) {
      // A plain Dart program: its code assets (macos_load_error.dart);
      // refused, naming why, before anything is loaded when there are none
      // or they are an older release's build (a preload of the framework's
      // name could load a stray copy). Absolute paths, so the preload and the
      // open are one image; checked all the same.
      final assets = macOSCodeAssetsHere;
      final dir = switch (assets) {
        MacOSPlainDartAssets(:final dir) => dir,
        _ => throw ArgumentError(macOSCodeAssetsRefusal(assets)),
      };
      final libPath = '$dir/$macOSLiteRtLmAssetFile';
      final preloadedAssetLib = preload(libPath);
      lib = requireOwnLiteRtLmBuild(
        openMacOSLiteRtLm(codeAssets: () => assets),
        libPath,
      );
      requireSameLoadedLibrary(preloadedAssetLib, lib, libPath);
      final assetProxyPath = '$dir/$macOSStreamProxyAssetFile';
      final preloadedAssetProxy = preload(assetProxyPath);
      proxyLib = DynamicLibrary.open(assetProxyPath);
      requireSameLoadedLibrary(preloadedAssetProxy, proxyLib, assetProxyPath);
    } else if (Platform.isMacOS) {
      // Relative paths: dyld resolves the preload's through its caller's and
      // the main executable's rpaths, the open's through FlutterMacOS's, so
      // the two are checked to be one image.
      final preloadedLib = preload(macOSLiteRtLmFramework);
      lib = requireOwnLiteRtLmBuild(
        openMacOSLiteRtLm(),
        macOSLiteRtLmFramework,
      );
      requireSameLoadedLibrary(preloadedLib, lib, macOSLiteRtLmFramework);
      const proxyPath = 'StreamProxy.framework/StreamProxy';
      final preloadedProxy = preload(proxyPath);
      proxyLib = DynamicLibrary.open(proxyPath);
      requireSameLoadedLibrary(preloadedProxy, proxyLib, proxyPath);
    } else if (Platform.isLinux) {
      // Load order matters: libLiteRt.so must be loaded first with
      // RTLD_GLOBAL so libLiteRtLm.so (built with
      // litert_runtime_link_mode=dynamic) and the WebGPU accelerator can
      // resolve LiteRt* C API symbols
      // against it. StreamProxy exposes a dlopen helper because Dart's
      // DynamicLibrary.open uses RTLD_LOCAL which hides symbols.
      //
      // Native Assets places .so files in <bundle>/lib/. Dart's
      // DynamicLibrary.open finds them by basename via Flutter-set RPATH,
      // but a raw C dlopen via stream_proxy_load_global doesn't see that
      // path — pass an absolute path so it resolves regardless of
      // LD_LIBRARY_PATH / RPATH inheritance.
      //
      // A plain Dart program has no bundle: there the code assets' directory
      // (native_asset_dir.dart), and every open takes an absolute path.
      final assetDir = liteRtLmOutsideFlutter ? requireNativeAssetDir() : null;
      final libDir =
          assetDir ?? '${File(Platform.resolvedExecutable).parent.path}/lib';
      // The preload takes the same absolute path, for the same reason: a
      // plain dlopen called from Dart code may not search Flutter's RPATH.
      preload('$libDir/libStreamProxy.so');
      proxyLib = DynamicLibrary.open(
        assetDir == null ? 'libStreamProxy.so' : '$libDir/libStreamProxy.so',
      );
      final loadGlobal = proxyLib
          .lookupFunction<
            Pointer Function(Pointer<Utf8>),
            Pointer Function(Pointer<Utf8>)
          >('stream_proxy_load_global');
      // Preload sequence:
      // - libLiteRt.so first (provides LiteRt C API used by the WebGPU
      //   accelerator at registration)
      // - libLiteRtWebGpuAccelerator.so so gpu_registry.cc:162 can find it
      //   via the loader's already-loaded modules table when it does
      //   basename-only dlopen
      // - libLiteRtLm.so itself
      //
      // libLiteRtTopKWebGpuSampler.so is intentionally NOT preloaded:
      // its Create() holds a process-static wgpu::Instance and rejects
      // any second engine_create with `wgpu::Instance already set`,
      // making model swap and multi-session tests impossible. With the
      // sampler not preloaded, sampler_factory.cc:443's dlopen returns
      // Unavailable and the factory falls back to the static / CPU
      // sampler chain — inference itself still runs on the GPU
      // accelerator, only the per-token argmax happens on CPU
      // (negligible perf hit, ~1-5ms/token).
      // A plain Dart program says why a preload failed; a Flutter app's
      // loads stay as they were.
      final dlerror = assetDir == null ? null : _dlerrorFunction();
      for (final name in linuxGlobalLibraries) {
        final fullPath = '$libDir/$name';
        final pathPtr = fullPath.toNativeUtf8();
        final handle = loadGlobal(pathPtr);
        calloc.free(pathPtr);
        if (handle == nullptr) {
          throw Exception(
            'Failed to load $fullPath with RTLD_GLOBAL${_dlerrorSuffix(dlerror)}',
          );
        }
      }
      // Already loaded by the RTLD_GLOBAL chain above: a reference count.
      preload('$libDir/libLiteRtLm.so');
      final libPath = assetDir == null
          ? 'libLiteRtLm.so'
          : '$libDir/libLiteRtLm.so';
      lib = requireOwnLiteRtLmBuild(DynamicLibrary.open(libPath), libPath);
    } else if (Platform.isWindows) {
      // Preload LiteRt.dll first so the WebGPU accelerator can resolve the
      // LiteRt* C API through the process module list (mirrors the
      // Linux/Android RTLD_GLOBAL pattern). No GPU sampler ships since
      // native-v0.19.0-a (patch_c_api.sh section 20: CPU sampling on
      // Windows), so none is preloaded: windowsPreloadLibraries must name only
      // files of the Windows archive (test/windows_preload_test.dart). StreamProxy.dll goes
      // through the std-handle realignment, before any static-CRT DLL loads
      // (windows_std_handles.dart).
      //
      // A plain Dart program has no bundle: there every library is opened by
      // its absolute path in the code assets' directory
      // (native_asset_dir.dart), and the preloads go through LoadLibraryExW
      // with the flag stream_proxy_load_global passes, which takes a path
      // outside the ANSI code page (the user's profile, for `dart run`). It
      // also loads the shader compiler and Dawn, which an app has beside its
      // executable (preloadWindowsGpuAssets).
      final assetDir = liteRtLmOutsideFlutter ? requireNativeAssetDir() : null;
      String bundled(String name) =>
          assetDir == null ? name : nativeAssetPath(assetDir, name);
      proxyLib = openBundledWindowsLibrary(
        bundled('StreamProxy.dll'),
        preload: preload,
      );
      final loadGlobal = proxyLib
          .lookupFunction<
            Pointer Function(Pointer<Utf8>),
            Pointer Function(Pointer<Utf8>)
          >('stream_proxy_load_global');
      if (assetDir != null) preloadWindowsGpuAssets(assetDir);
      for (final name in windowsPreloadLibraries) {
        if (assetDir != null) {
          try {
            loadWindowsAssetWithItsDirectory(bundled(name));
          } on ArgumentError catch (e, stack) {
            Error.throwWithStackTrace(
              Exception('Failed to preload ${bundled(name)}: ${e.message}'),
              stack,
            );
          }
          continue;
        }
        final pathPtr = name.toNativeUtf8();
        final handle = loadGlobal(pathPtr);
        calloc.free(pathPtr);
        if (handle == nullptr) {
          throw Exception('Failed to preload $name (LoadLibraryEx)');
        }
      }
      final libPath = bundled('LiteRtLm.dll');
      // Already loaded by the preloads above: a reference count.
      preload(libPath);
      lib = requireOwnLiteRtLmBuild(DynamicLibrary.open(libPath), libPath);
    } else if (Platform.isAndroid) {
      // LiteRT-LM ships native libs only for android_arm64 — bail with a
      // typed message before dlopen surfaces a generic ENOENT on x86_64
      // emulators / armeabi-v7a devices (#250).
      if (Abi.current() != Abi.androidArm64) {
        throw UnsupportedError(
          'LiteRT-LM requires an arm64-v8a Android device (got '
          '${Abi.current()}): it ships no other Android ABI. Run on an '
          'arm64-v8a device or an Apple Silicon emulator.',
        );
      }
      // No [preload] on Android. The first open of libLiteRtLm has to stay
      // the strict default-scope one below (#447). And bionic files a library
      // in the linker namespace of the code that calls dlopen: a non-leaf FFI
      // dlopen from Dart code (JIT code belongs to no library) could land
      // libStreamProxy.so, and through it libLiteRtLm, in another namespace
      // than DynamicLibrary.open's, which would then load a second copy. (In
      // AOT the caller is libapp.so, probably the same namespace, but that is
      // not measured; keep the preload off for release builds too.) The long
      // load is a non-leaf FFI call here already: stream_proxy_load_global.
      proxyLib = DynamicLibrary.open('libStreamProxy.so');
      // Load LiteRtLm into the default search scope, as every release since
      // #447 has. Its one verified consumer was the StreamProxy of
      // native-v0.18.0-e and earlier, whose ABI probe resolved the v0.15 chunk
      // accessors through dlsym(RTLD_DEFAULT); Dart's DynamicLibrary.open uses
      // RTLD_LOCAL, which hides them. stream_proxy_create2 (required since
      // native-v0.18.0-f) is handed the accessors and does not look, so the
      // default scope is kept only until a device run shows the plain open is
      // equivalent for every entry point. Measured on the shipped android_arm64 bundle, the GPU
      // and OpenCL accelerators have zero undefined LiteRt* symbols, and the
      // TopK samplers resolve theirs through DT_NEEDED, not RTLD_DEFAULT.
      //
      // Shared with the embeddings/speech entry point (litert_bindings.dart)
      // because the two race for "first to open", and the loser used to decide
      // the outcome silently. The helper also verifies the load rather than
      // trusting a non-NULL handle — see its header and #447.
      const libPath = 'libLiteRtLm.so';
      lib = requireOwnLiteRtLmBuild(
        openLiteRtLmRequiringDefaultScope(libPath),
        libPath,
      );
    } else {
      throw UnsupportedError(
        'Platform not supported for FFI: ${Platform.operatingSystem}',
      );
    }
    return (lib: lib, proxyLib: proxyLib);
  }

  static Pointer<Void>? _preloadNothing(String path) => null;

  /// The libraries a spawned isolate has loaded for this one.
  static final Set<LiteRtLmLibrary> _librariesWarm = {};

  /// Pays the process's first load of the native libraries on a spawned
  /// isolate. Libraries are loaded per process, not per isolate, so the open
  /// in [_ensureBindings] then finds every one mapped and costs a reference
  /// count, instead of mapping and relocating them (and, on Android, the
  /// default-scope check) on the calling isolate.
  ///
  /// Each library goes to the platform's own loader first, through
  /// [preloadNativeLibrary]. `DynamicLibrary.open` runs the loader in the
  /// VM's own state, which is not a safepoint (`Ffi_dl_open` in the Dart VM),
  /// so a garbage collection on the calling isolate, in the same group,
  /// waited for the whole load: 171-174 ms of LiteRtLm on an M3 Max. A
  /// non-leaf FFI call enters a safepoint for its duration. On Linux and
  /// Windows the heavy loads (LiteRt, the accelerators, LiteRtLm) were such
  /// calls already (stream_proxy_load_global), so the preload adds only
  /// StreamProxy there; the gain is on iOS and macOS. A
  /// load that throws leaves the flag unset, so the next initialize tries
  /// again.
  static Future<void> _warmNativeLibraries(LiteRtLmLibrary library) async {
    if (_librariesWarm.contains(library)) return;
    final isolateLogLevel = currentRuntimeLogLevel();
    // Top-level variables are per isolate: the warm-up isolate would see the
    // default loader, not one a test set here.
    final preload = preloadNativeLibrary;
    final sw = Stopwatch()..start();
    await offMainIsolate(() {
      runtimeLogLevel = isolateLogLevel;
      _openNativeLibraries(preload: preload, library: library);
    });
    _librariesWarm.add(library);
    runtimeLog(
      '[LiteRtLmFfi/perf] libraries loaded on a spawned isolate: '
      '${sw.elapsedMilliseconds}ms',
    );
  }

  /// Load the native library and create bindings.
  ///
  /// Meant to run after [_warmNativeLibraries], which leaves only a reference
  /// count and symbol lookups to do here.
  void _ensureBindings(LiteRtLmLibrary library) {
    if (_bindings != null) return;

    final loadSw = Stopwatch()..start();
    runtimeLog(
      '[LiteRtLmFfi] Loading native libraries'
      '${library == LiteRtLmLibrary.gpuArtisan ? " (with Google's GPU_ARTISAN library)" : ''}...',
    );
    final (:lib, :proxyLib) = _openNativeLibraries(library: library);

    try {
      _bindings = LiteRtLmBindings(lib);
      _library = library;
      _proxyLib = proxyLib;
      _resolveChunkAccessors(proxyLib, lib);
      _hasTurnRewind = lib.providesSymbol(
        'litert_lm_conversation_rewind_cancelled_turn',
      );
      _hasTurnEndRecord = lib.providesSymbol(
        'litert_lm_conversation_get_last_turn_end',
      );
      if (library == LiteRtLmLibrary.gpuArtisan) {
        noteGpuArtisanLimitsOnce(
          turnEndRecord: _hasTurnEndRecord,
          rewind: _hasTurnRewind,
        );
      }
      // Both stream_proxy_destroy_v1 and stream_proxy_destroy_v2 call proxy_free.
      _proxyDestroy = proxyLib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('stream_proxy_destroy_v2');
      _proxyFreeString = proxyLib
          .lookupFunction<_ProxyFreeStringNative, _ProxyFreeStringDart>(
            'stream_proxy_free_string',
          );
    } catch (error, stack) {
      // A StreamProxy without the entry points above is not a build this
      // release drives.
      _bindings = null;
      Error.throwWithStackTrace(markLibraryLoadFailure(error), stack);
    }

    // Flutter debug builds only: redirect native stderr to a file so we can
    // dump absl/glog output through the runtime log after engine_create
    // failure. Skipped in release builds — production users see crashes via
    // os_log/Crashlytics streams (or systemd journal on Linux); redirecting
    // stderr would silently swallow those — and in a plain Dart program,
    // whose own stderr (and an unhandled exception's trace) would end up in
    // the file for the rest of the process.
    //
    // Linux: flutter test does not surface child-process stderr, so without
    // this Linux integration tests get the same opaque 'Failed to create
    // engine' as iOS without any native diagnostics.
    if (capturesNativeStderr && !_stderrRedirectTried) {
      final int Function(Pointer<Utf8>) redirect;
      try {
        redirect = proxyLib
            .lookupFunction<
              Int32 Function(Pointer<Utf8>),
              int Function(Pointer<Utf8>)
            >('stream_proxy_redirect_stderr');
      } catch (error, stack) {
        // A StreamProxy without it is not a build this release drives; a
        // retry looks it up again.
        _bindings = null;
        Error.throwWithStackTrace(markLibraryLoadFailure(error), stack);
      }
      _stderrRedirectTried = true;
      _nativeLogPath = '${Directory.systemTemp.path}/litertlm_native.log';
      final pathPtr = _nativeLogPath!.toNativeUtf8();
      // The native redirect moves stdout too; put it back, or every print
      // after this load leaves `flutter run` on macOS and Linux.
      final StderrRedirectResult r;
      try {
        r = redirectStderrKeepingStdout(() => redirect(pathPtr));
      } finally {
        calloc.free(pathPtr);
      }
      if (r.restoreError != null) {
        runtimeLog(
          '[LiteRtLmFfi] WARNING: stdout was not restored after the native '
          'log redirect (${r.restoreError}); print output now goes to '
          '$_nativeLogPath',
        );
      }
      final rc = r.rc;
      if (rc != 0) {
        // Log capture is best-effort but its failure makes _dumpNativeLog
        // useless. Surface it instead of silently continuing.
        runtimeLog(
          rc == null
              ? '[LiteRtLmFfi] WARNING: stdout could not be saved, so native '
                    'stderr was not redirected — native log dumps will be empty'
              : '[LiteRtLmFfi] WARNING: stderr redirect failed (rc=$rc) — '
                    'native log dumps will be empty',
        );
        _nativeLogPath = null;
      } else {
        runtimeLog('[LiteRtLmFfi] stderr redirected to $_nativeLogPath');
      }
      _sharedNativeLogPath = _nativeLogPath;
    } else {
      _nativeLogPath = _sharedNativeLogPath;
    }

    runtimeLog(
      '[LiteRtLmFfi/perf] _ensureBindings total: ${loadSw.elapsedMilliseconds}ms',
    );
    runtimeLog('[LiteRtLmFfi] Libraries loaded');
  }

  /// The level the last client in this isolate set, only to say when another
  /// one replaces it: LiteRT-LM keeps one level for the whole process.
  static LiteRtLmLogLevel? _nativeLogLevel;

  /// Records [level], which the engine's isolate sets every time, not only
  /// when it differs from the last one this isolate set: a client on another
  /// isolate may have changed it since.
  static void _noteNativeLogLevel(LiteRtLmLogLevel level) {
    final previous = _nativeLogLevel;
    if (previous != null && previous != level) {
      runtimeLog(
        '[LiteRtLmFfi] nativeLogLevel ${level.name} replaces ${previous.name} '
        'for every LiteRT-LM engine in the process',
      );
    }
    _nativeLogLevel = level;
  }

  /// Initialize the engine with model path and settings.
  ///
  /// [activationDataType] is the C API's number (see
  /// `activationDataTypeWireValue`); null leaves the engine's own choice.
  ///
  /// [nativeLogLevel], when set, is applied with `litert_lm_set_min_log_level`
  /// before the engine is created.
  ///
  /// [thinkingTokenBudget] is what every send with thinking on hands
  /// LiteRT-LM (`LiteRtLmEngine.thinkingTokenBudget`); null sends none.
  ///
  /// [maxTokens] is the `max_num_tokens` sent; null sends none and leaves it
  /// to LiteRT-LM, whose choice the caller expects to be [contextWindow]: the
  /// window turns are accounted against until the executor reports its own.
  ///
  /// [npuDispatch] is what an `npu` [backend] hands LiteRT-LM: the dispatch
  /// directory of the vendor `chooseNpuVendor` chose, prepared by the caller,
  /// and whether that vendor turns the HW mask update path off. Required for
  /// `npu`: the client never picks a vendor itself.
  Future<void> initialize({
    required String modelPath,
    String backend = 'gpu',
    int? maxTokens = 2048,
    int? contextWindow,
    String? cacheDir,
    bool enableVision = false,
    String visionBackend = 'cpu',
    int maxNumImages = 0,
    bool enableAudio = false,
    String audioBackend = 'cpu',
    bool? enableSpeculativeDecoding,
    int? speculativeDecodingMode,
    double? speculativeDecodingLenience,
    List<String>? selectedSignatures,
    int? loraRank,
    int? audioLoraRank,
    int? numThreads,
    int? activationDataType,
    GpuActivationReason? gpuActivationReason,
    NpuDispatch? npuDispatch,
    LiteRtLmLogLevel? nativeLogLevel,
    int? thinkingTokenBudget,
    BenchmarkTokens? benchmarkTokens,
    int? maxVisionTokensPerImage,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) async {
    if (library == LiteRtLmLibrary.gpuArtisan && backend != 'gpu') {
      throw ArgumentError.value(
        backend,
        'backend',
        'GPU_ARTISAN runs on the GPU only',
      );
    }
    if (backend == 'npu' && npuDispatch == null) {
      throw ArgumentError.notNull('npuDispatch');
    }
    // A client binds one library for its life: its engine's handles belong
    // to it.
    if (_bindings != null && library != _library) {
      throw StateError(
        'This client is bound to the ${_library.name} LiteRT-LM library',
      );
    }
    _thinkingTokenBudget = thinkingTokenBudget;
    final initSw = Stopwatch()..start();
    // The process's first load runs on a spawned isolate, so the open in
    // _ensureBindings finds the libraries already mapped.
    if (_bindings == null) await _warmNativeLibraries(library);
    final bindingsSw = Stopwatch()..start();
    _ensureBindings(library);
    _backend = backend;
    _activationDataType = activationDataType;
    _gpuActivationReason = gpuActivationReason;
    // This engine's part of the shared native log starts here.
    final logPath = _nativeLogPath;
    if (logPath != null && File(logPath).existsSync()) {
      _nativeLogOffset = File(logPath).lengthSync();
    }
    // The warm-up above logs its own time.
    runtimeLog(
      '[LiteRtLmFfi/perf] _ensureBindings: ${bindingsSw.elapsedMilliseconds}ms',
    );
    // Log the resolved per-encoder backends: vision/audio follow the bundle
    // (the engine's load plan), independent of the text backend, so this makes
    // the choice visible when diagnosing "why isn't vision using my GPU".
    if (enableVision || enableAudio) {
      runtimeLog(
        '[LiteRtLmFfi] encoders: '
        '${enableVision ? "vision=$visionBackend " : ""}'
        '${enableAudio ? "audio=$audioBackend " : ""}'
        '(text=$backend)',
      );
    }
    if (nativeLogLevel != null) _noteNativeLogLevel(nativeLogLevel);

    final npuDispatchDir = backend == 'npu' ? npuDispatch!.dir : null;

    // The bundle's own sampler: the container header and its LlmMetadata
    // section, a few KB read before the engine exists. A bad or unreadable
    // file is reported, not thrown (see acceptBundleSamplerRead); a bug in the
    // reader throws, before the engine is created.
    final readSw = Stopwatch()..start();
    final samplerRead = await tryReadBundleSampler(modelPath);
    runtimeLog(
      '[LiteRtLmFfi/perf] bundle sampler read: ${readSw.elapsedMilliseconds}ms',
      verbose: true,
    );

    if (activationDataType != null) {
      runtimeLog(
        '[LiteRtLmFfi] activation_data_type=$activationDataType '
        '(${_activationName(activationDataType)}, backend=$backend; only the '
        'GPU executor reads it)',
      );
    }

    // The vendor and the bundle decide (`npuHwMasking`): Intel turns the HW
    // mask update path off, except for a bundle whose NPU-compiled mask graphs
    // are known to be wrong (Intel's public Gemma 4 26B for Panther Lake).
    final useHwMasking = backend == 'npu' ? npuDispatch!.useHwMasking : null;
    final npuFlags = backend == 'npu' ? npuDispatch!.executorFlags : null;
    if (useHwMasking != null) {
      runtimeLog('[LiteRtLmFfi] NPU: use_hw_masking_for_npu=$useHwMasking');
    }
    if (npuFlags != null) {
      runtimeLog(
        '[LiteRtLmFfi] NPU: enable_neon_for_npu_greedy_sampling='
        '${npuFlags.neonGreedySampling} use_hw_cache_update_for_npu='
        '${npuFlags.hwCacheUpdate} use_hw_ple_for_npu=${npuFlags.hwPle}',
      );
    }

    if (npuDispatchDir != null) {
      runtimeLog(
        '[LiteRtLmFfi] NPU ${Platform.operatingSystem}: '
        'dispatch_lib_dir=$npuDispatchDir',
      );
    }

    // #364: on Android, flush the OpenCL command queue every N ops during a
    // GPU prefill so it doesn't starve the Flutter raster/compositor thread.
    // By default LiteRT-LM's OpenCL backend dispatches the ENTIRE graph as one
    // uninterruptible batch (gpu_backend_opencl_litert.cc: "dispatch all
    // kernels in one batch" when kernel_batch_size<=0), so a ~2s prefill
    // freezes the compositor (repro'd on Adreno S23 Ultra: raster p95
    // 6.8ms->123ms). A positive hint_kernel_batch_size inserts a clFlush every
    // N ops, giving the display work interleave points. Upstream auto-applies
    // 4 for "generic" models to ensure smooth UI, but recognized Gemma types
    // aren't generic (engine_settings.cc gates the default on has_generic_model)
    // so gemma4/3/3n get NO flush unless we set it. Measured on dm3q: kb=4
    // (upstream value) still janks (p95 63ms), kb=2 is flat (p95 7.3ms ~=
    // baseline) with no TTFT cost, so 2 — not 4. NOT gpu_context_low_priority:
    // it only reorders cross-context submission (no Adreno preemption of a
    // running dispatch) and measured strictly worse (jank + TTFT both up).
    // Gated to Android: Metal (iOS/macOS) doesn't starve the compositor, and
    // the setter symbol only ships in the Android native rebuild.
    // Google's GPU_ARTISAN library has no such setter (it is this package's
    // patch), and its executor is not the OpenCL one the hint is for.
    final kernelBatchSize = library == LiteRtLmLibrary.gpuArtisan
        ? null
        : kernelBatchSizeFor(backend, isAndroid: Platform.isAndroid);

    // The engine settings and the engine are both made on a spawned isolate:
    // a frame started 98 ms late around the settings create on the calling
    // isolate of an S25 Ultra, and the engine create takes seconds.
    runtimeLog(
      '[LiteRtLmFfi] Creating engine from $modelPath (backend=$backend, maxTokens=${maxTokens ?? "the bundle's"}) ...',
    );
    runtimeLog(
      '[LiteRtLmFfi/perf] === START litert_lm_engine_create (native — settings + model load + accelerator init + KV cache prefill) ===',
    );
    final sw = Stopwatch()..start();
    final engineAddr = await createEngineOffMainIsolate(
      EngineCreateRequest(
        modelPath: modelPath,
        backend: backend,
        maxTokens: maxTokens,
        // The spawned isolate honors the caller's level instead of leaking
        // perf logs at the default.
        logLevel: currentRuntimeLogLevel(),
        // Vision + audio encoders run on visionBackend/audioBackend, NOT the
        // text backend: what the engine's load plan chose from the bundle (the
        // section's backend_constraint, else the NPU it is compiled for, else
        // CPU, because the VISION encoder's STABLEHLO_COMPOSITE ops fail to
        // prepare on the Metal/WebGPU delegates — hard-fails at
        // conversation_create, no fallback; reported on an iPhone, #413).
        visionBackend: enableVision ? visionBackend : null,
        audioBackend: enableAudio ? audioBackend : null,
        cacheDir: cacheDir,
        maxNumImages: maxNumImages,
        enableSpeculativeDecoding: enableSpeculativeDecoding,
        speculativeDecodingMode: speculativeDecodingMode,
        speculativeDecodingLenience: speculativeDecodingLenience,
        selectedSignatures: selectedSignatures,
        loraRank: loraRank,
        audioLoraRank: audioLoraRank,
        numThreads: numThreads,
        activationDataType: activationDataType,
        maxVisionTokensPerImage: maxVisionTokensPerImage,
        nativeLogLevel: nativeLogLevel,
        dispatchLibDir: npuDispatchDir,
        useHwMaskingForNpu: useHwMasking,
        npuExecutorFlags: npuFlags,
        kernelBatchSize: kernelBatchSize,
        // The QNN backend's init fails under the debug VM's SIGPROF sampling
        // on Linux (see withSigprofBlocked); Android's FastRPC client
        // survives it.
        blockSigprof: npuDispatchDir != null && Platform.isLinux,
        // The Intel dispatch writes a bundle's weights to a bank in the temp
        // directory during the create: the ones new after it are this load's.
        // Listed on the create's isolate; claimed here, where the lock handles
        // live as long as the engine.
        listWeightBanks: backend == 'npu' && npuDispatch!.stagesWeightBanks,
        benchmarkPrefillTokens: benchmarkTokens?.prefill,
        benchmarkDecodeTokens: benchmarkTokens?.decode,
        library: library,
      ),
    );
    _engine = Pointer<LiteRtLmEngine>.fromAddress(engineAddr.address);
    if (engineAddr.banks case (:final before, :final after)) {
      // shutdown() released the last engine's claim; a second initialize
      // without it would leak those handles.
      assert(_intelBanks == null);
      final claim = IntelWeightBankClaim.newSince(before, after);
      _intelBanks = claim;
      if (claim.banks.isNotEmpty) {
        runtimeLog(
          '[LiteRtLmFfi] Intel NPU weight bank(s) of this engine: '
          '${claim.banks.join(', ')}',
        );
      }
    }
    sw.stop();
    runtimeLog(
      '[LiteRtLmFfi/perf] === END litert_lm_engine_create: ${sw.elapsedMilliseconds}ms (includes isolate spawn ~50-200ms and the settings) ===',
    );
    runtimeLog(
      '[LiteRtLmFfi] litert_lm_engine_create took ${sw.elapsedMilliseconds}ms',
    );

    if (_engine == null || _engine == nullptr) {
      // Read the model's backend constraint BEFORE _dumpNativeLog() truncates
      // the log. A GPU-only model (e.g. Gemma 4 12B, whose decoder section
      // declares `section_backend_constraint: gpu`) fails engine_create on the
      // CPU backend with an otherwise opaque null — turn that into an
      // actionable error instead of the generic create failure below.
      final constraint = _backendConstraintFromNativeLog();
      _dumpNativeLog();
      final nativeCode = engineAddr.code == 0 ? null : engineAddr.code;
      final nativeMessage = engineAddr.message;
      // A GPU-artisan build fails the same way on every backend, so it is
      // named before a backend constraint it may also declare.
      if (constraint != null &&
          constraint != backend &&
          !isGpuArtisanRefusal(nativeMessage)) {
        throw LiteRtLmEngineCreateException(
          'This .litertlm model requires the "$constraint" backend — it '
          'declares section_backend_constraint: $constraint, but the '
          '"$backend" backend was requested. Load it on the $constraint '
          '(Backend.$constraint()).',
          nativeCode: nativeCode,
          nativeMessage: nativeMessage,
        );
      }
      throw LiteRtLmEngineCreateException(
        engineCreateFailureMessage(
          backend: backend,
          modelPath: modelPath,
          nativeMessage: nativeMessage,
          activationDataType: activationDataType,
          gpuActivationReason: gpuActivationReason,
        ),
        nativeCode: nativeCode,
        nativeMessage: nativeMessage,
      );
    }

    _isInitialized = true;
    acceptBundleSamplerRead(samplerRead);
    final channelWarning = thinkingBudgetChannelWarning(
      _thinkingTokenBudget,
      samplerRead,
      modelPath,
    );
    // A release build is where an uncapped turn gets reported, and
    // runtimeLog is silent there.
    // ignore: avoid_print
    if (channelWarning != null) print(channelWarning);
    runtimeLog(
      '[LiteRtLmFfi/perf] initialize() total: ${initSw.elapsedMilliseconds}ms',
    );
    runtimeLog('[LiteRtLmFfi] Engine initialized successfully');
    _modelPath = modelPath;
    // The window turns are accounted against until the executor reports its
    // own: the one sent, else the one the engine expects LiteRT-LM to choose.
    _maxTokens = maxTokens ?? contextWindow;
    _linearAttentionState = null;

    // Auto-dump the SDK's stderr log after successful engine_create so
    // users can see what happens inside the native call (model load time,
    // accelerator init, sampler dlopen attempts, KV cache prefill, etc.).
    // No-op when stderr redirection isn't wired (release / Android /
    // Windows). Safe to call before _isInitialized was true since the
    // dump only reads a file, doesn't touch native state.
    _dumpNativeLog();
  }

  /// Keeps the bundle-sampler [read] for the engine just created and says what
  /// it gave. A failed read is not thrown: the engine works, and sessions
  /// still get the family defaults. It is printed, because a release build is
  /// where a wrong sampler gets reported and runtimeLog is silent there.
  @visibleForTesting
  void acceptBundleSamplerRead(BundleSamplerRead read) {
    _bundleSamplerRead = read;
    _promptTemplateOverride = promptTemplateOverrideFor(read.jinjaTemplate);
    if (_promptTemplateOverride != null) {
      runtimeLog(
        '[LiteRtLmFfi] the bundle embeds litert-community\'s Gemma 4 chat '
        'template; conversations render LiteRT-LM\'s canonical one '
        '(gemma4_chat_template.dart)',
      );
    }
    final error = read.error;
    if (error == null) {
      final sampler = read.sampler;
      runtimeLog(
        '[LiteRtLmFfi] bundle sampler: ${sampler.isEmpty ? 'none' : sampler}',
      );
      return;
    }
    runtimeLog('[LiteRtLmFfi] bundle sampler read failed: $error');
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: could not read the sampler this '
      '.litertlm file ships, so sessions that set no sampling use the model '
      'family defaults instead. ${error.split('\n').first}',
    );
  }

  /// Says that the NPU executor decodes greedily when a conversation or a
  /// session (Engine.createSession) of an NPU engine sends a sampler the
  /// caller set ([explicit]): the executor argmaxes regardless, so the caller
  /// is told rather than left believing a seed or temperature took hold. Only
  /// for a sampler the caller set: the defaults are not greedy, and warning
  /// on every NPU context would train people to ignore it. Printed once per
  /// engine: a release build is where it gets reported, and runtimeLog is
  /// silent there.
  void noteNpuSampling(Sampler sampling, {required bool explicit}) {
    if (_backend != 'npu' || !explicit || _warnedNpuSampling) return;
    _warnedNpuSampling = true;
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: NPU backend: sampler params '
      '($sampling) are sent but the NPU executor decodes greedily and never '
      'reads them, so output is deterministic argmax. Use '
      'the CPU or the GPU if you need sampling. Shown once per '
      'engine.',
    );
  }

  /// Activates one adapter, [loraPath] or [audioLoraPath] (the other null),
  /// on this engine with a throwaway conversation and deletes it: LiteRT-LM
  /// activates an audio adapter when a conversation is created, and a text
  /// adapter at the conversation's first use, which counting its tokens is.
  ///
  /// Returns LiteRT-LM's failure to activate the adapter, or null when it
  /// activated: for an audio adapter a failed create, for a text adapter a
  /// failed count. LiteRT-LM may then keep an id for the file that it cannot
  /// use again. Throws anything else, among it a failed create of a text
  /// adapter's conversation, after which LiteRT-LM has not activated the
  /// adapter, so a retry is safe. A failure to close the throwaway
  /// conversation is printed, so it never hides the activation's outcome.
  ///
  /// Null, with no conversation created, on a client that never loaded
  /// libLiteRtLm: it has no native engine, so there is nothing to activate.
  /// A client that loaded it and was shut down still creates the throwaway
  /// conversation, and that create throws.
  Future<({LiteRtLmNativeException error, StackTrace stack})?> activateLora({
    String? loraPath,
    String? audioLoraPath,
    required Sampler sampling,
  }) async {
    if ((loraPath == null) == (audioLoraPath == null)) {
      throw ArgumentError('activateLora activates one adapter at a time');
    }
    // No libLiteRtLm loaded, so no native engine and nothing to activate.
    // Not keyed on the engine: shutdown() keeps the bindings, so a shut-down
    // client still reaches the create below and throws.
    if (_bindings == null) return null;
    final LiteRtLmConversationHandle probe;
    try {
      // No messages, system message or tools: a create that prefills would
      // activate a text adapter inside the create, where its failure is not
      // told from a failed create.
      probe = await createConversationHandle(
        sampling: sampling,
        samplingExplicit: false,
        multimodalOrder: MediaOrder.imagesAudioText,
        filterChannelContent: false,
        extras: ConversationExtras(
          loraPath: loraPath,
          audioLoraPath: audioLoraPath,
        ),
      );
    } on LiteRtLmNativeException catch (e, stack) {
      if (audioLoraPath != null) return (error: e, stack: stack);
      rethrow;
    }
    try {
      if (loraPath == null) return null;
      probe._assertOpen();
      try {
        await _activateTextLoraOn(probe._conversation!);
      } on LiteRtLmNativeException catch (e, stack) {
        return (error: e, stack: stack);
      }
      return null;
    } finally {
      try {
        await probe.close();
      } on Object catch (e, stack) {
        // ignore: avoid_print
        print(
          '[litertlm_dart] WARNING: the conversation that activated the LoRA '
          'adapter ${loraPath ?? audioLoraPath} could not be closed: $e\n'
          '$stack',
        );
      }
    }
  }

  /// Counts [conv]'s tokens, which switches the executor to it and so
  /// activates its text adapter, on a spawned isolate: a switch copies the
  /// outgoing conversation's KV cache and the adapter's tensors are uploaded
  /// in the same call. Under [_nativeMutex], as [_kvTokenCountOn], and with
  /// [shutdown] held off until the spawned call returns, as [_sessionCall]:
  /// the conversation and the engine must outlive it.
  Future<void> _activateTextLoraOn(Pointer<LiteRtLmConversation> conv) =>
      _guardCreate(
        () => _protectNativeMutex(() async {
          _liveBindingsFor(conv);
          final failure = await conversationTokenCountOff(
            conversationAddr: conv.address,
            library: _library,
          );
          if (failure != null) throw LiteRtLmNativeException(failure);
        }),
      );

  /// Create a new conversation handle with optional system message and
  /// tools. Each call gives an independent native conversation; the caller
  /// owns the handle and must call [LiteRtLmConversationHandle.close].
  ///
  /// [messagesJson] optionally seeds the conversation with prior turns
  /// (a JSON array of `{role, content}` objects), as when a conversation is
  /// rebuilt from its history. When null the conversation starts empty.
  ///
  /// [sampling] is already resolved by the model layer, which knows the
  /// model's family; [samplingExplicit] says whether the caller set any of it.
  ///
  /// [multimodalOrder] is where the handle's messages put their media around
  /// the text — the model's own, resolved by the model layer too.
  ///
  /// [filterChannelContent] is false unless the model is known to rewind
  /// ([liteRtLmFiltersChannelContent]), which the model layer knows.
  Future<LiteRtLmConversationHandle> createConversationHandle({
    String? systemMessage,
    String? toolsJson,
    String? messagesJson,
    required Sampler sampling,
    required bool samplingExplicit,
    int? maxOutputTokens,
    required MediaOrder multimodalOrder,
    Constraint? constraint,
    required bool filterChannelContent,
    ConversationExtras extras = ConversationExtras.none,
  }) {
    // The handle must be registered before the guard lifts: otherwise shutdown()
    // can clear _handles between the create and the add, leaving a live
    // conversation on a deleted engine that nothing will ever close.
    return _guardCreate(() async {
      // Serialize the native create against generation and any other create on
      // this engine. The engine is non-reentrant; the virtual path and
      // generation already hold _nativeMutex, but this path did not — and
      // once the create runs on a spawned isolate it can race them on the
      // shared engine pointer.
      // `protect` releases on every path (_createRawConversation can throw).
      // Only the native create is guarded; handle registration below is
      // pure-Dart bookkeeping and must stay inside _guardCreate, not the mutex.
      final conv = await _protectNativeMutex(
        () => _createRawConversation(
          systemMessage: systemMessage,
          toolsJson: toolsJson,
          messagesJson: messagesJson,
          sampling: sampling,
          samplingExplicit: samplingExplicit,
          maxOutputTokens: maxOutputTokens,
          constraint: constraint,
          filterChannelContent: filterChannelContent,
          extras: extras,
        ),
      );
      runtimeLog('[LiteRtLmFfi] Conversation created');
      final handle = LiteRtLmConversationHandle._(
        this,
        conv,
        multimodalOrder,
        constraint,
      );
      _handles.add(handle);
      return handle;
    });
  }

  /// Create a raw native conversation pointer with the given config.
  ///
  /// Shared by [createConversationHandle] (which wraps it in a tracked
  /// [LiteRtLmConversationHandle]) and the virtual-session multiplexer
  /// ([startVirtualTurn]) which owns the pointer's lifecycle directly and
  /// does not register a handle. Lock-free — callers that need
  /// serialization (the multiplexer) hold [_nativeMutex] around it.
  Future<Pointer<LiteRtLmConversation>> _createRawConversation({
    String? systemMessage,
    String? toolsJson,
    String? messagesJson,
    required Sampler sampling,
    required bool samplingExplicit,
    int? maxOutputTokens,
    Constraint? constraint,
    required bool filterChannelContent,
    ConversationExtras extras = ConversationExtras.none,
  }) async {
    final testCreate = structuredCreateForTest;
    if (testCreate == null) _assertInitialized();
    final b = _bindings!;
    late final Pointer<LiteRtLmConversationConfig> convConfig;
    final extraContext = conversationCreateContext(
      extras,
      templateOverride: _promptTemplateOverride,
      bundleTemplate: _bundleSamplerRead.jinjaTemplate,
      filterChannelContent: filterChannelContent,
    );
    final extraContextJson = extraContext.isEmpty
        ? null
        : jsonEncode(extraContext);
    lastCreateExtraContextForTest = extraContextJson;

    if (testCreate != null) {
      convConfig = Pointer.fromAddress(0x30);
    } else {
      // Always send a sampler, already resolved (caller, then the bundle's own,
      // then the family, then the fallback). A session config without one makes
      // LiteRT-LM copy the bundle's sampler WHOLE, or fall back to greedy when
      // the bundle has none (engine_settings.cc MaybeUpdateAndValidate), so a
      // caller's single field could not be merged with the bundle's others.
      //
      // LiteRT-LM v0.14.0: litert_lm_conversation_config_create() takes no
      // arguments — session_config, system message, tools, and messages are
      // attached afterwards via the litert_lm_conversation_config_set_*
      // setter chain built below. This is now real upstream API; the old
      // 6-arg overload from the now-deleted
      // native/litert_lm/patch_c_api.sh ("PATCH: 6-arg overload") is gone.
      void check(String call, int code) =>
          checkLiteRtLmSetter(call, code, b.lastError);
      final sessionConfig = createLiteRtLm(
        'litert_lm_session_config_create',
        b.litert_lm_session_config_create,
        b.lastError,
      );
      try {
        // Sampler params go to every backend, NPU included.
        //
        // We used to skip this whole chain when the backend was NPU, citing a May
        // measurement against LiteRT-LM 032334d8 where GetSamplerBackend() did
        // `sampler_backend = backend` and then required CPU or GPU.
        //
        // Traced at the shipped pin v0.16.0 (924e79c9), that reason was never the
        // operative one: `GetSamplerBackend(LlmExecutorSettings)` is only reachable
        // from LlmLiteRtCompiledModelExecutorBase, and the NPU executor
        // (LlmLiteRtNpuCompiledModelExecutor) does not derive from it. The real
        // situation is simpler and worse — the NPU executor stores sampler_params_
        // and never reads it; every Decode() path calls ApplyGreedySampling, a
        // plain argmax. So NPU accepts the params because it discards them.
        //
        // Sending them anyway is harmless and correct the day upstream implements
        // NPU sampling. But the caller must not be left thinking they took effect,
        // which is why the warning below exists — dropping the old guard also
        // dropped the only signal the user had.
        //
        // Sampler TYPE is a separate question: at 5e0d86b only TopP (=2) was
        // implemented at engine level, with types 1 (TopK) and 3 (Greedy) rejected
        // as "UNIMPLEMENTED: Sampler type: N not implemented yet". We still send
        // TopP unconditionally and pass top_k as a hint, which native honours.
        // At v0.18.0 the CPU sampler factory still rejects TOP_K and GREEDY
        // (sampler_factory.cc), so a bundle declaring either is sent as TOP_P too.
        final samplerParams = createLiteRtLm<LiteRtLmSamplerParams>(
          'litert_lm_sampler_params_create',
          (out) => b.litert_lm_sampler_params_create(
            LiteRtLmSamplerType.kLiteRtLmSamplerTypeTopP, // always TopP
            out,
          ),
          b.lastError,
        );
        try {
          check(
            'litert_lm_sampler_params_set_top_k',
            b.litert_lm_sampler_params_set_top_k(samplerParams, sampling.topK),
          );
          check(
            'litert_lm_sampler_params_set_top_p',
            b.litert_lm_sampler_params_set_top_p(samplerParams, sampling.topP),
          );
          check(
            'litert_lm_sampler_params_set_temperature',
            b.litert_lm_sampler_params_set_temperature(
              samplerParams,
              sampling.temperature,
            ),
          );
          check(
            'litert_lm_sampler_params_set_seed',
            b.litert_lm_sampler_params_set_seed(
              samplerParams,
              sampling.randomSeed,
            ),
          );
          check(
            'litert_lm_session_config_set_sampler_params',
            b.litert_lm_session_config_set_sampler_params(
              sessionConfig,
              samplerParams,
            ),
          );
        } finally {
          b.litert_lm_sampler_params_delete(samplerParams);
        }

        noteNpuSampling(sampling, explicit: samplingExplicit);

        // Optional per-session cap on how many tokens are *generated* (output),
        // independent of the engine's context window (maxTokens / KV-cache). This
        // is what callers usually want when they say "limit the response length".
        //
        // This was skipped on NPU too, "for the same reason as sampler params".
        // It was never measured — the reason was borrowed from the guard above by
        // analogy, and an output cap has nothing to do with sampling. Exercised
        // 2026-08-15 on Intel Lunar Lake NPU: accepted and honoured. Passing it
        // unconditionally, because silently ignoring a documented parameter is
        // worse than the failure the guard was imagining.
        if (maxOutputTokens != null) {
          check(
            'litert_lm_session_config_set_max_output_tokens',
            b.litert_lm_session_config_set_max_output_tokens(
              sessionConfig,
              maxOutputTokens,
            ),
          );
        }
        final speculative = extras.speculativeDecoding;
        if (speculative != null) {
          _setSessionSpeculativeDecoding(sessionConfig, speculative, check);
        }
        for (final (name, path, set) in [
          (
            'litert_lm_session_config_set_lora_path',
            extras.loraPath,
            b.litert_lm_session_config_set_lora_path,
          ),
          (
            'litert_lm_session_config_set_audio_lora_path',
            extras.audioLoraPath,
            b.litert_lm_session_config_set_audio_lora_path,
          ),
        ]) {
          if (path == null) continue;
          final pathPtr = path.toNativeUtf8();
          try {
            check(name, set(sessionConfig, pathPtr.cast()));
          } finally {
            malloc.free(pathPtr);
          }
        }

        // No-argument create + setter chain: the session config carries
        // everything the native side needs.
        convConfig = createLiteRtLm(
          'litert_lm_conversation_config_create',
          b.litert_lm_conversation_config_create,
          b.lastError,
        );
        // A caller's chatTemplate (applyConversationExtras) replaces the
        // bundle's template itself, so the override is not set under it.
        final templatePtr = extras.chatTemplate == null
            ? _promptTemplateOverride?.toNativeUtf8()
            : null;
        final systemPtr = systemMessage?.toNativeUtf8();
        final toolsPtr = toolsJson?.toNativeUtf8();
        final messagesPtr = messagesJson?.toNativeUtf8();
        final extraContextPtr = extraContextJson?.toNativeUtf8();
        try {
          check(
            'litert_lm_conversation_config_set_session_config',
            b.litert_lm_conversation_config_set_session_config(
              convConfig,
              sessionConfig,
            ),
          );
          if (templatePtr != null) {
            check(
              'litert_lm_conversation_config_set_prompt_template',
              b.litert_lm_conversation_config_set_prompt_template(
                convConfig,
                templatePtr.cast(),
              ),
            );
          }
          if (systemPtr != null) {
            check(
              'litert_lm_conversation_config_set_system_message',
              b.litert_lm_conversation_config_set_system_message(
                convConfig,
                systemPtr.cast(),
              ),
            );
          }
          if (toolsPtr != null) {
            check(
              'litert_lm_conversation_config_set_tools',
              b.litert_lm_conversation_config_set_tools(
                convConfig,
                toolsPtr.cast(),
              ),
            );
            check(
              'litert_lm_conversation_config_set_enable_constrained_decoding',
              b.litert_lm_conversation_config_set_enable_constrained_decoding(
                convConfig,
                true,
              ),
            );
          }
          if (messagesPtr != null) {
            check(
              'litert_lm_conversation_config_set_messages',
              b.litert_lm_conversation_config_set_messages(
                convConfig,
                messagesPtr.cast(),
              ),
            );
          }
          if (extraContextPtr != null) {
            check(
              'litert_lm_conversation_config_set_extra_context',
              b.litert_lm_conversation_config_set_extra_context(
                convConfig,
                extraContextPtr.cast(),
              ),
            );
          }
          applyConversationExtras(b, convConfig, extras);
        } catch (_) {
          b.litert_lm_conversation_config_delete(convConfig);
          rethrow;
        } finally {
          if (templatePtr != null) calloc.free(templatePtr);
          if (systemPtr != null) calloc.free(systemPtr);
          if (toolsPtr != null) calloc.free(toolsPtr);
          if (messagesPtr != null) calloc.free(messagesPtr);
          if (extraContextPtr != null) calloc.free(extraContextPtr);
        }
      } finally {
        b.litert_lm_session_config_delete(sessionConfig);
      }
    }

    final Pointer<LiteRtLmConversation> conv;
    final ({int address, int code, String? message}) created;
    try {
      _setConstraintProvider(convConfig, constraint);
      _setChannelContentFilter(convConfig, filter: filterChannelContent);
      if (testCreate != null) {
        conv = await testCreate(messagesJson, constraint?.text);
        created = (address: conv.address, code: 0, message: null);
      } else {
        created = await _createConversationOffMainIsolate(
          engineAddr: _engine!.address,
          configAddr: convConfig.address,
          library: _library,
        );
        conv = Pointer<LiteRtLmConversation>.fromAddress(created.address);

        // The await above yielded the event loop for the whole native round trip.
        // _guardCreate keeps shutdown() from deleting the engine meanwhile, but a
        // shutdown may now be queued behind us — in which case this conversation
        // must not escape. The engine is still alive here, so deleting is safe.
        if (_isShuttingDown || _engine == null) {
          // Not published yet (not in _liveConvs), so delete it directly.
          if (conv != nullptr) b.litert_lm_conversation_delete(conv);
          throw StateError('Client shut down while creating a conversation');
        }
      }
    } finally {
      // Isolate.run can throw (isolate spawn failure under memory pressure,
      // dlopen/lookupFunction failure in the fresh isolate). Without this the
      // config leaks on that path.
      if (testCreate == null) {
        b.litert_lm_conversation_config_delete(convConfig);
      }
    }

    if (conv == nullptr) {
      _dumpNativeLog();
      // With tools the runtime also builds a constraint for tool calls, and
      // that is the usual culprit here: FunctionGemma's constraint provider
      // accepts only a SentencePiece tokenizer, so a bundle exported with a
      // Hugging Face tokenizer cannot open a conversation with tools at all.
      final status =
          '(${liteRtLmStatusName(created.code)}'
          '${created.message == null ? '' : ': ${created.message}'})';
      throw LiteRtLmNativeException(
        toolsJson == null
            ? 'Failed to create conversation $status'
            : 'Failed to create conversation with tools $status. Tool calls '
                  'run with constrained decoding; for FunctionGemma that needs '
                  'the .litertlm to carry a SentencePiece tokenizer, and a '
                  'bundle exported with a Hugging Face tokenizer cannot '
                  'provide one.',
      );
    }

    // A create may prefill its seeded messages on the executor.
    _executor.unknown();
    _liveConvs.add(conv); // #379: track liveness so late cancels can't UAF
    if (filterChannelContent) _filteringConvs.add(conv);
    return conv;
  }

  void _setConstraintProvider(
    Pointer<LiteRtLmConversationConfig> config,
    Constraint? constraint,
  ) {
    if (constraint == null) return;
    final b = _bindings!;
    checkLiteRtLmSetter(
      'litert_lm_conversation_config_set_constraint_provider',
      b.litert_lm_conversation_config_set_constraint_provider(
        config,
        LiteRtLmConstraintProviderType
            .kLiteRtLmConstraintProviderTypeLlGuidance,
      ),
      b.lastError,
    );
  }

  /// Sets [mode] on a session config through a speculative decoding config.
  void _setSessionSpeculativeDecoding(
    Pointer<LiteRtLmSessionConfig> sessionConfig,
    SpeculativeDecodingConfig speculative,
    void Function(String name, int code) check,
  ) {
    final b = _bindings!;
    final config = createLiteRtLm(
      'litert_lm_speculative_decoding_config_create',
      b.litert_lm_speculative_decoding_config_create,
      b.lastError,
    );
    try {
      // A mode left null inherits the engine's: native keeps a field that is
      // not set (`litert_lm_session_config_set_speculative_decoding_config`),
      // as Kotlin's and Swift's conversation configs leave it.
      applySpeculativeDecodingFields(
        b,
        config,
        mode: speculative.mode?.index,
        lenience: speculative.lenience,
      );
      check(
        'litert_lm_session_config_set_speculative_decoding_config',
        b.litert_lm_session_config_set_speculative_decoding_config(
          sessionConfig,
          config,
        ),
      );
    } finally {
      b.litert_lm_speculative_decoding_config_delete(config);
    }
  }

  /// Turns off LiteRT-LM's channel filter when [filter] is false; when true
  /// the native default (on) is left alone. Why, and what it costs:
  /// [liteRtLmFiltersChannelContent].
  void _setChannelContentFilter(
    Pointer<LiteRtLmConversationConfig> config, {
    required bool filter,
  }) {
    if (filter) return;
    final b = _bindings!;
    checkLiteRtLmSetter(
      'litert_lm_conversation_config_set_filter_channel_content_from_kv_cache',
      b.litert_lm_conversation_config_set_filter_channel_content_from_kv_cache(
        config,
        false,
      ),
      b.lastError,
    );
  }

  void _setConstraint(
    Pointer<LiteRtLmConversationOptionalArgs> args,
    Constraint? constraint,
  ) {
    if (constraint == null) return;
    final b = _bindings!;
    final schemaPtr = constraint.text.toNativeUtf8();
    try {
      checkLiteRtLmSetter(
        'litert_lm_conversation_optional_args_set_constraint',
        b.litert_lm_conversation_optional_args_set_constraint(
          args,
          constraint.regex
              ? LiteRtLmConstraintType.kLiteRtLmConstraintTypeRegex
              : LiteRtLmConstraintType.kLiteRtLmConstraintTypeJsonSchema,
          schemaPtr.cast(),
        ),
        b.lastError,
      );
    } finally {
      calloc.free(schemaPtr);
    }
  }

  Pointer<LiteRtLmConversationOptionalArgs> _createOptionalArgs({
    required bool thinking,
    required Constraint? constraint,
    SendOptions options = SendOptions.none,
  }) {
    final testSend = structuredSendForTest != null;
    // The test seam stands in for native: no bindings are needed then.
    final b = testSend ? null : _bindings!;
    final optionalArgs = b == null
        ? Pointer<LiteRtLmConversationOptionalArgs>.fromAddress(0x40)
        : createLiteRtLm(
            'litert_lm_conversation_optional_args_create',
            b.litert_lm_conversation_optional_args_create,
            b.lastError,
          );
    try {
      if (b != null) {
        applyThinkingTokenBudget(
          b,
          optionalArgs,
          thinking: thinking,
          budget: options.thinkingTokenBudget ?? thinkingTokenBudget,
        );
        applySendOptions(b, optionalArgs, options);
      } else {
        lastSendOptionsForTest = options;
      }
      _setConstraint(optionalArgs, constraint);
      return optionalArgs;
    } catch (_) {
      b?.litert_lm_conversation_optional_args_delete(optionalArgs);
      rethrow;
    }
  }

  /// Whether the loaded model keeps linear attention state, read from its file
  /// on first use; null when there is no model or the file could not be read.
  Future<bool?> _loadedLinearAttentionState() {
    final path = _modelPath;
    if (path == null) return Future.value();
    return _linearAttentionState ??= () async {
      try {
        return await linearAttentionStateReader(path);
      } on LiteRtLmBundleException catch (e) {
        runtimeLog('[LiteRtLmFfi] linear attention state of $path unread: $e');
      } on FileSystemException catch (e) {
        runtimeLog('[LiteRtLmFfi] linear attention state of $path unread: $e');
      }
      return null;
    }();
  }

  /// Legacy single-conversation create. Closes the previous legacy
  /// conversation (if any) and opens a fresh one stored in [_legacyHandle].
  /// Kept for backward compat — new code should use
  /// [createConversationHandle] and own the handle directly.
  Future<void> createConversation({
    String? systemMessage,
    String? toolsJson,
    required Sampler sampling,
  }) async {
    _legacyHandle?.close();
    final handle = await createConversationHandle(
      systemMessage: systemMessage,
      toolsJson: toolsJson,
      sampling: sampling,
      samplingExplicit: true,
      multimodalOrder: MediaOrder.imagesAudioText,
      // This raw path has no model layer, so the client reads the loaded
      // bundle itself.
      filterChannelContent: liteRtLmFiltersChannelContent(
        npu: _backend == 'npu',
        linearAttentionState: await _loadedLinearAttentionState(),
        hasTools: toolsJson != null,
      ),
    );
    // A shutdown that landed while we were suspended already closed this handle
    // (it was registered in _handles inside the guard). Publishing it would
    // leave a closed conversation reachable on a torn-down client.
    if (handle.isClosed) {
      throw StateError('Client shut down while creating a conversation');
    }
    _legacyHandle = handle;
  }

  /// Build the JSON message for the Conversation API.
  ///
  /// Format: `{"role": "user", "content": [{"type": "text", "text": "..."}]}`
  /// Supports multiple images via `imagesBytes` list, kept in their order.
  /// [order] puts the images and the audio before or after the text; on the
  /// same side the images come first. The text part is always sent, empty or
  /// not.
  static String buildMessageJson(
    String text, {
    List<Uint8List>? imagesBytes,
    Uint8List? audioBytes,
    MediaOrder order = MediaOrder.imagesAudioText,
  }) {
    final before = <Map<String, dynamic>>[];
    final after = <Map<String, dynamic>>[];
    List<Map<String, dynamic>> side(MediaSide position) =>
        position == MediaSide.beforeText ? before : after;
    for (final imageBytes in imagesBytes ?? const <Uint8List>[]) {
      side(
        order.images,
      ).add({'type': 'image', 'blob': base64Encode(imageBytes)});
    }
    if (audioBytes != null) {
      side(
        order.audio,
      ).add({'type': 'audio', 'blob': base64Encode(audioBytes)});
    }
    return jsonEncode({
      'role': 'user',
      'content': [
        ...before,
        {'type': 'text', 'text': text},
        ...after,
      ],
    });
  }

  /// Serialize a message history into the `messages_json` array the
  /// conversation config accepts as a preface. Each entry is a whole
  /// Conversation API message — user and assistant text, an assistant turn
  /// with `tool_calls`, a role-`tool` result. Used by the virtual-session
  /// multiplexer to rebuild a session's full context in one prefill when
  /// switching the single live conversation.
  ///
  /// Verified honored by the patched native (a `messages_json` preface with
  /// a prior user+assistant turn lets the model recall it).
  static String buildHistoryJson(List<Map<String, Object?>> messages) =>
      jsonEncode(messages);

  /// Extract text from a LiteRT-LM JSON response chunk
  /// ([extractResponseText], held equal to core's `SdkTextExtractor`, which
  /// the web `@litert-lm/core` path uses, so both engines map identical
  /// chunks to text the same way).
  static String extractTextFromResponse(String jsonStr) =>
      extractResponseText(jsonStr);

  /// Legacy: streaming chat on the implicit [_legacyHandle] conversation.
  Stream<String> chat(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) {
    _assertConversation();
    return _legacyHandle!.chat(
      text,
      imageBytes: imageBytes,
      audioBytes: audioBytes,
      enableThinking: enableThinking,
    );
  }

  /// Legacy: raw streaming chat on the implicit [_legacyHandle] conversation.
  Stream<String> chatRaw(
    String text, {
    List<Uint8List>? imageBytes,
    Uint8List? audioBytes,
    bool enableThinking = false,
  }) {
    _assertConversation();
    return _legacyHandle!.chatRaw(
      text,
      imageBytes: imageBytes,
      audioBytes: audioBytes,
      enableThinking: enableThinking,
    );
  }

  /// Send a raw JSON message on the given conversation and get a streaming
  /// response. Holds [_nativeMutex] until native has ended the generation —
  /// not until the consumer stops listening — so the next native call on this
  /// engine never runs under it. [onEnded] hears how native ended it.
  Stream<String> _sendMessageStreamRawOn(
    Pointer<LiteRtLmConversation> conv,
    String messageJson, {
    String? extraContext,
    required bool thinking,
    Constraint? constraint,
    SendOptions options = SendOptions.none,
    void Function(NativeTurnEnd how)? onEnded,
  }) {
    final stalled = _nativeTurnStallError;
    if (stalled != null) return Stream<String>.error(stalled);
    return heldUntilNativeEnd(_nativeMutex, () {
      final stalledAfterWait = _nativeTurnStallError;
      if (stalledAfterWait != null) throw stalledAfterWait;
      final send = _doSendMessageStreamRawOn(
        conv,
        messageJson,
        extraContext: extraContext,
        thinking: thinking,
        constraint: constraint,
        options: options,
      );
      if (onEnded != null) unawaited(send.turn.ended.then(onEnded));
      return send;
    }, abort: _nativeTurnStall.future);
  }

  /// The single native conversation currently materialized for the
  /// virtual-session multiplexer. On the backends where several live
  /// conversations were not verified (`liteRtLmOpenSessionBacking`; on
  /// LiteRT-LM 0.18 every backend, upstream #966) virtual sessions share it
  /// and take turns: it is torn down and rebuilt, seeded with the active
  /// session's history, on a session switch, the first turn, after a stop,
  /// and on every MediaTek fresh-conversation turn. null when no virtual turn
  /// is in flight.
  Pointer<LiteRtLmConversation>? _virtualConv;

  /// Run one turn for a virtual session, holding [_nativeMutex] for the whole
  /// turn so no other virtual session can swap the live conversation out from
  /// under it.
  ///
  /// The turn is: tear down the previously-active virtual conversation (if
  /// any), create a fresh one seeded with [historyJson] (a `messages_json`
  /// preface that replays this session's prior user+assistant turns — proven
  /// honored by the patched native), then stream the response for
  /// [messageJson]. The conversation is left live after the stream so a
  /// follow-up turn on the SAME session can reuse it without a rebuild; only a
  /// turn on a DIFFERENT session pays the teardown+replay cost.
  ///
  /// [conversationToken] identifies the virtual session. When it equals the
  /// token that built [_virtualConv], the existing live conversation is
  /// reused (cheap same-session follow-up), unless [freshConversation] (the
  /// MediaTek NPU, LiteRT-LM #4256). Otherwise it's rebuilt.
  /// True while a virtual turn holds [_nativeMutex] and is actively streaming.
  /// Lets [releaseVirtualConversation] (a session closing mid-generation) defer
  /// the native teardown instead of deleting the pointer out from under the
  /// live stream (use-after-free).
  bool _virtualTurnInFlight = false;

  /// Set when a virtual turn is cancelled mid-generation. A cancelled
  /// conversation answers every later message with nothing, so cleanup must
  /// rewind it before releasing the mutex, or leave it for a rebuild.
  bool _virtualConvStopped = false;

  /// Set when a completed virtual turn may not have settled
  /// ([_markUnsettled]: a stop that reached native before the end-of-turn
  /// chunk, or a failed settle): the refill may have been cancelled while
  /// native records the turn completed, so a rewind would report
  /// [StoppedTurnRewind.notCancelled] and keep a conversation whose next send
  /// fails. Unlike [_virtualConvStopped], no rewind clears it; only the
  /// rebuild at the next turn does.
  bool _virtualConvUnsettled = false;

  /// The exact exchange a stopped virtual turn asks native rewind to put back.
  /// A null [StoppedExchange.json] means Rule A: take the user message back
  /// too.
  final Map<Object, StoppedExchange> _virtualStoppedExchanges = {};

  /// Completed by the virtual handle once it has assembled the partial reply.
  /// The native mutex stays held until then, so another session cannot replace
  /// the conversation before its exact stopped exchange is rewound.
  final Map<Object, Completer<void>> _virtualStoppedExchangeReady = {};

  /// Token of a session that asked to release the live conversation while a
  /// turn was in flight. The teardown is deferred to the turn's cleanup.
  Object? _pendingReleaseToken;

  /// Virtual sessions that have closed. A close can land while the session's
  /// turn is queued on [_nativeMutex], before that token owns [_virtualConv],
  /// so [releaseVirtualConversation] cannot identify a native pointer to
  /// cancel or delete yet. The queued turn checks this tombstone immediately
  /// after it acquires the mutex and again after an asynchronous create.
  final Set<Object> _releasedVirtualTokens = {};

  /// Virtual turns stopped while they are still waiting for the mutex or
  /// creating their shared conversation. There is no native operation to
  /// cancel yet, so the turn consumes this marker before it sends.
  final Set<Object> _pendingVirtualStops = {};

  /// Turns waiting for, or holding, the virtual-session mutex per token. This
  /// bounds [_releasedVirtualTokens]: the close tombstone is forgotten after
  /// every already-started turn of that closed handle has drained.
  final Map<Object, int> _virtualTurnCounts = {};

  /// Started virtual turns that have not reached their native send yet. Unlike
  /// [_virtualTurnCounts], this excludes a native turn that ended but whose
  /// stream cleanup is still draining, so a late consumer-cancel cannot leave
  /// a stop marker for the next turn.
  final Map<Object, int> _virtualTurnsBeforeSend = {};

  Stream<String> startVirtualTurn({
    required Object conversationToken,
    required String messageJson,
    required List<Map<String, Object?>> history,
    String? systemMessage,
    String? toolsJson,
    required Sampler sampling,
    required bool samplingExplicit,
    String? extraContext,
    required bool thinking,
    int? maxOutputTokens,
    Constraint? constraint,
    required bool filterChannelContent,
    SendOptions options = SendOptions.none,
    ConversationExtras extras = ConversationExtras.none,
    bool freshConversation = false,
  }) {
    // StreamController (not async*) so the mutex release is tied to the native
    // turn's end — done, error, or a cancel that native has finished — and not
    // to the consumer. An async* generator's finally only runs when the
    // consumer drains the stream, so an abandoned stream would hold the mutex
    // forever and deadlock every other session; releasing at the consumer's
    // cancel instead lets the next turn start under a task still running.
    final controller = StreamController<String>();
    var mutexHeld = false;
    var cleanedUp = false;
    StreamSubscription<String>? inner;
    // Set by onCancel. If the consumer cancels while onListen is still awaiting
    // the mutex or the conversation create, `inner` is null so the cancel can't
    // reach it — and onListen would otherwise resume and start a generation
    // nobody is listening to. onListen checks this before starting the turn.
    var cancelledByConsumer = false;
    var reachedNativeSend = false;

    void leaveBeforeSend() {
      if (reachedNativeSend) return;
      reachedNativeSend = true;
      final turnsLeft = (_virtualTurnsBeforeSend[conversationToken] ?? 1) - 1;
      if (turnsLeft == 0) {
        _virtualTurnsBeforeSend.remove(conversationToken);
      } else {
        _virtualTurnsBeforeSend[conversationToken] = turnsLeft;
      }
    }

    Future<void> releaseAndCleanup() async {
      if (cleanedUp) return;
      cleanedUp = true;
      leaveBeforeSend();
      // Generation has ended. A rewind below registers its own operation in
      // [_turns], which releaseVirtualConversation also checks before delete.
      _virtualTurnInFlight = false;
      // An unsettled conversation is rebuilt at the next turn whatever a
      // rewind says ([_virtualConvUnsettled]): no rewind is worth its prefill.
      if (_virtualConvStopped &&
          !_virtualConvUnsettled &&
          _virtualActiveToken == conversationToken &&
          !_releasedVirtualTokens.contains(conversationToken)) {
        final ready = _virtualStoppedExchangeReady[conversationToken];
        if (ready != null) {
          await ready.future.timeout(
            _virtualStoppedExchangeTimeout,
            onTimeout: () {},
          );
        }
        final exchange = _virtualStoppedExchanges.remove(conversationToken);
        if (exchange != null) {
          try {
            final rewind = await _rewindStoppedTurnLocked(
              _virtualConv!,
              exchange,
            );
            if (rewind == StoppedTurnRewind.rewound ||
                (rewind == StoppedTurnRewind.notCancelled &&
                    exchange.json != null)) {
              _virtualConvStopped = false;
              runtimeLog(
                '[FfiInferenceModel] rewound the conversation after a '
                'stopped turn or a full context',
              );
            }
          } catch (e) {
            // ignore: avoid_print
            print(
              '[litertlm_dart] could not rewind the stopped '
              'virtual conversation ($e); rebuilding it',
            );
          }
        }
        _virtualStoppedExchangeReady.remove(conversationToken);
      }
      // A close can land while this turn creates its conversation. At that
      // point releaseVirtualConversation saw another token as active; delete
      // the newly-created conversation here before handing the mutex on.
      if (_releasedVirtualTokens.contains(conversationToken) &&
          _virtualActiveToken == conversationToken) {
        final conv = _virtualConv;
        if (conv != null) {
          _deleteConversation(conv);
          _virtualConv = null;
          _virtualActiveToken = null;
        }
      }
      // Honor a teardown that a closing session deferred while we held the lock.
      if (_pendingReleaseToken != null) {
        final pending = _pendingReleaseToken;
        _pendingReleaseToken = null;
        if (_virtualActiveToken == pending) {
          final conv = _virtualConv;
          if (conv != null) {
            _deleteConversation(conv);
            _virtualConv = null;
            _virtualActiveToken = null;
          }
        }
      }
      if (mutexHeld) {
        mutexHeld = false;
        _nativeMutex.release();
      }
      final turnsLeft = (_virtualTurnCounts[conversationToken] ?? 1) - 1;
      if (turnsLeft == 0) {
        _virtualTurnCounts.remove(conversationToken);
        _releasedVirtualTokens.remove(conversationToken);
        _pendingVirtualStops.remove(conversationToken);
        _virtualStoppedExchanges.remove(conversationToken);
        _virtualStoppedExchangeReady.remove(conversationToken);
      } else {
        _virtualTurnCounts[conversationToken] = turnsLeft;
      }
    }

    controller.onListen = () async {
      _virtualTurnCounts.update(
        conversationToken,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      _virtualTurnsBeforeSend.update(
        conversationToken,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      // A turn that fails before its send has no end of its own: never read
      // the session's previous end or metrics for it.
      _virtualTurnEnds[conversationToken] = null;
      _virtualMetrics[conversationToken] = null;
      _virtualBenchmarks[conversationToken] = null;
      try {
        await _acquireNativeMutex();
        mutexHeld = true;
        _virtualTurnInFlight = true;
        if (_releasedVirtualTokens.contains(conversationToken)) {
          throw LiteRtLmTurnClosedException();
        }
        if (_pendingVirtualStops.remove(conversationToken)) {
          await releaseAndCleanup();
          if (!controller.isClosed) await controller.close();
          return;
        }
        final rebuildingStoppedConversation =
            _virtualConvStopped || _virtualConvUnsettled;
        if (_virtualActiveToken != conversationToken ||
            _virtualConv == null ||
            rebuildingStoppedConversation ||
            freshConversation) {
          // Switching sessions (or first turn, or the turn after a stop, or
          // every turn where a conversation answers one message only,
          // [freshConversation]): drop the old live conversation and rebuild
          // one replaying this session's history as a preface.
          _virtualConvStopped = false;
          _virtualConvUnsettled = false;
          _virtualStoppedExchanges.remove(conversationToken);
          _virtualStoppedExchangeReady.remove(conversationToken);
          final old = _virtualConv;
          if (old != null) {
            _deleteConversation(old);
            _virtualConv = null;
          }
          final historyJson = history.isEmpty
              ? null
              : buildHistoryJson(history);
          // Both fields are published inside the guard body: assigning them in
          // the await's continuation would let shutdown() delete the engine
          // first, leaving _virtualConv pointing at a conversation whose engine
          // is gone — which releaseAndCleanup() would then try to delete.
          await _guardCreate(() async {
            final create = virtualCreateForTest;
            final conv = create != null
                ? await create(historyJson)
                : await _createRawConversation(
                    systemMessage: systemMessage,
                    toolsJson: toolsJson,
                    messagesJson: historyJson,
                    sampling: sampling,
                    samplingExplicit: samplingExplicit,
                    maxOutputTokens: maxOutputTokens,
                    constraint: constraint,
                    filterChannelContent: filterChannelContent,
                    extras: extras,
                  );
            _virtualConv = conv;
            _virtualActiveToken = conversationToken;
          });
          if (rebuildingStoppedConversation) {
            runtimeLog(
              '[FfiInferenceModel] rebuilt the conversation after a stopped '
              'turn or a full context (${history.length} messages replayed)',
            );
          }
        }
        // Conversation creation yields to the event loop. A close during that
        // await must still prevent the send and tear down what was just made.
        if (_releasedVirtualTokens.contains(conversationToken)) {
          throw LiteRtLmTurnClosedException();
        }
        if (_pendingVirtualStops.remove(conversationToken)) {
          await releaseAndCleanup();
          if (!controller.isClosed) await controller.close();
          return;
        }
        // _guardCreate above yields the event loop, so a shutdown() queued
        // behind us can delete _virtualConv before we get here. Surface it as a
        // clean "closed" error instead of a Null-check-operator crash.
        if (_isShuttingDown || _virtualConv == null) {
          throw StateError('Client is shutting down; conversation was closed');
        }
        // A cancel that landed during the mutex wait or the create above left
        // `inner` null, so it never reached native. Don't start an orphan turn
        // for a consumer that is already gone — release and close instead.
        if (cancelledByConsumer) {
          await releaseAndCleanup();
          if (!controller.isClosed) await controller.close();
          return;
        }
        final conv = _virtualConv!;
        // No await separates this from registering the native turn. Until its
        // spawned isolate enters the C send, that turn itself retains a stop;
        // see NativeTurn.nativeStartPending.
        leaveBeforeSend();
        final send =
            virtualSendForTest?.call(conv) ??
            _doSendMessageStreamRawOn(
              conv,
              messageJson,
              extraContext: extraContext,
              thinking: thinking,
              constraint: constraint,
              options: options,
            );
        // Read when native ends the turn, in the same event as the release
        // below: a session queued on the lock resumes only after it, so the
        // shared conversation and its record still exist here.
        _snapshotVirtualTurnAtEnd(conversationToken, conv, send.turn);
        // The lock goes when native has ended the turn, not when the consumer
        // stops listening: until then the conversation is still in use.
        unawaited(send.turn.ended.whenComplete(releaseAndCleanup));
        inner = send.stream.listen(
          controller.add,
          onError: (Object e, StackTrace st) {
            // Decision W: after any native error the rejected/partial message
            // may already be in native history. Rebuild from Dart's history,
            // which deliberately does not contain this failed turn.
            _virtualConvStopped = true;
            controller.addError(e, st);
          },
          onDone: () {
            if (!controller.isClosed) controller.close();
          },
          cancelOnError: false,
        );
      } catch (e, st) {
        controller.addError(e, st);
        await releaseAndCleanup();
        if (!controller.isClosed) await controller.close();
      }
    };

    // Fires when the consumer cancels / abandons the stream — guarantees the
    // mutex is released even if generation never completed.
    controller.onCancel = () async {
      cancelledByConsumer = true;
      // Cancel the live native turn explicitly. `inner?.cancel()` alone only
      // reaches native transitively, and only once `inner` exists; a cancel
      // that arrives during the mutex wait or create would otherwise never stop
      // the native decode. `cancelVirtualTurn` is lock-free and a no-op unless
      // this token owns the currently-live conversation.
      //
      // Guard on `mutexHeld`: onCancel also fires as implicit teardown after a
      // stream completes normally (Dart delivers `done` by cancelling the
      // subscription). By then native has ended the turn and
      // `releaseAndCleanup()` has cleared `mutexHeld`, so we skip cancelling a
      // just-finished, about-to-be-reused `_virtualConv`. A genuine mid-flight
      // cancel comes before native's end, with `mutexHeld` still true.
      if (mutexHeld) cancelVirtualTurn(conversationToken);
      // Waits, bounded, for native's end; the lock is released at that end.
      // Without a running turn, onListen releases it when it sees the cancel.
      await inner?.cancel();
    };

    return controller.stream;
  }

  /// Test seams for [startVirtualTurn] with no engine: the conversation a
  /// virtual turn creates (registered live), and its send (a turn from
  /// [newTurnForTest]).
  @visibleForTesting
  Future<Pointer<LiteRtLmConversation>> Function(String? historyJson)?
  virtualCreateForTest;
  @visibleForTesting
  NativeTurnStream<Pointer<LiteRtLmConversation>> Function(
    Pointer<LiteRtLmConversation> conv,
  )?
  virtualSendForTest;
  @visibleForTesting
  Future<StoppedTurnRewind> Function(
    Pointer<LiteRtLmConversation> conv,
    StoppedExchange exchange,
  )?
  virtualRewindForTest;

  /// Test seam: a turn on [conv] registered with this client's native turns.
  @visibleForTesting
  NativeTurnStream<Pointer<LiteRtLmConversation>> newTurnForTest(
    Pointer<LiteRtLmConversation> conv,
  ) => NativeTurnStream(_turns, conv);

  /// Test seam: models an engine-level native operation that owns the same
  /// serialization lock as tokenization and option scoring.
  @visibleForTesting
  Future<T> holdNativeMutexForTest<T>(Future<T> Function() body) =>
      _nativeMutex.protect(body);

  /// Token of the virtual session whose history is currently materialized in
  /// [_virtualConv]. Used to skip the teardown+replay when the next turn is on
  /// the same session.
  Object? _virtualActiveToken;

  /// Cancel an in-flight virtual turn for [conversationToken]. Mirrors
  /// [_cancelOn] but targets the shared live virtual conversation. Does NOT
  /// take the mutex (it must interrupt a generation that already holds it).
  ///
  /// No-op unless [conversationToken] owns the currently-live conversation —
  /// otherwise one session's `stopGeneration()` would cancel another session's
  /// in-flight generation (the single conversation is shared).
  void cancelVirtualTurn(Object conversationToken) {
    final conv = _virtualActiveToken == conversationToken ? _virtualConv : null;
    if (conv == null) {
      if ((_virtualTurnsBeforeSend[conversationToken] ?? 0) > 0) {
        _pendingVirtualStops.add(conversationToken);
      }
      return;
    }
    // The active conversation can remain published while a follow-up waits for
    // the mutex behind tokenization, option scoring or another engine-level
    // operation. Until this token has reached its native send there is nothing
    // to cancel, so leave a marker for the queued turn to consume. Cleanup
    // removes it when this was instead a stop after an already-ended turn.
    final running = _turns.runningOn(conv);
    if (running == null) {
      if ((_virtualTurnsBeforeSend[conversationToken] ?? 0) > 0) {
        _pendingVirtualStops.add(conversationToken);
      }
      return;
    }
    // The reply is complete and settling: nothing to stop, and the shared
    // conversation is not damaged (NativeTurn.settling).
    if (running.settling) return;
    _pendingVirtualStops.remove(conversationToken);
    // Only a cancel that lands inside a turn damages the conversation.
    if (_virtualTurnInFlight) _virtualConvStopped = true;
    _virtualStoppedExchangeReady.putIfAbsent(
      conversationToken,
      Completer<void>.new,
    );
    _cancelOn(conv);
  }

  /// Records the stopped exchange after its Dart stream has drained. Cleanup
  /// rewinds it on the still-live shared conversation before releasing the
  /// mutex; this preserves media exactly instead of re-encoding it through a
  /// preface.
  void finishVirtualStoppedTurn(
    Object conversationToken, {
    required String messageJson,
    required Map<String, Object?>? partialReply,
    String? extraContext,
    int? visualTokenBudget,
    bool freshConversation = false,
  }) {
    // A fresh conversation is rebuilt for the next turn anyway, so a rewind
    // would only cost a prefill with the mutex held.
    if (!freshConversation &&
        _virtualActiveToken == conversationToken &&
        _virtualConvStopped) {
      _virtualStoppedExchanges[conversationToken] = (
        json: partialReply == null
            ? null
            : '[$messageJson,${jsonEncode(partialReply)}]',
        extraContext: extraContext,
        visualTokenBudget: visualTokenBudget,
      );
    }
    // A consumer-cancel, error or close can end the Dart turn without
    // stopGeneration setting the handle's stop flag. Always release cleanup's
    // readiness wait; the state check above decides whether there is an
    // exchange to rewind.
    final ready = _virtualStoppedExchangeReady[conversationToken];
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  /// Tear down the live virtual conversation if it belongs to
  /// [conversationToken]. Called when a virtual session closes so its native
  /// conversation doesn't linger. If a different session is active, this is a
  /// no-op — that session's conversation must stay live.
  ///
  /// If a turn is in flight, the teardown is DEFERRED to the turn's cleanup —
  /// deleting the pointer now would be a use-after-free. We also cancel the
  /// in-flight generation so the turn finishes promptly and the deferred
  /// teardown runs.
  /// Marks a virtual turn as running on [conv] for [conversationToken] and
  /// returns its stream, with no native call, so tests can drive a close while
  /// a turn is in flight.
  @visibleForTesting
  NativeTurnStream<Pointer<LiteRtLmConversation>> startVirtualTurnForTest(
    Object conversationToken,
    Pointer<LiteRtLmConversation> conv,
  ) {
    _virtualConv = conv;
    _virtualActiveToken = conversationToken;
    _virtualTurnInFlight = true;
    return NativeTurnStream(_turns, conv);
  }

  void releaseVirtualConversation(Object conversationToken) {
    // Remember the close even when another virtual session owns the shared
    // conversation: this token may already have a turn queued on the mutex.
    if ((_virtualTurnCounts[conversationToken] ?? 0) > 0) {
      _releasedVirtualTokens.add(conversationToken);
    }
    if (_virtualActiveToken != conversationToken) return;
    final conv = _virtualConv;
    if (_virtualTurnInFlight ||
        (conv != null && _turns.runningOn(conv) != null)) {
      _pendingReleaseToken = conversationToken;
      // A close, not a stop: a turn nobody stopped ends with the distinct
      // closed error expected by the session contract.
      if (conv != null) _turns.cancelForClose(conv);
      return;
    }
    if (conv != null) {
      _deleteConversation(conv);
      _virtualConv = null;
      _virtualActiveToken = null;
    }
  }

  /// Starts one native streamed send on [conv]; the returned stream is fed by
  /// its callbacks and its turn ends when native posts the end. The caller
  /// holds [_nativeMutex] until then.
  NativeTurnStream<Pointer<LiteRtLmConversation>> _doSendMessageStreamRawOn(
    Pointer<LiteRtLmConversation> conv,
    String messageJson, {
    String? extraContext,
    required bool thinking,
    Constraint? constraint,
    SendOptions options = SendOptions.none,
  }) {
    if (options.unconstrained) constraint = null;
    final testSend = structuredSendForTest;
    if (testSend != null) {
      final optionalArgs = _createOptionalArgs(
        thinking: thinking,
        constraint: constraint,
        options: options,
      );
      try {
        return testSend(conv, constraint?.text);
      } finally {
        // The opaque test handle has no native allocation to release.
        assert(optionalArgs.address == 0x40);
      }
    }
    _assertInitialized();
    final b = _bindings!;
    // Queued behind an operation whose end deleted it (a close meanwhile).
    if (!_liveConvs.contains(conv)) {
      throw StateError('Conversation was closed before the message was sent');
    }

    // Registered before anything native is allocated; every path below either
    // starts the send or ends this turn.
    final send = NativeTurnStream(_turns, conv, nativeStartPending: true);
    send.onCancelTimeout = _markNativeTurnStalled;

    final messagePtr = messageJson.toNativeUtf8();
    final extraPtr = extraContext != null
        ? extraContext.toNativeUtf8()
        : nullptr;

    late final NativeCallable<StreamCallbackV2Native> callable;
    var nativeReleased = false;
    final gate = SendCallGate(
      freeStrings: () {
        calloc.free(messagePtr);
        if (extraPtr != nullptr) calloc.free(extraPtr);
      },
    );

    void releaseNative() {
      if (nativeReleased) return;
      nativeReleased = true;
      callable.close();
      gate.release();
    }

    void onChunk(
      Pointer<Char> chunk,
      int isFinal,
      Pointer<Char> errorMsg,
      Pointer<Char> finishReason,
      Pointer<Char> executorStatsJson,
    ) {
      if (errorMsg != nullptr && errorMsg.address != 0) {
        final error = decodeNativeString(errorMsg, maxBytes: _maxErrorBytes);
        _proxyFreeString!(errorMsg); // free strdup'd string
        // The proxy copies the chunk's text too, error or not.
        if (chunk != nullptr) _proxyFreeString!(chunk);
        if (finishReason != nullptr) _proxyFreeString!(finishReason);
        if (executorStatsJson != nullptr) _proxyFreeString!(executorStatsJson);
        // stopGeneration() (and any other caller-initiated cancel) surfaces
        // here as a CANCELLED error from native. That's not an error from
        // the API consumer's perspective — the stream just stops cleanly
        // at whatever token was last delivered. A CANCELLED nobody asked for
        // is: the turn depended on an earlier cancelled one.
        gate.end(() {
          // C API 1.0 forbids another call on this conversation while the
          // spawned send call is still in flight. The gate defers these
          // getters, and the turn's end, until that call has returned.
          _recordTurnEnd(conv);
          _noteAfterTurn(conv, completed: false);
          if (error.startsWith('CANCELLED')) {
            send.cancelled();
          } else {
            send.failed(Exception(streamFailureFor(error)));
          }
        });
        releaseNative();
        return;
      }

      // The end-of-turn callback: the reply is complete, and a stop from here
      // on must not cancel what native still runs to put it back into the KV
      // cache (NativeTurn.settling), the repeat-cancel of [send.chunk] below
      // included.
      if (isFinal != 0) send.settling();

      String? finish;
      if (finishReason != nullptr && finishReason.address != 0) {
        finish = decodeNativeString(finishReason);
        _proxyFreeString!(finishReason);
      }
      String? statsRaw;
      if (executorStatsJson != nullptr && executorStatsJson.address != 0) {
        statsRaw = decodeNativeString(executorStatsJson);
        _proxyFreeString!(executorStatsJson);
      }

      if (chunk != nullptr && chunk.address != 0) {
        final text = decodeNativeString(chunk);
        _proxyFreeString!(chunk); // free strdup'd string
        if (text.isNotEmpty || (finish == null && statsRaw == null)) {
          send.chunk(text);
        }
      }

      if (isFinal != 0) {
        if (finish != null || statsRaw != null) {
          Object? statsDecoded;
          if (statsRaw != null) {
            try {
              statsDecoded = jsonDecode(statsRaw);
            } on FormatException {
              statsDecoded = null;
            }
          }
          if (finish != null || statsDecoded is Map<String, Object?>) {
            send.chunk(
              jsonEncode(<String, Object?>{
                'role': 'assistant',
                'finish_reason': ?finish,
                if (statsDecoded is Map<String, Object?>)
                  'executor_stats': statsDecoded,
              }),
            );
          }
        }
        gate.end(() {
          // See the error path above: native getters cannot overlap the
          // spawned send call on this conversation.
          _recordTurnEnd(conv);
          void finish() {
            _noteAfterTurn(conv, completed: true);
            send.finished();
          }

          // The turn ends once native has put the reply back into the KV
          // cache (a conversation with the channel filter on), still holding
          // the lock: a read after the stream's end is of a settled
          // conversation, and no read has to wait for it.
          if (!_settlesAfterTurn(conv)) {
            finish();
          } else {
            // A stop that reached native after it scheduled the refill but
            // before the end-of-turn chunk was seen here (the turn was not
            // settling yet) may have cancelled the refill: the wait then
            // returns OK, native records the turn completed, and a rewind
            // keeps a conversation whose next send fails CANCELLED. Rebuilt
            // from the history instead. A close's cancel is the close's.
            if (send.turn.cancelIssued && !send.turn.closedWhileSettling) {
              _markUnsettled(conv);
            }
            unawaited(
              _settleCompletedTurn(conv, send.turn).then((_) => finish()),
            );
          }
        });
        releaseNative();
      }
    }

    // NativeCallable.listener is thread-safe — the callback can be
    // invoked from the native background thread that LiteRT-LM uses
    // for streaming, and Dart will marshal it to the right isolate.
    callable = NativeCallable<StreamCallbackV2Native>.listener((
      Pointer<Void> data,
      Pointer<Char> chunk,
      int isFinal,
      Pointer<Char> errorMsg,
      Pointer<Char> finishReason,
      Pointer<Char> executorStatsJson,
    ) {
      // A throw here would leave the turn — and the engine lock — running
      // forever; end it as failed instead.
      try {
        onChunk(chunk, isFinal, errorMsg, finishReason, executorStatsJson);
      } catch (e) {
        if (!send.turn.hasEnded) {
          gate.end(() => send.failed(e));
          releaseNative();
        }
      }
    });

    if (_missingChunkAccessors.isNotEmpty) {
      releaseNative();
      send.failed(StateError('no stream-chunk accessors'));
      throw StateError(
        'libLiteRtLm does not export ${_missingChunkAccessors.join(', ')}, so '
        'no generation was started: without the stream-chunk accessors the '
        'callback cannot read a chunk (a broken export table). See #447 and '
        '#453.',
      );
    }
    // v0.12.0 send_message_stream takes a LiteRtLmConversationOptionalArgs*
    // that must be a real allocation (passing null sigsegvs inside
    // litert_lm_lib). We allocate an empty one per call and free it after
    // the native call returns; the callback fires synchronously inside.
    // Built before the stream proxy, whose data only the final chunk of a
    // started send frees (`stream_proxy.c`), so a failure here leaves nothing
    // native behind.
    final Pointer<LiteRtLmConversationOptionalArgs> optionalArgs;
    try {
      optionalArgs = _createOptionalArgs(
        thinking: thinking,
        constraint: constraint,
        options: options,
      );
    } catch (e) {
      releaseNative();
      send.failed(e);
      rethrow;
    }

    final outProxyFn = calloc<Pointer<NativeFunction<StreamCallbackNative>>>();
    final proxyData = _proxyCreateV2!(
      callable.nativeFunction,
      nullptr,
      _chunkGetText,
      _chunkGetError,
      _chunkIsFinal,
      _chunkGetFinishReason,
      _chunkGetExecutorStatsJson,
      outProxyFn,
    );
    final proxyFn = outProxyFn.value;
    calloc.free(outProxyFn);

    // NULL is the shim refusing to build a proxy: registering anything would
    // hand LiteRT-LM a callback whose arguments it does not pass. That is an
    // allocation failure, or an argument the checks above already rule out.
    if (proxyData == nullptr || proxyFn == nullptr) {
      b.litert_lm_conversation_optional_args_delete(optionalArgs);
      releaseNative();
      send.failed(StateError('no stream proxy'));
      throw StateError(
        'stream_proxy_create_v2 returned null, so no generation was started '
        '(an allocation failure in StreamProxy). See #453.',
      );
    }

    void handleResult(int result, String? nativeError) {
      if (result == 0) {
        b.litert_lm_conversation_optional_args_delete(optionalArgs);
        _sentConvs.add(conv);
        return;
      }
      // No callback comes for a refused send: its proxy is freed here.
      releaseRefusedStreamProxy(result, proxyData, _proxyDestroy!);
      b.litert_lm_conversation_optional_args_delete(optionalArgs);
      // A refused send ends its own turn natively (section 16's EndTurn with
      // the status), as context_full when the input does not fit.
      _recordTurnEnd(conv);
      final recorded = _lastTurnEnds[conv];
      _lastTurnEnds[conv] = (
        end: streamStartFailureTurnEnd(recorded?.end),
        code: recorded?.code ?? result,
      );
      send.failed(
        liteRtLmConstraintFailure(constraint?.text, nativeError) ??
            Exception(
              streamStartFailureMessage(
                code: result,
                nativeMessage: nativeError,
                npu: _backend == 'npu',
                laterMessage: _sentConvs.contains(conv),
              ),
            ),
      );
      releaseNative();
    }

    // LiteRT-LM performs prefill synchronously inside this call before it
    // returns and decode continues through callbacks. Run every send start on
    // a spawned isolate, including a follow-up on the same conversation, so a
    // timer or UI action can call stopGeneration() during a long prefill. A
    // switch additionally saves and restores KV caches inside the same call.
    _executor.send(conv);
    final uiBlock = Stopwatch()..start();
    gate.callStarted();
    final nativeEntry = ReceivePort();
    nativeEntry.listen((_) {
      nativeEntry.close();
      nativeSendEnteredForTest?.call();
      send.nativeEntered();
    });
    beforeSendSpawnForTest?.call();
    final call = _sendMessageStreamOffMainIsolate(
      conversationAddr: conv.address,
      messageAddr: messagePtr.address,
      extraAddr: extraPtr.address,
      optionalArgsAddr: optionalArgs.address,
      callbackAddr: proxyFn.address,
      proxyDataAddr: proxyData.address,
      nativeEntryPort: nativeEntry.sendPort,
      library: _library,
      testBeforeEntryMicros: spawnedSendBeforeEntryDelayForTest.inMicroseconds,
      testPrefillMicros: spawnedSendPrefillDelayForTest.inMicroseconds,
    );
    afterSendSpawnForTest?.call();
    lastSendCallMicros = uiBlock.elapsedMicroseconds;
    unawaited(
      call.then(
        (r) {
          lastSendNativeMicros = r.micros;
          gate.callReturned();
          // The call's own result first (the turn has not ended: an end
          // native called back with meanwhile is held), then that end.
          handleResult(r.code, r.message);
          gate.flushEnd();
          // A test-only serialized policy retains a stop until this return.
          // Production already cancelled (and retried) while the call ran;
          // this final boundary catches work created after the last retry.
          send.nativeReturned();
        },
        onError: (Object e, StackTrace st) {
          // The isolate could not run the call (a spawn that failed under
          // memory pressure): nothing was sent.
          _executor.unknown();
          nativeEntry.close();
          gate.callReturned();
          b.litert_lm_conversation_optional_args_delete(optionalArgs);
          releaseRefusedStreamProxy(-1, proxyData, _proxyDestroy!);
          send.failed(e);
          releaseNative();
          gate.flushEnd();
        },
      ),
    );

    // A consumer that abandons the stream (subscription.cancel) without
    // calling stopGeneration() still stops native: NativeTurnStream cancels it
    // and waits, bounded, for the end. Otherwise the GPU is left generating an
    // orphaned response, and the next close()/inference stalls on a still-busy
    // shared conversation (a hang on session.close() on a Windows Intel iGPU).
    return send;
  }

  /// Legacy: streaming raw on the implicit [_legacyHandle] conversation.
  Stream<String> sendMessageStreamRaw(
    String messageJson, {
    String? extraContext,
  }) {
    _assertConversation();
    return _legacyHandle!.sendMessageStreamRaw(
      messageJson,
      extraContext: extraContext,
    );
  }

  /// Send a text message on the given conversation and get the full response
  /// (sync C API, non-blocking Dart). Serialized via [_nativeMutex] so it
  /// can't run concurrently with another conversation's generation.
  Future<String> _sendMessageOn(
    Pointer<LiteRtLmConversation> conv,
    String messageJson, {
    String? extraContext,
  }) {
    return _protectNativeMutex(() async {
      _assertInitialized();
      final b = _bindings!;

      final messagePtr = messageJson.toNativeUtf8();
      final extraPtr = extraContext != null
          ? extraContext.toNativeUtf8()
          : nullptr;

      // send_message requires a non-null LiteRtLmConversationOptionalArgs*.
      final Pointer<LiteRtLmConversationOptionalArgs> optionalArgs;
      try {
        optionalArgs = createLiteRtLm(
          'litert_lm_conversation_optional_args_create',
          b.litert_lm_conversation_optional_args_create,
          b.lastError,
        );
      } catch (_) {
        calloc.free(messagePtr);
        if (extraPtr != nullptr) calloc.free(extraPtr);
        rethrow;
      }

      try {
        final Pointer<LiteRtLmJsonResponse> response;
        try {
          b.litert_lm_clear_last_error();
          response = createLiteRtLm(
            'litert_lm_conversation_send_message',
            (out) => b.litert_lm_conversation_send_message(
              conv,
              messagePtr.cast(),
              extraPtr == nullptr ? nullptr : extraPtr.cast(),
              optionalArgs,
              out,
            ),
            b.lastError,
          );
        } finally {
          _recordTurnEnd(conv);
        }

        try {
          final strPtr = readLiteRtLmPointer<Char>(
            'litert_lm_json_response_get_string',
            (out) => b.litert_lm_json_response_get_string(response, out),
            b.lastError,
          );
          return strPtr == nullptr ? '' : decodeNativeString(strPtr);
        } finally {
          b.litert_lm_json_response_delete(response);
        }
      } finally {
        b.litert_lm_conversation_optional_args_delete(optionalArgs);
        calloc.free(messagePtr);
        if (extraPtr != nullptr) calloc.free(extraPtr);
      }
    });
  }

  /// Legacy: sync send on the implicit [_legacyHandle] conversation.
  Future<String> sendMessage(String messageJson, {String? extraContext}) {
    _assertConversation();
    return _legacyHandle!.sendMessage(messageJson, extraContext: extraContext);
  }

  /// The native operation running on each conversation (a streamed send or a
  /// rewind): a conversation is deleted, and [_nativeMutex] handed to the next
  /// operation, only once the one that runs has ended natively.
  late final _turns = NativeTurns<Pointer<LiteRtLmConversation>>(
    cancelNative: _cancelNative,
    retryCancelNative: (conv) => _cancelNative(conv, log: false),
    deleteNative: _deleteConversation,
    serializeCancelWithNativeStart: serializeNativeCancelWithSendForTest,
    cancelEndTimeout: nativeCancelEndTimeoutForTest,
  );

  /// Cancel ongoing generation on the given conversation, marking it as asked
  /// for, so its cancelled end closes the stream cleanly.
  void _cancelOn(Pointer<LiteRtLmConversation> conv) {
    _turns.cancel(conv);
  }

  void _cancelNative(Pointer<LiteRtLmConversation> conv, {bool log = true}) {
    // #379: never cancel a conversation that has already been freed. The
    // raw-stream and virtual-turn onCancel hooks can fire after model/handle/
    // engine teardown deleted the conversation; dereferencing the dangling
    // pointer is a use-after-free SIGSEGV in native Conversation::CancelProcess.
    // (Address-keyed — see the _liveConvs ABA note for the residual it leaves.)
    if (!_liveConvs.contains(conv)) return;
    final b = _bindings;
    if (b != null) {
      // It refuses only a NULL conversation, which the check above rules out.
      final code = b.litert_lm_conversation_cancel_process(conv);
      if (log) {
        runtimeLog(
          code == liteRtLmStatusOk
              ? '[LiteRtLmFfi] Generation cancelled'
              : '[LiteRtLmFfi] '
                    'litert_lm_conversation_cancel_process failed with '
                    '${liteRtLmStatusName(code)}',
        );
      }
    }
  }

  /// Makes [conv] usable after a stopped send (`patch_c_api.sh` section 16):
  /// native waits until that send has ended, then rewinds it and prefills
  /// [exchange] in its place — or changes
  /// nothing when the send had ended by itself. Holds [_nativeMutex] like a
  /// send and holds [shutdown] off like a create, and registers as the
  /// conversation's running operation, so a close meanwhile waits for it.
  /// Throws [StoppedTurnRewindException] when the conversation must be rebuilt.
  Future<StoppedTurnRewind> _rewindStoppedTurnOn(
    Pointer<LiteRtLmConversation> conv,
    StoppedExchange exchange,
  ) async {
    if (!_hasTurnRewind) return StoppedTurnRewind.unsupported;
    return _guardCreate(() async {
      await _acquireNativeMutex();
      try {
        return await _rewindStoppedTurnLocked(conv, exchange);
      } finally {
        _nativeMutex.release();
      }
    });
  }

  /// Rewinds with [_nativeMutex] already held by the virtual multiplexer.
  Future<StoppedTurnRewind> _rewindStoppedTurnLocked(
    Pointer<LiteRtLmConversation> conv,
    StoppedExchange exchange,
  ) async {
    if (!_hasTurnRewind && virtualRewindForTest == null) {
      return StoppedTurnRewind.unsupported;
    }
    if (_isShuttingDown || !_liveConvs.contains(conv)) {
      throw StateError('Conversation was closed before it was rewound');
    }
    final turn = _turns.begin(conv);
    var how = NativeTurnEnd.failed;
    try {
      final testRewind = virtualRewindForTest;
      if (testRewind != null) {
        final outcome = await testRewind(conv, exchange);
        how = NativeTurnEnd.completed;
        return outcome;
      }
      final ({int code, int lastTurnEnd, String? message}) result;
      try {
        result = await rewindOffMainIsolate(
          conversationAddr: conv.address,
          exchange: exchange,
          library: _library,
        );
      } on Exception catch (e, st) {
        Error.throwWithStackTrace(
          StoppedTurnRewindException(-1, 'the call failed: $e'),
          st,
        );
      }
      final outcome = stoppedTurnRewindOutcome(
        result.code,
        result.lastTurnEnd,
        result.message,
      );
      _recordTurnEnd(conv);
      _executor.ranOn(conv);
      how = NativeTurnEnd.completed;
      return outcome;
    } finally {
      _turns.end(conv, turn, how);
    }
  }

  /// Reads how the last send on [conv] ended (§23,
  /// `litert_lm_conversation_get_last_turn_end`) into [_lastTurnEnds]. Called
  /// when the send's final or error chunk arrives, or when `send_message`
  /// returns: native settles the record before that callback runs. A record
  /// that cannot be read, or an end this client does not know, is kept as
  /// [NativeLastTurnEnd.failed] with the status, never taken for a completed
  /// turn. Never throws: it runs inside a turn's end, which must not fail
  /// because the record could not be read.
  void _recordTurnEnd(Pointer<LiteRtLmConversation> conv) {
    final b = _bindings;
    if (b == null || !_hasTurnEndRecord || !_liveConvs.contains(conv)) return;
    final end = calloc<Int>()..value = -1;
    final code = calloc<Int>();
    try {
      final status = b.litert_lm_conversation_get_last_turn_end(
        conv,
        end,
        code,
      );
      final known = NativeLastTurnEnd.fromCode(end.value);
      if (status == liteRtLmStatusOk && known != null) {
        _lastTurnEnds[conv] = (end: known, code: code.value);
      } else {
        _lastTurnEnds[conv] = (end: NativeLastTurnEnd.failed, code: status);
        _warnTurnEndUnread(
          'litert_lm_conversation_get_last_turn_end returned '
          '${liteRtLmStatusName(status)} with end ${end.value}',
        );
      }
    } on Object catch (e) {
      _lastTurnEnds.remove(conv);
      _warnTurnEndUnread('$e');
    } finally {
      calloc.free(end);
      calloc.free(code);
    }
  }

  /// Whether [conv] can still take an input: the entries its context window
  /// has left (the window LiteRT-LM's executor reports, else the `maxTokens`
  /// the engine was created with, minus `conversation_get_token_count`) reach
  /// the bundle's smallest prefill signature ([liteRtLmPrefillFits]). False
  /// means any input is refused as `context_full`, however short, so a
  /// conversation there needs a new one, not a rewind (core 2.6.0 design
  /// §6.4b). Null when it cannot be told: no prefill signature read (an NPU
  /// bundle, an unreadable file), or a count native did not give.
  Future<bool?> _prefillRoomOn(Pointer<LiteRtLmConversation> conv) async {
    final path = _modelPath;
    final generation = _engineGeneration;
    if (path == null || !_liveConvs.contains(conv)) return null;
    final List<int> lengths;
    try {
      lengths = await (_prefillLengths ??= readLiteRtLmPrefillSignatureLengths(
        path,
      ));
    } on Object catch (e) {
      runtimeLog('[LiteRtLmFfi] prefill signatures of $path unread: $e');
      return null;
    }
    if (lengths.isEmpty) return null;
    // Under the lock, as every native call on this engine: the counts must not
    // be read while a decode on another conversation moves them.
    return _protectNativeMutex(() async {
      final b = _bindings;
      // A shutdown (and maybe a new engine) during the awaits: the address
      // may now name another engine's conversation.
      if (b == null ||
          generation != _engineGeneration ||
          !_liveConvs.contains(conv)) {
        return null;
      }
      return _prefillFits(b, conv, lengths);
    });
  }

  bool? _prefillFits(
    LiteRtLmBindings b,
    Pointer<LiteRtLmConversation> conv,
    List<int> lengths,
  ) {
    final count = calloc<Size>();
    try {
      if (b.litert_lm_conversation_get_token_count(conv, count) !=
          liteRtLmStatusOk) {
        return null;
      }
      final maxNumTokens = _executorWindow(b, conv) ?? _maxTokens;
      if (maxNumTokens == null) return null;
      return liteRtLmPrefillFits(
        maxNumTokens: maxNumTokens,
        tokenCount: count.value,
        prefillLengths: lengths,
      );
    } finally {
      calloc.free(count);
    }
  }

  /// Whether a completed turn on [conv] settles before it ends
  /// ([_settleCompletedTurn]): only a live conversation with the channel
  /// filter on, where native may still be putting the reply back into the
  /// KV cache. Elsewhere nothing runs after the end-of-turn chunk, and the
  /// turn ends with no isolate hop.
  bool _settlesAfterTurn(Pointer<LiteRtLmConversation> conv) =>
      _bindings != null &&
      _filteringConvs.contains(conv) &&
      _liveConvs.contains(conv);

  /// Waits, on a spawned isolate, until native has ended every task it still
  /// runs on [conv] after a completed turn [turn]
  /// (`litert_lm_conversation_wait_until_done`, [waitUntilDoneOff]). Since
  /// LiteRT-LM v0.20.0 a reply with channel content (a thought) is put back
  /// into the KV cache without it by a prefill that runs in the background
  /// after the reply's final chunk; until it ends the token count and the
  /// benchmark record move, and the next send waits for it. Run before the
  /// turn ends, the lock still held, so the turn's stream ends settled.
  ///
  /// Never throws. A wait that fails leaves the conversation in a state
  /// nothing can tell (the refill may still run, or the KV cache lack the
  /// reply): a release-visible warning, and the conversation is rebuilt from
  /// its history at its next turn. One that fails because the conversation
  /// is closing (a close cancelled the settle, the client shutting down, or
  /// FAILED_PRECONDITION: the engine's execution manager is gone) is the
  /// close's and says nothing.
  ///
  /// No Dart-side timeout bounds the wait: one that gave up would end the
  /// turn and let a close delete, or a rebuild replace, the conversation
  /// while the wait's isolate is still inside it. It is bounded by LiteRT-LM's
  /// own stall timeout (`Engine::kDefaultTimeout` in v0.21.0, 10 minutes with
  /// no task making progress), the same exposure as a generation that hangs;
  /// [shutdown] already gives up on such a turn after 10 s without deleting
  /// the engine.
  Future<void> _settleCompletedTurn(
    Pointer<LiteRtLmConversation> conv,
    NativeTurn turn,
  ) async {
    String? failure;
    try {
      final r = await waitUntilDoneOff(
        conversationAddr: conv.address,
        library: _library,
      );
      if (r.code == liteRtLmStatusOk) return;
      if (r.code == _liteRtLmStatusFailedPrecondition) {
        runtimeLog(
          '[LiteRtLmFfi] the turn did not settle: the engine is closing',
        );
        return;
      }
      failure =
          'litert_lm_conversation_wait_until_done returned '
          '${liteRtLmStatusName(r.code)}'
          '${r.message == null ? '' : ': ${r.message}'}';
    } on Object catch (e) {
      // A spawn that failed, or a library without the export.
      failure = 'the wait could not run: $e';
    }
    if (turn.closedWhileSettling || _isShuttingDown) {
      runtimeLog('[LiteRtLmFfi] a closed turn did not settle: $failure');
      return;
    }
    _markUnsettled(conv);
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: a completed reply did not settle ($failure). '
      'The conversation is rebuilt from its history before its next message.',
    );
  }

  /// Marks [conv] for a rebuild from history before its next turn: the shared
  /// virtual conversation through [_virtualConvUnsettled], a native handle's
  /// through [_unsettledConvs].
  void _markUnsettled(Pointer<LiteRtLmConversation> conv) {
    if (_virtualConv == conv) {
      _virtualConvUnsettled = true;
    } else if (_liveConvs.contains(conv)) {
      _unsettledConvs.add(conv);
    }
  }

  /// Whether [conv]'s last completed turn failed to settle
  /// ([_settleCompletedTurn]), so its next turn must rebuild it from history.
  /// Reading it clears it.
  bool _takeNeedsRebuild(Pointer<LiteRtLmConversation> conv) =>
      _unsettledConvs.remove(conv);

  /// The context window LiteRT-LM's executor runs [conv] with
  /// (`benchmark_info_get_max_num_tokens`), or null before its first prefill
  /// (native reports 0 then) or when it cannot be read.
  int? _executorWindow(LiteRtLmBindings b, Pointer<LiteRtLmConversation> conv) {
    final infoOut = calloc<Pointer<LiteRtLmBenchmarkInfo>>();
    final window = calloc<Int>();
    try {
      if (b.litert_lm_conversation_get_benchmark_info(conv, infoOut) !=
          liteRtLmStatusOk) {
        return null;
      }
      final info = infoOut.value;
      try {
        return b.litert_lm_benchmark_info_get_max_num_tokens(info, window) ==
                    liteRtLmStatusOk &&
                window.value > 0
            ? window.value
            : null;
      } finally {
        b.litert_lm_benchmark_info_delete(info);
      }
    } finally {
      calloc.free(infoOut);
      calloc.free(window);
    }
  }

  /// The NPU prefill chunk of an engine whose turns each run in a fresh
  /// conversation (the MediaTek NPU, LiteRT-LM #4256), set by `Engine.create`
  /// through [setFreshConversationChunk]; null elsewhere. Cleared by
  /// [shutdown].
  int? _freshConversationChunk;

  /// [_freshConversationChunk] is the assumed default, not the bundle's.
  bool _freshConversationChunkAssumed = false;

  /// [noteFreshConversationTurn] has printed its note.
  bool _warnedFreshPrompt = false;

  /// Sets the prefill [chunk] the MediaTek NPU runs this engine's bundle
  /// with. [assumedBecause] says why it could not be read from the bundle,
  /// null when it was; that is printed now, release builds included, since
  /// the turn warning then rests on an assumed size.
  @internal
  void setFreshConversationChunk(int chunk, {String? assumedBecause}) {
    _freshConversationChunk = chunk;
    _freshConversationChunkAssumed = assumedBecause != null;
    if (assumedBecause != null) {
      // ignore: avoid_print
      print(freshConversationChunkAssumedNote(chunk, assumedBecause));
    }
  }

  /// The advisory notes read after each streamed turn, [completed] or ended
  /// by an error or a cancel. They never fail the turn: a note that throws is
  /// printed and dropped, as [_recordTurnEnd] never throws.
  void _noteAfterTurn(
    Pointer<LiteRtLmConversation> conv, {
    required bool completed,
  }) {
    try {
      _noteNpuWindow(conv);
    } on Object catch (e) {
      // ignore: avoid_print
      print('[litertlm_dart] the NPU context window could not be read: $e');
    }
    try {
      if (_freshConversationChunk == null ||
          _warnedFreshPrompt ||
          !_liveConvs.contains(conv)) {
        return;
      }
      noteFreshConversationTurn(_readBenchmarkOn(conv), completed: completed);
    } on Object catch (e) {
      // ignore: avoid_print
      print(
        '[litertlm_dart] the prompt length of a turn could not be read: $e',
      );
    }
  }

  /// After a turn on an engine with a [_freshConversationChunk], prints once
  /// per engine, release builds included, [freshConversationTurnNote] for
  /// LiteRT-LM's benchmark record of the turn's fresh conversation, [turns]
  /// (null when native gave none), the turn [completed] or not.
  @visibleForTesting
  void noteFreshConversationTurn(
    NativeBenchmark? turns, {
    required bool completed,
  }) {
    final chunk = _freshConversationChunk;
    if (chunk == null || _warnedFreshPrompt) return;
    final note = freshConversationTurnNote(
      turns,
      chunk: chunk,
      assumed: _freshConversationChunkAssumed,
      completed: completed,
    );
    if (note == null) return;
    _warnedFreshPrompt = true;
    // ignore: avoid_print
    print(note);
  }

  /// The NPU executor's context window was read ([_noteNpuWindow]).
  bool _npuWindowRead = false;

  /// Reads, once per NPU engine, the context window LiteRT-LM's NPU executor
  /// chose after the first turn on [conv], and prints
  /// [npuContextWindowNote] when it is not the `maxTokens` asked for. An NPU
  /// bundle has one compiled KV cache: the executor lowers a larger
  /// `max_num_tokens` to the bundle's own (upstream #4184 when the bundle's
  /// metadata is above its cache). A context past the window then ends
  /// `context_full`, which §23 reports, rather than failing later.
  void _noteNpuWindow(Pointer<LiteRtLmConversation> conv) {
    if (_backend != 'npu' || _npuWindowRead) return;
    final b = _bindings;
    final asked = _maxTokens;
    if (b == null || asked == null || !_liveConvs.contains(conv)) return;
    final window = _executorWindow(b, conv);
    if (window == null) return;
    _npuWindowRead = true;
    final note = npuContextWindowNote(asked: asked, window: window);
    // ignore: avoid_print
    if (note != null) print(note);
  }

  /// Says once per client, in release builds too, that a turn's end could
  /// not be read: the turn itself is not failed for it, so nothing else
  /// would show it.
  void _warnTurnEndUnread(String why) {
    if (_turnEndUnreadWarned) return;
    _turnEndUnreadWarned = true;
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: a turn end could not be read '
      '($why). Turns still run, but a turn whose input does not fit the '
      'context window cannot be told from another failure, so the '
      'conversation is not restored after it. Shown once.',
    );
  }

  bool _turnEndUnreadWarned = false;

  /// How the last turn of the virtual session holding [token] ended, as
  /// native recorded it when the turn ended; null before one has ended, or
  /// when the turn never reached native.
  NativeLastTurnEnd? virtualLastTurnEnd(Object token) =>
      _virtualTurnEnds[token]?.end;

  /// The status code that turn ended with; see [virtualLastTurnEnd].
  int? virtualLastTurnCode(Object token) => _virtualTurnEnds[token]?.code;

  /// Last completed native benchmark snapshot for [token].
  BenchmarkInfo virtualSessionMetrics(Object token) =>
      _virtualMetrics[token] ?? const BenchmarkInfo();

  /// The native benchmark record of the last completed turn of the virtual
  /// session holding [token]; null before one has ended.
  NativeBenchmark? virtualNativeBenchmark(Object token) =>
      _virtualBenchmarks[token];

  /// The end of each virtual session's last turn, snapshot when native ended
  /// it ([watchVirtualTurnEnd]): the shared conversation's own record goes
  /// with it when another session takes it over. Keyed weakly by the
  /// session's token, so a closed session leaves nothing behind.
  final Expando<({NativeLastTurnEnd end, int code})> _virtualTurnEnds =
      Expando();

  final Expando<BenchmarkInfo> _virtualMetrics = Expando();
  final Expando<NativeBenchmark> _virtualBenchmarks = Expando();

  /// When native ends the virtual turn [ended] of the session holding
  /// [token] on [conv], keeps how it ended for that session, and marks the
  /// shared conversation for a rebuild when the turn ended `context_full`
  /// (section 23: every later send fails until a rewind; the session's
  /// history, which the refused input is not in, is replayed instead). It
  /// must listen to [ended] itself, not to the turn's text: a session queued
  /// on the lock may delete [conv], and its record, before the text's error
  /// reaches this session.
  ///
  /// The production path is [_snapshotVirtualTurnAtEnd], which takes the
  /// snapshot inside the turn's end instead, before a release can delete
  /// [conv]; this keeps the test seam's signature.
  @visibleForTesting
  void watchVirtualTurnEnd(
    Object token,
    Pointer<LiteRtLmConversation> conv,
    Future<NativeTurnEnd> ended,
  ) {
    unawaited(ended.then((how) => _snapshotVirtualTurn(token, conv, how)));
  }

  /// [_snapshotVirtualTurn] for [turn], taken when it ends
  /// ([NativeTurn.onEnding]): after a completed turn has settled, and before
  /// a conversation released meanwhile (a close, [shutdown]) is deleted.
  void _snapshotVirtualTurnAtEnd(
    Object token,
    Pointer<LiteRtLmConversation> conv,
    NativeTurn turn,
  ) => turn.onEnding = (how) => _snapshotVirtualTurn(token, conv, how);

  void _snapshotVirtualTurn(
    Object token,
    Pointer<LiteRtLmConversation> conv,
    NativeTurnEnd how,
  ) {
    final record = _lastTurnEnds[conv];
    _virtualTurnEnds[token] = record;
    // One native read for both snapshots; the test seam replaces both.
    final testMetrics = metricsForTest;
    final turns = testMetrics == null ? _readBenchmarkOn(conv) : null;
    _virtualMetrics[token] =
        testMetrics?.call(conv) ??
        (turns == null ? const BenchmarkInfo() : benchmarkInfoOf(turns));
    _virtualBenchmarks[token] = turns;
    // A turn native ended context_full or failed (a decode error, a
    // resource other than the window): it is taken out of the session
    // (decision W), and the shared conversation, which still holds it or
    // fails every later send, is rebuilt from the session's history.
    // A library without the record (Google's GPU_ARTISAN library) only
    // says the turn failed: rebuilt the same way.
    if ((record != null &&
            (record.end == NativeLastTurnEnd.contextFull ||
                record.end == NativeLastTurnEnd.failed)) ||
        (record == null && !_hasTurnEndRecord && how == NativeTurnEnd.failed)) {
      _virtualConvStopped = true;
    }
  }

  /// Test seam: native's record for [conv], as [_recordTurnEnd] keeps it.
  @visibleForTesting
  void recordTurnEndForTest(
    Pointer<LiteRtLmConversation> conv,
    NativeLastTurnEnd end, {
    int code = 0,
  }) => _lastTurnEnds[conv] = (end: end, code: code);

  /// Test seam: whether the next virtual turn rebuilds the shared
  /// conversation.
  @visibleForTesting
  bool get virtualConversationNeedsRebuildForTest =>
      _virtualConvStopped || _virtualConvUnsettled;

  /// Legacy: cancel on the implicit [_legacyHandle] conversation.
  void cancelGeneration() {
    _legacyHandle?.cancelGeneration();
  }

  /// Delete a conversation pointer. Called by
  /// [LiteRtLmConversationHandle.close].
  ///
  /// Not under [_nativeMutex]: with several live conversations on one engine
  /// (LiteRT-LM 0.19), a delete can run while another conversation decodes,
  /// and that is safe. The `deleteduring` probe deleted an idle conversation,
  /// and one whose stream was just cancelled, while a third streamed: its
  /// reply ended with a final chunk, equal to a run without the delete, and
  /// it answered a follow-up — on macOS CPU and Metal, Adreno 830, Mali-G715,
  /// a Tesla T4, Arc B390 and Arc 140V, and the Qualcomm, Google Tensor and
  /// Intel NPUs (native-v0.19.0-a; phase 1 "Pre-tag probe 3", L1 paid runs).
  /// The conversation deleted here has no operation of its own running: the
  /// delete waits for that ([NativeTurns.release]).
  void _deleteConversation(Pointer<LiteRtLmConversation> conv) {
    // Drop liveness first so any onCancel that races this teardown no-ops in
    // [_cancelOn] rather than dereferencing the pointer we are about to free.
    // A conversation that is not live was deleted already: deleting it again
    // would free it twice. No path should get here; debug builds say so.
    if (!_liveConvs.remove(conv)) {
      assert(false, 'conversation $conv deleted twice');
      return;
    }
    _executor.forget(conv);
    _sentConvs.remove(conv);
    _lastTurnEnds.remove(conv);
    _filteringConvs.remove(conv);
    _unsettledConvs.remove(conv);
    if (_bindings != null) {
      _bindings!.litert_lm_conversation_delete(conv);
      runtimeLog('[LiteRtLmFfi] Conversation closed');
    }
  }

  /// Legacy: close the implicit [_legacyHandle] conversation.
  void closeConversation() {
    _legacyHandle?.close();
    _legacyHandle = null;
  }

  /// Shutdown the engine and release all resources. Closes every live
  /// conversation handle first (legacy + any opened directly).
  ///
  /// Waits for any conversation create suspended inside [_guardCreate]. Since
  /// `litert_lm_conversation_create` runs on a spawned isolate, deleting the
  /// engine while one is in flight frees the engine out from under native code
  /// that is still dereferencing it.
  ///
  /// Consequently this never completes if the native create itself hangs. That
  /// is deliberate — the alternative is tearing down the engine underneath it —
  /// but it means [FfiInferenceModel.close] inherits the hang. There is no
  /// timeout escape hatch.
  ///
  /// So a native call on a live conversation or on the engine must go
  /// through these guards, or shutdown can free what it uses:
  /// [_protectNativeMutex] (it runs between turns, never beside another
  /// native call), [_liveBindingsFor] right before the call (the conversation
  /// and the engine are still alive), and, when the call awaits between that
  /// check and its end (a spawned isolate), [_guardCreate] around it all,
  /// which holds this shutdown off until it returns ([_sessionCall],
  /// [_cloneOn], [_activateTextLoraOn]).
  Future<void> shutdown() async {
    _isShuttingDown = true;
    // A scoring run in flight stops at its next target instead of running all
    // of them first.
    for (final stop in _scoringStops) {
      stop.value = 1;
    }
    // A session call in flight (Engine.createSession) runs inside the guard
    // awaited below: it is stopped first, or shutdown would wait for a whole
    // decode. A call that passed its check under the lock but had not reached
    // native when the cancel came would run on: the cancel is repeated until
    // the guard is free.
    _cancelLiveSessions();
    if (_createsInFlight > 0) {
      _createsQuiescent ??= Completer<void>();
      final quiescent = _createsQuiescent!.future;
      final again = _liveSessions.isEmpty
          ? null
          : Timer.periodic(
              const Duration(milliseconds: 100),
              (_) => _cancelLiveSessions(),
            );
      try {
        await quiescent;
      } finally {
        again?.cancel();
      }
    }

    // Copy because close() mutates _handles.
    for (final h in _handles.toList()) {
      h.close();
    }
    _handles.clear();
    _legacyHandle = null;

    // Tear down the shared virtual-session conversation too. A turn still
    // running on it is cancelled and the delete waits for its end, as for the
    // handles above.
    final vc = _virtualConv;
    if (vc != null) {
      _turns.release(vc);
      _virtualConv = null;
      _virtualActiveToken = null;
    }
    _releasedVirtualTokens.clear();
    _virtualTurnCounts.clear();
    _virtualStoppedExchanges.clear();
    _virtualStoppedExchangeReady.clear();
    // A conversation released while an operation ran on it is deleted when
    // that operation ends; the engine must outlive both. Said out loud when it
    // takes long: nothing else would show why shutdown does not return.
    await _turns.allEnded().timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw TimeoutException(
        'LiteRT-LM shutdown stopped after 10 s because a native generation '
        'did not end; the engine was deliberately not deleted while native '
        'still owns its conversation.',
        const Duration(seconds: 10),
      ),
    );

    // Sessions (Engine.createSession) left open: their calls were stopped and
    // have ended (above), so each is deleted under the lock before the
    // engine. Like a generation that does not end, a delete that does not
    // come keeps the engine: deleting it under native's session would free
    // what native still uses.
    if (_liveSessions.isNotEmpty && _bindings != null) {
      final sessions = _liveSessions.toList();
      await _protectNativeMutex(() async {
        for (final session in sessions) {
          if (_liveSessions.remove(session)) {
            _bindings!.litert_lm_session_delete(Pointer.fromAddress(session));
          }
        }
      }).timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw TimeoutException(
          'LiteRT-LM shutdown stopped after 10 s because the open sessions '
          'could not be deleted; the engine was deliberately not deleted '
          'while native still owns them.',
          const Duration(seconds: 10),
        ),
      );
    }
    if (_engine != null && _engine != nullptr && _bindings != null) {
      _bindings!.litert_lm_engine_delete(_engine!);
      _engine = null;
      runtimeLog('[LiteRtLmFfi] Engine deleted');
    }
    // After the delete, which removes the banks the dispatch wrote.
    _intelBanks?.release();
    _intelBanks = null;
    // engine_delete bulk-frees every remaining conversation at once; the
    // handle/virtual drains above already emptied the registry, but clear it so
    // no address can linger as a dangling "live" entry after a bulk free.
    _liveConvs.clear();
    // Deleted with the engine: no address may stay "live" to a late cancel.
    _liveSessions.clear();
    _cancelledSessions.clear();
    _executor.unknown();
    _sentConvs.clear();
    _lastTurnEnds.clear();
    _engineGeneration++;

    _isInitialized = false;
    _backend = null;
    _activationDataType = null;
    _gpuActivationReason = null;
    _bundleSamplerRead = const BundleSamplerRead.notRead();
    _promptTemplateOverride = null;
    _modelPath = null;
    _maxTokens = null;
    _prefillLengths = null;
    _linearAttentionState = null;
    _npuWindowRead = false;
    _freshConversationChunk = null;
    _freshConversationChunkAssumed = false;
    _warnedFreshPrompt = false;
    _warnedNpuSampling = false;
    _tokenizerMissing = false;
    _isShuttingDown = false;
  }

  /// Latched once the tokenizer symbols turn out to be missing from the loaded
  /// library, so a native bump that drops them degrades once and loudly rather
  /// than silently on every call. Reset by [shutdown] with the rest of the
  /// engine state.
  bool _tokenizerMissing = false;

  /// Token count for [text] from the model's own tokenizer, or null when it
  /// cannot be obtained.
  ///
  /// Null means "ask someone else" — no engine, engine shut down, the native
  /// call returned NULL (the only failure `engine.h` documents), or the
  /// tokenizer symbols are absent from this build. Callers budget context with
  /// this, and a budgeting helper that throws is worse than one that admits it
  /// does not know: `chat.dart` wraps the call in a bare catch that would
  /// swallow the throw and skip the increment entirely — a 100% undercount.
  ///
  /// It does NOT swallow everything. The bindings resolve symbols lazily
  /// (`late final _lookup(...)`), so the first call is where a missing symbol
  /// surfaces as `ArgumentError` — and that is precisely the signal that this
  /// fix has stopped working after a native bump. It is caught once, latched,
  /// and reported; every other error propagates.
  ///
  /// `litert_lm_engine_tokenize` is engine-level, not conversation-level: the
  /// tokenizer belongs to the model, so no session is required.
  Future<int?> tokenCount(String text) async {
    if (text.isEmpty) return 0; // measured: this tokenizer prepends no BOS
    if (_tokenizerMissing) return null;

    // Holds [_nativeMutex] like every other native call on this engine. The
    // C API is not documented as reentrant on one engine (see the field's own
    // comment), and `send_message_stream` is documented as non-blocking with
    // callbacks on a background thread — so the Dart isolate is free while a
    // decode runs, and an unguarded tokenize would reach liblitert_lm
    // concurrently with it. Callers arrive through the already-async
    // sizeInTokens, so the await costs nothing.
    return _protectNativeMutex(() async {
      final b = _bindings;
      final engine = _engine;
      // Re-read inside the lock: shutdown() can null these while we waited.
      if (b == null || engine == null || engine == nullptr) return null;

      // Allocated inside the try: the default allocator throws ArgumentError
      // when it cannot allocate, and this method promises not to throw.
      Pointer<Utf8>? textPtr;
      Pointer<LiteRtLmTokenizeResult> result = nullptr;
      try {
        textPtr = text.toNativeUtf8();
        final out = calloc<Pointer<LiteRtLmTokenizeResult>>();
        final int code;
        try {
          code = b.litert_lm_engine_tokenize(engine, textPtr.cast(), out);
          result = code == liteRtLmStatusOk ? out.value : nullptr;
        } finally {
          calloc.free(out);
        }
        if (result == nullptr) return null;
        final count = calloc<Size>();
        final int n;
        try {
          if (b.litert_lm_tokenize_result_get_num_tokens(result, count) !=
              liteRtLmStatusOk) {
            return null;
          }
          n = count.value;
        } finally {
          calloc.free(count);
        }
        // Non-empty text cannot legitimately tokenize to nothing, and the
        // count is bound from size_t, so a negative would be a sentinel we do
        // not understand. Either way it is a failure, not a budget of zero —
        // which would mark the turn free and undercount worse than the
        // estimate this replaced.
        if (n <= 0) return null;
        return n;
      } on ArgumentError catch (e) {
        // Either a missing symbol (lazy lookup firing here) or an allocation
        // failure. Both mean "no count this time"; only the first is permanent,
        // and telling them apart is not worth a string match — latch on the
        // lookup wording only, and let a one-off OOM retry next turn.
        final missing = e.toString().contains('Failed to lookup symbol');
        if (missing) _tokenizerMissing = true;
        runtimeLog(
          '[LiteRtLmFfi] tokenCount unavailable${missing ? ' (symbol missing '
                    'from this native build — sizeInTokens will estimate from '
                    'here on)' : ''}: $e',
        );
        return null;
      } finally {
        if (result != nullptr) b.litert_lm_tokenize_result_delete(result);
        if (textPtr != null) calloc.free(textPtr);
      }
    });
  }

  /// The tokens in [conv]'s KV cache (`litert_lm_conversation_get_token_count`),
  /// read under [_nativeMutex]: a turn on any conversation of the engine ends
  /// before it, and a completed turn ends settled ([_settleCompletedTurn]).
  /// Throws [StateError] when the conversation or the engine is gone,
  /// [LiteRtLmNativeException] when native fails.
  Future<int> _kvTokenCountOn(Pointer<LiteRtLmConversation> conv) =>
      _protectNativeMutex(() async {
        final b = _liveBindingsFor(conv);
        try {
          return readLiteRtLmSize(
            'litert_lm_conversation_get_token_count',
            (out) => b.litert_lm_conversation_get_token_count(conv, out),
            b.lastError,
          );
        } on LiteRtLmCallException catch (e) {
          throw LiteRtLmNativeException('$e');
        }
      });

  /// [messageJson] rendered by [conv]'s template
  /// (`litert_lm_conversation_render_message_to_string`), or its preface
  /// when null (`litert_lm_conversation_render_preface_to_string`). Under
  /// [_nativeMutex]; the string native returns is copied before the lock
  /// goes, as the next render replaces it.
  Future<String> _renderOn(
    Pointer<LiteRtLmConversation> conv,
    String? messageJson,
  ) => _protectNativeMutex(() async {
    final b = _liveBindingsFor(conv);
    final json = messageJson?.toNativeUtf8();
    try {
      final call = json == null
          ? 'litert_lm_conversation_render_preface_to_string'
          : 'litert_lm_conversation_render_message_to_string';
      final Pointer<Char> text;
      try {
        b.litert_lm_clear_last_error();
        text = readLiteRtLmPointer<Char>(
          call,
          (out) => json == null
              ? b.litert_lm_conversation_render_preface_to_string(conv, out)
              : b.litert_lm_conversation_render_message_to_string(
                  conv,
                  json.cast(),
                  out,
                ),
          b.lastError,
        );
      } on LiteRtLmCallException catch (e) {
        throw LiteRtLmNativeException('$e');
      }
      if (text == nullptr) {
        throw LiteRtLmNativeException('$call returned no text');
      }
      return nativeText(text.cast());
    } finally {
      if (json != null) calloc.free(json);
    }
  });

  /// A new native conversation holding [source]'s state
  /// (`litert_lm_conversation_clone`: its history and KV cache), as a handle
  /// of its own, registered as one this client created. Under
  /// [_nativeMutex], held off [shutdown].
  Future<LiteRtLmConversationHandle> _cloneOn(
    LiteRtLmConversationHandle source,
  ) => _guardCreate(
    () => _protectNativeMutex(() async {
      final conv = source._conversation;
      if (conv == null) throw StateError('Conversation handle is closed');
      final b = _liveBindingsFor(conv);
      final Pointer<LiteRtLmConversation> cloned;
      try {
        b.litert_lm_clear_last_error();
        cloned = createLiteRtLm<LiteRtLmConversation>(
          'litert_lm_conversation_clone',
          (out) => b.litert_lm_conversation_clone(conv, out),
          b.lastError,
        );
      } on LiteRtLmCallException catch (e) {
        throw LiteRtLmNativeException('$e');
      }
      // The clone runs the session's clone, which may switch the executor's
      // context.
      _executor.unknown();
      _liveConvs.add(cloned);
      // A clone keeps its source's config, the channel filter included.
      if (_filteringConvs.contains(conv)) _filteringConvs.add(cloned);
      final handle = LiteRtLmConversationHandle._(
        this,
        cloned,
        source._multimodalOrder,
        source._constraint,
      );
      _handles.add(handle);
      return handle;
    }),
  );

  // ---- Kotlin's Session API (Engine.createSession), session_ffi.dart ----

  /// The sessions this client created and has not deleted, by address;
  /// [shutdown] deletes what is left.
  final Set<int> _liveSessions = {};

  /// The sessions whose caller asked them to stop ([sessionCancel]): a call
  /// on one that has not reached native yet is refused under the lock
  /// instead of running, and a CANCELLED end is the caller's, not a failure.
  /// LiteRT-LM does not support reusing a cancelled session, so the mark is
  /// never cleared while the session lives.
  final Set<int> _cancelledSessions = {};

  /// The status name a session call reports when its caller cancelled it.
  static const _sessionCancelled = 'CANCELLED';

  /// Runs a session call on a spawned isolate under [_nativeMutex], held off
  /// [shutdown]; a non-zero status is a [LiteRtLmNativeException] naming
  /// [call] and LiteRT-LM's last error. [publish] runs with the result before
  /// the guard is left, so [shutdown] sees what the call made.
  ///
  /// A prefill or decode ([stoppable]) that its caller stopped
  /// ([sessionCancel]) ends normally, as a stopped stream does: before native
  /// started it, without running; while it ran, with what native returned
  /// (the text decoded until then, or nothing when native answers
  /// CANCELLED). One that [shutdown] stopped is a [StateError].
  Future<SessionCallResult> _sessionCall(
    String call,
    Future<SessionCallResult> Function(int engineAddr) body, {
    int? session,
    bool stoppable = false,
    void Function(SessionCallResult r)? publish,
  }) => _guardCreate(
    () => _protectNativeMutex(() async {
      final engine = _engine;
      if (_isShuttingDown || engine == null || engine == nullptr) {
        throw StateError('The LiteRT-LM engine is not loaded.');
      }
      const stopped = (code: 0, address: 0, text: '', message: null);
      if (session != null) {
        if (!_liveSessions.contains(session)) {
          throw StateError('The session is closed.');
        }
        // Asked to stop before native started it: native's cancel found
        // nothing running, so the call does not run.
        if (_cancelledSessions.contains(session)) {
          if (stoppable) return stopped;
          throw StateError('$call: the session was cancelled.');
        }
      }
      // A session runs its own context on the executor.
      _executor.unknown();
      final r = await body(engine.address);
      final byCaller = session != null && _cancelledSessions.contains(session);
      if (session != null && _isShuttingDown && !byCaller) {
        // A session the call made (a clone) still exists natively: published,
        // so shutdown deletes it with the others instead of leaking it.
        if (r.code == liteRtLmStatusOk && r.address != 0) publish?.call(r);
        throw StateError(
          '$call: the engine was closed while the call ran; the session was '
          'stopped and deleted with it.',
        );
      }
      if (r.code != liteRtLmStatusOk) {
        if (stoppable &&
            byCaller &&
            liteRtLmStatusName(r.code) == _sessionCancelled) {
          return stopped;
        }
        throw LiteRtLmNativeException(
          '$call failed with ${liteRtLmStatusName(r.code)}'
          '${r.message == null ? '' : ': ${r.message}'}',
        );
      }
      publish?.call(r);
      return r;
    }),
  );

  /// A new session (`litert_lm_engine_create_session`), by address.
  Future<int> createSession(SessionSettings settings) async {
    final r = await _sessionCall(
      'litert_lm_engine_create_session',
      (engine) => createSessionOffMainIsolate(
        engineAddr: engine,
        settings: settings,
        library: _library,
      ),
      publish: (r) => _liveSessions.add(r.address),
    );
    return r.address;
  }

  /// `litert_lm_session_run_prefill`.
  Future<void> sessionPrefill(int session, List<SessionInput> inputs) =>
      _sessionCall(
        'litert_lm_session_run_prefill',
        (_) => sessionPrefillOffMainIsolate(
          sessionAddr: session,
          inputs: inputs,
          library: _library,
        ),
        session: session,
        stoppable: true,
      );

  /// `litert_lm_session_run_decode`, or `litert_lm_session_generate_content`
  /// with [inputs]: the first candidate's text.
  Future<String> sessionDecode(
    int session, {
    List<SessionInput>? inputs,
  }) async => (await _sessionCall(
    inputs == null
        ? 'litert_lm_session_run_decode'
        : 'litert_lm_session_generate_content',
    (_) => sessionDecodeOffMainIsolate(
      sessionAddr: session,
      inputs: inputs,
      library: _library,
    ),
    session: session,
    stoppable: true,
  )).text!;

  /// `litert_lm_session_clone`, by address.
  Future<int> sessionClone(int session) async {
    final r = await _sessionCall(
      'litert_lm_session_clone',
      (_) => sessionCloneOff(sessionAddr: session, library: _library),
      session: session,
      publish: (r) => _liveSessions.add(r.address),
    );
    return r.address;
  }

  /// `litert_lm_session_cancel_process`: asks the session's prefill or
  /// decode in flight to stop, and marks the session so a call queued on it
  /// is refused before native ([_cancelledSessions]). Thread-safe natively,
  /// so it runs here, outside the lock the call it stops holds; also while
  /// [shutdown] runs, until the session is deleted.
  void sessionCancel(int session) {
    final b = _bindings;
    if (b == null || !_liveSessions.contains(session)) return;
    _cancelledSessions.add(session);
    b.litert_lm_session_cancel_process(Pointer.fromAddress(session));
  }

  /// Stops every live session's call in flight, for [shutdown]: native's
  /// cancel, without the caller's mark, so the stream it stops ends with an
  /// error ([_sessionStreamFailure]).
  void _cancelLiveSessions() {
    final b = _bindings;
    if (b == null) return;
    for (final session in _liveSessions) {
      b.litert_lm_session_cancel_process(Pointer.fromAddress(session));
    }
  }

  /// Test seam: marks [session] live without a native engine, as a create
  /// does.
  @visibleForTesting
  void seedLiveSessionForTest(int session) => _liveSessions.add(session);

  /// Test seam: whether [session] was cancelled by its caller.
  @visibleForTesting
  bool isSessionCancelledForTest(int session) =>
      _cancelledSessions.contains(session);

  /// `litert_lm_session_delete`, under the lock, after a call in flight on it.
  Future<void> sessionDelete(int session) => _protectNativeMutex(() async {
    if (!_liveSessions.remove(session)) return;
    _cancelledSessions.remove(session);
    final b = _bindings;
    if (b == null || _engine == null) return;
    b.litert_lm_session_delete(Pointer.fromAddress(session));
  });

  /// `litert_lm_session_generate_content_stream`: the decode's chunks of
  /// text, through the stream proxy every conversation streams through. The
  /// lock is held from the call until native's final or error chunk; a
  /// cancelled subscription cancels the session and waits for that end.
  ///
  /// How it ends: a stop the caller asked for ([sessionCancel], during the
  /// prefill, the decode, or before native started) ends the stream normally
  /// with what came before it; [shutdown] ends it with a [StateError]; any
  /// other native error, the context window's end included ("Max number of
  /// tokens reached.", which the C API and Kotlin report as an error too), is
  /// a [LiteRtLmNativeException].
  Stream<String> sessionGenerateStream(int session, List<SessionInput> inputs) {
    late final StreamController<String> out;
    var started = false;
    var ended = false;
    var consumerCancelled = false;
    final end = Completer<void>();
    out = StreamController<String>(
      onListen: () {
        started = true;
        unawaited(() async {
          try {
            await _guardCreate(
              () => _protectNativeMutex(() async {
                await _sessionStream(
                  session,
                  inputs,
                  out,
                  () => consumerCancelled,
                  () => ended = true,
                );
                ended = true;
              }),
            );
          } on Object catch (e, st) {
            if (!out.isClosed && !consumerCancelled) out.addError(e, st);
          } finally {
            ended = true;
            if (!end.isCompleted) end.complete();
            if (!out.isClosed) await out.close();
          }
        }());
      },
      onCancel: () {
        if (!started || ended) return null;
        consumerCancelled = true;
        sessionCancel(session);
        return end.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      },
    );
    return out.stream;
  }

  /// One streamed generation, while the caller holds the lock: completes
  /// when native has sent its final or error chunk (or refused the call).
  Future<void> _sessionStream(
    int session,
    List<SessionInput> inputs,
    StreamController<String> out,
    bool Function() abandoned,
    void Function() nativeEnded,
  ) async {
    final b = _bindings;
    final engine = _engine;
    if (_isShuttingDown || b == null || engine == null || engine == nullptr) {
      throw StateError('The LiteRT-LM engine is not loaded.');
    }
    if (!_liveSessions.contains(session)) {
      throw StateError('The session is closed.');
    }
    // Asked to stop before native started: the caller's stop, so the stream
    // ends normally with nothing.
    if (_cancelledSessions.contains(session)) return;
    if (_missingChunkAccessors.isNotEmpty) {
      throw StateError(
        'libLiteRtLm does not export ${_missingChunkAccessors.join(', ')}: '
        'a streamed chunk cannot be read.',
      );
    }
    _executor.unknown();
    final done = Completer<void>();
    late final NativeCallable<StreamCallbackNative> callable;
    callable = NativeCallable<StreamCallbackNative>.listener((
      Pointer<Void> _,
      Pointer<Char> chunk,
      int isFinal,
      Pointer<Char> errorMsg,
    ) {
      if (done.isCompleted) return;
      if (errorMsg != nullptr) {
        // Ended natively: a cancel of the subscription after this error has
        // nothing to stop.
        nativeEnded();
        final error = decodeNativeString(errorMsg, maxBytes: _maxErrorBytes);
        _proxyFreeString!(errorMsg);
        if (chunk != nullptr) _proxyFreeString!(chunk);
        if (!out.isClosed && !abandoned()) {
          final failure = _sessionStreamFailure(session, error);
          if (failure != null) out.addError(failure);
        }
        callable.close();
        done.complete();
        return;
      }
      if (chunk != nullptr) {
        final text = decodeNativeString(chunk);
        _proxyFreeString!(chunk);
        if (!out.isClosed && !abandoned()) out.add(text);
      }
      if (isFinal != 0) {
        nativeEnded();
        callable.close();
        done.complete();
      }
    });
    final outProxyFn = calloc<Pointer<NativeFunction<StreamCallbackNative>>>();
    final Pointer<Void> proxyData;
    final Pointer<NativeFunction<StreamCallbackNative>> proxyFn;
    try {
      proxyData = _proxyCreate!(
        callable.nativeFunction,
        nullptr,
        _chunkGetText,
        _chunkGetError,
        _chunkIsFinal,
        outProxyFn,
      );
      proxyFn = outProxyFn.value;
    } finally {
      calloc.free(outProxyFn);
    }
    if (proxyData == nullptr || proxyFn == nullptr) {
      callable.close();
      throw StateError('stream_proxy_create_v1 returned null.');
    }
    final SessionCallResult r;
    try {
      r = await sessionStreamOff(
        sessionAddr: session,
        inputs: inputs,
        callbackAddr: proxyFn.address,
        callbackDataAddr: proxyData.address,
        library: _library,
      );
    } catch (_) {
      releaseRefusedStreamProxy(-1, proxyData, _proxyDestroy!);
      callable.close();
      rethrow;
    }
    if (r.code != liteRtLmStatusOk) {
      nativeEnded();
      // No callback comes for a refused call: its proxy is freed here.
      releaseRefusedStreamProxy(r.code, proxyData, _proxyDestroy!);
      callable.close();
      // A stop during the prefill, which native runs before it returns.
      final failure = _sessionStreamFailure(
        session,
        '${liteRtLmStatusName(r.code)}'
        '${r.message == null ? '' : ': ${r.message}'}',
      );
      if (failure != null) throw failure;
      return;
    }
    await done.future;
  }

  /// What a session stream's native [error] ends it with: null (a normal
  /// end) for a stop its caller asked for, a [StateError] for one [shutdown]
  /// asked for, else a [LiteRtLmNativeException].
  Object? _sessionStreamFailure(int session, String error) {
    if (error.startsWith(_sessionCancelled)) {
      if (_cancelledSessions.contains(session)) return null;
      if (_isShuttingDown) {
        return StateError(
          'The engine was closed while the session generated: the session '
          'was stopped and deleted with it.',
        );
      }
    }
    return LiteRtLmNativeException('Session stream error: $error');
  }

  /// Test seam: what a session stream ends with on [error]
  /// ([_sessionStreamFailure]), with [shuttingDown] as [shutdown] sets it.
  @visibleForTesting
  Object? sessionStreamFailureForTest(
    int session,
    String error, {
    bool shuttingDown = false,
  }) {
    final was = _isShuttingDown;
    _isShuttingDown = shuttingDown;
    try {
      return _sessionStreamFailure(session, error);
    } finally {
      _isShuttingDown = was;
    }
  }

  /// The bindings, for a native call on [conv]: a [StateError] when the
  /// engine is gone or [conv] is no longer one of its conversations.
  LiteRtLmBindings _liveBindingsFor(Pointer<LiteRtLmConversation> conv) {
    final b = _bindings;
    if (b == null ||
        _isShuttingDown ||
        _engine == null ||
        !_liveConvs.contains(conv)) {
      throw StateError('The conversation or its engine is closed.');
    }
    return b;
  }

  /// The engine's token ids for [text], with no BOS added: what the option
  /// scorer of `InferenceModel.createDecider` compares. Unlike [tokenCount]
  /// it throws: a [StateError] without a loaded engine, and a
  /// [LiteRtLmNativeException] when the native call fails. Holds
  /// [_nativeMutex].
  Future<List<int>> tokenIds(String text) => _protectNativeMutex(() async {
    final b = _bindings;
    final engine = _engine;
    if (b == null || engine == null || engine == nullptr) {
      throw StateError('The LiteRT-LM engine is not loaded.');
    }
    final textPtr = text.toNativeUtf8();
    Pointer<LiteRtLmTokenizeResult> result = nullptr;
    try {
      try {
        result = createLiteRtLm(
          'litert_lm_engine_tokenize',
          (out) => b.litert_lm_engine_tokenize(engine, textPtr.cast(), out),
          b.lastError,
        );
      } on LiteRtLmCallException catch (e) {
        throw LiteRtLmNativeException(
          'litert_lm_engine_tokenize failed for a text of ${text.length} '
          'characters: $e',
        );
      }
      final r = result;
      final int n;
      final Pointer<Int> ids;
      try {
        n = readLiteRtLmSize(
          'litert_lm_tokenize_result_get_num_tokens',
          (out) => b.litert_lm_tokenize_result_get_num_tokens(r, out),
          b.lastError,
        );
        ids = readLiteRtLmPointer<Int>(
          'litert_lm_tokenize_result_get_tokens',
          (out) => b.litert_lm_tokenize_result_get_tokens(r, out),
          b.lastError,
        );
      } on LiteRtLmCallException catch (e) {
        throw LiteRtLmNativeException('$e');
      }
      // Non-empty text cannot tokenise to nothing (see [tokenCount]).
      if (n < 0 || (n == 0 && text.isNotEmpty) || (n > 0 && ids == nullptr)) {
        throw LiteRtLmNativeException(
          'litert_lm_engine_tokenize returned $n tokens for a text of '
          '${text.length} characters',
        );
      }
      return [for (var i = 0; i < n; i++) ids[i]];
    } finally {
      if (result != nullptr) b.litert_lm_tokenize_result_delete(result);
      calloc.free(textPtr);
    }
  });

  /// The text of [ids], from the engine's tokenizer, malformed UTF-8 (a
  /// token that ends inside a character) replaced rather than thrown. Throws
  /// as [tokenIds].
  Future<String> detokenizeIds(List<int> ids) => _protectNativeMutex(() async {
    final b = _bindings;
    final engine = _engine;
    if (b == null || engine == null || engine == nullptr) {
      throw StateError('The LiteRT-LM engine is not loaded.');
    }
    final tokens = calloc<Int>(ids.isEmpty ? 1 : ids.length);
    Pointer<LiteRtLmDetokenizeResult> result = nullptr;
    try {
      for (var i = 0; i < ids.length; i++) {
        tokens[i] = ids[i];
      }
      try {
        result = createLiteRtLm(
          'litert_lm_engine_detokenize',
          (out) =>
              b.litert_lm_engine_detokenize(engine, tokens, ids.length, out),
          b.lastError,
        );
      } on LiteRtLmCallException catch (e) {
        throw LiteRtLmNativeException(
          'litert_lm_engine_detokenize failed for $ids: $e',
        );
      }
      final r = result;
      final Pointer<Char> text;
      try {
        text = readLiteRtLmPointer<Char>(
          'litert_lm_detokenize_result_get_string',
          (out) => b.litert_lm_detokenize_result_get_string(r, out),
          b.lastError,
        );
      } on LiteRtLmCallException catch (e) {
        throw LiteRtLmNativeException('$e');
      }
      if (text == nullptr) {
        throw LiteRtLmNativeException(
          'litert_lm_engine_detokenize returned no text',
        );
      }
      return nativeText(text.cast());
    } finally {
      if (result != nullptr) b.litert_lm_detokenize_result_delete(result);
      calloc.free(tokens);
    }
  });

  /// [content] as one user message, rendered by the model's chat template up
  /// to where its reply begins. On a spawned isolate, under [_nativeMutex];
  /// [shutdown] waits for it.
  Future<String> renderUserMessage(String content) => _guardCreate(
    () => _protectNativeMutex(() async {
      final engine = _engine;
      if (_isShuttingDown || engine == null || engine == nullptr) {
        throw StateError('The LiteRT-LM engine is not loaded.');
      }
      // A throwaway conversation on the executor.
      _executor.unknown();
      return renderUserMessageOffMainIsolate(
        engineAddr: engine.address,
        content: content,
        library: _library,
      );
    }),
  );

  /// The stop flags of the scoring runs in flight; [shutdown] sets them.
  final Set<Pointer<Int32>> _scoringStops = {};

  /// Scores [targets] as the model's continuation of [prompt] in one fresh
  /// session without a prompt template (`OptionScorer.score`). On a spawned
  /// isolate, under [_nativeMutex], so it runs between turns of any
  /// conversation on this engine; [shutdown] waits for it.
  ///
  /// [cancelSignal], [stops] and [shutdown] stop the run before its prefill or
  /// between targets: a cancel fails it with `ScoringCancelledException`, a
  /// stop of [stops] (its scorer closed) and a shutdown with [StateError]. A
  /// cancel while the run still waits for [_nativeMutex] — behind a chat turn,
  /// which holds it until the turn ends — fails it at once; the run then
  /// never starts.
  Future<ScoringRun> scoreTargets(
    String prompt,
    List<String> targets, {
    CancelSignal? cancelSignal,
    ScoringStops? stops,
  }) {
    final run = _guardCreate(
      () => _protectNativeMutex(() async {
        final engine = _engine;
        if (_isShuttingDown || engine == null || engine == nullptr) {
          throw StateError('The LiteRT-LM engine is not loaded.');
        }
        if (cancelSignal?.isCancelled ?? false) {
          throw const ScoringCancelledException('The decision was cancelled.');
        }
        if (stops?.isStopped ?? false) {
          throw ScoringStoppedError('The option scorer is closed.');
        }
        // A session of its own on the executor.
        _executor.unknown();
        final stop = calloc<Int32>();
        _scoringStops.add(stop);
        stops?.track(stop);
        var running = true;
        if (cancelSignal != null) {
          unawaited(
            cancelSignal.whenCancelled.then((_) {
              if (running) stop.value = 1;
            }),
          );
        }
        try {
          return await scoreTargetsOffMainIsolate(
            engineAddr: engine.address,
            prompt: prompt,
            targets: targets,
            stopFlagAddr: stop.address,
            library: _library,
          );
        } on ScoringCancelledException {
          if (cancelSignal?.isCancelled ?? false) rethrow;
          if (_isShuttingDown) {
            throw ScoringStoppedError(
              'The model was closed while it scored options.',
            );
          }
          if (stops?.isStopped ?? false) {
            throw ScoringStoppedError(
              'The option scorer was closed while it scored.',
            );
          }
          rethrow;
        } finally {
          running = false;
          _scoringStops.remove(stop);
          stops?.untrack(stop);
          calloc.free(stop);
        }
      }),
    );
    if (cancelSignal == null) return run;
    // Answer a cancel now even while the run waits for the mutex; the run
    // itself then fails at its first check, and nobody reads that.
    final cancelled = Completer<ScoringRun>();
    unawaited(
      cancelSignal.whenCancelled.then((_) {
        if (!cancelled.isCompleted) {
          cancelled.completeError(
            const ScoringCancelledException('The decision was cancelled.'),
          );
        }
      }),
    );
    unawaited(
      run.then(
        (value) {
          if (!cancelled.isCompleted) cancelled.complete(value);
        },
        onError: (Object e, StackTrace st) {
          if (!cancelled.isCompleted) {
            cancelled.completeError(e, st);
          } else if (e is! ScoringCancelledException &&
              e is! ScoringStoppedError) {
            // The caller already has its cancel; a run that then failed for
            // a reason of its own is still said, release builds included.
            // ignore: avoid_print
            print(
              '[litertlm_dart] a scoring run cancelled by its caller then '
              'failed: $e',
            );
          }
        },
      ),
    );
    return cancelled.future;
  }

  /// Get session metrics from the given conversation including token usage.
  /// Returns empty BenchmarkInfo if benchmark unavailable.
  BenchmarkInfo _getMetricsOn(Pointer<LiteRtLmConversation> conv) {
    final testMetrics = metricsForTest;
    if (testMetrics != null) return testMetrics(conv);
    final turns = _readBenchmarkOn(conv);
    return turns == null ? const BenchmarkInfo() : benchmarkInfoOf(turns);
  }

  /// LiteRT-LM's benchmark record of [conv], turn by turn; null when native
  /// gives none (no bindings, a conversation no longer live, no record, or a
  /// getter that failed, which is logged). Never waits: a completed turn ends
  /// settled ([_settleCompletedTurn]).
  NativeBenchmark? _readBenchmarkOn(Pointer<LiteRtLmConversation> conv) {
    final b = _bindings;
    if (b == null || !_liveConvs.contains(conv)) return null;
    // Reached from a turn's end (the virtual snapshot) and from the
    // adapter's reads after a stream ends: whatever the read throws (a
    // getter missing from the library is an ArgumentError at its lazy
    // lookup, its cleanup included) is logged and read as no record, never
    // let out into the turn's end.
    try {
      return _readBenchmarkWith(b, conv);
    } on Object catch (e) {
      runtimeLog('[LiteRtLmFfiClient] Error getting metrics: $e');
      return null;
    }
  }

  NativeBenchmark? _readBenchmarkWith(
    LiteRtLmBindings b,
    Pointer<LiteRtLmConversation> conv,
  ) {
    final out = calloc<Pointer<LiteRtLmBenchmarkInfo>>();
    final Pointer<LiteRtLmBenchmarkInfo> info;
    try {
      final code = b.litert_lm_conversation_get_benchmark_info(conv, out);
      info = code == liteRtLmStatusOk ? out.value : nullptr;
    } finally {
      calloc.free(out);
    }
    if (info == nullptr) return null;

    try {
      int size(String call, int Function(Pointer<Size>) get) =>
          readLiteRtLmSize(call, get, b.lastError);
      double number(String call, int Function(Pointer<Double>) get) =>
          readLiteRtLmDouble(call, get, b.lastError);

      final numPrefillTurns = size(
        'litert_lm_benchmark_info_get_num_prefill_turns',
        (o) => b.litert_lm_benchmark_info_get_num_prefill_turns(info, o),
      );
      final numDecodeTurns = size(
        'litert_lm_benchmark_info_get_num_decode_turns',
        (o) => b.litert_lm_benchmark_info_get_num_decode_turns(info, o),
      );
      final prefill = [
        for (var i = 0; i < numPrefillTurns; i++)
          (
            tokens: size(
              'litert_lm_benchmark_info_get_prefill_token_count_at',
              (o) => b.litert_lm_benchmark_info_get_prefill_token_count_at(
                info,
                i,
                o,
              ),
            ),
            tokensPerSecond: number(
              'litert_lm_benchmark_info_get_prefill_tokens_per_sec_at',
              (o) => b.litert_lm_benchmark_info_get_prefill_tokens_per_sec_at(
                info,
                i,
                o,
              ),
            ),
          ),
      ];
      final decode = [
        for (var i = 0; i < numDecodeTurns; i++)
          (
            tokens: size(
              'litert_lm_benchmark_info_get_decode_token_count_at',
              (o) => b.litert_lm_benchmark_info_get_decode_token_count_at(
                info,
                i,
                o,
              ),
            ),
            tokensPerSecond: number(
              'litert_lm_benchmark_info_get_decode_tokens_per_sec_at',
              (o) => b.litert_lm_benchmark_info_get_decode_tokens_per_sec_at(
                info,
                i,
                o,
              ),
            ),
          ),
      ];
      final window = calloc<Int>();
      final int maxNumTokens;
      try {
        maxNumTokens =
            b.litert_lm_benchmark_info_get_max_num_tokens(info, window) ==
                liteRtLmStatusOk
            ? window.value
            : 0;
      } finally {
        calloc.free(window);
      }
      final initToFirstTokenSeconds = number(
        'litert_lm_benchmark_info_get_init_to_first_token_time_in_second',
        (o) =>
            b.litert_lm_benchmark_info_get_init_to_first_token_time_in_second(
              info,
              o,
            ),
      );
      return (
        initSeconds: number(
          'litert_lm_benchmark_info_get_total_init_time_in_second',
          (o) =>
              b.litert_lm_benchmark_info_get_total_init_time_in_second(info, o),
        ),
        timeToFirstTokenSeconds: number(
          'litert_lm_benchmark_info_get_time_to_first_token',
          (o) => b.litert_lm_benchmark_info_get_time_to_first_token(info, o),
        ),
        initToFirstTokenSeconds: initToFirstTokenSeconds,
        prefill: prefill,
        decode: decode,
        maxNumTokens: maxNumTokens,
      );
    } on LiteRtLmCallException catch (e) {
      runtimeLog('[LiteRtLmFfiClient] Error getting metrics: $e');
      return null;
    } finally {
      b.litert_lm_benchmark_info_delete(info);
    }
  }

  /// Legacy: metrics for the implicit [_legacyHandle] conversation.
  BenchmarkInfo getSessionMetrics() {
    final h = _legacyHandle;
    if (h == null) return const BenchmarkInfo();
    return h.getSessionMetrics();
  }

  void _assertInitialized() {
    if (!_isInitialized || _engine == null || _engine == nullptr) {
      throw StateError('Engine not initialized. Call initialize() first.');
    }
  }

  void _assertConversation() {
    if (_legacyHandle == null || _legacyHandle!.isClosed) {
      throw StateError('No conversation. Call createConversation() first.');
    }
  }
}

/// Name of a LiteRT-LM activation wire value, for logs and errors.
String _activationName(int value) => switch (value) {
  0 => 'float32',
  1 => 'float16',
  2 => 'int16',
  3 => 'int8',
  _ => 'type $value',
};

/// A scoring run stopped on purpose — its scorer or its model closed — as
/// opposed to a native call that failed (a plain [StateError]). Main isolate
/// only, like [ScoringStops].
final class ScoringStoppedError extends StateError {
  ScoringStoppedError(super.message);
}

/// The stop flags of one owner's scoring runs — an option scorer's — so that
/// closing it stops what it has in flight and refuses what it starts later.
/// Main isolate only: the flags are set and freed there.
final class ScoringStops {
  final Set<Pointer<Int32>> _flags = {};
  bool _stopped = false;

  /// Whether [stopAll] ran.
  bool get isStopped => _stopped;

  /// Adds a run's flag, set at once if [stopAll] already ran.
  void track(Pointer<Int32> flag) {
    if (_stopped) flag.value = 1;
    _flags.add(flag);
  }

  /// Removes a run's flag; call it before freeing the flag, so [stopAll]
  /// never writes to freed memory.
  void untrack(Pointer<Int32> flag) => _flags.remove(flag);

  /// Stops every run in flight at its next check and every later run before
  /// it starts.
  void stopAll() {
    _stopped = true;
    for (final flag in _flags) {
      flag.value = 1;
    }
  }
}
