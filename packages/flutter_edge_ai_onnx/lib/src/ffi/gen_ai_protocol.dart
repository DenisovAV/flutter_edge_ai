// Isolate message protocol for the ORT-GenAI worker (`gen_ai_client.dart`).
// Every class here must be plain-data (no closures, no FFI pointers) to
// survive `SendPort.send`.
//
// Deliberately its own file, src-only (NOT barrel-exported from
// `flutter_edge_ai_onnx.dart`) — hardened plan Task 2a. Pulling the protocol
// out from under `gen_ai_client.dart`'s leading underscores lets
// `test/gen_ai_client_lifecycle_test.dart` spawn a FAKE worker (a real
// isolate, real ports, zero FFI/dlopen) that runs the real worker loop
// (`serveGenAiWorker`, `gen_ai_worker.dart`) over a scripted engine —
// exercising the REAL `GenAiFfiClient` dispatch/mutex/`_closed`-recheck
// machinery and the real queue/close rules, which a `FakeGenAiClient`-based
// session test cannot reach. It still cannot prove the FFI engine's native
// handle teardown is use-after-free-safe (see
// `onnx_generation_host_smoke_test.dart` for that).
import 'dart:isolate';
import 'dart:typed_data';

import '../runtime/runtime_log.dart' show RuntimeLogLevel;
import '../runtime/runtime_types.dart';
import 'gen_ai_client.dart' show GenAiTurn;

/// Initial message sent to the worker isolate at spawn time.
class WorkerInit {
  WorkerInit({
    required this.replyTo,
    required this.modelDir,
    required this.contextWindow,
    required this.providers,
    required this.libsDir,
    required this.logLevel,
    this.image = false,
    this.audio = false,
  });

  final SendPort replyTo;
  final String modelDir;
  final int contextWindow;

  /// The model's execution providers: null keeps its `genai_config.json`'s,
  /// empty clears them (CPU), else exactly these, in order.
  final List<String>? providers;
  final String? libsDir;
  final RuntimeLogLevel logLevel;

  /// Whether the model is loaded to take images ([image]) or audio
  /// ([audio]): either creates its multimodal processor at load, and has
  /// the load probe run that encoder.
  final bool image;
  final bool audio;
}

/// Worker → main: the model loaded, but no turn could run on it on any
/// device (the probe prompt could not be rendered: no chat template, or a
/// context window that holds no turn). The client fails the load with an
/// [UnsupportedError] — an [ArgumentError] for the window — which the
/// engine's backend fallback does not retry.
class LoadRefused {
  LoadRefused(this.message, {this.windowTooSmall = false});
  final String message;

  /// The caller's context window holds no turn: an [ArgumentError] on
  /// `contextWindow` (OnnxEngine's `maxTokens`) rather than an
  /// [UnsupportedError].
  final bool windowTooSmall;
}

/// Worker → main: load succeeded, here is the command port.
class Ready {
  Ready(this.commandPort, {this.deviceType});
  final SendPort commandPort;

  /// The loaded model's device type (`OgaModelGetDeviceType`), or null when
  /// the runtime could not say.
  final String? deviceType;
}

/// A main → worker request the worker queues and serves one at a time, in
/// arrival order (`gen_ai_worker.dart`). Sealed so serving it, and failing it
/// when a [Close] arrives before it started, are exhaustive switches.
sealed class QueuedRequest {
  const QueuedRequest();
}

/// Main → worker: start streaming a turn.
class GenerateRequest extends QueuedRequest {
  GenerateRequest(
    this.id,
    this.turn, {
    this.guidance,
    this.seedHistory,
    this.images = const [],
    this.audios = const [],
  });
  final int id;
  final GenAiTurn turn;

  /// The JSON schema every reply of the turn's session must match, set on
  /// the generator's params when its generator is created
  /// (`OgaGeneratorParamsSetGuidance`, `json_schema`). Null = unguided. A
  /// session sends the same value on every turn, so a generator it creates
  /// again is guided again.
  final String? guidance;

  /// On a first turn, the conversation (`role`/`content` messages after the
  /// system message, each with its media under `images`/`audios`) the new
  /// generator starts from — what a session rebuilt from its history would
  /// hold. Null = none.
  final List<Map<String, Object>>? seedHistory;

  /// The turn's images and audio clips, in order. A turn with any starts a
  /// new generator from the whole conversation, every earlier medium with
  /// it (`OgaGenerator_SetInputs`). Sent as they are: the port copies them
  /// once.
  final List<Uint8List> images;
  final List<Uint8List> audios;
}

/// Worker → main: one decoded text piece for [id].
class Chunk {
  Chunk(this.id, this.text);
  final int id;
  final String text;
}

/// Worker → main: [id]'s stream finished (normally or via [StopSignal]).
class GenerateDone {
  GenerateDone(
    this.id,
    this.end,
    this.promptTokens,
    this.generatedTokens,
    this.decodeMs, {
    required this.imagesHeld,
  });
  final int id;

  /// How the turn ended: [RuntimeTurnEnd.endOfSequence], [RuntimeTurnEnd.outputLimit] or
  /// [RuntimeTurnEnd.contextLimit] from the engine, [RuntimeTurnEnd.stopped] after a
  /// [StopSignal] or a [ResetSessionRequest], [RuntimeTurnEnd.closed] after a
  /// [Close].
  final RuntimeTurnEnd end;
  final int promptTokens;
  final int generatedTokens;
  final int decodeMs;

  /// The images the session's history holds once the turn is settled: what
  /// the next media turn or rebuild hands the processor besides its own.
  /// It means nothing for a turn a [Close] ended (not settled).
  final int imagesHeld;
}

/// Worker → main: [id]'s generation failed, or never ran because a [Close]
/// overtook it.
class GenerateError {
  GenerateError(
    this.id,
    this.error, {
    this.end,
    this.badMedia = false,
    this.imagesHeld,
  });
  final int id;
  final String error;

  /// As [GenerateDone.imagesHeld], after the failed turn is settled; null
  /// for a turn the worker never ran (a [Close] overtook it).
  final int? imagesHeld;

  /// The turn's images or audio could not be read (`GenAiMediaRefusedException`).
  final bool badMedia;

  /// [RuntimeTurnEnd.contextLimit] when the prompt did not fit the context window;
  /// null for any other failure.
  final RuntimeTurnEnd? end;
}

/// Main → worker: stop [sessionId]'s generation, if it is the one in flight
/// (or queued) — or, from [StopSignal.request], only the turn [requestId]. A
/// stop for one session never cuts off another's turn. NOT gated by the
/// client's `_mutex` — it must be able to interrupt a call holding it. A null
/// [sessionId] is the legacy session.
class StopSignal {
  const StopSignal([this.sessionId]) : requestId = null;

  /// Stops the turn [requestId] and nothing else: what a cancelled
  /// subscription sends. A consumer that paused its stream and cancels it
  /// after the turn ended — and the session's next turn started — must not
  /// stop that next turn, which a stop naming the session would.
  const StopSignal.request(int this.requestId) : sessionId = null;

  final int? sessionId;
  final int? requestId;
}

/// Main → worker: destroy [sessionId]'s live generator so its next turn starts
/// fresh (and, for an opened session, so its KV cache is released), and
/// release its LoRA adapter, if it has one. A null [sessionId] is the legacy
/// session.
class ResetSessionRequest extends QueuedRequest {
  const ResetSessionRequest([this.sessionId]);
  final int? sessionId;
}

/// Worker → main: [ResetSessionRequest] handled. [error] is set, with its
/// stack, when destroying the generator threw: the next turn may then
/// continue the old conversation, and the client says so.
class ResetSessionAck {
  const ResetSessionAck([this.error, this.adapterError]);
  final String? error;

  /// Set, with its stack, when unloading the session's LoRA adapter threw:
  /// the adapter stays loaded until a later unload succeeds or the model
  /// closes.
  final String? adapterError;
}

/// Main → worker: bind [sessionId] (null = the legacy session) to the LoRA
/// adapter at [path] for the session's lifetime — loaded and checked once per
/// path and model — so every generator the session creates has it active. A
/// [ResetSessionRequest] for the session releases it.
class AcquireAdapterRequest extends QueuedRequest {
  const AcquireAdapterRequest(this.id, this.sessionId, this.path);
  final int id;
  final int? sessionId;
  final String path;
}

/// Worker → main: reply to an [AcquireAdapterRequest]. [error] is null when
/// the session is bound; [refused] says the error is the adapter's — a file
/// ORT-GenAI cannot load, or a model that cannot run with it — and not a
/// failure of the engine.
class AcquireAdapterReply {
  const AcquireAdapterReply(this.id, {this.error, this.refused = false});
  final int id;
  final String? error;
  final bool refused;
}

/// Main → worker: tokenize [text] (no chat template) and report its length.
class CountTokensRequest extends QueuedRequest {
  CountTokensRequest(this.id, this.text);
  final int id;
  final String text;
}

/// Main → worker: how many tokens [sessionId]'s context holds (null = the
/// legacy session), answered with a [CountTokensReply].
class ContextTokensRequest extends QueuedRequest {
  ContextTokensRequest(this.id, this.sessionId);
  final int id;
  final int? sessionId;
}

/// Worker → main: reply to a [CountTokensRequest] or a
/// [ContextTokensRequest].
class CountTokensReply {
  CountTokensReply(this.id, this.count, this.error);
  final int id;

  /// Null with no [error]: the context's length is not known
  /// (`GenAiWorkerEngine.contextTokens`).
  final int? count;
  final String? error;
}

/// Main → worker: fail every queued request that has not started, let the
/// one in flight finish (a generation stops at its next token), free every
/// native handle, then leave with [CloseAck].
class Close {
  const Close();
}

/// Worker → main: the last message, sent through `Isolate.exit` once every
/// native handle has been freed — nothing of the worker runs after it.
/// [error] is set, with its stack, when freeing them threw: the native model
/// may then still be resident, and the main isolate says so.
class CloseAck {
  const CloseAck([this.error]);
  final String? error;
}

/// Worker → main: the last message of a worker whose load failed. The load
/// error itself went first, as a plain `String`, so the caller never waits
/// for this; it follows once the worker has freed what the load allocated.
/// [error] is set, with its stack, when that close threw.
class LoadCleanup {
  const LoadCleanup([this.error]);
  final String? error;
}

/// Worker → main: the serving loop itself threw — a bug, since serving a
/// request never throws — and the worker closed the engine anyway before the
/// error ends it. [error] is set, with its stack, when that close threw too.
class LoopFailed {
  const LoopFailed([this.error]);
  final String? error;
}

/// Signature every worker entry point (real or a test fake) must match —
/// the injection seam `GenAiFfiClient({workerEntry})` spawns. Both the real
/// entry and the test fake hand their engine to `serveGenAiWorker`
/// (`gen_ai_worker.dart`), so a fake exercises the real worker loop.
typedef GenAiWorkerEntry = Future<void> Function(WorkerInit init);
