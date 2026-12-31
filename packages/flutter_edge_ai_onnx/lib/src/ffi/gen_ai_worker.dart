// Worker side of the ORT-GenAI isolate (`gen_ai_client.dart` is the main
// side, `gen_ai_protocol.dart` the messages between them). [serveGenAiWorker]
// is the loop; [GenAiWorkerEngine] is what it drives — the `dart:ffi` engine
// in production, a scripted fake in tests, so the tests exercise this loop
// itself. src-only, not barrel-exported.
//
// Close never kills the worker. The client used to wait five seconds for an
// ack and then `Isolate.kill` — but a prompt's prefill is one synchronous FFI
// call that can run longer than that on a CPU, and a kill that lands when it
// returns stops the isolate before it frees anything: the model, tokenizer
// and generator stayed resident for the life of the process. Now the worker
// queues requests itself and serves one at a time; a close fails what has not
// started, lets the call in flight finish (a generation stops at its next
// token), frees every handle and leaves through `Isolate.exit` on its own.
import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:typed_data';

import '../runtime/runtime_log.dart';
import '../runtime/runtime_types.dart';
import 'gen_ai_adapters.dart';
import 'gen_ai_client.dart' show GenAiGenerationStats, GenAiTurn;
import 'gen_ai_protocol.dart';
import 'load_probe_steps.dart' show ProbeWindowTooSmall;

/// What [serveGenAiWorker] drives. Every native handle lives inside it, on the
/// worker isolate. Construction must not allocate anything native — that is
/// [load]'s job, so a failure there can be cleaned up.
abstract interface class GenAiWorkerEngine {
  /// Opens the libraries and loads model + tokenizer, and the multimodal
  /// processor when the model takes images or audio. When it throws, the
  /// worker calls [close] before it reports the error, so whatever it
  /// allocated is freed.
  Future<void> load();

  /// The loaded model's device type as the runtime names it (`CPU`,
  /// `WebGPU`, …); null when it cannot say. Read once, after [load].
  String? get deviceType;

  /// Runs the loaded model on a probe prompt (a prefill and one decode
  /// step, `runLoadProbeSteps`) and frees everything that run allocated: a
  /// model a GPU execution provider creates but cannot run (on WebGPU, an
  /// operator the device lacks, e.g. GatherBlockQuantized without
  /// shader-f16) fails here, at load, instead of on every turn. Called by
  /// the worker after a [load] whose [deviceType] is not `CPU`; a throw fails
  /// the load as a [load] throw does.
  Future<void> probe();

  /// Renders and encodes the probe prompt (`loadProbeMessage`) and frees
  /// it, running no model: cheap, so every load does it. A throw means no
  /// turn could run on any device (no chat template, a context window that
  /// holds no turn), and the load is refused, never retried on another
  /// backend.
  Future<void> checkPrompt();

  /// Whether the model's `genai_config.json` declares an execution provider
  /// other than the CPU (a GPU or NPU export): such a model is probed on the
  /// CPU too, where a kernel it needs may be missing.
  bool get declaresAccelerator;

  /// Runs one turn, passing each decoded piece to [emit]. Between tokens it
  /// must yield with a zero-duration timer (`await Future<void>(() {})`) and
  /// return as soon as [stopRequested] reports true: that yield is how a
  /// `StopSignal`, `ResetSessionRequest` or `Close` sent mid-turn reaches the
  /// worker.
  ///
  /// [guidance] is the session's JSON schema, set on a generator the turn
  /// creates; null = unguided. [adapter] is the name of the session's LoRA
  /// adapter ([adapterOps]), active on a generator the turn creates; null =
  /// none. [seedHistory], on a first turn, is the conversation the new
  /// generator starts from (after the system message), each message with its
  /// media. [images] and [audios] are the turn's own; a turn with any starts
  /// a new generator from the whole conversation, every earlier medium
  /// included. A prompt that does not fit the context window throws
  /// [GenAiContextFullException]; media ORT-GenAI cannot read,
  /// [GenAiMediaRefusedException].
  Future<GenAiTurnResult> generate(
    GenAiTurn turn, {
    String? guidance,
    String? adapter,
    List<Map<String, Object>>? seedHistory,
    List<Uint8List> images = const [],
    List<Uint8List> audios = const [],
    required void Function(String piece) emit,
    required bool Function() stopRequested,
  });

  /// Settles [sessionId]'s last turn before anything else is served: keeps
  /// it in the generator and the session's history ([AfterTurn.keep]), or
  /// restores the generator to its length before the turn
  /// ([AfterTurn.rewind]; where a rewind fails, the generator is dropped and
  /// the session's next turn rebuilds it from the session's history text,
  /// said once). Called after every turn, including one that threw; a turn
  /// that never reached its prefill has nothing to undo. Returns false when
  /// a rewind fell back to the rebuild.
  bool endTurn({int? sessionId, required AfterTurn how});

  /// Token count for [text] via the tokenizer's own encoder (no template).
  int countTokens(String text);

  /// Tokens [sessionId]'s generator holds: 0 before the session's first
  /// prompt, null when the generator was dropped and the next turn rebuilds
  /// it from the conversation's text.
  int? contextTokens({int? sessionId});

  /// The images [sessionId]'s history holds (`SessionTurns.imagesHeld`): the
  /// session's count of images in its context, read right after a turn is
  /// settled and reported with its reply. A turn a pending close ends is not
  /// settled, and the count then means nothing.
  int imagesHeld({int? sessionId});

  /// The model's LoRA adapter calls. The loop decides, through
  /// [SessionAdapters], which session has which adapter and when one is
  /// loaded, checked and unloaded; it is created once, after [load].
  AdapterOps get adapterOps;

  /// Destroys [sessionId]'s live generator (null = the legacy session), so its
  /// next turn starts a fresh one. A session with no generator is a no-op.
  void resetGenerator({int? sessionId});

  /// Frees every native handle. Called exactly once, also after a failed
  /// [load], so it must cope with a partial one.
  void close();
}

/// What happens to a session's generator after a turn ([afterTurn]).
enum AfterTurn {
  /// The turn stays in the generator and the history.
  keep,

  /// The generator goes back to its length before the turn, so the session
  /// keeps its history without the turn.
  rewind,

  /// A stopped turn: its exchange — the prompt and the reply as far as it
  /// got, the tokens the user saw — stays in the generator, closed with the
  /// model's end-of-turn token, as if the reply had ended there. Core's chat
  /// keeps the partial reply in its history, so the model's context must
  /// hold it too (LiteRT-LM keeps a stopped exchange the same way, §16). A
  /// stop before any text is taken back by core's chat, so it keeps nothing.
  /// The grammar of a guided session is reset, so the next turn is guided
  /// from its start.
  keepStopped,

  /// A turn cut by the model's limits — a guided turn at its cap, a window
  /// filled during decode: kept closed as [keepStopped] keeps a stop, but
  /// also when it streamed no text, since core's chat keeps that turn's
  /// message too.
  keepCut,
}

/// The rule for what a turn that ended [end] (null: it failed) leaves
/// behind — rule (A): a turn that streamed text stays in the model's context
/// exactly as core keeps it in the chat:
/// - an end of sequence is kept;
/// - a stop, a guided turn at `maxOutputTokens` and a window filled during
///   decode keep their exchange, closed as a finished turn
///   ([AfterTurn.keepStopped], [AfterTurn.keepCut]); a guided session's
///   grammar starts again;
/// - an unguided turn at its cap is kept and continued, as before;
/// - a [refused] prompt (it did not fit: nothing reached the generator, and
///   core's chat takes the turn back), a failure and a close are rewound:
///   the session keeps its earlier turns, without this one.
AfterTurn afterTurn(
  RuntimeTurnEnd? end, {
  required bool guided,
  bool refused = false,
}) => refused
    ? AfterTurn.rewind
    : switch (end) {
        RuntimeTurnEnd.endOfSequence => AfterTurn.keep,
        RuntimeTurnEnd.outputLimit =>
          guided ? AfterTurn.keepCut : AfterTurn.keep,
        RuntimeTurnEnd.stopped => AfterTurn.keepStopped,
        RuntimeTurnEnd.contextLimit => AfterTurn.keepCut,
        RuntimeTurnEnd.closed || null => AfterTurn.rewind,
      };

/// What [GenAiWorkerEngine.generate] returns: the turn's counters and how it
/// ended — [RuntimeTurnEnd.endOfSequence], [RuntimeTurnEnd.outputLimit],
/// [RuntimeTurnEnd.contextLimit], or [RuntimeTurnEnd.stopped] when it returned because
/// `stopRequested` reported true. The loop turns a stop that a close caused
/// into [RuntimeTurnEnd.closed].
final class GenAiTurnResult {
  const GenAiTurnResult(this.stats, this.end);
  final GenAiGenerationStats stats;
  final RuntimeTurnEnd end;
}

/// Thrown by [GenAiWorkerEngine.generate] when the prompt does not fit what is
/// left of the context window; the turn's error then reports
/// [RuntimeTurnEnd.contextLimit].
final class GenAiContextFullException implements Exception {
  const GenAiContextFullException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Thrown by [GenAiWorkerEngine.generate] when ORT-GenAI cannot read a
/// turn's images or audio, or its multimodal processor refuses them: the
/// client gives the turn an [ArgumentError] on `message`, as a sniffed
/// format it does not decode is.
final class GenAiMediaRefusedException implements Exception {
  const GenAiMediaRefusedException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// The error a queued request gets when a [Close] arrived before it started.
/// Says "shut down", like every other request the client refuses once
/// `shutdown()` has begun.
const closedBeforeRunMessage =
    'GenAiFfiClient shut down before this request ran';

/// Loads [engine], then serves the client's requests until [Close].
///
/// - The port listener only files messages; it never starts work. A
///   [StopSignal] only raises the stop flag the running generation polls.
/// - Requests run one at a time, in arrival order, each after a zero-duration
///   timer: a call may block this isolate in synchronous FFI, so a [Close]
///   sent meanwhile is still in the message queue when it returns, and the
///   timer — posted behind it — lets the listener file the close before
///   anything else starts.
/// - [Close] fails every queued request that has not started, stops the
///   generation in flight at its next token, frees the engine (a failure is
///   reported in the ack, not thrown) and leaves with [CloseAck] through
///   `Isolate.exit`, so the client never has to kill the isolate.
/// - A failed [GenAiWorkerEngine.load] sends its error first, so the caller
///   fails at once, then closes the engine and leaves through `Isolate.exit`
///   with [LoadCleanup].
/// - Serving a request never throws; a failure is the request's reply. Should
///   the loop itself throw, the engine is closed anyway, [LoopFailed] says
///   so, and the error ends the isolate.
Future<void> serveGenAiWorker(WorkerInit init, GenAiWorkerEngine engine) async {
  runtimeLogLevel = init.logLevel;

  try {
    await engine.load();
    // A model on a GPU is run once before it is reported loaded, so one its
    // driver or shaders cannot run fails the load (and the engine's backend
    // fallback takes it), as a LiteRT-LM engine compiles its GPU programs at
    // create. A CPU load is not probed: the probe catches nothing there and
    // would cost every load seconds, the CPU fallback after a failed GPU
    // attempt included.
    try {
      await engine.checkPrompt();
    } catch (e) {
      throw _NoTurnFits('$e', windowTooSmall: e is ProbeWindowTooSmall);
    }
    // A CPU export on the CPU is not probed; a GPU export on the CPU is, as
    // the CPU may lack a kernel the export uses.
    if (engine.deviceType != 'CPU' || engine.declaresAccelerator) {
      await engine.probe();
    }
  } catch (e, st) {
    runtimeLog('[GenAiFfiClient/worker] load failed: $e\n$st');
    // The error goes FIRST, so a native close that never returns cannot hold
    // the caller too.
    init.replyTo.send(switch (e) {
      _NoTurnFits() => LoadRefused(
        'ONNX GenAI model cannot run a turn: ${e.message}',
        windowTooSmall: e.windowTooSmall,
      ),
      _ => 'ONNX GenAI worker failed to load: $e',
    });
    // Then what the load allocated is freed, in this same isolate — never by
    // killing it, which would skip the close. The client is still listening
    // and reports a close that fails.
    Isolate.exit(init.replyTo, LoadCleanup(_closeEngine(engine)));
  }

  final commandPort = ReceivePort();
  final queued = Queue<QueuedRequest>();
  var closeRequested = false;
  // Sessions (null = the legacy one) whose running or queued turn has had a
  // stop filed. A stop names its session, so one session's stop never cuts
  // off the turn of another.
  final stopped = <int?>{};
  // Turns stopped by request id: a cancelled subscription names its own turn,
  // so a stop that arrives after that turn ended stops nothing.
  final stoppedRequests = <int>{};
  var hasRunning = false;
  int? runningSession;
  int? runningRequest;
  Completer<void>? wake;

  bool isLive(int? sessionId) =>
      (hasRunning && runningSession == sessionId) ||
      queued.any((r) => r is GenerateRequest && r.turn.sessionId == sessionId);

  bool isLiveRequest(int requestId) =>
      runningRequest == requestId ||
      queued.any((r) => r is GenerateRequest && r.id == requestId);

  commandPort.listen((msg) {
    switch (msg) {
      case GenerateRequest():
        // A turn starts un-stopped, and any StopSignal for its session filed
        // from here on — even before the turn has started — stops it. A
        // session stop (`stopGeneration`) names a session, not a turn, so the
        // worker cannot tell a late one for the session's previous turn from
        // one meant for this one: one filed before this request is dropped,
        // one filed after it applies. A cancelled subscription's stop names
        // its request instead (StopSignal.request), so it never reaches a
        // later turn. The client sends a turn only after the previous one
        // finished, so this never un-stops a running generation.
        stopped.remove(msg.turn.sessionId);
        queued.add(msg);
      case CountTokensRequest():
        queued.add(msg);
      case ContextTokensRequest():
        queued.add(msg);
      case AcquireAdapterRequest():
        queued.add(msg);
      case ResetSessionRequest():
        // Unwind the session's generation in flight, if any — bounded to one
        // more token — so the reset runs right after it, not after a full
        // decode. Another session's turn is left alone.
        if (isLive(msg.sessionId)) stopped.add(msg.sessionId);
        queued.add(msg);
      case StopSignal(:final requestId?):
        if (isLiveRequest(requestId)) stoppedRequests.add(requestId);
      case StopSignal(:final sessionId):
        if (isLive(sessionId)) stopped.add(sessionId);
      case Close():
        closeRequested = true;
        commandPort.close();
        // Only what has not started. The request in flight, if any, was taken
        // off the queue when it started, and it finishes on its own terms.
        while (queued.isNotEmpty) {
          _failUnstarted(queued.removeFirst(), init.replyTo);
        }
    }
    final waiting = wake;
    wake = null;
    waiting?.complete();
  });

  // Which session has which LoRA adapter: bound by an AcquireAdapterRequest,
  // given to every generator the session creates, released by its reset.
  final adapters = SessionAdapters(engine.adapterOps, modelDir: init.modelDir);

  // A device type that cannot be read is null, as when the runtime cannot
  // say: the model is loaded and the caller reports it.
  String? deviceType;
  try {
    deviceType = engine.deviceType;
  } on Object catch (e) {
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: ONNX the loaded model\'s device type could '
      'not be read: InferenceModel.activeBackend is null, and a load that '
      'asked for a backend without fallback is refused: $e',
    );
  }
  init.replyTo.send(Ready(commandPort.sendPort, deviceType: deviceType));

  try {
    while (!closeRequested) {
      if (queued.isEmpty) {
        final idle = wake = Completer<void>();
        await idle.future;
        continue;
      }
      // Yield to the event loop before every request — see this function's
      // doc. Awaiting an already-completed future would drain only
      // microtasks, never the message queue a Close waits in.
      await Future<void>.delayed(Duration.zero);
      if (closeRequested || queued.isEmpty) continue;
      final request = queued.removeFirst();
      final sessionId = request is GenerateRequest
          ? request.turn.sessionId
          : null;
      final requestId = request is GenerateRequest ? request.id : null;
      if (request is GenerateRequest) {
        hasRunning = true;
        runningSession = sessionId;
        runningRequest = requestId;
      }
      try {
        await _serve(
          request,
          engine,
          adapters,
          init.replyTo,
          () =>
              closeRequested ||
              stopped.contains(sessionId) ||
              stoppedRequests.contains(requestId),
          () => closeRequested,
        );
      } finally {
        if (request is GenerateRequest) {
          hasRunning = false;
          runningRequest = null;
          stopped.remove(sessionId);
          stoppedRequests.remove(requestId);
        }
      }
    }
  } catch (_) {
    // Serving a request never throws, so this is a bug in the loop itself.
    // The native handles are freed anyway, and the client told so; the error
    // then ends the isolate and reaches the client through onError and
    // onExit.
    init.replyTo.send(LoopFailed(_closeEngine(engine)));
    rethrow;
  }
  // Ack and exit in one step: nothing of this worker runs after the ack, so
  // the client never has to kill it.
  Isolate.exit(init.replyTo, CloseAck(_closeEngine(engine)));
}

/// Runs one request and replies. Never throws, so one failure cannot stop the
/// loop that serves the rest.
Future<void> _serve(
  QueuedRequest request,
  GenAiWorkerEngine engine,
  SessionAdapters adapters,
  SendPort replyTo,
  bool Function() stopRequested,
  bool Function() closeRequested,
) async {
  switch (request) {
    case GenerateRequest(
      :final id,
      :final turn,
      :final guidance,
      :final seedHistory,
      :final images,
      :final audios,
    ):
      // The turn is settled (kept, kept closed, or rewound) before its reply is
      // sent and before the next request is served, so no later turn — of
      // this session or another — ever meets a generator the turn left
      // half done, however the consumer reads the reply.
      void settle(RuntimeTurnEnd? end, {bool refused = false}) {
        // A close frees every generator anyway.
        if (closeRequested()) return;
        try {
          engine.endTurn(
            sessionId: turn.sessionId,
            how: afterTurn(end, guided: guidance != null, refused: refused),
          );
        } catch (e, st) {
          // endTurn handles its own failures; this is a bug in it.
          // ignore: avoid_print
          print(
            '[flutter_edge_ai_onnx] WARNING: settling an ONNX GenAI turn '
            'failed: $e\n$st',
          );
        }
      }

      // Read right after the settle, with no await before the reply is
      // sent, so no stop or other request lands in between.
      int held() => engine.imagesHeld(sessionId: turn.sessionId);

      final GenAiTurnResult result;
      try {
        result = await engine.generate(
          turn,
          guidance: guidance,
          adapter: adapters.nameFor(turn.sessionId),
          seedHistory: seedHistory,
          images: images,
          audios: audios,
          emit: (piece) => replyTo.send(Chunk(id, piece)),
          stopRequested: stopRequested,
        );
      } on GenAiContextFullException catch (e) {
        settle(RuntimeTurnEnd.contextLimit, refused: true);
        replyTo.send(
          GenerateError(
            id,
            '$e',
            end: RuntimeTurnEnd.contextLimit,
            imagesHeld: held(),
          ),
        );
        return;
      } on GenAiMediaRefusedException catch (e) {
        settle(null, refused: true);
        replyTo.send(
          GenerateError(id, e.message, badMedia: true, imagesHeld: held()),
        );
        return;
      } catch (e, st) {
        runtimeLog('[GenAiFfiClient/worker] generate failed: $e\n$st');
        settle(null);
        replyTo.send(GenerateError(id, '$e', imagesHeld: held()));
        return;
      }
      // Outside the try: the turn is settled once, whatever the count read
      // after it does.
      final GenAiTurnResult(:stats, :end) = result;
      settle(end);
      final heldNow = held();
      replyTo.send(
        GenerateDone(
          id,
          end == RuntimeTurnEnd.stopped && closeRequested()
              ? RuntimeTurnEnd.closed
              : end,
          stats.promptTokens,
          stats.generatedTokens,
          stats.decodeMs,
          imagesHeld: heldNow,
        ),
      );
    case CountTokensRequest(:final id, :final text):
      try {
        replyTo.send(CountTokensReply(id, engine.countTokens(text), null));
      } catch (e) {
        replyTo.send(CountTokensReply(id, null, '$e'));
      }
    case ContextTokensRequest(:final id, :final sessionId):
      try {
        final count = engine.contextTokens(sessionId: sessionId);
        replyTo.send(CountTokensReply(id, count, null));
      } catch (e) {
        replyTo.send(CountTokensReply(id, null, '$e'));
      }
    case AcquireAdapterRequest(:final id, :final sessionId, :final path):
      try {
        adapters.acquire(sessionId, path);
        replyTo.send(AcquireAdapterReply(id));
      } on GenAiAdapterRefusedException catch (e) {
        replyTo.send(AcquireAdapterReply(id, error: e.message, refused: true));
      } catch (e, st) {
        runtimeLog(
          '[GenAiFfiClient/worker] loading an adapter failed: $e\n$st',
        );
        replyTo.send(AcquireAdapterReply(id, error: '$e'));
      }
    case ResetSessionRequest(:final sessionId):
      // Each failure is carried in the ack, not swallowed, and the client
      // says so where release builds see: a failed reset may let the next
      // turn continue the old conversation; a failed unload leaves the
      // adapter resident until the model closes.
      String? resetError;
      String? adapterError;
      try {
        engine.resetGenerator(sessionId: sessionId);
      } catch (e, st) {
        runtimeLog(
          '[GenAiFfiClient/worker] resetting the generator failed: $e\n$st',
        );
        resetError = '$e\n$st';
      }
      try {
        // After the generator is gone: ORT-GenAI refuses to unload an adapter
        // a live generator still uses. Unbound even when the reset failed,
        // so no later generator of this session id gets the adapter.
        adapters.release(sessionId);
      } catch (e, st) {
        adapterError = '$e\n$st';
      }
      replyTo.send(ResetSessionAck(resetError, adapterError));
  }
}

/// Answers a request a [Close] overtook. A reset needs no work: the close
/// destroys the generator anyway.
void _failUnstarted(QueuedRequest request, SendPort replyTo) {
  switch (request) {
    case GenerateRequest(:final id):
      replyTo.send(GenerateError(id, closedBeforeRunMessage));
    case CountTokensRequest(:final id) || ContextTokensRequest(:final id):
      replyTo.send(CountTokensReply(id, null, closedBeforeRunMessage));
    case AcquireAdapterRequest(:final id):
      replyTo.send(AcquireAdapterReply(id, error: closedBeforeRunMessage));
    case ResetSessionRequest():
      replyTo.send(const ResetSessionAck());
  }
}

/// Closes [engine], reporting a failure as text — error and stack, since the
/// stack is all the client will ever see of it — instead of throwing, so the
/// caller still sends its last message. Null means it closed cleanly.
String? _closeEngine(GenAiWorkerEngine engine) {
  try {
    engine.close();
    return null;
  } catch (e, st) {
    runtimeLog('[GenAiFfiClient/worker] close failed: $e\n$st');
    return '$e\n$st';
  }
}

/// [GenAiWorkerEngine.checkPrompt] failed: no backend can fix it.
final class _NoTurnFits implements Exception {
  _NoTurnFits(this.message, {required this.windowTooSmall});
  final String message;
  final bool windowTooSmall;
}
