import 'dart:async';
import 'package:flutter_edge_ai/engine.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:mutex/mutex.dart';

import 'package:flutter_edge_ai_mediapipe/pigeon.g.dart';

import '../reported_engine_turn.dart';
import 'native_turn_log.dart';

/// Shared MediaPipe pigeon client. Library-level (non-private) so the engine
/// (`mediapipe_engine.dart`) and both session classes use the SAME channel
/// instance — its own `flutter_edge_ai`-domain pigeon channel, distinct from
/// core's removed `PlatformService`.
final platformService = PlatformService();

@visibleForTesting
const eventChannel = EventChannel('flutter_gemma_stream');

/// A generation error as the turn sees it. A refused input arrives as the
/// `CONTEXT_LIMIT` code, and the native side has already put the session back
/// to what it held before the turn, so it is a [ContextLimitException]: core
/// takes the turn back and the next message works. Anything else stays what it
/// was.
Object _turnError(Object error) =>
    error is PlatformException && error.code == 'CONTEXT_LIMIT'
    ? ContextLimitException(
        error.message ?? 'The input did not fit the context window',
      )
    : error;

/// How long a cancelled turn waits for native to end the generation it
/// stopped, before the next turn may start anyway: core's bound on a close.
/// MediaPipe does not interrupt a prefill that is running, so a stop during a
/// long prompt's prefill ends only when the prefill does.
@visibleForTesting
Duration nativeStopWait = const Duration(seconds: 60);

/// [d] in seconds as a person reads it: `60`, `0.3`, `1.25`.
String _seconds(Duration d) {
  final ms = d.inMilliseconds;
  if (ms % 1000 == 0) return '${ms ~/ 1000}';
  return (ms / 1000).toString();
}

void _warn(String message) {
  // Release builds too: a generation left running blocks the next turn.
  // ignore: avoid_print
  print('[flutter_edge_ai_mediapipe] WARNING: $message');
}

/// Asks native to stop the generation a cancelled subscription left running
/// and waits until it has ended ([ended]), so the next turn never meets it.
/// Neither platform stops on a cancelled event subscription.
Future<void> _stopNative(
  Future<void> Function() stop,
  Future<void> ended,
) async {
  try {
    await stop();
  } catch (e) {
    _warn('could not stop the generation of a cancelled turn: $e');
  }
  await ended.timeout(
    nativeStopWait,
    onTimeout: () {
      final next = defaultTargetPlatform == TargetPlatform.android
          // Android's gate holds the next generation until the engine is idle.
          ? 'and its generation still waits for the engine'
          // iOS waits for a closed session's generation only.
          : 'and is refused while it runs, or waits if its session is closed';
      _warn(
        'the generation of a cancelled turn did not end within '
        '${_seconds(nativeStopWait)} s; the next turn starts $next',
      );
    },
  );
}

/// A refused turn whose native session could not be rebuilt: the context the
/// refusal promised to keep is gone and the session is unusable, so the turn
/// ends as [TurnEnd.closed] instead of a context limit.
final class _SessionLostError extends StateError {
  _SessionLostError(Object cause)
    : super(
        'The native session could not be rebuilt after a refused turn '
        '($cause); this session cannot be used again.',
      );
}

/// [error] as the turn reports it once the take-back has run: a context
/// limit whose rebuild failed ([rebuildFailure]) is a [_SessionLostError].
Object _afterTakeBack(Object error, Object? rebuildFailure) =>
    error is ContextLimitException && rebuildFailure != null
    ? _SessionLostError(rebuildFailure)
    : error;

/// Refuses a video before the session changes: MediaPipe takes images and
/// audio only.
void _refuseVideo(Message message) {
  if (message.videoFrames.isNotEmpty) {
    throw UnsupportedError('MediaPipe does not support video input');
  }
}

base class MobileInferenceModelSession extends InferenceModelSession {
  final ModelType modelType;
  final ModelFileType fileType;
  final VoidCallback onClose;
  final bool supportImage;
  final bool supportAudio; // Enabling audio support (Gemma 3n E4B)

  /// [stopGeneration] was called during the current turn.
  bool _stopAsked = false;

  /// What the native session holds, so a turn can be taken back (rule A).
  final NativeTurnLog _log = NativeTurnLog();

  /// Builds the native session again, as the model first built it. Null in
  /// a session made for a test without one: a take-back then only forgets.
  final Future<void> Function()? recreateNative;

  Completer<void>? _responseCompleter;
  StreamController<String>? _asyncResponseController;
  StreamSubscription? _eventSubscription;

  /// Ends a cancelled turn's wait for native; see [closeSession].
  void Function()? _endNativeWait;

  final String? systemInstruction;
  bool _systemInstructionSent = false;

  bool get _isNativeSystemInstruction =>
      fileType == ModelFileType.litertlm &&
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  MobileInferenceModelSession({
    required this.onClose,
    required this.modelType,
    this.fileType = ModelFileType.task,
    this.supportImage = false,
    this.supportAudio = false,
    this.systemInstruction,
    this.recreateNative,
  });

  void _assertNotClosed() {
    if (isClosing) {
      throw StateError(
        'Model is closed. Create a new instance to use it again',
      );
    }
    _assertRebuilt();
  }

  void _assertRebuilt() {
    if (_rebuildFailure case final failure?) {
      throw StateError(
        'This session could not be rebuilt after a turn was taken back '
        '($failure); create a new session.',
      );
    }
  }

  Future<void> _awaitLastResponse() async {
    if (_responseCompleter case Completer<void> completer) {
      await completer.future;
    }
  }

  @override
  Future<int> sizeInTokens(String text) => platformService.sizeInTokens(text);

  @override
  Future<void> addQueryChunk(Message message) async {
    _assertRebuilt();
    _refuseVideo(message);
    var messageToSend = message;
    if (message.isUser &&
        !_systemInstructionSent &&
        systemInstruction != null &&
        systemInstruction!.isNotEmpty &&
        !_isNativeSystemInstruction) {
      _systemInstructionSent = true;
      _log.stagedSystemInstruction();
      messageToSend = message.copyWith(
        text: '[System: ${systemInstruction!}]\n\n${message.text}',
      );
    }
    edgeAiLog(
      '[MobileSession.addQueryChunk] modelType=$modelType, fileType=$fileType, msgType=${message.type}',
      level: EdgeAiLogLevel.verbose,
    );
    final finalPrompt = messageToSend.transformToChatPrompt(
      type: modelType,
      fileType: fileType,
    );
    edgeAiLog(
      '[MobileSession.addQueryChunk] finalPrompt length=${finalPrompt.length}',
      level: EdgeAiLogLevel.verbose,
    );
    if (message.hasImage && supportImage) {
      final images = message.images.isNotEmpty
          ? message.images
          : (message.imageBytes != null
                ? [message.imageBytes!]
                : const <Uint8List>[]);
      for (final image in images) {
        await _addImage(image);
      }
    }
    if (message.hasAudio && message.audioBytes != null && supportAudio) {
      await _addAudio(message.audioBytes!);
    }
    await platformService.addQueryChunk(finalPrompt);
    _log.stage(NativeText(finalPrompt));
  }

  /// The model's reply as a prompt chunk, for a replay.
  String _replyChunk(String text) => Message(
    text: text,
  ).transformToChatPrompt(type: modelType, fileType: fileType);

  /// Records how a turn ended in [_log]: kept with what the model wrote, or
  /// taken back when it failed or was stopped before any text. A take-back
  /// builds the native session again and replays what it held before the
  /// turn: MediaPipe cannot drop queued input.
  ///
  /// [nativeRestored] is a turn the context window refused: the native side
  /// put the session back to what it held before the turn by itself (the
  /// clone it takes before each turn), so the log entry is taken back and
  /// nothing is replayed, unless that clone predates a replay
  /// ([_replayPending]) or the turn staged nothing. Replaying is the lossy
  /// path here: a `.task` session has no way to tell the model's reply from
  /// the user's text.
  Future<void> _endTurn(
    String text, {
    required bool failed,
    bool nativeRestored = false,
  }) async {
    if (isClosing) return;
    final takeBack = failed && !_stopAsked || _stopAsked && text.isEmpty;
    if (!takeBack) {
      _replayPending = false;
      _log.kept(text.isEmpty ? null : _replyChunk(text));
      return;
    }
    final before = _log.takeBack();
    // The restored session holds what the snapshot held, so a system
    // instruction the refused turn carried has to go out again.
    if (before?.systemInstruction ?? false) _systemInstructionSent = false;
    // A turn that staged nothing generated on the session the turn before it
    // left, whose snapshot predates that turn: a restore or a dead session
    // loses it. A stop leaves that session as it was.
    if (before == null && !nativeRestored && _stopAsked) return;
    if (before != null && nativeRestored && !_replayPending) return;
    final replay = _log.inputs;
    final recreate = recreateNative;
    if (recreate == null) return;
    _rebuildFailure = await rebuildNativeSession(
      before: replay,
      recreate: recreate,
      closeRebuilt: platformService.closeSession,
      isClosed: () => isClosing,
      send: (input) => switch (input) {
        NativeText(:final prompt) => platformService.addQueryChunk(prompt),
        NativeImage(:final bytes) => platformService.addImage(bytes),
        NativeAudio(:final bytes) => platformService.addAudio(bytes),
      },
    );
    _replayPending = _rebuildFailure == null && replay.isNotEmpty;
  }

  /// The native session holds a replay no turn has run over yet. What a
  /// refused turn goes back to is then from before the replay (Android's
  /// snapshot; iOS keeps the replay with the turn's own inputs), without the
  /// history: the history is replayed again.
  bool _replayPending = false;

  /// Why the native session could not be rebuilt after a take-back; the
  /// session refuses every call from then on.
  Object? _rebuildFailure;

  Future<void> _addImage(Uint8List imageBytes) async {
    _assertNotClosed();
    if (!supportImage) {
      throw ArgumentError('This model does not support images');
    }
    await platformService.addImage(imageBytes);
    _log.stage(NativeImage(imageBytes));
  }

  Future<void> _addAudio(Uint8List audioBytes) async {
    _assertNotClosed();
    if (!supportAudio) {
      throw ArgumentError('This model does not support audio');
    }
    await platformService.addAudio(audioBytes);
    _log.stage(NativeAudio(audioBytes));
  }

  @override
  Future<String> getResponse({Message? message}) async {
    _assertNotClosed();
    _stopAsked = false;
    await _awaitLastResponse();
    final completer = _responseCompleter = Completer<void>();
    try {
      if (message != null) {
        await addQueryChunk(message);
      }
      final String reply;
      try {
        reply = await platformService.generateResponse();
      } catch (e, st) {
        final error = _turnError(e);
        await _endTurn(
          '',
          failed: true,
          nativeRestored: error is ContextLimitException,
        );
        final thrown = _afterTakeBack(error, _rebuildFailure);
        if (identical(thrown, e)) rethrow;
        Error.throwWithStackTrace(thrown, st);
      }
      await _endTurn(reply, failed: false);
      return reply;
    } finally {
      completer.complete();
    }
  }

  @override
  Stream<String> getResponseAsync({Message? message}) async* {
    _assertNotClosed();
    // A stop while it waits for the previous turn still counts.
    _stopAsked = false;
    await _awaitLastResponse();
    final completer = _responseCompleter = Completer<void>();
    try {
      final controller = _asyncResponseController = StreamController<String>();
      // Native has ended the generation: its end, its error or a failed start.
      final nativeEnded = Completer<void>();
      void nativeEnd() {
        if (!nativeEnded.isCompleted) nativeEnded.complete();
      }

      // A close cancels the event subscription, so native's end never
      // arrives: the close ends a cancel's wait instead.
      _endNativeWait = nativeEnd;

      // Store subscription for proper cleanup
      _eventSubscription = eventChannel.receiveBroadcastStream().listen(
        (event) {
          // Check if controller is still open before adding events
          if (!controller.isClosed) {
            if (event is Map && event.containsKey('sessionId')) {
              // Tagged event belongs to a concurrent openSession() session —
              // ignore it on the legacy singleton listener (it's demuxed by
              // MultiSessionMobileInferenceModelSession).
            } else if (event is Map &&
                event.containsKey('code') &&
                event['code'] == "ERROR") {
              controller.addError(
                Exception(event['message'] ?? 'Unknown async error occurred'),
              );
              // A failed generation is over: no end follows it.
              controller.close();
              nativeEnd();
            } else if (event is Map && event.containsKey('partialResult')) {
              final partial = event['partialResult'] as String;
              controller.add(partial);
            } else {
              controller.addError(Exception('Unknown event type: $event'));
            }
          }
        },
        onError: (error, st) {
          nativeEnd();
          if (!controller.isClosed) {
            controller.addError(_turnError(error), st);
            // A failed or cancelled generation is over: neither Android's
            // error path nor an older iOS plugin sends an end after it.
            controller.close();
          }
        },
        onDone: () {
          nativeEnd();
          if (!controller.isClosed) {
            controller.close();
          }
        },
      );

      if (message != null) {
        await addQueryChunk(message);
      }
      // A start the native side refuses (a previous generation still
      // running, no session) fails this turn; unheard, the turn would wait
      // forever for events that never come.
      unawaited(
        platformService.generateResponseAsync().then<void>(
          (_) {},
          onError: (Object e, StackTrace st) {
            nativeEnd();
            if (controller.isClosed) return;
            controller.addError(e, st);
            controller.close();
          },
        ),
      );

      final text = StringBuffer();
      var ended = false;
      try {
        await for (final chunk in controller.stream) {
          text.write(chunk);
          yield chunk;
        }
      } catch (e, st) {
        ended = true;
        final error = _turnError(e);
        await _endTurn(
          text.toString(),
          failed: true,
          nativeRestored: error is ContextLimitException,
        );
        final thrown = _afterTakeBack(error, _rebuildFailure);
        if (identical(thrown, e)) rethrow;
        Error.throwWithStackTrace(thrown, st);
      } finally {
        // Cancelled by the consumer, which this async* stream sees only at the
        // next chunk: native is still generating and is stopped first.
        // A close, which stops native itself, or native's own end closes the
        // controller; open, it is the consumer's cancel.
        if (!ended && !controller.isClosed) {
          _stopAsked = true;
          await _stopNative(platformService.stopGeneration, nativeEnded.future);
        }
        // Run to its end, or cancelled: a turn with text is kept either way.
        if (!ended) await _endTurn(text.toString(), failed: false);
      }
    } finally {
      completer.complete();
      _asyncResponseController = null;
    }
  }

  /// How the turn ended, for core's chat: a stop is [TurnEnd.stopped] (the
  /// cancel's own error, iOS's among them, is not the turn's), a close the
  /// consumer did not ask for [TurnEnd.closed], so the chat keeps the
  /// partial reply (decision H). MediaPipe has no output cap here.
  @override
  EngineTurn startTurn() {
    _stopAsked = false;
    return reportedEngineTurn(
      getResponseAsync(),
      stopped: () => _stopAsked,
      closed: () => isClosing,
      isCloseError: (e) => e is _SessionLostError,
      isContextLimit: (e) => e is ContextLimitException,
      completed: () => TurnEnd.endOfSequence,
    );
  }

  @override
  Future<void> stopGeneration() async {
    _stopAsked = true;
    try {
      await platformService.stopGeneration();
    } catch (e) {
      if (e.toString().contains('stop_not_supported')) {
        throw PlatformException(
          code: 'stop_not_supported',
          message: 'Stop generation is not supported on this platform',
        );
      }
      rethrow;
    }
  }

  @override
  SessionMetrics getSessionMetrics() {
    // MediaPipe doesn't expose detailed token metrics via the current platform channel.
    // To get metrics on mobile, you would need to:
    // 1. Add a new platform method to fetch metrics from native side
    // 2. Or track tokens manually using sizeInTokens() before/after generation
    //
    // For now, return empty metrics. Users can estimate using:
    //   final inputTokens = await session.sizeInTokens(prompt);
    //   final outputTokens = await session.sizeInTokens(responseText);
    return SessionMetrics();
  }

  @override
  @protected
  Future<void> closeSession() async {
    // Core calls this once, so a second close never runs native
    // `closeSession()` again. With the singleton-session lifecycle (a fresh
    // createSession supersedes the prior wrapper), a superseded wrapper and
    // the live one can both be closed by a caller; a second native close
    // would tear down the *current* native session (closeSession is
    // argument-less and closes whatever session is active). See the
    // createSession comment and issue #308.

    // A cancel waiting for native's end gets none once the subscription goes.
    _endNativeWait?.call();
    _endNativeWait = null;

    // Cancel event subscription first to stop receiving events
    await _eventSubscription?.cancel();
    _eventSubscription = null;

    // Try to stop generation if possible (ignore errors on unsupported platforms)
    try {
      await platformService.stopGeneration();
    } on PlatformException catch (e) {
      // Ignore "not supported" errors, but rethrow others
      if (e.code != 'stop_not_supported') {
        if (kDebugMode) {
          edgeAiLog('Warning: Failed to stop generation: ${e.message}');
        }
      }
    } catch (e) {
      // Ignore other errors during cleanup
      if (kDebugMode) {
        edgeAiLog('Warning: Unexpected error during stop generation: $e');
      }
    }

    // Close controller after stopping subscription
    _asyncResponseController?.close();

    onClose();
    await platformService.closeSession();
  }
}

/// A concurrent MediaPipe `.task` session opened via
/// [MobileInferenceModel.openSession]. Independent of the legacy singleton
/// [MobileInferenceModelSession]: it routes every call through the
/// session-scoped `*ForSession` pigeon methods keyed by [sessionId], so N of
/// these can be live at once (MediaPipe holds N real `LlmInferenceSession`).
///
/// Generation is serialized across all sessions by the model's shared
/// [_generationMutex] — concurrent contexts, serialized inference, identical
/// to the `.litertlm` FFI path. Because only one session generates at a time,
/// the single `flutter_gemma_stream` EventChannel is unambiguous; this session
/// demuxes by filtering events whose `sessionId` matches its own.
base class MultiSessionMobileInferenceModelSession
    extends InferenceModelSession {
  final int sessionId;
  final ModelType modelType;
  final ModelFileType fileType;
  final bool supportImage;
  final bool supportAudio;
  final String? systemInstruction;
  final Mutex generationMutex;
  final VoidCallback onClose;

  bool _systemInstructionSent = false;

  /// [stopGeneration] was called during the current turn.
  bool _stopAsked = false;

  /// Ends the turn that is running, if any; [closeSession] calls it.
  void Function()? _endRunningTurn;

  /// The platform call that started the last turn's generation.
  Future<void>? _runningStart;

  /// The running turn's cancel has sent native its stop, after the start.
  /// Reset by each turn when it starts.
  bool _turnStopSent = false;

  /// What the native session holds, so a turn can be taken back (rule A).
  final NativeTurnLog _log = NativeTurnLog();

  /// Builds this native session again (same id), as the model first built
  /// it. Null in a session made for a test without one: a take-back then
  /// only forgets.
  final Future<void> Function()? recreateNative;

  MultiSessionMobileInferenceModelSession({
    required this.sessionId,
    required this.modelType,
    required this.fileType,
    required this.supportImage,
    required this.supportAudio,
    required this.generationMutex,
    required this.onClose,
    this.systemInstruction,
    this.recreateNative,
  });

  void _assertNotClosed() {
    if (isClosing) {
      throw StateError('Session is closed');
    }
    if (_rebuildFailure case final failure?) {
      throw StateError(
        'This session could not be rebuilt after a turn was taken back '
        '($failure); open a new session.',
      );
    }
  }

  @override
  Future<int> sizeInTokens(String text) =>
      platformService.sizeInTokensForSession(sessionId, text);

  @override
  Future<void> addQueryChunk(Message message) async {
    _assertNotClosed();
    _refuseVideo(message);
    var messageToSend = message;
    if (message.isUser &&
        !_systemInstructionSent &&
        systemInstruction != null &&
        systemInstruction!.isNotEmpty) {
      _systemInstructionSent = true;
      _log.stagedSystemInstruction();
      messageToSend = message.copyWith(
        text: '[System: ${systemInstruction!}]\n\n${message.text}',
      );
    }
    final finalPrompt = messageToSend.transformToChatPrompt(
      type: modelType,
      fileType: fileType,
    );
    if (message.hasImage && supportImage) {
      final images = message.images.isNotEmpty
          ? message.images
          : (message.imageBytes != null
                ? [message.imageBytes!]
                : const <Uint8List>[]);
      for (final image in images) {
        await platformService.addImageToSession(sessionId, image);
        _log.stage(NativeImage(image));
      }
    }
    if (message.hasAudio && message.audioBytes != null && supportAudio) {
      await platformService.addAudioToSession(sessionId, message.audioBytes!);
      _log.stage(NativeAudio(message.audioBytes!));
    }
    await platformService.addQueryChunkToSession(sessionId, finalPrompt);
    _log.stage(NativeText(finalPrompt));
  }

  /// See [MobileInferenceModelSession._endTurn]. [generated] is false for a
  /// turn that failed before its generation was asked for (an input the
  /// platform refused): with nothing staged, the native session is as the
  /// last turn left it.
  Future<void> _endTurn(
    String text, {
    required bool failed,
    bool nativeRestored = false,
    bool generated = true,
  }) async {
    if (isClosing) return;
    final takeBack = failed && !_stopAsked || _stopAsked && text.isEmpty;
    if (!takeBack) {
      _replayPending = false;
      _log.kept(
        text.isEmpty
            ? null
            : Message(
                text: text,
              ).transformToChatPrompt(type: modelType, fileType: fileType),
      );
      return;
    }
    final before = _log.takeBack();
    // The restored session holds what the snapshot held, so a system
    // instruction the refused turn carried has to go out again.
    if (before?.systemInstruction ?? false) _systemInstructionSent = false;
    // A turn that staged nothing generated on the session the turn before it
    // left, whose snapshot predates that turn: a restore or a dead session
    // loses it. A stop leaves that session as it was.
    if (before == null && (!generated || !nativeRestored && _stopAsked)) {
      return;
    }
    if (before != null && nativeRestored && !_replayPending) return;
    final replay = _log.inputs;
    final recreate = recreateNative;
    if (recreate == null) return;
    _rebuildFailure = await rebuildNativeSession(
      before: replay,
      recreate: recreate,
      closeRebuilt: () => platformService.closeSessionId(sessionId),
      isClosed: () => isClosing,
      send: (input) => switch (input) {
        NativeText(:final prompt) => platformService.addQueryChunkToSession(
          sessionId,
          prompt,
        ),
        NativeImage(:final bytes) => platformService.addImageToSession(
          sessionId,
          bytes,
        ),
        NativeAudio(:final bytes) => platformService.addAudioToSession(
          sessionId,
          bytes,
        ),
      },
    );
    _replayPending = _rebuildFailure == null && replay.isNotEmpty;
  }

  /// See [MobileInferenceModelSession._replayPending].
  bool _replayPending = false;

  /// See [MobileInferenceModelSession._rebuildFailure].
  Object? _rebuildFailure;

  @override
  Future<String> getResponse({Message? message}) async {
    _assertNotClosed();
    _stopAsked = false;
    if (message != null) await addQueryChunk(message);
    // Serialize generation across sessions (mobile can't afford parallel
    // generations; also keeps the shared event channel unambiguous).
    return generationMutex.protect(() async {
      // This turn's own: a stop sent by an earlier turn's cancel stops
      // nothing here, and a blocking call's start cannot be told from its end,
      // so a close does not wait for it.
      _turnStopSent = false;
      _runningStart = null;
      final String reply;
      try {
        reply = await platformService.generateResponseForSession(sessionId);
      } catch (e, st) {
        final error = _turnError(e);
        await _endTurn(
          '',
          failed: true,
          nativeRestored: error is ContextLimitException,
        );
        final thrown = _afterTakeBack(error, _rebuildFailure);
        if (identical(thrown, e)) rethrow;
        Error.throwWithStackTrace(thrown, st);
      }
      await _endTurn(reply, failed: false);
      return reply;
    });
  }

  @override
  Stream<String> getResponseAsync({Message? message}) {
    _assertNotClosed();
    _stopAsked = false;
    _turnStopSent = false;

    // StreamController (not async*/yield*) so the mutex release is tied to the
    // controller lifecycle — it fires on done, error, AND consumer cancel /
    // abandon. With async*+yield* an abandoned stream would never run the
    // finally and would hold the generation mutex forever, deadlocking every
    // other session.
    final controller = StreamController<String>();
    StreamSubscription? subscription;
    var mutexHeld = false;
    var finished = false;
    final text = StringBuffer();
    // The generation was asked for, and native has ended it (its done, its
    // error or a failed start); a cancel in between stops it first.
    Future<void>? started;
    var cancelling = false;
    final nativeEnded = Completer<void>();
    void nativeEnd() {
      if (!nativeEnded.isCompleted) nativeEnded.complete();
    }

    /// Ends the turn once: records it in [_log] (kept, or taken back from the
    /// native session) before the generation lock goes, then delivers
    /// [error], if any, and the end.
    Future<void> endTurn({
      (Object, StackTrace)? error,
      bool cancelled = false,
      bool nativeRestored = false,
      bool generated = true,
    }) async {
      if (finished) return;
      finished = true;
      await subscription?.cancel();
      if (cancelled) _stopAsked = true;
      try {
        // Never throws: a failed rebuild is kept by the session, and the turn
        // keeps the engine's own error.
        await _endTurn(
          text.toString(),
          failed: error != null,
          nativeRestored: nativeRestored,
          generated: generated,
        );
      } finally {
        if (mutexHeld) {
          mutexHeld = false;
          generationMutex.release();
        }
        if (error != null && !controller.isClosed) {
          controller.addError(
            _afterTakeBack(error.$1, _rebuildFailure),
            error.$2,
          );
        }
        if (!controller.isClosed) await controller.close();
      }
    }

    // A close ends this turn: the native session it ran on is gone, and no
    // tagged done will come.
    _endRunningTurn = () {
      nativeEnd();
      unawaited(endTurn());
    };

    controller.onListen = () async {
      try {
        if (message != null) await addQueryChunk(message);
        await generationMutex.acquire();
        // Closed or cancelled while it waited: the turn has ended already and
        // would not release a lock taken after it.
        if (finished) {
          generationMutex.release();
          return;
        }
        mutexHeld = true;
        subscription = eventChannel.receiveBroadcastStream().listen(
          (event) {
            if (event is! Map) return;
            // Only consume events tagged for THIS session.
            if (event['sessionId'] != sessionId) return;
            if (finished) return;
            // Native emits generation errors as a TAGGED DATA event
            // {code: ERROR, sessionId, message} (not an EventChannel error,
            // which would be broadcast to every session and lose the id).
            // A refused input comes with its own code and a session the native
            // side has already restored; _endTurn decides whether that
            // restore kept the history or it has to be replayed.
            final code = event['code'];
            if (code == 'CONTEXT_LIMIT' ||
                code == 'ERROR' ||
                event['done'] == true) {
              nativeEnd();
            }
            if (cancelling) {
              text.write(event['partialResult'] as String? ?? '');
              return;
            }
            if (event['code'] == 'CONTEXT_LIMIT') {
              unawaited(
                endTurn(
                  error: (
                    _turnError(
                      PlatformException(
                        code: 'CONTEXT_LIMIT',
                        message: event['message'] as String?,
                      ),
                    ),
                    StackTrace.current,
                  ),
                  nativeRestored: true,
                ),
              );
              return;
            }
            if (event['code'] == 'ERROR') {
              unawaited(
                endTurn(
                  error: (
                    Exception(
                      event['message'] ?? 'Unknown async error occurred',
                    ),
                    StackTrace.current,
                  ),
                ),
              );
              return;
            }
            final partial = event['partialResult'] as String? ?? '';
            if (partial.isNotEmpty) {
              text.write(partial);
              controller.add(partial);
            }
            // Tagged completion (native sends done:true with our sessionId
            // rather than closing the whole channel via endOfStream).
            if (event['done'] == true) unawaited(endTurn());
          },
          onError: (Object error, StackTrace st) {
            nativeEnd();
            if (!cancelling) unawaited(endTurn(error: (error, st)));
          },
        );
        final asked = started = _runningStart = platformService
            .generateResponseAsyncForSession(sessionId);
        unawaited(
          asked.then<void>(
            (_) {},
            // A synchronous native failure (before any event) must surface
            // and release the mutex, not hang the controller.
            onError: (Object e, StackTrace st) {
              nativeEnd();
              if (!cancelling) unawaited(endTurn(error: (e, st)));
            },
          ),
        );
      } catch (e, st) {
        // Before the generation was asked for: an input the platform
        // refused, the lock or the listen.
        await endTurn(error: (e, st), generated: false);
      }
    };

    // Consumer cancelled / abandoned the stream: a stop. Native is stopped
    // and has ended before the mutex goes, so another session never meets it.
    controller.onCancel = () async {
      final asked = started;
      if (!finished && asked != null && !nativeEnded.isCompleted) {
        cancelling = true;
        _stopAsked = true;
        // A stop sent before native has taken the start stops nothing: Android
        // runs both calls at once, iOS runs the stop first. A refused start
        // has ended the generation itself.
        await asked.then<void>((_) {}, onError: (Object _) {});
        if (!nativeEnded.isCompleted) {
          _turnStopSent = true;
          await _stopNative(
            () => platformService.stopGenerationForSession(sessionId),
            nativeEnded.future,
          );
        }
      }
      await endTurn(cancelled: true);
    };

    return controller.stream;
  }

  /// How the turn ended, for core's chat: a stop is [TurnEnd.stopped] (the
  /// cancel's own error, iOS's among them, is not the turn's), a close the
  /// consumer did not ask for [TurnEnd.closed], so the chat keeps the
  /// partial reply (decision H). MediaPipe has no output cap here.
  @override
  EngineTurn startTurn() {
    _stopAsked = false;
    return reportedEngineTurn(
      getResponseAsync(),
      stopped: () => _stopAsked,
      closed: () => isClosing,
      isCloseError: (e) => e is _SessionLostError,
      isContextLimit: (e) => e is ContextLimitException,
      completed: () => TurnEnd.endOfSequence,
    );
  }

  @override
  Future<void> stopGeneration() async {
    _stopAsked = true;
    await platformService.stopGenerationForSession(sessionId);
  }

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  @protected
  Future<void> closeSession() async {
    // A stop sent before native has taken the start stops nothing (see the
    // turn's cancel), so a close during a start waits for it first.
    await _runningStart?.then<void>((_) {}, onError: (Object _) {});
    _endRunningTurn?.call();
    _endRunningTurn = null;
    // Closing the native session stops nothing (Android retires it from the
    // gate, iOS drops it): a running generation would run to its end and hold
    // the engine, so it is stopped first, unless the turn's cancel has just
    // stopped it. A session with none refuses the stop.
    if (!_turnStopSent) {
      try {
        await platformService.stopGenerationForSession(sessionId);
      } catch (e) {
        if (kDebugMode) edgeAiLog('A close could not stop the generation: $e');
      }
    }
    onClose();
    await platformService.closeSessionId(sessionId);
  }
}
