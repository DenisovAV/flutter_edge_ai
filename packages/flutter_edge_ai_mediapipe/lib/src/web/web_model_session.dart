// The MediaPipe-web session: the conversation, and the calls that run it.
// Platform-neutral: the JS call sits behind [WebLlmBackend], so VM tests drive
// the session with a fake.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/engine.dart';

import '../reported_engine_turn.dart';
import 'web_llm_lane.dart';
import 'web_prompt.dart';

export 'web_llm_lane.dart' show WebLlmCall;

/// What the session needs from `LlmInference`: a stateless call that takes
/// the whole prompt. Every session of the model shares one backend, which
/// runs their calls one at a time, in the order they were made.
abstract interface class WebLlmBackend {
  /// The number of tokens in [text].
  Future<int> sizeInTokens(String text);

  /// Runs [prompt] as [call] and returns the reply, or null when [call] was
  /// cancelled before it started.
  Future<String?> generate(List<PromptPart> prompt, WebLlmCall call);

  /// Runs [prompt] as [call] and streams the reply, in pieces that add up to
  /// it. A failure is an error on the stream.
  Stream<String> generateStream(List<PromptPart> prompt, WebLlmCall call);

  /// Asks [call] to stop: one still waiting never starts, one running is
  /// cancelled. The calls of other sessions go on.
  void cancel(WebLlmCall call);
}

/// One generation: what it has produced so far, and whether it is over.
class _Run {
  _Run(String owner) : call = WebLlmCall(owner: owner);

  final StringBuffer text = StringBuffer();

  /// This generation in the backend, which a stop cancels.
  final WebLlmCall call;

  /// Whether the session is through with it: completed, failed, stopped or
  /// closed. What the backend sends after that is not recorded.
  bool get done => _done.isCompleted;

  /// Marks it [done]; it stays done.
  void markDone() {
    if (!_done.isCompleted) _done.complete();
  }

  final Completer<void> _done = Completer<void>();

  /// Completes when it is marked done: a call stopped while it waits stops
  /// waiting.
  Future<void> get whenDone => _done.future;

  /// Whether it began: the conversation's turn is open and the backend has the
  /// call. A run stopped before that never reached either.
  bool started = false;

  /// Completes when the backend call has ended, whatever way: after a stop
  /// that is later than the stop. A stopped call whose backend call has not
  /// ended by the time a later call gives up waiting is ended then too, so
  /// nothing waits for it again.
  final Completer<void> ended = Completer<void>();
  void end() {
    if (!ended.isCompleted) ended.complete();
  }
}

base class WebModelSession extends InferenceModelSession {
  WebModelSession({
    required WebLlmBackend backend,
    required VoidCallback onClose,
    required ModelType modelType,
    ModelFileType fileType = ModelFileType.task,
    bool supportImage = false,
    bool supportAudio = false,
    String? systemInstruction,
    WebChatTemplate? template,
    int? maxImages,
    Duration previousCallWait = const Duration(seconds: 30),
    WebModelSession Function(WebModelSession source)? onClone,
  }) : this._(
         backend: backend,
         onClose: onClose,
         modelType: modelType,
         fileType: fileType,
         supportImage: supportImage,
         supportAudio: supportAudio,
         systemInstruction: systemInstruction,
         template: template,
         maxImages: maxImages,
         preformatted: _formatsByHand(modelType, fileType),
         previousCallWait: previousCallWait,
         onClone: onClone,
       );

  WebModelSession._({
    required this._backend,
    required this.onClose,
    required this.modelType,
    required this.fileType,
    required this.supportImage,
    required this.supportAudio,
    required this.systemInstruction,
    required WebChatTemplate? template,
    required int? maxImages,
    required bool preformatted,
    required this.previousCallWait,
    required this.onClone,
  }) : _preformatted = preformatted,
       _conversation = WebConversation(
         // A message core wrote the markers into carries them already, so the
         // file's template must not add them a second time.
         template: preformatted ? null : template,
         maxImages: maxImages,
         preformatted: preformatted,
       );

  /// Whether core writes the turn markers into the messages itself: a `.bin`
  /// file, and FunctionGemma, whose `.task` has none (`transformToChatPrompt`).
  static bool _formatsByHand(ModelType modelType, ModelFileType fileType) =>
      fileType == ModelFileType.binary ||
      (fileType == ModelFileType.task && modelType == ModelType.functionGemma);

  final bool _preformatted;

  /// Whether the turns are written with the file's template and the model is
  /// Gemma 4, whose chat template trims what the user said and strips the
  /// thinking from a reply, as core does for a `.bin` (`transformToChatPrompt`).
  bool get _gemma4Template => !_preformatted && modelType == ModelType.gemma4;

  String _cleanUser(String text) => _gemma4Template ? text.trim() : text;

  /// The template's `strip_thinking` macro, then a trim.
  String _cleanReply(String reply) {
    if (!_gemma4Template) return reply;
    final result = StringBuffer();
    for (final part in reply.split('<channel|>')) {
      final open = part.indexOf('<|channel>');
      result.write(open >= 0 ? part.substring(0, open) : part);
    }
    return result.toString().trim();
  }

  /// A reply of the model as the history holds it: the raw text when the
  /// conversation writes the markers, and closed by core's own marker when the
  /// messages are written by hand.
  String _inHistory(String reply) => _preformatted
      ? Message(
          text: reply,
          isUser: false,
        ).transformToChatPrompt(type: modelType, fileType: fileType)
      : _cleanReply(reply);

  final WebLlmBackend _backend;
  final WebConversation _conversation;
  final ModelType modelType;
  final ModelFileType fileType;
  final VoidCallback onClose;

  /// How the owning model opens another session with this one's options; null
  /// without a model.
  final WebModelSession Function(WebModelSession source)? onClone;
  final bool supportImage; // Enabling image support
  final bool supportAudio; // Enabling audio support (Gemma 3n E4B)
  StreamController<String>? _controller;

  /// The calls of this session that have not ended, oldest first: one in the
  /// backend at most, and those waiting for it. A stop or a close ends every
  /// one of them.
  final List<_Run> _runs = [];

  /// How long a call waits for the ones before it to end. Past it, a call
  /// that was stopped is not waited for again: its backend call may never
  /// settle, and every later turn would wait as long.
  final Duration previousCallWait;

  /// Names this session in the backend's warnings.
  final String _name = 'session ${++_sessionCount}';
  static int _sessionCount = 0;

  _Run _register() {
    final run = _Run(_name);
    _runs.add(run);
    return run;
  }

  void _end(_Run run) {
    run.end();
    _runs.remove(run);
  }

  final String? systemInstruction;
  bool _systemInstructionSent = false;

  /// A session whose close has started must not touch the backend, which
  /// the next session of the model shares.
  void _requireOpen() {
    if (isClosing) throw StateError('This session is closed.');
  }

  @override
  Future<int> sizeInTokens(String text) => _backend.sizeInTokens(text);

  /// Refuses a user message with an image without [supportImage] or audio
  /// without [supportAudio] ([ArgumentError]). A reply of the model that the
  /// chat replays is taken as text. A video is refused ([UnsupportedError]):
  /// MediaPipe takes images and audio only.
  @override
  void validateMessage(Message message) {
    if (message.videoFrames.isNotEmpty) {
      throw UnsupportedError('MediaPipe does not support video input');
    }
    if (!message.isUser) return;
    if (message.hasImage && !supportImage) {
      throw ArgumentError('This model does not support images');
    }
    if (message.hasAudio && message.audioBytes != null && !supportAudio) {
      throw ArgumentError('This model does not support audio');
    }
  }

  @override
  Future<void> addQueryChunk(Message message) async {
    _requireOpen();
    validateMessage(message);
    if (kDebugMode) {
      edgeAiLog(
        'WebModelSession.addQueryChunk() - isUser: ${message.isUser}, '
        'hasImage: ${message.hasImage}, hasAudio: ${message.hasAudio}',
      );
    }

    var messageToSend = message;
    final addsSystemInstruction =
        message.isUser &&
        !_systemInstructionSent &&
        systemInstruction != null &&
        systemInstruction!.isNotEmpty;
    if (addsSystemInstruction) {
      messageToSend = message.copyWith(
        text: '[System: ${systemInstruction!}]\n\n${message.text}',
      );
    }

    final text = messageToSend.transformToChatPrompt(
      type: modelType,
      fileType: fileType,
    );

    if (!message.isUser) {
      // A reply of the model that the chat replays into a new session. What
      // this session generates itself is recorded when it is generated.
      if (message.type != MessageType.thinking && text.isNotEmpty) {
        _conversation.addModel(_cleanReply(text));
      }
      return;
    }

    final parts = <PromptPart>[];
    // Image parts first, then audio, then text last.
    if (message.hasImage) {
      final images = message.images.isNotEmpty
          ? message.images
          : (message.imageBytes != null
                ? [message.imageBytes!]
                : const <Uint8List>[]);
      for (final imageBytes in images) {
        parts.add(ImagePromptPart.fromBytes(imageBytes));
      }
    }
    if (message.hasAudio && message.audioBytes != null) {
      parts.add(AudioPromptPart(message.audioBytes!));
    }
    // Text last, so a multimodal turn keeps its image/audio context first.
    parts.add(TextPromptPart(_cleanUser(text)));
    _conversation.addUser(parts);
    // Only now: a message the conversation refused must not use up the
    // instruction.
    if (addsSystemInstruction) {
      _systemInstructionSent = true;
      _systemInstructionPending = true;
    }
  }

  /// The pending user turn carries the system instruction.
  bool _systemInstructionPending = false;

  /// Takes back the user turn the model has not answered: the turn failed,
  /// or was stopped before any text (rule A, as the chat does). The next
  /// message carries the system instruction again when this one did.
  void _takeBackPending() {
    if (_conversation.dropPendingUserTurn() && _systemInstructionPending) {
      _systemInstructionSent = false;
    }
    _systemInstructionPending = false;
  }

  /// MediaPipe refuses a call while the one before it is still ending, which
  /// after a stop is a moment later than the stop itself.
  ///
  /// It ends early when [run], the call that waits, is stopped or closed:
  /// it will not start, so it has nothing to wait for. Past
  /// [previousCallWait], a stopped call that has not ended is let go of (see
  /// [_Run.ended]). When some earlier call ended or was let go of during the
  /// wait, the wait starts afresh for those still running, as for any call
  /// queued behind one that runs; when none did, the caller finds them
  /// running. A call that was not stopped is never let go of, so a stop still
  /// finds it.
  Future<void> _previousEnded(List<_Run> before, _Run run) async {
    var earlier = before;
    while (true) {
      final pending = [
        for (final call in earlier)
          if (!call.ended.isCompleted) call.ended.future,
      ];
      if (pending.isEmpty || run.done) return;
      var timedOut = false;
      await Future.any([
        Future.wait(pending),
        run.whenDone,
      ]).timeout(previousCallWait, onTimeout: () => timedOut = true);
      if (!timedOut) return;
      edgeAiLog(
        '[WebModelSession] the previous call did not end in '
        '${previousCallWait.inMilliseconds} ms',
      );
      final stillPending = [
        for (final call in earlier)
          if (!call.ended.isCompleted) call,
      ];
      // Ending a stopped one also releases every other call that waits for it.
      stillPending.where((call) => call.done).toList().forEach(_end);
      final running = [
        for (final call in stillPending)
          if (!call.done) call,
      ];
      // Waited the whole time for calls that are still running: the caller
      // finds them so. Otherwise a call ended or was let go of meanwhile, here
      // or by another waiter's timeout, and the rest get a fresh wait.
      if (running.isEmpty || running.length == pending.length) return;
      earlier = running;
    }
  }

  /// Ends [run] with the reply the model wrote.
  void _complete(_Run run, String reply) {
    if (run.done) return;
    run.markDone();
    _conversation.completeGeneration(_inHistory(reply));
    _systemInstructionPending = false;
  }

  /// Ends [run] without a reply: the user's turn is taken back, as the chat
  /// takes a failed turn back.
  void _fail(_Run run) {
    if (run.done) return;
    run.markDone();
    _conversation.failGeneration();
    _takeBackPending();
  }

  @override
  Future<String> getResponse() async {
    _requireOpen();
    // Registered before it waits, so a stop that comes while it waits for the
    // previous call finds it and ends it before it starts.
    final before = [..._runs];
    final run = _register();
    final List<PromptPart> prompt;
    try {
      await _previousEnded(before, run);
      // Closed while it waited: it must not start a call on the shared
      // backend.
      _requireOpen();
      // Stopped while it waited: it ends with nothing generated, as a stopped
      // stream does, and the user's turn is taken back.
      if (run.done) {
        _end(run);
        _takeBackPending();
        return '';
      }
      prompt = _conversation.beginGeneration();
      run.started = true;
    } catch (_) {
      run.markDone();
      _end(run);
      rethrow;
    }
    try {
      final response = await _backend.generate(prompt, run.call);
      if (response == null) {
        // Cancelled before it ran, while it waited for another session's
        // call: a close is an error, as for a call closed while it waits for
        // this session's own; a stop ends with nothing generated.
        _requireOpen();
        return '';
      }
      _complete(run, response);
      return response;
    } catch (e, stackTrace) {
      if (kDebugMode) {
        edgeAiLog('getResponse: $e\n$stackTrace');
      }
      _fail(run);
      rethrow;
    } finally {
      _end(run);
    }
  }

  @override
  Stream<String> getResponseAsync() {
    _requireOpen();
    // Close previous controller to prevent leak if called again before completion
    _controller?.close();
    // Registered before it waits, as in [getResponse].
    final before = [..._runs];
    final run = _register();
    late final StreamController<String> controller;
    controller = _controller = StreamController<String>(
      // A subscription the consumer cancels is a stop of this call (a
      // [TurnEnd.stopped]): the partial reply stays in the history and the
      // backend lets the next call run. When the session closed the
      // controller itself (a stop, a close, a newer call), it is not one.
      onCancel: () {
        if (controller.isClosed) return;
        if (_stopRun(run, record: true)) _cancelBackend([run]);
        if (identical(_controller, controller)) _controller = null;
      },
    );
    unawaited(_stream(controller, before, run));
    return controller.stream;
  }

  Future<void> _stream(
    StreamController<String> controller,
    List<_Run> before,
    _Run run,
  ) async {
    final List<PromptPart> prompt;
    try {
      await _previousEnded(before, run);
      // Stopped, closed or replaced by a newer call while it waited: each
      // closes this controller (a stop or close marks the run done as well);
      // a cancelled subscription marks the run done.
      if (controller.isClosed || run.done) {
        // Stopped, closed or cancelled (the run is done): the user's turn is
        // taken back. Replaced by a newer call: that call answers it.
        final stopped = run.done;
        run.markDone();
        _end(run);
        if (stopped) _takeBackPending();
        if (!controller.isClosed) unawaited(controller.close());
        return;
      }
      prompt = _conversation.beginGeneration();
      run.started = true;
    } catch (e, stackTrace) {
      run.markDone();
      _end(run);
      if (!controller.isClosed) {
        controller
          ..addError(e, stackTrace)
          ..close();
      }
      return;
    }
    _backend
        .generateStream(prompt, run.call)
        .listen(
          (piece) {
            if (run.done) return;
            run.text.write(piece);
            // The consumer may have started a newer call, which closed this
            // controller; the reply still ends up in the history.
            if (!controller.isClosed) controller.add(piece);
          },
          onError: (Object e, StackTrace st) {
            _end(run);
            if (run.done) return;
            _fail(run);
            if (controller.isClosed) return;
            controller
              ..addError(e, st)
              ..close();
          },
          onDone: () {
            _end(run);
            if (run.done) return;
            _complete(run, run.text.toString());
            controller.close();
          },
        );
  }

  /// Ends every call of this session that has not ended: the one in the
  /// backend and those waiting for it. Returns the ones that had started, so
  /// the backend has something of this session's to cancel.
  ///
  /// With [record], the call that had started leaves what it streamed until
  /// now in the conversation, as in a native session's cache; a call that
  /// produced nothing the session can see has its user turn taken back (rule
  /// A). Whatever a stopped call returns later is not recorded.
  List<_Run> _stopRuns({required bool record}) => [
    for (final run in [..._runs])
      if (_stopRun(run, record: record)) run,
  ];

  /// Ends [run] as [_stopRuns] does; returns whether it had started.
  bool _stopRun(_Run run, {required bool record}) {
    if (run.done) return false;
    run.markDone();
    if (!run.started) return false;
    if (record) {
      final generated = run.text.toString();
      _conversation.stopGeneration(
        generated.isEmpty ? generated : _inHistory(generated),
      );
      if (generated.isEmpty) {
        _takeBackPending();
      } else {
        _systemInstructionPending = false;
      }
    }
    return true;
  }

  void _cancelBackend(List<_Run> runs) {
    for (final run in runs) {
      try {
        _backend.cancel(run.call);
      } catch (e) {
        // Release builds too: a generation the cancel missed keeps running.
        // ignore: avoid_print
        print('[flutter_edge_ai_mediapipe] WARNING: a cancel failed: $e');
      }
    }
  }

  /// [stopGeneration] was called during the current turn.
  bool _stopAsked = false;

  /// How the turn ended, for core's chat: a stop (or a cancelled
  /// subscription) is [TurnEnd.stopped], a close the consumer did not ask for
  /// [TurnEnd.closed], so the chat keeps the partial reply (decision H).
  /// Every other end is reported as [TurnEnd.endOfSequence], a placeholder:
  /// MediaPipe cannot say whether the context filled, so this engine keeps
  /// no structured output support (design section 3).
  @override
  EngineTurn startTurn() {
    _stopAsked = false;
    return reportedEngineTurn(
      getResponseAsync(),
      stopped: () => _stopAsked,
      closed: () => isClosing,
      completed: () => TurnEnd.endOfSequence,
    );
  }

  /// A session with this one's options and a copy of its conversation, a
  /// message not sent yet included: MediaPipe keeps nothing between calls, so
  /// the conversation is the whole context.
  @override
  Future<InferenceModelSession> cloneSession() async {
    final clone = onClone;
    if (clone == null) return super.cloneSession();
    // A call stopped before it started takes its user turn back as it ends.
    await Future.wait([
      for (final run in _runs)
        if (run.done && !run.started) run.ended.future,
    ]);
    _requireOpen();
    final copy = clone(this);
    copy._conversation.copyTurnsOf(_conversation);
    copy._systemInstructionSent = _systemInstructionSent;
    copy._systemInstructionPending = _systemInstructionPending;
    return copy;
  }

  @override
  Future<void> stopGeneration() async {
    _stopAsked = true;
    // The backend is shared with the other sessions of the model, so only
    // this session's calls are cancelled: a stop here must not end another
    // session's generation.
    _cancelBackend(_stopRuns(record: true));
    _controller?.close();
    _controller = null;
  }

  @override
  SessionMetrics getSessionMetrics() {
    // Web MediaPipe implementation doesn't expose detailed token metrics.
    // Users can estimate using sizeInTokens() before/after generation.
    return SessionMetrics();
  }

  /// The number of images the conversation holds.
  @visibleForTesting
  int get imageCount => _conversation.imageCount;

  /// The calls of this session that have not ended.
  @visibleForTesting
  int get pendingCalls => _runs.length;

  @override
  @protected
  Future<void> closeSession() async {
    // The loaded model belongs to the model, not to a session: closing a
    // session ends its conversation, and the next session reuses the model.
    _cancelBackend(_stopRuns(record: false));
    _conversation.clear();
    _controller?.close();
    _controller = null;
    onClose();
  }
}
