// ORT-GenAI text generation over `dart:ffi`, driven from a long-lived worker
// isolate — the productionized form of the throughput spike at
// `scratchpad/ort_genai_spike/bin/main.dart` (hardened plan Phase 3, Task 1).
//
// Why a long-lived worker and not `Isolate.run` per call (mirrors core's
// embedding worker host, `flutter_edge_ai/lib/src/embedding/embedding_host_io.dart`):
//   - Model + tokenizer load costs hundreds of ms and must happen once.
//   - FFI `Pointer`/`DynamicLibrary` cannot cross isolate boundaries — every
//     native handle (model, tokenizer, generator) is created and used
//     entirely inside the worker; only sendable values (strings, ints,
//     bools, plain data classes) cross the port. This resolves D4 by
//     construction: no FFI handle ever crosses an isolate.
//   - ORT-GenAI has no native stream callback (unlike LiteRT-LM's
//     `stream_proxy`), so the decode loop is Dart-driven. Reloading the
//     model+tokenizer on every `Isolate.run` call (~hundreds of ms) would
//     dwarf the ~18ms/token decode cost this is trying to measure/serve.
//
// The worker loop — one request at a time, close without a kill — lives in
// `gen_ai_worker.dart`; this file holds the main-isolate client and the
// `dart:ffi` engine that loop drives (`_FfiGenAiEngine`).
//
// GOTCHA (verified in the spike, and load-bearing here): on this GenAI
// version the prompt forward pass (prefill) runs INSIDE
// `OgaGenerator_AppendTokenSequences`, not the first `GenerateNextToken`.
// Every timing/stop-flag decision below assumes that.
//
// iOS shape (verified via otool -L / nm -gU on the extracted xcframework
// slice, see `hook/build.dart`'s iOS branch doc): Microsoft's
// `onnxruntime-genai.framework/onnxruntime-genai` links ORT STATICALLY and,
// since ORT-GenAI 0.18.0, exports only `Oga*` (its ORT stays private). So
// [_openGenAiLibraries] opens that one library on iOS and returns it as both
// halves of its tuple; the plain-ORT embedding arm (`ort_ffi_client.dart`)
// opens the separate `onnxruntime.framework` instead.
import 'dart:async';
import 'dart:collection' show Queue;
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as pkg_ffi;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart';
import 'package:mutex/mutex.dart';

import '../onnx_sampling.dart';
import 'gen_ai_adapters.dart';
import 'gen_ai_protocol.dart';
import 'gen_ai_turns.dart';
import 'gen_ai_worker.dart';
import '../onnx_execution_providers.dart' show onnxDeclaredBackend;
import '../onnx_media.dart';
import 'load_probe_steps.dart';
import 'ort_genai_bindings.g.dart';
import 'ort_telemetry.dart';
import 'tokenizer_special_tokens.dart';

/// Env var override for host tests / macOS dev: a directory containing both
/// `libonnxruntime` and `libonnxruntime-genai` (platform-specific names) —
/// mirrors `ort_ffi_client.dart`'s `FLUTTER_GEMMA_ORT_LIBRARY` for the plain
/// ORT embedding arm. Production app builds never set this; `hook/build.dart`
/// (Task 4) resolves the CodeAsset bundle instead once it lands.
const genAiLibsDirEnvVar = 'FLUTTER_GEMMA_ORT_GENAI_LIBS';

/// One user turn to generate a response for. [GenAiFfiClient] applies the
/// model's own chat template (`OgaTokenizerApplyChatTemplate`) inside the
/// worker — callers (`OnnxSession`) pass raw content, never pre-formatted
/// turn markers (Task 3: onnx routes through the SDK-owns-templates path).
///
/// Must stay a plain sendable data class — it crosses the isolate port.
class GenAiTurn {
  const GenAiTurn({
    required this.userContent,
    this.systemInstruction,
    this.isFirstTurn = false,
    this.maxOutputTokens,
    this.searchOptions = const {},
    this.sessionId,
  });

  /// Which session's generator this turn runs on: null is the legacy
  /// singleton session (`createSession`), any other value an `openSession`
  /// session, each with its own generator (and KV cache). Turns of different
  /// sessions never run at the same time.
  final int? sessionId;

  /// Raw user-turn content (tool responses are already folded into plain
  /// text by `Message._formatToolResponseContent` upstream, via the
  /// raw-mode `transformToChatPrompt`).
  final String userContent;

  /// System role content. [GenAiFfiClient]'s worker puts it in a session's
  /// context (as a `system` message) once, on the turn that starts the
  /// session: [isFirstTurn], or the first of the session's turns to reach
  /// the worker. Later turns rely on the persistent generator's KV cache,
  /// and its history, to remember it, so `OnnxSession` sends it on every
  /// turn to that client; any other client gets it on [isFirstTurn] only,
  /// matching every other raw-mode engine's posture.
  final String? systemInstruction;

  /// True for the first turn of a session: destroys any live generator and
  /// creates a fresh one (fresh KV cache) instead of reusing it.
  final bool isFirstTurn;

  /// Cap on GENERATED tokens for this turn — distinct from the model's
  /// context-window `max_length`, which is set once when the generator is
  /// created (see [GenAiClient.load]'s `contextWindow`).
  final int? maxOutputTokens;

  /// Search options (`do_sample`, `temperature`, `top_k`, `top_p`,
  /// `random_seed`, `repetition_penalty`) the caller set, from `onnxSearchOptions`. Applied when a
  /// fresh generator is created, so a session's first turn decides them; an
  /// option left out keeps the model's `genai_config.json` value.
  final Map<String, Object> searchOptions;
}

/// Prompt/decode counters for the most recently completed [GenAiClient.generate]
/// call — read via [GenAiClient.lastGenerationStats] for
/// [InferenceModelSession.getSessionMetrics].
class GenAiGenerationStats {
  const GenAiGenerationStats({
    required this.promptTokens,
    required this.generatedTokens,
    required this.decodeMs,
  });

  final int promptTokens;
  final int generatedTokens;

  /// Wall time of the decode loop only: from the first generated token to the
  /// last (excludes model load and prefill).
  final int decodeMs;

  /// Decode speed: the tokens after the first over [decodeMs], which starts
  /// at the first. Null with fewer than two tokens.
  double? get tokensPerSecond => decodeMs > 0 && generatedTokens > 1
      ? (generatedTokens - 1) * 1000.0 / decodeMs
      : null;
}

/// The `dart:ffi` seam for ORT-GenAI text generation. [GenAiFfiClient] is the
/// only implementation that touches native handles — see this file's doc for
/// why they live entirely inside a worker isolate. [OnnxSession] /
/// [OnnxInferenceModel] depend on this abstract type so unit tests can inject
/// a fake with zero dlopen (hardened plan Task 6).
abstract class GenAiClient {
  /// Loads the model + tokenizer from [modelDir] (an ORT-GenAI model
  /// directory: `genai_config.json` + `.onnx`(+`.onnx_data`) + tokenizer
  /// files). [contextWindow] sizes the persistent generator's `max_length` —
  /// the model's whole KV-cache budget (same number as
  /// `InferenceModel.maxTokens`), NOT the per-turn output cap (that's
  /// [GenAiTurn.maxOutputTokens]).
  ///
  /// The model loads on the execution providers its `genai_config.json`
  /// names: [loadWithProviders] with `providers: null`.
  Future<void> load(String modelDir, {int contextWindow = 1024});

  /// [load] with the model's execution providers chosen: what `OnnxEngine`
  /// calls for a `preferredBackend`.
  ///
  /// - `null` keeps the providers the model's `genai_config.json` names.
  /// - An empty list clears them: ONNX Runtime's CPU provider.
  /// - Anything else replaces them with exactly these, in order
  ///   (`OgaConfigClearProviders` + `OgaConfigAppendProvider`), e.g.
  ///   `['WebGPU']`. The WebGPU provider is built into the ONNX Runtime this
  ///   package bundles for macOS arm64 and Android arm64 only; on any other
  ///   host, and for a provider the build lacks, the load fails.
  ///
  /// A load that ORT-GenAI refuses — the provider missing, a model the
  /// provider cannot run (on WebGPU, for example, a GroupQueryAttention with
  /// a sliding-window cache) — throws a [StateError] with ORT-GenAI's own
  /// message. A client loads at most once: a second call, or one after a
  /// failed load, throws [StateError].
  Future<void> loadWithProviders(
    String modelDir, {
    int contextWindow = 1024,
    required List<String>? providers,
  });

  /// The loaded model's device type as ORT-GenAI reports it
  /// (`OgaModelGetDeviceType`, ORT-GenAI 0.20's names: `CPU`, `WebGPU`,
  /// `DirectML`, `CUDA`, …), on every host. Null before a load, or when the
  /// runtime could not say (a warning is printed then). Kept after
  /// [shutdown].
  String? get deviceType;

  /// Streams decoded text for [turn]. Only one `generate()` call may be
  /// in-flight at a time — concrete clients serialize with a mutex; a second
  /// concurrent caller's stream doesn't start until the first completes.
  Stream<String> generate(GenAiTurn turn);

  /// Token count for [text] via the tokenizer's own encoder (no chat
  /// template applied) — used for [InferenceModelSession.sizeInTokens].
  Future<int> countTokens(String text);

  /// Stops [sessionId]'s [generate] stream if it is the one in flight (no-op
  /// otherwise; a null [sessionId] is the legacy session). A stop for one
  /// session never cuts off another's turn. Deliberately NOT covered by the
  /// `generate`/`countTokens` mutex — it must be able to interrupt a call
  /// that's holding it.
  Future<void> stopGeneration({int? sessionId});

  /// Destroys [sessionId]'s generator (null = the legacy session) so its NEXT
  /// [generate] call starts a fresh conversation (fresh KV cache) instead of
  /// continuing the live one, and so an opened session gives back its
  /// 0.75 MiB × `max_length` of cache. [OnnxSession.close] calls this so a
  /// superseded session never bleeds its history into whatever session is
  /// created next — the ORT-GenAI sibling of the `.litertlm` FFI engine's
  /// "close previous conversation before creating a new one" rule.
  Future<void> resetSession({int? sessionId});

  /// Frees every native handle (generator, tokenizer, model) and stops the
  /// worker isolate — after the call in flight, however long it takes; the
  /// worker is never killed, because a killed worker frees nothing.
  /// Idempotent.
  Future<void> shutdown();

  /// Stats from the most recently completed [generate] call of the legacy
  /// session, or `null` before the first one finishes.
  GenAiGenerationStats? get lastGenerationStats;

  /// Stats from the most recently completed [generate] call of [sessionId]
  /// (null = the legacy session), or `null` before its first one finishes or
  /// after its [resetSession].
  GenAiGenerationStats? generationStatsOf(int? sessionId);
}

/// Main-isolate handle to the ORT-GenAI worker. Spawns the isolate, performs
/// the load handshake, and multiplexes concurrent requests by id. See this
/// file's top doc for why native handles never cross the port. The message
/// protocol itself lives in `gen_ai_protocol.dart`, the worker loop in
/// `gen_ai_worker.dart`.
class GenAiFfiClient implements GenAiClient {
  /// [workerEntry] is the injection seam for tests — defaults to the real
  /// dlopen-ing `_defaultWorkerEntry`. Tests spawn a fake worker (real
  /// isolate, real ports, zero FFI) that runs the same worker loop
  /// (`serveGenAiWorker`) over a scripted engine, exercising the real
  /// dispatch/mutex/`_closed`-recheck machinery below and the real queue/close
  /// rules with no native library involved (hardened plan Task 2b) — that
  /// fake cannot speak to whether the FFI engine's native handle teardown is
  /// use-after-free-safe (only `onnx_generation_host_smoke_test.dart`, which
  /// runs against real ORT-GenAI libs, can). Never override it in production
  /// code.
  ///
  /// [slowLoadNotice] and [slowCloseNotice] are how long [load] and
  /// [shutdown] wait before saying, once, that they are still waiting; tests
  /// shorten them.
  GenAiFfiClient({
    @visibleForTesting GenAiWorkerEntry? workerEntry,
    @visibleForTesting this._slowLoadNotice = _defaultSlowLoadNotice,
    @visibleForTesting this._slowCloseNotice = _defaultSlowCloseNotice,
  }) : _workerEntry = workerEntry ?? _defaultWorkerEntry;

  /// How long [shutdown] waits, by default, before saying it is still
  /// waiting. It keeps waiting afterwards: the only way to stop sooner is to
  /// kill the isolate, and a killed isolate never frees its native model.
  static const _defaultSlowCloseNotice = Duration(seconds: 30);

  /// How long [load] waits, by default, before saying it is still waiting. It
  /// keeps waiting afterwards, for the same reason.
  static const _defaultSlowLoadNotice = Duration(seconds: 30);

  final GenAiWorkerEntry _workerEntry;
  final Duration _slowLoadNotice;
  final Duration _slowCloseNotice;

  SendPort? _commandPort;
  ReceivePort? _fromWorker;
  StreamSubscription<dynamic>? _sub;

  /// The model directory [load] was given; names the model in warnings.
  String? _modelDir;

  /// Serializes `generate`/`countTokens` calls. [stopGeneration] is
  /// deliberately NOT gated by this — see its doc.
  final Mutex _mutex = Mutex();

  bool _loaded = false;

  /// True from the moment [shutdown] is called, or the worker dies; every
  /// call refuses from then on.
  bool _closed = false;

  /// Why the worker is gone when it went without being asked to — the text
  /// every later call fails with. Null otherwise.
  String? _deathReason;

  /// The error, with its stack, an uncaught exception in the worker reported
  /// through the spawn's `onError` port, kept until the `onExit` that follows.
  String? _crashError;

  /// True once the worker's [CloseAck] arrived; the `onExit` after it is the
  /// normal end, not a death.
  bool _acked = false;

  /// True once a [LoopFailed] arrived: the worker closed its engine before the
  /// error that ends it, so the death that follows has not left the model
  /// resident — unless [_closeErrorBeforeDeath] says that close failed.
  bool _closedBeforeDeath = false;
  String? _closeErrorBeforeDeath;

  /// Completes when the worker is gone: its [CloseAck], or its onExit.
  final _gone = Completer<void>();

  /// Completes, with the reason, when the worker exits without acking a
  /// [shutdown]; read through [unexpectedExitOf].
  final _unexpectedExit = Completer<String>();

  /// The one teardown every [shutdown] call shares.
  Future<void>? _shutdownFuture;

  int _nextId = 0;
  final Map<int, StreamController<String>> _activeStreams = {};
  final Map<int, Completer<void>> _streamDone = {};
  final Map<int, Completer<int?>> _countPending = {};

  /// [AcquireAdapterRequest]s sent and not answered yet, by id, with the path
  /// each one names.
  final Map<int, ({Completer<void> done, String path})> _adapterPending = {};

  /// The session of each turn in flight, by request id.
  final Map<int, int?> _streamSession = {};

  /// How each turn in flight ended, by request id; completed before its text
  /// closes.
  final Map<int, _TurnReport> _turnReports = {};

  /// One completer per reset sent and not yet acknowledged; the worker serves
  /// requests in order, so its acks come back in the same order.
  final Queue<Completer<void>> _resetAcks = Queue();

  final Map<int?, GenAiGenerationStats> _stats = {};
  @override
  GenAiGenerationStats? get lastGenerationStats => _stats[null];

  @override
  GenAiGenerationStats? generationStatsOf(int? sessionId) => _stats[sessionId];

  /// The device type the worker read from the loaded model.
  String? _deviceType;

  /// Completes when the worker of a failed [load] has exited, after freeing
  /// what that load allocated; null unless a load failed that way.
  Completer<void>? _failedLoadGone;

  @override
  String? get deviceType => _deviceType;

  @override
  Future<void> load(String modelDir, {int contextWindow = 1024}) =>
      loadWithProviders(
        modelDir,
        contextWindow: contextWindow,
        providers: null,
      );

  @override
  Future<void> loadWithProviders(
    String modelDir, {
    int contextWindow = 1024,
    required List<String>? providers,
  }) => _load(modelDir, contextWindow: contextWindow, providers: providers);

  /// [loadWithProviders], for a model that takes [media]; see
  /// [loadGenAiModel].
  Future<void> _load(
    String modelDir, {
    required int contextWindow,
    required List<String>? providers,
    OnnxMedia media = onnxTextOnly,
  }) async {
    if (_closed) {
      throw StateError('GenAiFfiClient is closed');
    }
    if (_loaded) {
      throw StateError('GenAiFfiClient is already loaded');
    }
    // A worker that reported its failed load is still freeing it, and
    // shutdown() waits for that one: a client loads at most once after it.
    if (_failedLoadGone != null) {
      throw StateError(
        'GenAiFfiClient failed to load once; create a new one to load again',
      );
    }

    final fromWorker = ReceivePort();
    final readyCompleter = Completer<Ready>();

    // First message from the worker is either Ready or a String error. A
    // two-element List is an uncaught error (the onError port), which comes
    // before the onExit `null`; if that `null` arrives before Ready, the
    // worker died during load, so fail the completer instead of hanging.
    String? uncaughtDuringLoad;
    var loadFailureReported = false;
    late final StreamSubscription<dynamic> sub;
    sub = fromWorker.listen((msg) {
      if (msg is Ready) {
        if (!readyCompleter.isCompleted) readyCompleter.complete(msg);
      } else if (msg is String) {
        loadFailureReported = true;
        if (!readyCompleter.isCompleted) {
          readyCompleter.completeError(StateError(msg));
        }
      } else if (msg is LoadRefused) {
        // Not a device's failure: the engine's fallback does not retry it.
        loadFailureReported = true;
        if (!readyCompleter.isCompleted) {
          readyCompleter.completeError(
            msg.windowTooSmall
                ? ArgumentError.value(
                    contextWindow,
                    'contextWindow',
                    '${msg.message} (OnnxEngine passes RuntimeConfig.maxTokens '
                        'here)',
                  )
                : UnsupportedError(msg.message),
          );
        }
      } else if (msg is List) {
        uncaughtDuringLoad = _describeUncaught(msg);
      } else if (msg == null) {
        if (!readyCompleter.isCompleted) {
          final reason = uncaughtDuringLoad;
          readyCompleter.completeError(
            StateError(
              reason == null
                  ? 'ONNX GenAI worker isolate exited during load'
                  : 'ONNX GenAI worker isolate exited during load: $reason',
            ),
          );
        }
      }
    });

    final notice = Timer(
      _slowLoadNotice,
      () => _warn(
        'loading the ONNX GenAI model $modelDir has taken '
        '${_describeDuration(_slowLoadNotice)}: the worker is still inside a '
        'native call. It keeps waiting rather than kill the worker, because a '
        'killed worker never frees its native model.',
      ),
    );
    final envLibsDir = Platform.environment[genAiLibsDirEnvVar];
    final Ready ready;
    try {
      await Isolate.spawn(
        _workerEntry,
        WorkerInit(
          replyTo: fromWorker.sendPort,
          modelDir: modelDir,
          contextWindow: contextWindow,
          providers: providers,
          libsDir: (envLibsDir != null && envLibsDir.isNotEmpty)
              ? envLibsDir
              : null,
          logLevel: edgeAiLogLevel,
          image: media.image,
          audio: media.audio,
        ),
        // onError + onExit post to fromWorker so we never wait on a dead
        // isolate, and learn why it died when it says.
        onError: fromWorker.sendPort,
        onExit: fromWorker.sendPort,
        debugName: 'onnx-genai-worker',
      );
      ready = await readyCompleter.future;
    } catch (_) {
      // Nothing to kill: a killed worker never frees what its load allocated.
      // A worker that reported a load failure is still freeing it, so keep
      // listening — not waiting — until it exits, and report a close that
      // fails. Otherwise it is already gone (onExit), or was never started.
      if (loadFailureReported) {
        final gone = _failedLoadGone = Completer<void>();
        // Read only by shutdown(); unhandled when nobody calls it, which the
        // printed warning already covers.
        gone.future.ignore();
        // Whether the worker could not free what the load allocated: its
        // close failed, or it died while freeing. shutdown() then throws, so
        // nothing loads next beside a model that may still be resident.
        String? notFreed;
        sub.onData((msg) {
          _afterFailedLoad(msg, modelDir, sub, fromWorker);
          if (msg is LoadCleanup && msg.error != null) {
            notFreed = 'its close failed: ${msg.error}';
          } else if (msg is List) {
            notFreed = 'the worker died while freeing it';
          }
          if (msg == null && !gone.isCompleted) {
            final reason = notFreed;
            if (reason == null) {
              gone.complete();
            } else {
              gone.completeError(
                StateError(
                  'the failed load of the ONNX GenAI model $modelDir may '
                  'still be resident: $reason',
                ),
              );
            }
          }
        });
      } else {
        await sub.cancel();
        fromWorker.close();
      }
      rethrow;
    } finally {
      notice.cancel();
    }

    _fromWorker = fromWorker;
    _commandPort = ready.commandPort;
    _deviceType = ready.deviceType;
    _modelDir = modelDir;
    _loaded = true;
    sub.onData(_dispatch);
    _sub = sub;
  }

  void _dispatch(dynamic msg) {
    if (msg is Chunk) {
      final report = _turnReports[msg.id];
      report?.firstText ??= report.sinceSend.elapsed;
      _activeStreams[msg.id]?.add(msg.text);
    } else if (msg is GenerateDone) {
      final stats = GenAiGenerationStats(
        promptTokens: msg.promptTokens,
        generatedTokens: msg.generatedTokens,
        decodeMs: msg.decodeMs,
      );
      if (_streamSession.containsKey(msg.id)) {
        _stats[_streamSession[msg.id]] = stats;
      }
      _streamSession.remove(msg.id);
      // The end first: a consumer reading it after the text's done finds it.
      _turnReports
          .remove(msg.id)
          ?.complete(msg.end, stats: stats, imagesHeld: msg.imagesHeld);
      final controller = _activeStreams.remove(msg.id);
      unawaited(controller?.close());
      _streamDone.remove(msg.id)?.complete();
    } else if (msg is GenerateError) {
      _streamSession.remove(msg.id);
      _turnReports
          .remove(msg.id)
          ?.complete(msg.end ?? TurnEnd.closed, imagesHeld: msg.imagesHeld);
      final controller = _activeStreams.remove(msg.id);
      // A refused input — a prompt that did not fit, nothing of it kept — is
      // core's ContextLimitException, with end contextLimit; media ORT-GenAI
      // could not read, an ArgumentError on the message; any other failure
      // is a StateError.
      controller?.addError(
        msg.end == TurnEnd.contextLimit
            ? ContextLimitException(msg.error)
            : msg.badMedia
            ? ArgumentError(msg.error, 'message')
            : StateError(msg.error),
      );
      unawaited(controller?.close());
      _streamDone.remove(msg.id)?.complete();
    } else if (msg is CountTokensReply) {
      final completer = _countPending.remove(msg.id);
      if (completer == null) return;
      if (msg.error != null) {
        completer.completeError(StateError(msg.error!));
      } else {
        completer.complete(msg.count);
      }
    } else if (msg is AcquireAdapterReply) {
      final pending = _adapterPending.remove(msg.id);
      if (pending == null) return;
      final error = msg.error;
      if (error == null) {
        pending.done.complete();
      } else if (msg.refused) {
        pending.done.completeError(
          ArgumentError.value(pending.path, 'loraPath', error),
        );
      } else {
        pending.done.completeError(StateError(error));
      }
    } else if (msg is ResetSessionAck) {
      if (msg.adapterError case final error?) {
        _warn(
          'unloading a LoRA adapter of the ONNX GenAI model $_modelDir '
          'failed, so it stays loaded until a later unload succeeds or the '
          'model is closed: $error',
        );
      }
      if (msg.error case final error?) {
        // Not rethrown — resetSession() has no caller that could act on it —
        // but not swallowed either: the next turn may continue the old
        // conversation.
        _warn(
          'resetting the ONNX GenAI generator for $_modelDir failed, so the '
          'next turn may continue the previous conversation: $error',
        );
      }
      _completeResetAck();
    } else if (msg is CloseAck) {
      _acked = true;
      if (msg.error case final error?) {
        _warn(
          'the ONNX GenAI model $_modelDir failed to close; its native model '
          'may still be resident: $error',
        );
      }
      if (!_gone.isCompleted) _gone.complete();
      _completeAllResetAcks();
    } else if (msg is LoopFailed) {
      _closedBeforeDeath = true;
      _closeErrorBeforeDeath = msg.error;
    } else if (msg is List) {
      // onError: an uncaught error is about to take the worker down. The
      // onExit `null` that follows reports it.
      _crashError = _describeUncaught(msg);
    } else if (msg == null) {
      if (_acked) return; // the normal exit after a CloseAck.
      _died();
    }
  }

  /// The worker exited without acking — an uncaught error, or an isolate
  /// killed from outside: tell the owner, fail everything in flight rather
  /// than leave callers hanging, refuse new calls with the reason, and say so
  /// where release builds can see it.
  void _died() {
    final crash = _crashError;
    final what = _shutdownFuture == null
        ? 'exited unexpectedly'
        : 'exited while shutting down';
    final reason =
        'the ONNX GenAI worker isolate $what${crash == null ? '' : ': $crash'}';
    _deathReason = reason;
    _closed = true;
    // Before anything in flight fails: the owning model turns itself closed
    // first, so a caller that retries from its error handler gets a fresh
    // model instead of this one.
    if (!_unexpectedExit.isCompleted) _unexpectedExit.complete(reason);
    _failAllPending(StateError(reason));
    _fromWorker?.close();
    final closeError = _closeErrorBeforeDeath;
    final model = !_closedBeforeDeath
        ? 'its native model may still be resident'
        : closeError == null
        ? 'its native model was freed before the worker ended'
        : 'freeing its native model failed too, so it may still be resident: '
              '$closeError';
    _warn('$reason (model $_modelDir); $model');
    if (!_gone.isCompleted) _gone.complete();
    _completeAllResetAcks();
  }

  /// Handles what a worker whose load failed sends after the error: the
  /// outcome of freeing what the load allocated, then its exit.
  static void _afterFailedLoad(
    dynamic msg,
    String modelDir,
    StreamSubscription<dynamic> sub,
    ReceivePort fromWorker,
  ) {
    if (msg is LoadCleanup) {
      final error = msg.error;
      if (error != null) {
        _warn(
          'the ONNX GenAI model $modelDir failed to close after its load '
          'failed; its native model may still be resident: $error',
        );
      }
    } else if (msg is List) {
      _warn(
        'the ONNX GenAI worker for $modelDir died while freeing what its '
        'failed load had allocated; its native model may still be resident: '
        '${_describeUncaught(msg)}',
      );
    } else if (msg == null) {
      unawaited(sub.cancel());
      fromWorker.close();
    }
  }

  /// "30 s", or "200 ms" for the short durations tests inject.
  static String _describeDuration(Duration d) => d.inMilliseconds % 1000 == 0
      ? '${d.inSeconds} s'
      : '${d.inMilliseconds} ms';

  /// An `onError` message — `[error, stack]`, both as strings — as one text.
  static String _describeUncaught(List<dynamic> message) {
    final error = message.isNotEmpty ? message[0] : null;
    final stack = message.length > 1 ? message[1] : null;
    return stack == null ? '$error' : '$error\n$stack';
  }

  /// Completes the oldest reset still waiting for its ack.
  void _completeResetAck() {
    while (_resetAcks.isNotEmpty) {
      final ack = _resetAcks.removeFirst();
      if (!ack.isCompleted) {
        ack.complete();
        return;
      }
    }
  }

  /// Completes every reset still waiting: the worker is gone, no ack follows.
  void _completeAllResetAcks() {
    while (_resetAcks.isNotEmpty) {
      final ack = _resetAcks.removeFirst();
      if (!ack.isCompleted) ack.complete();
    }
  }

  void _failAllPending(StateError error) {
    for (final report in _turnReports.values) {
      report.complete(TurnEnd.closed);
    }
    _turnReports.clear();
    for (final id in _activeStreams.keys.toList()) {
      final controller = _activeStreams.remove(id);
      controller?.addError(error);
      unawaited(controller?.close());
      _streamDone.remove(id)?.complete();
    }
    _streamSession.clear();
    for (final c in _countPending.values) {
      if (!c.isCompleted) c.completeError(error);
    }
    _countPending.clear();
    for (final pending in _adapterPending.values) {
      if (!pending.done.isCompleted) pending.done.completeError(error);
    }
    _adapterPending.clear();
  }

  /// The error a call gets once the client cannot serve it: [shutdown] ran,
  /// the worker died ([_deathReason]), or [load] never succeeded.
  StateError _unusable(String whenShutDown) {
    final death = _deathReason;
    return StateError(
      death == null ? whenShutDown : 'GenAiFfiClient is closed: $death',
    );
  }

  @override
  Stream<String> generate(GenAiTurn turn) => _startTurn(turn).text;

  /// [generate], guided by [guidance] (a JSON schema) when it is set, with
  /// how the turn ended. The end completes once the worker has answered —
  /// after a cancelled subscription too — and never with an error: a failed
  /// turn puts its error on the text — [ContextLimitException] with end
  /// [TurnEnd.contextLimit] when the prompt did not fit, a [StateError] with
  /// end [TurnEnd.closed] otherwise. The metrics complete with the end: null
  /// for a turn that failed, was stopped or never ran. So does `imagesHeld`,
  /// the images the session's history holds once the worker settled the
  /// turn: null for a turn the worker never ran — never sent, a send that
  /// threw, a [Close] that overtook it — or whose worker died.
  ({
    Stream<String> text,
    Future<TurnEnd> end,
    Future<TurnMetrics?> metrics,
    Future<int?> imagesHeld,
  })
  _startTurn(
    GenAiTurn turn, {
    String? guidance,
    List<Map<String, Object>>? seedHistory,
    List<Uint8List> images = const [],
    List<Uint8List> audios = const [],
  }) {
    final report = _TurnReport();
    // If the consumer cancels its subscription (a plain `break` out of
    // `await for`, or a voice-loop barge-in) WITHOUT calling
    // [stopGeneration] itself, nothing would otherwise tell the worker to
    // stop decoding — it would keep generating to `max_length` while
    // `_runGenerateGuarded` sits on `done.future`, wedging `_mutex` for the
    // whole abandoned decode. Mirrors the litertlm engine's "StreamController
    // onCancel -> native cancel" fix (commit 93a5298). `stopGeneration` is
    // idempotent/cheap when the turn already finished normally.
    var cancelled = false;
    int? requestId;
    final controller = StreamController<String>(
      onCancel: () {
        // Also runs when the stream ends normally, so this only tells the
        // worker (which ignores a stop for a turn that is not live) and marks
        // this turn: another waiting turn of the session is not its business.
        // The stop names this turn's request, not its session: a consumer
        // that paused the stream and cancels it once the turn has ended —
        // and the session's next turn has started — must not stop that one.
        // A turn not sent yet sees `cancelled` and is never sent.
        cancelled = true;
        if (requestId case final id?) {
          _commandPort?.send(StopSignal.request(id));
        }
      },
    );
    unawaited(
      _runGenerateGuarded(
        controller,
        turn,
        () => cancelled,
        report,
        guidance: guidance,
        seedHistory: seedHistory,
        images: images,
        audios: audios,
        onSent: (id) => requestId = id,
      ),
    );
    return (
      text: controller.stream,
      end: report.end.future,
      metrics: report.metrics.future,
      imagesHeld: report.imagesHeld.future,
    );
  }

  /// Sessions released by [resetSession]. Ids are never reused, so a turn of a
  /// released session that was still waiting on [_mutex] must not run: it
  /// would build a generator (a whole KV cache) nothing would ever free.
  final Set<int> _released = {};

  /// How many times the legacy session (null) was reset: a legacy turn still
  /// waiting on [_mutex] from before a reset belongs to a closed session and
  /// must not run, as a released session's (its id, null, is reused, so
  /// [_released] cannot say).
  int _legacyResets = 0;

  /// The lane a turn of [session] waits in: the session, and for the legacy
  /// one the reset it came after.
  (int?, int) _lane(int? session) =>
      (session, session == null ? _legacyResets : 0);

  /// How many turns of each lane are waiting on [_mutex], and the lanes that
  /// had a stop filed meanwhile. The worker only knows turns that were sent,
  /// so a stop for a waiting turn is kept here.
  final Map<(int?, int), int> _waiting = {};
  final Set<(int?, int)> _stoppedWhileWaiting = {};

  Future<void> _runGenerateGuarded(
    StreamController<String> controller,
    GenAiTurn turn,
    bool Function() cancelled,
    _TurnReport report, {
    String? guidance,
    List<Map<String, Object>>? seedHistory,
    List<Uint8List> images = const [],
    List<Uint8List> audios = const [],
    required void Function(int id) onSent,
  }) async {
    if (_closed || !_loaded) {
      report.complete(TurnEnd.closed);
      controller.addError(_unusable('GenAiFfiClient is not loaded'));
      await controller.close();
      return;
    }
    final session = turn.sessionId;
    final lane = _lane(session);
    _waiting[lane] = (_waiting[lane] ?? 0) + 1;
    await _mutex.acquire();
    final waiting = (_waiting[lane] ?? 1) - 1;
    if (waiting == 0) {
      _waiting.remove(lane);
    } else {
      _waiting[lane] = waiting;
    }
    final stopped = _stoppedWhileWaiting.remove(lane);
    if (cancelled()) {
      // The consumer is gone: nobody is left to tell.
      _mutex.release();
      report.complete(TurnEnd.stopped);
      await controller.close();
      return;
    }
    // A client that shut down or died, and a released session, come before a
    // stop: closing a session files its stop first, and the caller waiting on
    // this turn must get the reason, not an empty reply that looks like
    // success.
    if (_closed) {
      _mutex.release();
      report.complete(TurnEnd.closed);
      controller.addError(_unusable('GenAiFfiClient shut down'));
      await controller.close();
      return;
    }
    if ((session != null && _released.contains(session)) ||
        lane != _lane(session)) {
      _mutex.release();
      report.complete(TurnEnd.closed);
      controller.addError(
        StateError('ONNX session ${session ?? '(createSession)'} was closed'),
      );
      await controller.close();
      return;
    }
    if (stopped) {
      // A stop was filed while this turn waited behind another session's.
      _mutex.release();
      report.complete(TurnEnd.stopped);
      await controller.close();
      return;
    }
    // Recheck AFTER acquiring: a caller that passed the check above can park
    // on the mutex behind an in-flight generate() while shutdown() runs to
    // completion (the worker stops the holder, frees its handles and exits,
    // the ports close) — without this recheck, the send below would go into
    // a dead port and `done.future` would never complete, hanging this stream
    // forever AND wedging the mutex for every caller behind it (hardened plan
    // Task 2, the FLAG fix — see `gen_ai_client_lifecycle_test.dart`'s
    // shutdown-while-generating test).
    final commandPort = _commandPort;
    if (_closed || commandPort == null) {
      _mutex.release();
      report.complete(TurnEnd.closed);
      controller.addError(_unusable('GenAiFfiClient shut down'));
      await controller.close();
      return;
    }
    final id = _nextId++;
    final done = _streamDone[id] = Completer<void>();
    _activeStreams[id] = controller;
    _streamSession[id] = turn.sessionId;
    _turnReports[id] = report;
    try {
      commandPort.send(
        GenerateRequest(
          id,
          turn,
          guidance: guidance,
          seedHistory: seedHistory,
          images: images,
          audios: audios,
        ),
      );
      onSent(id);
      await done.future;
    } catch (e) {
      if (_activeStreams.containsKey(id)) {
        controller.addError(e);
        _activeStreams.remove(id);
        await controller.close();
      }
    } finally {
      _streamSession.remove(id);
      _streamDone.remove(id);
      _turnReports.remove(id);
      report.complete(TurnEnd.closed);
      _mutex.release();
    }
  }

  // `async` so a closed or unloaded client's error reaches the caller through
  // the returned Future, not as a synchronous throw. Nothing awaits before
  // `_mutex.protect`, so the mutex is still requested during the call, in
  // call order.
  @override
  Future<int> countTokens(String text) async =>
      (await _count((id) => CountTokensRequest(id, text)))!;

  /// Sends the [request] made for a new id and completes with its
  /// [CountTokensReply].
  Future<int?> _count(QueuedRequest Function(int id) request) async {
    if (_closed || !_loaded) {
      throw _unusable('GenAiFfiClient is not loaded');
    }
    return _mutex.protect(() {
      // Same recheck as `_runGenerateGuarded` — see its comment. A caller
      // can pass the check above and then park on the mutex behind a
      // `shutdown()` that runs to completion before this callback gets the
      // mutex.
      final commandPort = _commandPort;
      if (_closed || commandPort == null) {
        throw _unusable('GenAiFfiClient shut down');
      }
      final id = _nextId++;
      final completer = Completer<int?>();
      _countPending[id] = completer;
      commandPort.send(request(id));
      return completer.future;
    });
  }

  /// See [acquireGenAiAdapter]. Serialized with the turns and token counts,
  /// like [countTokens].
  Future<void> _acquireAdapter(int? sessionId, String path) async {
    if (_closed || !_loaded) {
      throw _unusable('GenAiFfiClient is not loaded');
    }
    return _mutex.protect(() {
      // Same recheck as `_runGenerateGuarded` — see its comment.
      final commandPort = _commandPort;
      if (_closed || commandPort == null) {
        throw _unusable('GenAiFfiClient shut down');
      }
      final id = _nextId++;
      final done = Completer<void>();
      _adapterPending[id] = (done: done, path: path);
      commandPort.send(AcquireAdapterRequest(id, sessionId, path));
      return done.future;
    });
  }

  @override
  Future<void> stopGeneration({int? sessionId}) async {
    final lane = _lane(sessionId);
    if (_waiting.containsKey(lane)) _stoppedWhileWaiting.add(lane);
    _commandPort?.send(StopSignal(sessionId));
  }

  @override
  Future<void> resetSession({int? sessionId}) async {
    final commandPort = _commandPort;
    if (_closed || commandPort == null) return;
    if (sessionId != null) {
      _released.add(sessionId);
    } else {
      _legacyResets++;
    }
    _stats.remove(sessionId);
    // A turn of this session still running must not write its stats back when
    // it ends: they would outlive the reset (and a new legacy session would
    // report them).
    _streamSession.removeWhere((_, session) => session == sessionId);
    final ack = Completer<void>();
    _resetAcks.add(ack);
    commandPort.send(ResetSessionRequest(sessionId));
    try {
      await ack.future.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // The worker is still busy with the call ahead of the reset — a long
      // prefill. Nothing more to do here: the reset stays queued in front of
      // any later request, so it still runs before the next turn.
    }
  }

  /// Stops the worker without abandoning its native model.
  ///
  /// Requests the worker has not started fail with a "shut down"
  /// [StateError]. A generation in flight stops at its next token and its
  /// stream ends normally; a token count in flight finishes. Then the worker
  /// frees the generator, tokenizer and model, acks and exits, and this
  /// returns.
  ///
  /// It waits for all of that however long the call in flight takes (a
  /// prefill is one synchronous native call), and never kills the isolate: a
  /// killed isolate runs no more Dart code, so its handles are never freed
  /// and the model stays resident for the life of the process. After
  /// [_slowCloseNotice] it says what it is waiting for, once.
  ///
  /// Idempotent; concurrent callers share one teardown.
  @override
  Future<void> shutdown() => _shutdownFuture ??= _shutDown();

  Future<void> _shutDown() async {
    _closed = true;
    final commandPort = _commandPort;
    if (commandPort == null) {
      // Never loaded — nothing native to tear down. A load that failed after
      // allocating is freed by its worker before it exits: wait for that, so
      // whatever loads next (the next backend of a fallback) does not
      // overlap its model. ORT-GenAI's process-wide WebGPU device and
      // allocator are not freed with a model and stay for the process.
      final failedLoadGone = _failedLoadGone;
      if (failedLoadGone != null) {
        final notice = Timer(
          _slowCloseNotice,
          () => _warn(
            'freeing what the failed load of an ONNX GenAI model allocated '
            'has taken ${_describeDuration(_slowCloseNotice)}; still waiting.',
          ),
        );
        try {
          await failedLoadGone.future;
        } finally {
          notice.cancel();
        }
      }
      return;
    }
    if (!_gone.isCompleted) {
      commandPort.send(const Close());
      final notice = Timer(
        _slowCloseNotice,
        () => _warn(
          'shutting down the ONNX GenAI model $_modelDir has taken '
          '${_describeDuration(_slowCloseNotice)}: the worker is still inside '
          'a native call — the call in flight, if any, or freeing the model. '
          'It keeps waiting rather than kill the worker, because a killed '
          'worker never frees its native model.',
        ),
      );
      try {
        await _gone.future;
      } finally {
        notice.cancel();
      }
    }
    await _sub?.cancel();
    _fromWorker?.close();
    // The worker answers every request it received before it acks, and the
    // port delivers in order; if it died instead, `_died` has already failed
    // them. So nothing should be left — anything that is, is a bug here, and
    // its error says so rather than claim the request was never run.
    _failAllPending(
      StateError(
        'internal error: the ONNX GenAI worker for $_modelDir stopped without '
        'answering this request',
      ),
    );
  }

  /// `print`, not [edgeAiLog]: edgeAiLog is silent in release, and release is
  /// where a leaked native model or a hung shutdown gets debugged. Both are
  /// abnormal, so this costs nothing in the normal case.
  static void _warn(String message) {
    // ignore: avoid_print
    print('[flutter_edge_ai_onnx] WARNING: $message');
  }
}

/// Completes, with the reason, when [client]'s worker exits without being
/// asked to — an uncaught error, or an isolate killed from outside — and never
/// after a clean [GenAiClient.shutdown]. Null for a client that has no worker
/// of its own (any [GenAiClient] that is not a [GenAiFfiClient]).
///
/// `OnnxInferenceModel` listens to it to turn itself closed and fire its
/// close listeners, so nothing keeps handing out a model whose every call
/// fails. A top-level function rather than a member, and
/// not exported, so the public [GenAiClient] and [GenAiFfiClient] surface
/// stays as it is.
Future<String>? unexpectedExitOf(GenAiClient client) => switch (client) {
  GenAiFfiClient() => client._unexpectedExit.future,
  _ => null,
};

/// Binds [sessionId] (null = the legacy session) of [client]'s model to the
/// ORT-GenAI LoRA adapter (`.onnx_adapter`) at [path], for the session's
/// lifetime: the worker loads it once per path and model, checks it with one
/// token, and sets it on every generator the session creates; the session's
/// [GenAiClient.resetSession] releases it, and the adapter is unloaded once
/// no session holds it.
///
/// An adapter the model will not take — a file ORT-GenAI cannot load, a base
/// without LoRA inputs — is an [ArgumentError] on `loraPath`; nothing is
/// bound or kept loaded then. Only a [GenAiFfiClient] loads adapters: any
/// other client gets an [UnsupportedError]. Not exported, like
/// [unexpectedExitOf].
Future<void> acquireGenAiAdapter(
  GenAiClient client, {
  int? sessionId,
  required String path,
}) async {
  if (client is GenAiFfiClient) {
    return client._acquireAdapter(sessionId, path);
  }
  throw UnsupportedError(
    '${client.runtimeType} cannot load a LoRA adapter: only GenAiFfiClient '
    'loads ORT-GenAI adapters (loraPath=$path).',
  );
}

/// Loads [modelDir] on [client] as [GenAiClient.loadWithProviders] does, for
/// a model that takes [media]: one that takes images or audio gets its
/// multimodal processor at load (`OgaCreateMultiModalProcessor`), and a load
/// probe runs its encoders too. Only a [GenAiFfiClient] takes media: any
/// other client asked for them gets an [UnsupportedError] before it loads
/// anything. Not exported, like [unexpectedExitOf].
Future<void> loadGenAiModel(
  GenAiClient client,
  String modelDir, {
  required int contextWindow,
  required List<String>? providers,
  OnnxMedia media = onnxTextOnly,
}) async {
  if (!media.image && !media.audio) {
    return client.loadWithProviders(
      modelDir,
      contextWindow: contextWindow,
      providers: providers,
    );
  }
  if (client is GenAiFfiClient) {
    return client._load(
      modelDir,
      contextWindow: contextWindow,
      providers: providers,
      media: media,
    );
  }
  throw UnsupportedError(
    '${client.runtimeType} cannot load a model for images or audio: only '
    "GenAiFfiClient runs ORT-GenAI's multimodal processor.",
  );
}

/// Tokens [sessionId]'s generator on [client] holds (null = the legacy
/// session): 0 before its first turn; null when it has to be rebuilt first, or
/// when [client] is not a [GenAiFfiClient]. Waits for any turn running on
/// [client]. Not exported, like [unexpectedExitOf].
Future<int?> genAiContextTokens(GenAiClient client, {int? sessionId}) async =>
    client is GenAiFfiClient
    ? client._count((id) => ContextTokensRequest(id, sessionId))
    : null;

/// One turn on [client], guided by [guidance] (a JSON schema) when it is set,
/// with how it ended and its numbers. A [GenAiFfiClient] reports both; any
/// other client gives null for them and cannot take [guidance] ([StateError]): only the
/// worker of a [GenAiFfiClient] sets it on a generator. Not exported, like
/// [unexpectedExitOf].
///
/// [seedHistory] starts a first turn's new generator from a conversation
/// given as chat template messages (`{role, content}`, a message's media
/// under `images` and `audios`): the history a session replays
/// (`OnnxSession`), and what a session rebuilt from its history holds. A
/// client other than [GenAiFfiClient] takes none ([StateError]).
/// [images] and [audios] are the turn's own, encoded. `imagesHeld` is the
/// worker's report of the images the session's history holds after the
/// turn, null when the worker never ran it (stopped while it waited, its
/// session or the client closed first, or the worker died); a client other
/// than [GenAiFfiClient] gives no report (null future).
({
  Stream<String> text,
  Future<TurnEnd>? end,
  Future<TurnMetrics?>? metrics,
  Future<int?>? imagesHeld,
})
startGenAiTurn(
  GenAiClient client,
  GenAiTurn turn, {
  String? guidance,
  List<Map<String, Object>>? seedHistory,
  List<Uint8List> images = const [],
  List<Uint8List> audios = const [],
}) {
  if (client is GenAiFfiClient) {
    return client._startTurn(
      turn,
      guidance: guidance,
      seedHistory: seedHistory,
      images: images,
      audios: audios,
    );
  }
  if (guidance != null) {
    throw StateError(
      '${client.runtimeType} cannot take a response format: only '
      'GenAiFfiClient sets ORT-GenAI guidance.',
    );
  }
  if (seedHistory != null) {
    throw StateError(
      '${client.runtimeType} cannot start a turn from a history: only '
      'GenAiFfiClient seeds a generator.',
    );
  }
  return (
    text: client.generate(turn),
    end: null,
    metrics: null,
    imagesHeld: null,
  );
}

/// What a [GenAiFfiClient] reports about one turn: how it ended, and its
/// numbers.
final class _TurnReport {
  /// Started when the turn was asked for, so the first token's time includes
  /// a wait for another session's turn.
  final Stopwatch sinceSend = Stopwatch()..start();

  /// When the turn's first text arrived.
  Duration? firstText;

  final Completer<TurnEnd> end = Completer();
  final Completer<TurnMetrics?> metrics = Completer();

  /// The worker's count of the images the session's history holds after
  /// the turn; null when the worker never ran it.
  final Completer<int?> imagesHeld = Completer();

  /// Completes all three, once; [stats] is null for a turn that failed or
  /// never ran, and not reported for one that was stopped; [imagesHeld] is
  /// null for a turn the worker never ran.
  void complete(TurnEnd how, {GenAiGenerationStats? stats, int? imagesHeld}) {
    if (end.isCompleted) return;
    this.imagesHeld.complete(imagesHeld);
    end.complete(how);
    metrics.complete(
      stats == null || how == TurnEnd.stopped
          ? null
          : TurnMetrics(
              inputTokens: stats.promptTokens,
              outputTokens: stats.generatedTokens,
              timeToFirstToken: firstText,
              tokensPerSecond: stats.tokensPerSecond,
            ),
    );
  }
}

/// Whether a prompt of [promptTokens] fits a generator that holds [used] of
/// [contextWindow] tokens: it must leave room for one generated token, since
/// AppendTokenSequences takes a prompt that fills the window exactly and the
/// first GenerateNextToken then throws at max_length.
@visibleForTesting
bool promptFits(int used, int promptTokens, int contextWindow) =>
    used + promptTokens < contextWindow;

/// What a guided session sends ORT-GenAI for [format]: its schema, in the
/// caller's key order, plus llguidance's own `x-guidance` options, which
/// llguidance reads and removes before it compiles the schema.
///
/// llguidance's JSON grammar allows any run of whitespace between tokens by
/// default, and a model may never leave it: measured on Phi-3.5-mini int4,
/// every value of the reply was right and then newlines ran to
/// `maxOutputTokens` where the closing `}` belonged. With whitespace fixed,
/// the separators are the ones models write unguided (`", "`, `": "`), and
/// the only way on is the value's next token. Core validates the reply
/// against the caller's own schema; this changes nothing it checks.
String genAiGuidanceSchema(JsonSchemaResponseFormat format) => jsonEncode({
  ...format.schema,
  'x-guidance': const {
    'whitespace_flexible': false,
    'item_separator': ', ',
    'key_separator': ': ',
  },
});

/// Whether ORT-GenAI 0.20.0's archive for [abi], as `hook/build.dart` bundles
/// it, was built with guidance (llguidance). Read from the archives
/// themselves: Microsoft's macOS arm64, Linux x64, Windows x64 and Windows
/// ARM64 builds and this repository's Android arm64 build
/// (`build_genai_android.sh`, `native-onnx-genai-v0.20.0-b`) link llguidance
/// in (its symbols and `GuidanceLogitsProcessor` are there); Microsoft's iOS
/// xcframework does not, and says "guidance is unavailable" when asked for it.
/// Keep in step with the hook's pins.
@visibleForTesting
bool genAiArchiveHasGuidance(ffi.Abi abi) => const {
  ffi.Abi.macosArm64,
  ffi.Abi.linuxX64,
  ffi.Abi.windowsX64,
  ffi.Abi.windowsArm64,
  ffi.Abi.androidArm64,
}.contains(abi);

/// The hosts whose response-format run has passed: real ORT-GenAI guidance
/// through this engine (`onnx_response_format_host_smoke_test.dart`). A host
/// whose archive has guidance stays refused, naming the missing run, until it
/// is here (design 2.6.0 §5.1: a backend is enabled after its run). A host is
/// listed once the run passed on every device its build can load (the gate
/// does not look at the device): on macOS arm64 the CPU and WebGPU.
/// - macOS arm64: Mac mini, Phi-3.5-mini cpu-int4, 2026-11-04, 4/4 (CPU);
///   WebGPU (Metal) 2026-12-10, ORT-GenAI 0.20.0 + ONNX Runtime 1.32.0,
///   Phi-3.5-mini cpu-int4-awq 8/8, Qwen2.5-0.5B int4 WebGPU export 7/8 with
///   the eighth (recalling a word from an earlier turn) failing on its CPU
///   too.
/// - Windows x64: `intel-ptl` (Core Ultra X7 358H), Phi-3.5-mini cpu-int4-awq,
///   ORT-GenAI 0.20.0 + ONNX Runtime 1.32.0, 2026-11-17, 8/8.
/// - Linux x64: i5-12450H, Ubuntu 24.04, Phi-3.5-mini cpu-int4,
///   ORT-GenAI 0.20.0 + ONNX Runtime 1.32.0 (the hook's mirror), 2026-11-20,
///   8/8.
/// Still to run: Windows ARM64 (the GitHub-hosted Windows 11 ARM64 runner)
/// and Android arm64 (`native-onnx-genai-v0.20.0-b` on a device).
const _verifiedGuidanceAbis = {
  ffi.Abi.macosArm64,
  ffi.Abi.linuxX64,
  ffi.Abi.windowsX64,
};

/// Replaces [_verifiedGuidanceAbis] in tests: the fake-worker tests drive the
/// guided path on any host, and the host smoke is the run that verifies one.
@visibleForTesting
Set<ffi.Abi>? debugVerifiedGuidanceAbis;

/// Why a model on [client] cannot take a response format, or null when it
/// can: the client must be a loaded [GenAiFfiClient], the host's archive must
/// have guidance ([genAiArchiveHasGuidance]) and its run must have passed
/// ([_verifiedGuidanceAbis]), and the model directory must
/// hold `tokenizer.json`, which ORT-GenAI's guidance reads (without it every
/// guided generator fails to create). Not exported.
String? guidanceRefusalOf(GenAiClient client, {ffi.Abi? abi}) {
  if (client is! GenAiFfiClient) {
    return 'This ONNX model runs on ${client.runtimeType}, which does not '
        'enforce a format: only GenAiFfiClient sets ORT-GenAI guidance.';
  }
  final host = abi ?? ffi.Abi.current();
  if (!genAiArchiveHasGuidance(host)) {
    return 'The ORT-GenAI runtime bundled for $host is built without '
        'guidance (llguidance), so a format cannot be enforced there. It is '
        'enforced on ${_enforcedHosts()}.';
  }
  if (!(debugVerifiedGuidanceAbis ?? _verifiedGuidanceAbis).contains(host)) {
    return 'ORT-GenAI guidance on $host has not been run through this engine '
        'yet: its archive includes guidance, and a format is enabled there '
        'after that run passes. It is enforced on ${_enforcedHosts()}.';
  }
  final modelDir = client._modelDir;
  if (modelDir == null) return 'The ONNX model is not loaded.';
  // Read each time a format is asked for, not once at load: the file is
  // what every guided generator opens when it is created.
  if (!FileSystemEntity.isFileSync('$modelDir/tokenizer.json')) {
    return 'The ONNX model directory $modelDir has no tokenizer.json, which '
        'ORT-GenAI reads to enforce a format.';
  }
  return null;
}

/// The hosts a format is enforced on, from [_verifiedGuidanceAbis], for the
/// refusal texts: "macOS arm64, Linux x64 and Windows x64".
String _enforcedHosts() {
  const names = {
    ffi.Abi.macosArm64: 'macOS arm64',
    ffi.Abi.linuxX64: 'Linux x64',
    ffi.Abi.windowsX64: 'Windows x64',
    ffi.Abi.windowsArm64: 'Windows ARM64',
    ffi.Abi.androidArm64: 'Android arm64',
    ffi.Abi.iosArm64: 'iOS arm64',
  };
  final hosts = [
    for (final abi in debugVerifiedGuidanceAbis ?? _verifiedGuidanceAbis)
      names[abi] ?? '$abi',
  ];
  if (hosts.isEmpty) return 'no host yet';
  if (hosts.length == 1) return hosts.single;
  return '${hosts.sublist(0, hosts.length - 1).join(', ')} and ${hosts.last}';
}

// ---------------------------------------------------------------------------
// Worker isolate: library loading and the dart:ffi engine.
// ---------------------------------------------------------------------------

/// Candidate paths/names to try opening [libraryName] (bare, no `lib`
/// prefix/extension) with, in priority order, for the current platform.
///
/// On macOS the FIRST candidate is the CodeAsset's framework leaf name
/// (`hook/build.dart` registers each dylib under a bare asset name; Flutter's
/// macOS build wraps every CodeAsset in its own `<name>.framework`, renaming
/// the binary inside to `<name>.framework/<name>`) — Task 4's framework-wrap
/// risk: GenAI dlopens `libonnxruntime.dylib` by BARE LEAF NAME at runtime,
/// which does not automatically resolve to an already-loaded framework-wrapped
/// image unless something opens it by its real (framework) path FIRST, putting
/// it in dyld's loaded-image set before GenAI's own lookup runs. The bare
/// `lib<name>.dylib` names are a fallback for host runs that bypass the
/// CodeAsset bundle (`flutter test`, the macOS host smoke test's `libsDir`
/// override takes priority over all of this — see [_openGenAiLibraries]).
///
/// iOS gets its OWN branch, deliberately NOT grouped with macOS: iOS dyld 4
/// cannot resolve a bare `<name>.framework/<name>` leaf name the way macOS's
/// dyld does — it needs an explicit anchor, exactly the
/// `@executable_path/Frameworks/<name>.framework/<name>` shape
/// `litertlm_dart/lib/src/ffi/litert_lm_client.dart` already uses
/// (and documents, with the same "dyld 4 cannot resolve from .framework
/// names alone" reasoning) for `LiteRtLm.framework`/`StreamProxy.framework`.
/// A bare leaf name here would dlopen-fail on every real iPhone (and the
/// simulator — verified: unanchored fails there too). This list is only ever
/// consulted for `'onnxruntime-genai'` on iOS — genai links its own ORT
/// statically (see [_openGenAiLibraries]'s iOS branch), so the generation
/// client never opens `'onnxruntime'` there; the bundled
/// `onnxruntime.framework` is the embedding client's.
List<String> _candidateNames(String libraryName) {
  if (Platform.isIOS) {
    return [
      '@executable_path/Frameworks/$libraryName.framework/$libraryName',
      'lib$libraryName.dylib',
    ];
  }
  if (Platform.isMacOS) {
    return ['$libraryName.framework/$libraryName', 'lib$libraryName.dylib'];
  }
  if (Platform.isLinux || Platform.isAndroid) return ['lib$libraryName.so'];
  if (Platform.isWindows) return ['$libraryName.dll'];
  throw UnsupportedError(
    'ONNX GenAI is not available on ${Platform.operatingSystem}',
  );
}

ffi.DynamicLibrary _openFirst(List<String> candidates) {
  Object? lastError;
  for (final path in candidates) {
    try {
      return ffi.DynamicLibrary.open(path);
    } catch (e) {
      lastError = e;
    }
  }
  throw StateError('Could not open any of $candidates. Last error: $lastError');
}

/// POSIX `Dl_info` — only `dli_fname` (the absolute on-disk path of the image
/// a symbol lives in) is used here.
final class _DlInfo extends ffi.Struct {
  external ffi.Pointer<pkg_ffi.Utf8> dli_fname;
  external ffi.Pointer<ffi.Void> dli_fbase;
  external ffi.Pointer<pkg_ffi.Utf8> dli_sname;
  external ffi.Pointer<ffi.Void> dli_saddr;
}

typedef _DladdrNative =
    ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<_DlInfo>);
typedef _DladdrDart = int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<_DlInfo>);
typedef _SetenvNative =
    ffi.Int32 Function(
      ffi.Pointer<pkg_ffi.Utf8>,
      ffi.Pointer<pkg_ffi.Utf8>,
      ffi.Int32,
    );
typedef _SetenvDart =
    int Function(ffi.Pointer<pkg_ffi.Utf8>, ffi.Pointer<pkg_ffi.Utf8>, int);

/// Resolves the absolute on-disk path of the already-loaded [ortLib] via
/// `dladdr` on its `OrtGetApiBase` symbol, then exports it as `ORT_LIB_PATH`.
///
/// This is the fix for the framework-wrap co-location blocker: onnxruntime-genai
/// resolves onnxruntime at runtime by a bare `dlopen("libonnxruntime.dylib")`
/// (a string constant, not a Mach-O load command — nothing for install_name_tool
/// to patch) with a `dladdr`-based "next to my own binary" fallback. Under
/// Flutter's Native-Assets `.framework` wrapping the two libs land in SEPARATE
/// `.framework` bundles, so that fallback fails. But GenAI's `InitApi()` checks
/// the `ORT_LIB_PATH` env var FIRST and unconditionally `dlopen`s that absolute
/// path — Microsoft's own sanctioned override. We set it before GenAI's dylib
/// static initializer runs (i.e. before opening its library), pointing at ORT's
/// real path (whatever Flutter named the framework), so resolution succeeds with
/// zero packaging/Podfile/hook changes. No-op on platforms without
/// dladdr/setenv. iOS keeps the `Platform.isIOS` gate below (this function IS
/// harmless there — genai's iOS build is static, so `ORT_LIB_PATH` is simply
/// never consulted) but [_openGenAiLibraries]'s iOS branch never calls this
/// function at all — see its doc for why an explicit skip is cleaner than
/// relying on this being a no-op.
void _exportOrtLibPath(ffi.DynamicLibrary ortLib) {
  if (!(Platform.isMacOS || Platform.isIOS || Platform.isLinux)) return;
  final proc = ffi.DynamicLibrary.process();
  final dladdr = proc.lookupFunction<_DladdrNative, _DladdrDart>('dladdr');
  final setenv = proc.lookupFunction<_SetenvNative, _SetenvDart>('setenv');
  final info = pkg_ffi.calloc<_DlInfo>();
  final namePtr = 'ORT_LIB_PATH'.toNativeUtf8();
  ffi.Pointer<pkg_ffi.Utf8>? valuePtr;
  try {
    final sym = ortLib.lookup<ffi.Void>('OrtGetApiBase');
    if (dladdr(sym, info) == 0 || info.ref.dli_fname == ffi.nullptr) return;
    final ortPath = info.ref.dli_fname.toDartString();
    valuePtr = ortPath.toNativeUtf8();
    setenv(namePtr, valuePtr, 1); // overwrite
    edgeAiLog('[OnnxGenAi] ORT_LIB_PATH=$ortPath');
  } catch (_) {
    // Best-effort: if the env override can't be set, GenAI still tries its
    // bare-name + self-directory paths (works for the flat host-test layout).
  } finally {
    pkg_ffi.calloc.free(info);
    pkg_ffi.calloc.free(namePtr);
    if (valuePtr != null) pkg_ffi.calloc.free(valuePtr);
  }
}

(ffi.DynamicLibrary, ffi.DynamicLibrary) _openGenAiLibraries(String? libsDir) {
  disableOrtTelemetry();
  if (Platform.isIOS && libsDir == null) {
    // On iOS onnxruntime-genai statically links its own ORT — verified via
    // `otool -L` (zero LC_LOAD_DYLIB on onnxruntime) on the extracted
    // xcframework slice; since 0.18.0 that ORT is private (only `Oga*` is
    // exported). The `onnxruntime.framework` the hook also bundles on iOS is
    // the embedding arm's, not genai's; see this file's top doc. Skip the
    // two-library open/`ORT_LIB_PATH` dance entirely: genai does no runtime
    // dlopen of ORT on iOS (a static build, unlike macOS's
    // `MACOS_USE_DLOPEN` path), so there is nothing to co-locate — calling
    // `_exportOrtLibPath` here would be a harmless no-op (its own
    // `Platform.isIOS` gate stays for that reason) but an explicit skip is
    // cleaner than relying on it.
    final genaiLib = _openFirst(_candidateNames('onnxruntime-genai'));
    return (genaiLib, genaiLib);
  }

  final ffi.DynamicLibrary ortLib;
  if (libsDir != null) {
    // Host-test override (FLUTTER_GEMMA_ORT_GENAI_LIBS / the macOS host
    // smoke test): exact spike layout, bare platform-default names in one
    // directory — bypasses the CodeAsset bundle entirely.
    final ortName = _candidateNames('onnxruntime').last;
    ortLib = ffi.DynamicLibrary.open('$libsDir/$ortName');
  } else {
    ortLib = _openFirst(_candidateNames('onnxruntime'));
  }
  ortLib.providesSymbol('OrtGetApiBase'); // keep ortLib reachable/loaded

  // Point GenAI's InitApi() at ORT's real absolute path BEFORE its dylib static
  // initializer (which resolves ORT) runs — i.e. before we open the GenAI lib.
  _exportOrtLibPath(ortLib);

  final genaiLib = libsDir != null
      ? ffi.DynamicLibrary.open(
          '$libsDir/${_candidateNames('onnxruntime-genai').last}',
        )
      : _openFirst(_candidateNames('onnxruntime-genai'));
  return (ortLib, genaiLib);
}

Future<void> _defaultWorkerEntry(WorkerInit init) =>
    serveGenAiWorker(init, _FfiGenAiEngine(init));

/// The production [GenAiWorkerEngine]: every native handle — model,
/// tokenizer, generator — is created, used and destroyed here, on the worker
/// isolate.
final class _FfiGenAiEngine implements GenAiWorkerEngine {
  _FfiGenAiEngine(this._init);

  final WorkerInit _init;

  /// Null until [load] opened the libraries. Every handle below is created
  /// through it, so a non-null handle implies non-null bindings.
  OrtGenAiBindings? _oga;
  ffi.Pointer<OgaModel>? _model;
  ffi.Pointer<OgaTokenizer>? _tokenizer;

  /// The model's multimodal processor (`OgaCreateMultiModalProcessor`),
  /// created at load for a model loaded to take images or audio
  /// ([WorkerInit.image], [WorkerInit.audio]); destroyed before the model.
  ffi.Pointer<OgaMultiModalProcessor>? _processor;

  /// One generator — one KV cache, 0.75 MiB × `max_length` — per session
  /// that has had a turn and not been reset; null keys the legacy session.
  final Map<int?, ffi.Pointer<OgaGenerator>> _generators = {};

  /// What each session's generator holds, turn by turn; set up by [load].
  late final SessionTurns _turns;

  /// The model's LoRA adapters (`OgaCreateAdapters`), created when the first
  /// one is loaded and destroyed before the model.
  ffi.Pointer<OgaAdapters>? _ogaAdapters;

  @override
  late final AdapterOps adapterOps = _FfiAdapterOps(this);

  /// Whether a failed rewind has been reported; once per model.
  bool _rewindFailureReported = false;

  OrtGenAiBindings get _bindings =>
      _oga ?? (throw StateError('ORT-GenAI engine used before it was loaded'));

  ffi.Pointer<OgaModel> get _loadedModel =>
      _model ?? (throw StateError('ORT-GenAI model is not loaded'));

  ffi.Pointer<OgaTokenizer> get _loadedTokenizer =>
      _tokenizer ?? (throw StateError('ORT-GenAI tokenizer is not loaded'));

  void _check(ffi.Pointer<OgaResult> result, String step) {
    if (result == ffi.nullptr) return;
    final oga = _bindings;
    // Free the result in `finally` — mirrors `ort_ffi_client.dart`'s
    // `_check()` — so a non-UTF-8 error message (toDartString() throwing)
    // can't leak the native OgaResult handle.
    try {
      final errPtr = oga.OgaResultGetError(result);
      final message = errPtr == ffi.nullptr
          ? '<no message>'
          : errPtr.cast<pkg_ffi.Utf8>().toDartString();
      throw StateError('ORT-GenAI $step failed: $message');
    } finally {
      oga.OgaDestroyResult(result);
    }
  }

  @override
  Future<void> load() async {
    // Only GenAI's handle is used from here on. ORT stays loaded whether or
    // not anything holds its handle — Dart never unloads a DynamicLibrary —
    // and opening it first is what lets GenAI's own lookup find it (see
    // [_openGenAiLibraries]).
    final (_, genaiLib) = _openGenAiLibraries(_init.libsDir);
    final oga = _oga = OrtGenAiBindings(genaiLib);

    final configPathC = _init.modelDir.toNativeUtf8();
    final modelOut = pkg_ffi.calloc<ffi.Pointer<OgaModel>>();
    try {
      final providers = _init.providers;
      if (providers == null) {
        _check(
          oga.OgaCreateModel(configPathC.cast(), modelOut),
          'OgaCreateModel',
        );
      } else {
        _createModelOn(oga, configPathC, providers, modelOut);
      }
      _model = modelOut.value;
    } finally {
      pkg_ffi.calloc.free(configPathC);
      pkg_ffi.calloc.free(modelOut);
    }
    _deviceType = _readDeviceType(oga, _loadedModel);

    final tokenizerOut = pkg_ffi.calloc<ffi.Pointer<OgaTokenizer>>();
    try {
      _check(
        oga.OgaCreateTokenizer(_loadedModel, tokenizerOut),
        'OgaCreateTokenizer',
      );
      _tokenizer = tokenizerOut.value;
    } finally {
      pkg_ffi.calloc.free(tokenizerOut);
    }

    if (_init.image || _init.audio) {
      final processorOut = pkg_ffi
          .calloc<ffi.Pointer<OgaMultiModalProcessor>>();
      try {
        _check(
          oga.OgaCreateMultiModalProcessor(_loadedModel, processorOut),
          'OgaCreateMultiModalProcessor',
        );
        _processor = processorOut.value;
      } finally {
        pkg_ffi.calloc.free(processorOut);
      }
    }

    final marker = _templateEndMarker(oga);
    _turns = SessionTurns(
      contextWindow: _init.contextWindow,
      endOfTurnToken: marker ?? _configEosToken(_init.modelDir),
      endOfTurnFixed: marker != null,
      onRewindFailure: _reportRewindFailure,
    );
  }

  /// [templateEndMarker] of the loaded model; null when it cannot be read.
  int? _templateEndMarker(OrtGenAiBindings oga) {
    try {
      return templateEndMarker(
        render: (messages) => _render(oga, _loadedTokenizer, messages),
        encode: (text) {
          final sequences = _encodeProbe(oga, text);
          try {
            final data = oga.OgaSequencesGetSequenceData(sequences, 0);
            final count = oga.OgaSequencesGetSequenceCount(sequences, 0);
            return [for (var i = 0; i < count; i++) data[i]];
          } finally {
            oga.OgaDestroySequences(sequences);
          }
        },
        specialTokens: readSpecialTokenIds('${_init.modelDir}/tokenizer.json'),
      );
    } on Object {
      return null;
    }
  }

  String? _deviceType;

  @override
  String? get deviceType => _deviceType;

  @override
  Future<void> checkPrompt() async {
    final oga = _bindings;
    oga.OgaDestroySequences(
      _encodeProbe(oga, _renderProbe(oga, _probeMessage(oga))),
    );
  }

  @override
  bool get declaresAccelerator {
    final Object? config;
    try {
      config = jsonDecode(
        File('${_init.modelDir}/genai_config.json').readAsStringSync(),
      );
    } on FormatException {
      return false;
    }
    final declared = onnxDeclaredBackend(config);
    return declared != null && declared != PreferredBackend.cpu;
  }

  /// A prompt of at least loadProbeMinPromptTokens tokens, rendered through
  /// the model's own chat template as a turn is, so the prefill shaders a
  /// first turn compiles are compiled at load (see loadProbeMessage). Capped
  /// as a turn is (`promptFits`: one slot left for the reply): no turn is
  /// longer. A prompt that leaves no room for the decode step ends the probe
  /// at its first token (IsDone), which runLoadProbeSteps says.
  String _probeMessage(OrtGenAiBindings oga) => loadProbeMessage((candidate) {
    final counted = _encodeProbe(oga, _renderProbe(oga, candidate));
    try {
      return oga.OgaSequencesGetSequenceCount(counted, 0);
    } finally {
      oga.OgaDestroySequences(counted);
    }
  }, maxPromptTokens: _init.contextWindow - 1);

  @override
  Future<void> probe() async {
    final oga = _bindings;
    final model = _loadedModel;
    final prompt = _encodeProbe(oga, _renderProbe(oga, _probeMessage(oga)));
    ffi.Pointer<OgaGenerator>? generator;
    try {
      final gen = generator = _createGenerator(oga, model, const {}, null);
      runLoadProbeSteps(
        appendPrompt: () => _check(
          oga.OgaGenerator_AppendTokenSequences(gen, prompt),
          'OgaGenerator_AppendTokenSequences (probe on $_deviceType)',
        ),
        nextToken: () => _check(
          oga.OgaGenerator_GenerateNextToken(gen),
          'OgaGenerator_GenerateNextToken (probe on $_deviceType)',
        ),
        isDone: () => oga.OgaGenerator_IsDone(gen),
        onDoneBeforeDecode: () => GenAiFfiClient._warn(
          "the load probe's first token ended the reply, so no decode step "
          'ran on ${_deviceType ?? 'its device'} before the first turn.',
        ),
      );
    } finally {
      oga.OgaDestroySequences(prompt);
      if (generator != null) oga.OgaDestroyGenerator(generator);
    }
    _probeEncoders(oga, model);
  }

  /// Runs the encoders of a model loaded to take images or audio once, as a
  /// first media turn would: one [loadProbeImage] and one [loadProbeClip]
  /// through the multimodal processor, `OgaGenerator_SetInputs` and a
  /// decode step ([runLoadProbeSteps]), so an encoder its device cannot run
  /// fails the load, as LiteRT-LM fails at engine create. One whose prompt
  /// does not fit the context window is not run (said in the log): no turn
  /// with that medium would fit either.
  void _probeEncoders(OrtGenAiBindings oga, ffi.Pointer<OgaModel> model) {
    if (_processor == null) return;
    final images = [if (_init.image) loadProbeImage];
    final audios = [if (_init.audio) loadProbeClip()];
    final templated = _render(oga, _loadedTokenizer, [
      {
        'role': 'user',
        'content': 'Describe it.',
        if (images.isNotEmpty) onnxImagesKey: images,
        if (audios.isNotEmpty) onnxAudiosKey: audios,
      },
    ]);
    final ffi.Pointer<OgaNamedTensors> inputs;
    try {
      inputs = _processMedia(
        oga,
        templated,
        images: images,
        audios: audios,
      ).inputs;
    } on GenAiContextFullException catch (e) {
      edgeAiLog('[GenAiFfiClient/worker] the load probe ran no encoder: $e');
      return;
    }
    ffi.Pointer<OgaGenerator>? generator;
    final watch = Stopwatch()..start();
    try {
      final gen = generator = _createGenerator(oga, model, const {}, null);
      runLoadProbeSteps(
        appendPrompt: () => _check(
          oga.OgaGenerator_SetInputs(gen, inputs),
          'OgaGenerator_SetInputs (encoder probe on $_deviceType)',
        ),
        nextToken: () => _check(
          oga.OgaGenerator_GenerateNextToken(gen),
          'OgaGenerator_GenerateNextToken (encoder probe on $_deviceType)',
        ),
        isDone: () => oga.OgaGenerator_IsDone(gen),
        onDoneBeforeDecode: () {},
      );
      edgeAiLog(
        '[GenAiFfiClient/worker] encoder probe on $_deviceType: '
        '${[if (images.isNotEmpty) 'image', if (audios.isNotEmpty) 'audio'].join(' + ')} '
        'in ${watch.elapsedMilliseconds} ms',
      );
    } finally {
      oga.OgaDestroyNamedTensors(inputs);
      if (generator != null) oga.OgaDestroyGenerator(generator);
    }
  }

  /// [message] as one user turn through the model's own chat template, with
  /// the generation prompt, as a turn renders it.
  String _renderProbe(OrtGenAiBindings oga, String message) {
    final messagesC = jsonEncode([
      {'role': 'user', 'content': message},
    ]).toNativeUtf8();
    final templatedOut = pkg_ffi.calloc<ffi.Pointer<ffi.Char>>();
    try {
      _check(
        oga.OgaTokenizerApplyChatTemplate(
          _loadedTokenizer,
          ffi.nullptr,
          messagesC.cast(),
          ffi.nullptr,
          true,
          templatedOut,
        ),
        'OgaTokenizerApplyChatTemplate (probe)',
      );
      return templatedOut.value.cast<pkg_ffi.Utf8>().toDartString();
    } finally {
      pkg_ffi.calloc.free(messagesC);
      if (templatedOut.value != ffi.nullptr) {
        oga.OgaDestroyString(templatedOut.value);
      }
      pkg_ffi.calloc.free(templatedOut);
    }
  }

  /// [text] encoded into new sequences, which the caller destroys.
  ffi.Pointer<OgaSequences> _encodeProbe(OrtGenAiBindings oga, String text) {
    final sequencesOut = pkg_ffi.calloc<ffi.Pointer<OgaSequences>>();
    final textC = text.toNativeUtf8();
    ffi.Pointer<OgaSequences>? sequences;
    try {
      _check(oga.OgaCreateSequences(sequencesOut), 'OgaCreateSequences');
      sequences = sequencesOut.value;
      _check(
        oga.OgaTokenizerEncode(_loadedTokenizer, textC.cast(), sequences),
        'OgaTokenizerEncode (probe)',
      );
      return sequences;
    } on Object {
      if (sequences != null) oga.OgaDestroySequences(sequences);
      rethrow;
    } finally {
      pkg_ffi.calloc.free(textC);
      pkg_ffi.calloc.free(sequencesOut);
    }
  }

  /// Creates the model with exactly [providers] as its execution providers,
  /// in order — none = ONNX Runtime's CPU provider — in place of the ones
  /// its `genai_config.json` names.
  void _createModelOn(
    OrtGenAiBindings oga,
    ffi.Pointer<pkg_ffi.Utf8> configPathC,
    List<String> providers,
    ffi.Pointer<ffi.Pointer<OgaModel>> modelOut,
  ) {
    final configOut = pkg_ffi.calloc<ffi.Pointer<OgaConfig>>();
    ffi.Pointer<OgaConfig>? config;
    try {
      _check(
        oga.OgaCreateConfig(configPathC.cast(), configOut),
        'OgaCreateConfig',
      );
      config = configOut.value;
      _check(oga.OgaConfigClearProviders(config), 'OgaConfigClearProviders');
      for (final provider in providers) {
        final providerC = provider.toNativeUtf8();
        try {
          _check(
            oga.OgaConfigAppendProvider(config, providerC.cast()),
            'OgaConfigAppendProvider($provider)',
          );
        } finally {
          pkg_ffi.calloc.free(providerC);
        }
      }
      _check(
        oga.OgaCreateModelFromConfig(config, modelOut),
        'OgaCreateModelFromConfig'
        '(${providers.isEmpty ? "CPU" : providers.join(", ")})',
      );
    } finally {
      if (config != null) oga.OgaDestroyConfig(config);
      pkg_ffi.calloc.free(configOut);
    }
  }

  /// [model]'s device type (`OgaModelGetDeviceType`); null, printed, when
  /// the runtime cannot say — `activeBackend` is then null, never a guess.
  String? _readDeviceType(OrtGenAiBindings oga, ffi.Pointer<OgaModel> model) {
    final out = pkg_ffi.calloc<ffi.Pointer<ffi.Char>>();
    try {
      _check(oga.OgaModelGetDeviceType(model, out), 'OgaModelGetDeviceType');
      final value = out.value;
      if (value == ffi.nullptr) return null;
      try {
        return value.cast<pkg_ffi.Utf8>().toDartString();
      } finally {
        oga.OgaDestroyString(value);
      }
    } on Object catch (e) {
      // A library without the export throws from the symbol lookup. Printed,
      // not logged: release builds would otherwise show a null activeBackend
      // with no reason.
      // ignore: avoid_print
      print(
        '[flutter_edge_ai] WARNING: ONNX ORT-GenAI could not report the '
        'model\'s device type: InferenceModel.activeBackend is null, and a '
        'load that asked for a backend without fallback is refused: $e',
      );
      return null;
    } finally {
      pkg_ffi.calloc.free(out);
    }
  }

  /// Runs one turn: (re)creates the generator if needed, applies the chat
  /// template, prefills, then decodes token-by-token, passing pieces to
  /// [emit] as they arrive. The `await Future(() {})` yields are what let a
  /// queued `StopSignal`/`ResetSessionRequest`/`Close` flip [stopRequested].
  @override
  Future<GenAiTurnResult> generate(
    GenAiTurn turn, {
    String? guidance,
    String? adapter,
    List<Map<String, Object>>? seedHistory,
    List<Uint8List> images = const [],
    List<Uint8List> audios = const [],
    required void Function(String piece) emit,
    required bool Function() stopRequested,
  }) async {
    final oga = _bindings;
    final model = _loadedModel;
    final tokenizer = _loadedTokenizer;
    ffi.Pointer<OgaTokenizerStream>? tokenizerStream;
    final session = turn.sessionId;
    // A generator created for this turn joins the session only once its
    // prompt is in: until then a failure (a prompt that does not fit, a
    // failed prefill) destroys it, and the history stays to be replayed.
    ffi.Pointer<OgaGenerator>? created;
    try {
      final media = images.isNotEmpty || audios.isNotEmpty;
      if (_turns.startsSession(session, isFirstTurn: turn.isFirstTurn)) {
        _dropGenerator(session);
        _turns.begin(
          session,
          system: turn.systemInstruction,
          seed: seedHistory,
        );
      }
      final plan = planGenAiTurn(
        live: _generators[session] != null,
        turnMedia: media,
        historyMedia: _turns.hasMedia(session),
      );

      // --- Chat template (SDK-owns-templates, Task 3) ----------------------
      // A generator created now for a session with history — dropped by a
      // failed rewind, or replaced for a turn with media — gets that history
      // first. A live one holding a history gets only what follows it in the
      // template's rendering.
      final history = _turns.history(session);
      final user = <String, Object>{
        'role': 'user',
        'content': turn.userContent,
        if (images.isNotEmpty) onnxImagesKey: images,
        if (audios.isNotEmpty) onnxAudiosKey: audios,
      };
      final (prompt: templated, :fellBack) = turnPrompt(
        history: history,
        user: user,
        freshGenerator: plan.fresh,
        render: (messages) => _render(oga, tokenizer, messages),
      );
      if (fellBack) _noteContinuationFallback();

      final int promptTokens;
      final ffi.Pointer<OgaGenerator> generator;
      if (plan.withMedia) {
        // --- A new generator given media: the processor's inputs ---------
        // The rendered conversation goes through the multimodal processor
        // with every image and clip of it, in message order; the template
        // wrote each placeholder, the processor expands them. Only once the
        // inputs are ready and fit is the live generator dropped, right
        // before its successor is created: a turn refused or failed before
        // that keeps the session's context, and two KV caches are never held.
        final whole = [...history, user];
        final (:inputs, tokens: count) = _processMedia(
          oga,
          templated,
          images: onnxMediaOf(whole, onnxImagesKey),
          audios: onnxMediaOf(whole, onnxAudiosKey),
        );
        try {
          _dropGenerator(session);
          generator = created = _createGenerator(
            oga,
            model,
            turn.searchOptions,
            guidance,
            adapter: adapter,
          );
          _turns.started(session, 0);
          _check(
            oga.OgaGenerator_SetInputs(generator, inputs),
            'OgaGenerator_SetInputs (prefill)',
          );
        } finally {
          oga.OgaDestroyNamedTensors(inputs);
        }
        promptTokens = count;
        _generators[session] = generator;
        created = null;
        _turns.prefilled(
          session,
          turn.userContent,
          images: images,
          audios: audios,
        );
      } else {
        generator =
            _generators[session] ??
            (created = _createGenerator(
              oga,
              model,
              turn.searchOptions,
              guidance,
              adapter: adapter,
            ));
        _turns.started(
          session,
          oga.OgaGenerator_GetSequenceCount(generator, 0),
        );
        promptTokens = _prefillText(oga, tokenizer, generator, templated);
        if (created != null) {
          _generators[session] = generator;
          created = null;
        }
        _turns.prefilled(session, turn.userContent);
      }

      final streamOut = pkg_ffi.calloc<ffi.Pointer<OgaTokenizerStream>>();
      try {
        _check(
          oga.OgaCreateTokenizerStream(tokenizer, streamOut),
          'OgaCreateTokenizerStream',
        );
        tokenizerStream = streamOut.value;
      } finally {
        pkg_ffi.calloc.free(streamOut);
      }
      final stream = tokenizerStream;

      var generatedCount = 0;
      int? lastToken;
      final cap = turn.maxOutputTokens;

      void decodeAndEmit() {
        final outPtr = pkg_ffi.calloc<ffi.Pointer<ffi.Int32>>();
        final outCount = pkg_ffi.calloc<ffi.Size>();
        final int token;
        try {
          _check(
            oga.OgaGenerator_GetNextTokens(generator, outPtr, outCount),
            'OgaGenerator_GetNextTokens',
          );
          token = outPtr.value[outCount.value - 1];
          lastToken = token;
        } finally {
          pkg_ffi.calloc.free(outPtr);
          pkg_ffi.calloc.free(outCount);
        }
        final decodedOut = pkg_ffi.calloc<ffi.Pointer<ffi.Char>>();
        try {
          _check(
            oga.OgaTokenizerStreamDecode(stream, token, decodedOut),
            'OgaTokenizerStreamDecode',
          );
          // `out` from OgaTokenizerStreamDecode is owned by the stream — do
          // NOT OgaDestroyString it (unlike OgaTokenizerDecode's out_string).
          final piece = decodedOut.value == ffi.nullptr
              ? ''
              : decodedOut.value.cast<pkg_ffi.Utf8>().toDartString();
          if (piece.isNotEmpty) {
            _turns.emitted(session, piece);
            emit(piece);
          }
        } finally {
          pkg_ffi.calloc.free(decodedOut);
        }
        generatedCount++;
      }

      // Prefill above is one long synchronous FFI call with no `await` in
      // it — a `StopSignal` sent while it was running sits unprocessed in
      // the isolate's mailbox the whole time (the worker's port listener
      // can't file it until this function yields), so it would otherwise
      // ALWAYS survive to force one unconditional token out of the
      // just-primed generator. Yield once here, mirroring the decode loop's
      // own per-token yield below, so that already-queued stop lands before
      // (not after) the first token is spent.
      await Future<void>(() {});
      var stopped = stopRequested();
      if (!stopped) {
        _check(
          oga.OgaGenerator_GenerateNextToken(generator),
          'OgaGenerator_GenerateNextToken (first token)',
        );
        decodeAndEmit();
      }

      // Timed separately from prefill+first-token, matching the spike: the
      // first token's forward pass rides along with AppendTokenSequences.
      final swDecode = Stopwatch()..start();
      while (!stopped &&
          !oga.OgaGenerator_IsDone(generator) &&
          (cap == null || generatedCount < cap)) {
        // Yield one event-loop turn per token so a queued StopSignal can
        // flip `stopRequested` before the next token is generated.
        await Future<void>(() {});
        if (stopRequested()) {
          stopped = true;
          break;
        }
        _check(
          oga.OgaGenerator_GenerateNextToken(generator),
          'OgaGenerator_GenerateNextToken (decode)',
        );
        decodeAndEmit();
      }
      swDecode.stop();

      // IsDone is true at an end-of-sequence token and at max_length (the
      // context window); the length tells them apart. A cap reached first
      // leaves it false. (With guidance, IsDone also resets the grammar for
      // the generator's next turn; any other end leaves it mid-value, and
      // the session starts a fresh generator.)
      final end = classifyTurnEnd(
        stopped: stopped,
        done: !stopped && oga.OgaGenerator_IsDone(generator),
        length: oga.OgaGenerator_GetSequenceCount(generator, 0),
        contextWindow: _init.contextWindow,
      );
      final endToken = lastToken;
      if (end == TurnEnd.endOfSequence && endToken != null) {
        _turns.finished(endToken);
      }
      return GenAiTurnResult(
        GenAiGenerationStats(
          promptTokens: promptTokens,
          generatedTokens: generatedCount,
          decodeMs: swDecode.elapsedMilliseconds,
        ),
        end,
      );
    } finally {
      if (tokenizerStream != null) {
        oga.OgaDestroyTokenizerStream(tokenizerStream);
      }
      final unused = created;
      if (unused != null) oga.OgaDestroyGenerator(unused);
    }
  }

  /// Encodes [templated] and prefills it into [generator]
  /// (`OgaGenerator_AppendTokenSequences`; the prefill runs inside it on this
  /// GenAI version, not in the first GenerateNextToken — verified spike
  /// gotcha). Returns the prompt's length. A prompt that does not fit what is
  /// left of the window throws [GenAiContextFullException] before anything
  /// reaches the generator.
  int _prefillText(
    OrtGenAiBindings oga,
    ffi.Pointer<OgaTokenizer> tokenizer,
    ffi.Pointer<OgaGenerator> generator,
    String templated,
  ) {
    var sequences = _newSequences(oga);
    final promptC = templated.toNativeUtf8();
    try {
      _check(
        oga.OgaTokenizerEncode(tokenizer, promptC.cast(), sequences),
        'OgaTokenizerEncode',
      );
      var count = oga.OgaSequencesGetSequenceCount(sequences, 0);
      // A later turn's prompt starts with the last reply's end marker; a
      // turn closed with its end token already holds it.
      final held = oga.OgaGenerator_GetSequenceCount(generator, 0);
      final data = oga.OgaSequencesGetSequenceData(sequences, 0);
      if (count > 1 &&
          held > 0 &&
          repeatsHeldEnd(
            generatorLast: oga.OgaGenerator_GetSequenceData(
              generator,
              0,
            )[held - 1],
            promptFirst: data[0],
            endOfTurn: _turns.endOfTurnToken,
          )) {
        final rest = _newSequences(oga);
        try {
          _check(
            oga.OgaAppendTokenSequence(data + 1, count - 1, rest),
            'OgaAppendTokenSequence',
          );
        } on Object {
          oga.OgaDestroySequences(rest);
          rethrow;
        }
        oga.OgaDestroySequences(sequences);
        sequences = rest;
        count--;
      }
      // Checked here, not left to ORT-GenAI's own throws, so the turn can
      // say it ended on the context window, and the conversation is left
      // as it was.
      final used = oga.OgaGenerator_GetSequenceCount(generator, 0);
      _checkFits(used, count);
      _check(
        oga.OgaGenerator_AppendTokenSequences(generator, sequences),
        'OgaGenerator_AppendTokenSequences (prefill)',
      );
      return count;
    } finally {
      pkg_ffi.calloc.free(promptC);
      oga.OgaDestroySequences(sequences);
    }
  }

  /// Throws [GenAiContextFullException] when a prompt of [promptTokens] does
  /// not fit a generator holding [used] tokens ([promptFits]).
  void _checkFits(int used, int promptTokens) {
    if (!promptFits(used, promptTokens, _init.contextWindow)) {
      throw GenAiContextFullException(
        'ORT-GenAI prompt of $promptTokens tokens does not fit the '
        'context window: $used of ${_init.contextWindow} tokens '
        '(maxTokens) are already used.',
      );
    }
  }

  /// Runs [templated] with its [images] and [audios] through the model's
  /// multimodal processor (`OgaProcessorProcessImagesAndAudios`, which
  /// expands each placeholder the template wrote into the medium's tokens):
  /// the inputs a new generator takes as its first (`OgaGenerator_SetInputs`,
  /// which prefills; the caller destroys them), and the prompt's length, read
  /// from their `input_ids` and checked against the window
  /// ([GenAiContextFullException]). Touches no generator.
  ({ffi.Pointer<OgaNamedTensors> inputs, int tokens}) _processMedia(
    OrtGenAiBindings oga,
    String templated, {
    required List<Uint8List> images,
    required List<Uint8List> audios,
  }) {
    // A turn brings media only to a session that takes them, of a model
    // loaded with them: its processor was created at load.
    final processor = _processor!;
    final allocated = <ffi.Pointer<ffi.Uint8>>[];
    ffi.Pointer<OgaImages>? loadedImages;
    ffi.Pointer<OgaAudios>? loadedAudios;
    ffi.Pointer<OgaNamedTensors>? inputs;
    final promptC = templated.toNativeUtf8();
    try {
      // Bytes that passed the format sniff but that ORT-GenAI cannot decode,
      // or that its processor refuses (Gemma 4: a second clip in one
      // prompt), are the message's fault, as an unknown format is.
      try {
        if (images.isNotEmpty) {
          loadedImages = _fromBuffers<OgaImages>(
            images,
            allocated,
            oga.OgaLoadImagesFromBuffers,
            'OgaLoadImagesFromBuffers',
          );
        }
        if (audios.isNotEmpty) {
          loadedAudios = _fromBuffers<OgaAudios>(
            audios,
            allocated,
            oga.OgaLoadAudiosFromBuffers,
            'OgaLoadAudiosFromBuffers',
          );
        }
        final inputsOut = pkg_ffi.calloc<ffi.Pointer<OgaNamedTensors>>();
        try {
          _check(
            oga.OgaProcessorProcessImagesAndAudios(
              processor,
              promptC.cast(),
              loadedImages ?? ffi.nullptr,
              loadedAudios ?? ffi.nullptr,
              inputsOut,
            ),
            'OgaProcessorProcessImagesAndAudios',
          );
          inputs = inputsOut.value;
        } finally {
          pkg_ffi.calloc.free(inputsOut);
        }
      } on StateError catch (e) {
        throw GenAiMediaRefusedException(e.message);
      }
      final tokens = _inputIdsLength(oga, inputs);
      _checkFits(0, tokens);
      final ready = inputs;
      inputs = null;
      return (inputs: ready, tokens: tokens);
    } finally {
      pkg_ffi.calloc.free(promptC);
      if (inputs != null) oga.OgaDestroyNamedTensors(inputs);
      if (loadedImages != null) oga.OgaDestroyImages(loadedImages);
      if (loadedAudios != null) oga.OgaDestroyAudios(loadedAudios);
      for (final buffer in allocated) {
        pkg_ffi.calloc.free(buffer);
      }
    }
  }

  /// [buffers] copied to native memory (added to [allocated], which the
  /// caller frees) and loaded by [load] (`OgaLoadImagesFromBuffers`,
  /// `OgaLoadAudiosFromBuffers`).
  ffi.Pointer<T> _fromBuffers<T extends ffi.NativeType>(
    List<Uint8List> buffers,
    List<ffi.Pointer<ffi.Uint8>> allocated,
    ffi.Pointer<OgaResult> Function(
      ffi.Pointer<ffi.Pointer<ffi.Void>> data,
      ffi.Pointer<ffi.Size> sizes,
      int count,
      ffi.Pointer<ffi.Pointer<T>> out,
    )
    load,
    String step,
  ) {
    final data = pkg_ffi.calloc<ffi.Pointer<ffi.Void>>(buffers.length);
    final sizes = pkg_ffi.calloc<ffi.Size>(buffers.length);
    final out = pkg_ffi.calloc<ffi.Pointer<ffi.Void>>();
    try {
      for (var i = 0; i < buffers.length; i++) {
        final bytes = buffers[i];
        final buffer = pkg_ffi.calloc<ffi.Uint8>(bytes.length);
        allocated.add(buffer);
        buffer.asTypedList(bytes.length).setAll(0, bytes);
        data[i] = buffer.cast();
        sizes[i] = bytes.length;
      }
      final typed = out.cast<ffi.Pointer<T>>();
      _check(load(data, sizes, buffers.length, typed), step);
      return typed.value;
    } finally {
      pkg_ffi.calloc.free(data);
      pkg_ffi.calloc.free(sizes);
      pkg_ffi.calloc.free(out);
    }
  }

  /// The number of tokens in [inputs]' `input_ids` (shape `[1, n]`).
  int _inputIdsLength(
    OrtGenAiBindings oga,
    ffi.Pointer<OgaNamedTensors> inputs,
  ) {
    final nameC = 'input_ids'.toNativeUtf8();
    final tensorOut = pkg_ffi.calloc<ffi.Pointer<OgaTensor>>();
    final rankOut = pkg_ffi.calloc<ffi.Size>();
    ffi.Pointer<OgaTensor>? tensor;
    try {
      _check(
        oga.OgaNamedTensorsGet(inputs, nameC.cast(), tensorOut),
        'OgaNamedTensorsGet(input_ids)',
      );
      tensor = tensorOut.value;
      if (tensor == ffi.nullptr) {
        tensor = null;
        throw StateError(
          "ORT-GenAI's multimodal processor gave no input_ids for the prompt",
        );
      }
      _check(
        oga.OgaTensorGetShapeRank(tensor, rankOut),
        'OgaTensorGetShapeRank',
      );
      final rank = rankOut.value;
      final dims = pkg_ffi.calloc<ffi.Int64>(rank);
      try {
        _check(oga.OgaTensorGetShape(tensor, dims, rank), 'OgaTensorGetShape');
        var length = 1;
        for (var i = 0; i < rank; i++) {
          length *= dims[i];
        }
        return length;
      } finally {
        pkg_ffi.calloc.free(dims);
      }
    } finally {
      pkg_ffi.calloc.free(nameC);
      pkg_ffi.calloc.free(tensorOut);
      pkg_ffi.calloc.free(rankOut);
      if (tensor != null) oga.OgaDestroyTensor(tensor);
    }
  }

  ffi.Pointer<OgaSequences> _newSequences(OrtGenAiBindings oga) {
    final out = pkg_ffi.calloc<ffi.Pointer<OgaSequences>>();
    try {
      _check(oga.OgaCreateSequences(out), 'OgaCreateSequences');
      return out.value;
    } finally {
      pkg_ffi.calloc.free(out);
    }
  }

  /// [messages] through the tokenizer's own chat template, with the
  /// generation prompt.
  String _render(
    OrtGenAiBindings oga,
    ffi.Pointer<OgaTokenizer> tokenizer,
    List<Map<String, Object>> messages,
  ) {
    final messagesJsonC = jsonEncode(
      onnxTemplateMessages(messages),
    ).toNativeUtf8();
    final templatedOut = pkg_ffi.calloc<ffi.Pointer<ffi.Char>>();
    try {
      _check(
        oga.OgaTokenizerApplyChatTemplate(
          tokenizer,
          ffi.nullptr, // template_str: use the tokenizer's own built-in
          messagesJsonC.cast(),
          ffi.nullptr, // tools
          true, // add_generation_prompt
          templatedOut,
        ),
        'OgaTokenizerApplyChatTemplate',
      );
      return templatedOut.value.cast<pkg_ffi.Utf8>().toDartString();
    } finally {
      pkg_ffi.calloc.free(messagesJsonC);
      if (templatedOut.value != ffi.nullptr) {
        oga.OgaDestroyString(templatedOut.value);
      }
      pkg_ffi.calloc.free(templatedOut);
    }
  }

  /// Says once per model that a later turn was rendered on its own
  /// ([turnPrompt]'s fallback).
  void _noteContinuationFallback() {
    if (_continuationNoted) return;
    _continuationNoted = true;
    // `print`: edgeAiLog is silent in release.
    // ignore: avoid_print
    print(
      '[flutter_edge_ai_onnx] WARNING: the chat template of this model '
      "could not render a conversation's next turn after its last reply, so "
      'a later turn is rendered on its own, and what the template puts at '
      'the start of a conversation reaches the context again. Said once per '
      'model.',
    );
  }

  bool _continuationNoted = false;

  /// A generator of [model] with [searchOptions] and [guidance], and with the
  /// LoRA adapter [adapter] active when it is set — on every generator a
  /// session creates, its first and each one after a dropped generator.
  ffi.Pointer<OgaGenerator> _createGenerator(
    OrtGenAiBindings oga,
    ffi.Pointer<OgaModel> model,
    Map<String, Object> searchOptions,
    String? guidance, {
    String? adapter,
  }) {
    final paramsOut = pkg_ffi.calloc<ffi.Pointer<OgaGeneratorParams>>();
    final ffi.Pointer<OgaGeneratorParams> params;
    try {
      _check(
        oga.OgaCreateGeneratorParams(model, paramsOut),
        'OgaCreateGeneratorParams',
      );
      params = paramsOut.value;
    } finally {
      pkg_ffi.calloc.free(paramsOut);
    }
    final maxLengthNameC = 'max_length'.toNativeUtf8();
    try {
      _check(
        oga.OgaGeneratorParamsSetSearchNumber(
          params,
          maxLengthNameC.cast(),
          _init.contextWindow.toDouble(),
        ),
        'OgaGeneratorParamsSetSearchNumber(max_length)',
      );
      void set(
        String name,
        ffi.Pointer<OgaResult> Function(ffi.Pointer<ffi.Char> name) call,
      ) {
        final nameC = name.toNativeUtf8();
        try {
          _check(call(nameC.cast()), 'OgaGeneratorParamsSetSearch($name)');
        } finally {
          pkg_ffi.calloc.free(nameC);
        }
      }

      applySearchOptions(
        searchOptions,
        setBool: (name, value) => set(
          name,
          (nameC) => oga.OgaGeneratorParamsSetSearchBool(params, nameC, value),
        ),
        setNumber: (name, value) => set(
          name,
          (nameC) =>
              oga.OgaGeneratorParamsSetSearchNumber(params, nameC, value),
        ),
      );
      if (guidance != null) {
        // The grammar is compiled in OgaCreateGenerator below. Fast-forward
        // tokens stay off: they append tokens the model never scored, which
        // the per-token decode and its counts here do not expect.
        final typeC = 'json_schema'.toNativeUtf8();
        final dataC = guidance.toNativeUtf8();
        try {
          _check(
            oga.OgaGeneratorParamsSetGuidance(
              params,
              typeC.cast(),
              dataC.cast(),
              false,
            ),
            'OgaGeneratorParamsSetGuidance(json_schema)',
          );
        } finally {
          pkg_ffi.calloc.free(typeC);
          pkg_ffi.calloc.free(dataC);
        }
      }
      final genOut = pkg_ffi.calloc<ffi.Pointer<OgaGenerator>>();
      final ffi.Pointer<OgaGenerator> generator;
      try {
        _check(
          oga.OgaCreateGenerator(model, params, genOut),
          'OgaCreateGenerator',
        );
        generator = genOut.value;
      } finally {
        pkg_ffi.calloc.free(genOut);
      }
      if (adapter != null) {
        final nameC = adapter.toNativeUtf8();
        try {
          _check(
            oga.OgaSetActiveAdapter(generator, _loadedAdapters, nameC.cast()),
            'OgaSetActiveAdapter',
          );
        } catch (_) {
          oga.OgaDestroyGenerator(generator);
          rethrow;
        } finally {
          pkg_ffi.calloc.free(nameC);
        }
      }
      return generator;
    } finally {
      pkg_ffi.calloc.free(maxLengthNameC);
      oga.OgaDestroyGeneratorParams(params);
    }
  }

  @override
  int countTokens(String text) {
    final oga = _bindings;
    final sequencesOut = pkg_ffi.calloc<ffi.Pointer<OgaSequences>>();
    final ffi.Pointer<OgaSequences> sequences;
    try {
      _check(oga.OgaCreateSequences(sequencesOut), 'OgaCreateSequences');
      sequences = sequencesOut.value;
    } finally {
      pkg_ffi.calloc.free(sequencesOut);
    }
    final textC = text.toNativeUtf8();
    try {
      _check(
        oga.OgaTokenizerEncode(_loadedTokenizer, textC.cast(), sequences),
        'OgaTokenizerEncode',
      );
      return oga.OgaSequencesGetSequenceCount(sequences, 0);
    } finally {
      pkg_ffi.calloc.free(textC);
      oga.OgaDestroySequences(sequences);
    }
  }

  @override
  int imagesHeld({int? sessionId}) => _turns.imagesHeld(sessionId);

  @override
  int? contextTokens({int? sessionId}) {
    final generator = _generators[sessionId];
    if (generator != null) {
      return _bindings.OgaGenerator_GetSequenceCount(generator, 0);
    }
    return _turns.history(sessionId).isEmpty ? 0 : null;
  }

  ffi.Pointer<OgaAdapters> get _loadedAdapters =>
      _ogaAdapters ?? (throw StateError('No ORT-GenAI adapter is loaded'));

  @override
  void resetGenerator({int? sessionId}) {
    _turns.forget(sessionId);
    _dropGenerator(sessionId);
  }

  void _reportRewindFailure(Object error) {
    if (_rewindFailureReported) return;
    _rewindFailureReported = true;
    // `print`: edgeAiLog is silent in release.
    // ignore: avoid_print
    print(
      '[flutter_edge_ai_onnx] WARNING: ORT-GenAI could not rewind this model '
      '($error). After a turn that does not end on its own, a session\'s '
      "next turn rebuilds its context from the conversation's text instead, "
      'which costs a full prefill. Said once per model.',
    );
  }

  /// The first `model.eos_token_id` in [modelDir]'s genai_config.json, or
  /// null when it has none or does not parse.
  static int? _configEosToken(String modelDir) {
    try {
      final config = jsonDecode(
        File('$modelDir/genai_config.json').readAsStringSync(),
      );
      final eos = config is Map && config['model'] is Map
          ? (config['model'] as Map)['eos_token_id']
          : null;
      return switch (eos) {
        final int id => id,
        [final int id, ...] => id,
        _ => null,
      };
    } on Object {
      return null;
    }
  }

  void _dropGenerator(int? sessionId) {
    // Forgotten first, so a throw below cannot hand the next turn a
    // generator that is half destroyed.
    final generator = _generators.remove(sessionId);
    if (generator == null) return;
    _bindings.OgaDestroyGenerator(generator);
  }

  @override
  bool endTurn({int? sessionId, required AfterTurn how}) {
    final generator = _generators[sessionId];
    return _turns.settle(
      sessionId,
      how,
      generator: generator == null
          ? null
          : _FfiGeneratorOps(_bindings, generator),
      drop: () => _dropGenerator(sessionId),
    );
  }

  /// Destroys generator, tokenizer and model — whichever exist, so a load
  /// that failed halfway is cleaned up too.
  @override
  void close() {
    final oga = _oga;
    if (oga == null) return; // the libraries never opened: nothing to free.
    final generators = _generators.values.toList();
    final adapters = _ogaAdapters;
    final processor = _processor;
    final tokenizer = _tokenizer;
    final model = _model;
    _generators.clear();
    _ogaAdapters = null;
    _processor = null;
    _tokenizer = null;
    _model = null;
    // Generators, then the adapters they use, then the model they belong to.
    for (final generator in generators) {
      oga.OgaDestroyGenerator(generator);
    }
    // Every adapter with them, loaded or not: the loop's bindings die with
    // the worker.
    if (adapters != null) oga.OgaDestroyAdapters(adapters);
    if (processor != null) oga.OgaDestroyMultiModalProcessor(processor);
    if (tokenizer != null) oga.OgaDestroyTokenizer(tokenizer);
    if (model != null) oga.OgaDestroyModel(model);
  }
}

/// [AdapterOps] over the engine's `OgaAdapters`, created at the first load.
final class _FfiAdapterOps implements AdapterOps {
  _FfiAdapterOps(this._engine);

  final _FfiGenAiEngine _engine;

  @override
  void load(String path, String name) {
    final engine = _engine;
    final oga = engine._bindings;
    var adapters = engine._ogaAdapters;
    if (adapters == null) {
      final out = pkg_ffi.calloc<ffi.Pointer<OgaAdapters>>();
      try {
        engine._check(
          oga.OgaCreateAdapters(engine._loadedModel, out),
          'OgaCreateAdapters',
        );
        adapters = engine._ogaAdapters = out.value;
      } finally {
        pkg_ffi.calloc.free(out);
      }
    }
    final pathC = path.toNativeUtf8();
    final nameC = name.toNativeUtf8();
    try {
      engine._check(
        oga.OgaLoadAdapter(adapters, pathC.cast(), nameC.cast()),
        'OgaLoadAdapter',
      );
    } finally {
      pkg_ffi.calloc.free(pathC);
      pkg_ffi.calloc.free(nameC);
    }
  }

  /// One token — token 0, which every vocabulary has — through a generator
  /// with the adapter active: the forward pass is where ORT-GenAI finds an
  /// adapter input the model does not have. The generator is as large as a
  /// session's (`max_length` = the context window, whose KV cache it
  /// allocates), because a smaller one can fail for reasons of its own
  /// (Gemma 3 refuses one below its 512-token sliding window); it lives only
  /// for the check. Every failure is thrown as ORT-GenAI reports it;
  /// [SessionAdapters] refuses the adapter only for a mismatch with the
  /// model.
  @override
  void check(String name, String path) {
    final engine = _engine;
    final oga = engine._bindings;
    final generator = engine._createGenerator(
      oga,
      engine._loadedModel,
      const {},
      null,
    );
    final nameC = name.toNativeUtf8();
    final token = pkg_ffi.calloc<ffi.Int32>()..value = 0;
    try {
      engine._check(
        oga.OgaSetActiveAdapter(
          generator,
          engine._loadedAdapters,
          nameC.cast(),
        ),
        'OgaSetActiveAdapter',
      );
      engine._check(
        oga.OgaGenerator_AppendTokens(generator, token, 1),
        'OgaGenerator_AppendTokens',
      );
    } finally {
      pkg_ffi.calloc.free(nameC);
      pkg_ffi.calloc.free(token);
      oga.OgaDestroyGenerator(generator);
    }
  }

  @override
  void unload(String name) {
    final engine = _engine;
    final nameC = name.toNativeUtf8();
    try {
      engine._check(
        engine._bindings.OgaUnloadAdapter(engine._loadedAdapters, nameC.cast()),
        'OgaUnloadAdapter',
      );
    } finally {
      pkg_ffi.calloc.free(nameC);
    }
  }
}

/// [GeneratorOps] over one ORT-GenAI generator.
final class _FfiGeneratorOps implements GeneratorOps {
  _FfiGeneratorOps(this._oga, this._generator);

  final OrtGenAiBindings _oga;
  final ffi.Pointer<OgaGenerator> _generator;

  void _check(ffi.Pointer<OgaResult> result, String step) {
    if (result == ffi.nullptr) return;
    try {
      final errPtr = _oga.OgaResultGetError(result);
      final message = errPtr == ffi.nullptr
          ? '<no message>'
          : errPtr.cast<pkg_ffi.Utf8>().toDartString();
      throw StateError('ORT-GenAI $step failed: $message');
    } finally {
      _oga.OgaDestroyResult(result);
    }
  }

  @override
  int get length => _oga.OgaGenerator_GetSequenceCount(_generator, 0);

  @override
  int tokenAt(int index) =>
      _oga.OgaGenerator_GetSequenceData(_generator, 0)[index];

  @override
  void rewindTo(int length) => _check(
    _oga.OgaGenerator_RewindTo(_generator, length),
    'OgaGenerator_RewindTo',
  );

  @override
  void append(List<int> tokens) {
    final buffer = pkg_ffi.calloc<ffi.Int32>(tokens.length);
    try {
      for (var k = 0; k < tokens.length; k++) {
        buffer[k] = tokens[k];
      }
      _check(
        _oga.OgaGenerator_AppendTokens(_generator, buffer, tokens.length),
        'OgaGenerator_AppendTokens',
      );
    } finally {
      pkg_ffi.calloc.free(buffer);
    }
  }
}
