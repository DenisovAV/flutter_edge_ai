import 'dart:async';
import 'dart:typed_data' show Uint8List;

import 'package:flutter_edge_ai/engine.dart'
    show
        EngineTurn,
        InferenceModelSession,
        JsonSchemaResponseFormat,
        Message,
        MessageExtension,
        ModelFileType,
        ModelType,
        SessionMetrics,
        TurnEnd,
        TurnMetrics;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_local_ai/flutter_local_ai.dart'
    show LocalAiSession, LocalAiContextOverflowEvent;
import 'package:meta/meta.dart' show experimental, internal, protected;

import 'structured_output.dart'
    show BuiltInPlatform, builtInWireSchema, currentBuiltInPlatform;

/// A generation session on an OS built-in model, adapting flutter_local_ai's
/// [LocalAiSession] to flutter_edge_ai's [InferenceModelSession].
///
/// Thin by design: buffering, streaming, cancellation, session demultiplexing
/// and token counting all live in flutter_local_ai. This class only translates
/// flutter_edge_ai's [Message] into the text and images the session takes.
base class BuiltInAiSession extends InferenceModelSession {
  BuiltInAiSession({
    required this._session,
    required this.modelType,
    required this.fileType,
    required this.supportImage,
    required this._onClose,
    this.maxNumImages,
  }) {
    // Subscribe before any generation, including through the escape hatch.
    _overflowSubscription = _session.contextOverflows.listen(
      (_) => _hasContextOverflowed = true,
      // After a stream error we cannot know whether the browser evicted context.
      onError: (Object _) => _hasContextOverflowed = true,
    );
  }

  late final StreamSubscription<LocalAiContextOverflowEvent>
  _overflowSubscription;
  bool _hasContextOverflowed = false;

  /// Whether the context start is unknown; only a new session resets it.
  @internal
  bool get hasContextOverflowed => _hasContextOverflowed;

  final LocalAiSession _session;
  final ModelType modelType;
  final ModelFileType fileType;
  final bool supportImage;
  final int? maxNumImages;
  final void Function() _onClose;

  /// The underlying flutter_local_ai session.
  ///
  /// This is the supported escape hatch for the capabilities flutter_edge_ai's
  /// [InferenceModelSession] has no slot for — native tool calling, and
  /// schema-constrained output (`getStructuredResponse`) where
  /// `responseFormat` is not enabled yet. It is the same
  /// native session this adapter drives, so anything read or generated through
  /// it shares this session's context.
  ///
  /// Experimental: this is a `flutter_local_ai` type, so it may change with
  /// that package's next major release independently of this one.
  @experimental
  LocalAiSession get localAiSession {
    // What it generates is not seen here, so a copy must not skip it.
    _mayHoldHistory = true;
    return _session;
  }

  /// Opens a session with this one's options, for [cloneSession]; set by the
  /// model on a session of its own `openSession`.
  @internal
  Future<BuiltInAiSession> Function()? openCopy;

  /// Messages added since the last turn was sent.
  final _queued = <Message>[];

  /// Whether the OS session may hold more than its instruction and [_queued].
  bool _mayHoldHistory = false;

  void _turnSent() {
    _queued.clear();
    _mayHoldHistory = true;
  }

  /// Refuses audio, a video and an image without [supportImage]
  /// ([UnsupportedError]), and more images than [maxNumImages]
  /// ([ArgumentError]).
  @override
  void validateMessage(Message message) {
    if (message.hasAudio) {
      throw UnsupportedError('Audio is not supported by built-in OS models');
    }
    if (message.videoFrames.isNotEmpty) {
      throw UnsupportedError('Video is not supported by built-in OS models');
    }
    if (message.hasImage && !supportImage) {
      throw UnsupportedError('Enable vision before adding an image.');
    }
    final imageCount = message.images.isNotEmpty
        ? message.images.length
        : (message.hasImage ? 1 : 0);
    if (maxNumImages != null && imageCount > maxNumImages!) {
      throw ArgumentError('Message exceeds maxNumImages ($maxNumImages).');
    }
  }

  @override
  Future<void> addQueryChunk(Message message) async {
    validateMessage(message);
    final prompt = message.transformToChatPrompt(
      type: modelType,
      fileType: fileType,
    );
    // Images first, so the host has them buffered before the text that refers
    // to them — the ordering the native multimodal requests expect.
    if (message.hasImage && supportImage) {
      final images = message.images.isNotEmpty
          ? message.images
          : (message.imageBytes != null
                ? <Uint8List>[message.imageBytes!]
                : const <Uint8List>[]);
      for (final image in images) {
        await _session.addImage(image);
      }
    }
    await _session.addQueryChunk(prompt);
    _queued.add(message);
  }

  // flutter_local_ai checks that the session is open before it returns, so a
  // closed session throws synchronously; here the failure is the future's
  // and the stream's, as on every other engine (B82).
  @override
  Future<String> getResponse() => Future.sync(() {
    _turnSent();
    return _session.getResponse();
  });

  @override
  Stream<String> getResponseAsync() => startTurn().text;

  /// How often [stopGeneration] was asked; a turn compares it with its start.
  int _stops = 0;

  /// One turn. The OS models report no finish reason and no token counts
  /// (flutter_local_ai's last event only says done), so the exact end is known
  /// for a stopped and a closed turn alone, and the metrics of a completed one
  /// hold the time to the first text. Windows sends the whole reply at once:
  /// no metrics there.
  @override
  EngineTurn startTurn() {
    final report = Completer<({TurnEnd? end, TurnMetrics? metrics})>();
    final clock = Stopwatch();
    Duration? firstText;
    var failed = false;
    var ending = false;
    StreamSubscription<String>? source;
    late final StreamController<String> text;

    void listen() {
      final stopsBefore = _stops;
      final closedBefore = isClosing;
      _turnSent();
      clock.start();
      Stream<String> reply;
      try {
        reply = _session.getResponseAsync();
      } catch (error, stack) {
        reply = Stream.error(error, stack);
      }
      source = reply.listen(
        (chunk) {
          firstText ??= clock.elapsed;
          text.add(chunk);
        },
        onError: (Object error, StackTrace stack) {
          failed = true;
          text.addError(error, stack);
        },
        onDone: () {
          ending = true;
          final end = failed
              ? null
              : _stops > stopsBefore
              ? TurnEnd.stopped
              : isClosing && !closedBefore
              ? TurnEnd.closed
              : null;
          final timed =
              !failed &&
              end == null &&
              firstText != null &&
              currentBuiltInPlatform() != BuiltInPlatform.windows;
          final metrics = timed
              ? TurnMetrics(timeToFirstToken: firstText)
              : null;
          unawaited(
            text.close().whenComplete(
              () => report.complete((end: end, metrics: metrics)),
            ),
          );
        },
      );
    }

    text = StreamController<String>(
      onListen: listen,
      onPause: () => source?.pause(),
      onResume: () => source?.resume(),
      onCancel: () async {
        // Also runs after the done; only a cancel before it is a stop.
        if (!ending) {
          report.complete((
            end: failed ? null : TurnEnd.stopped,
            metrics: null,
          ));
        }
        await source?.cancel();
      },
    );
    return EngineTurn(
      text: text.stream,
      end: null,
      exactEnd: report.future.then((r) => r.end),
      metrics: report.future.then((r) => r.metrics),
    );
  }

  @override
  Future<int> sizeInTokens(String text) => _session.sizeInTokens(text);

  /// What the browser's Prompt API says its session holds; null natively,
  /// where flutter_local_ai has no such count.
  @override
  Future<int?> contextTokens() => _session.contextUsage();

  @override
  Future<void> stopGeneration() {
    _stops++;
    return _session.stopGeneration();
  }

  /// A session opened with the same options, holding a snapshot of this one's
  /// conversation (Android, iOS and macOS; flutter_local_ai has none on Windows
  /// and the web). The platform takes no snapshot while input is queued: the
  /// queued messages are sent again to the copy of a session that had no turn
  /// yet, and refused after one.
  @override
  @protected
  Future<InferenceModelSession> cloneSession() async {
    final openCopy = this.openCopy;
    if (openCopy == null || !(await _session.features()).supportsSnapshots) {
      return super.cloneSession();
    }
    final queued = List.of(_queued);
    if (queued.isNotEmpty && _mayHoldHistory) {
      throw UnsupportedError(
        'Built-in AI cannot copy a conversation with messages queued for its '
        'next turn: clone it before adding them',
      );
    }
    final snapshot = queued.isEmpty ? await _session.exportSnapshot() : null;
    final copy = await openCopy();
    try {
      if (snapshot != null) {
        await copy._session.restoreSnapshot(snapshot);
        copy._mayHoldHistory = _mayHoldHistory;
      }
      for (final message in queued) {
        await copy.addQueryChunk(message);
      }
    } catch (_) {
      await copy.close();
      rethrow;
    }
    return copy;
  }

  /// Built-in OS models expose no benchmark counters, so there is nothing
  /// truthful to report here. Empty metrics beat invented ones; use
  /// [sizeInTokens] for the one number that is real.
  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  @protected
  Future<void> closeSession() async {
    // Even when the native close fails: the session is closed for core and
    // its model, so the next createSession opens a fresh one; what the OS
    // kept goes with the OS model at the model's close.
    try {
      await _session.close();
    } finally {
      await _overflowSubscription.cancel();
      _onClose();
    }
  }
}

/// A built-in session opened with a response format: every turn sends the
/// format's schema and reports how it ended.
///
/// Not exported: an app holds core's structured session around this one,
/// and core checks every reply. The reply arrives as one chunk
/// (`StructuredDelivery.buffered`): flutter_local_ai has no streamed
/// structured call.
@internal
final class StructuredBuiltInAiSession extends BuiltInAiSession {
  StructuredBuiltInAiSession({
    required super.session,
    required super.modelType,
    required super.fileType,
    required super.supportImage,
    required super.onClose,
    required this.format,
    super.maxNumImages,
  });

  /// What every reply must be; its schema is sent with each turn.
  final JsonSchemaResponseFormat format;

  _StructuredTurn? _turn;

  @override
  EngineTurn startTurn() {
    final turn = _turn = _StructuredTurn();
    turn.text.onListen = () {
      // Ended before anyone listened (a close, a stop): nothing to send.
      if (turn.ended) return;
      _turnSent();
      Future<String> reply;
      try {
        reply = _session.getStructuredResponse(builtInWireSchema(format));
      } catch (error, stack) {
        // A closed session throws synchronously (B82).
        reply = Future.error(error, stack);
      }
      reply.then(
        (text) => turn.finish(turn.askedEnd ?? TurnEnd.endOfSequence, text),
        onError: (Object error, StackTrace stack) {
          final asked = turn.askedEnd;
          if (asked != null) {
            turn.finish(asked);
          } else if (error is PlatformException &&
              error.code == 'STRUCTURED_OUTPUT_INVALID' &&
              error.details is String) {
            // Windows finished a reply that strayed from the schema and sends
            // it in the details: handed to core as the reply, so core's check
            // reports it (NonConformingStructuredOutputException).
            turn.finish(TurnEnd.endOfSequence, error.details as String);
          } else {
            // Every other failure, a full context window included, is the
            // platform's error with end closed. An error with end
            // contextLimit tells core the input was refused and nothing of
            // the turn was kept, which no platform here guarantees: Windows
            // keeps the overflowing prompt in its native transcript (one
            // string it only appends to; flutter_local_ai can neither trim
            // it nor reopen the session without it), and on Apple whether
            // FoundationModels drops it is not documented (its
            // transcriptErrorHandlingPolicy, OS 27 only, is left unset by
            // flutter_local_ai, and its default is unstated). The overflow
            // codes are Apple's `contextSizeExceeded` /
            // `exceededContextWindowSize` and Windows `PROMPT_TOO_LONG`;
            // Chrome's is the Prompt API's own JS error.
            turn.fail(error, stack);
          }
        },
      );
    };
    // A cancelled subscription is a stop, at the model too. A stop that fails
    // here has no listener left to take it; the turn still ends when the
    // platform call settles.
    turn.text.onCancel = () async {
      if (turn.ended) return;
      try {
        await stopGeneration();
      } catch (error) {
        // ignore: avoid_print
        print(
          '[flutter_edge_ai_builtin_ai] WARNING: stopping a cancelled '
          'structured turn failed ($error).',
        );
      }
    };
    return EngineTurn(text: turn.text.stream, end: turn.end.future);
  }

  @override
  Stream<String> getResponseAsync() => startTurn().text;

  @override
  Future<String> getResponse() => getResponseAsync().join();

  /// Stops the turn at the model. The turn stays open until the platform
  /// call has settled, so the next turn never meets a busy session; it then
  /// ends as [TurnEnd.stopped], whatever the platform answered (Apple fails a
  /// cancelled request, Chrome returns '', Windows fails it as cancelled). A
  /// second stop of the same turn does not reach the model again.
  @override
  Future<void> stopGeneration() async {
    final turn = _turn;
    if (turn != null && !turn.ended) {
      if (turn.stopRequested) return;
      turn.stopRequested = true;
    }
    await super.stopGeneration();
  }

  /// Closes the native session first: when that fails, the turn keeps
  /// running until the model closes under it. Then a turn still running
  /// ends as [TurnEnd.closed].
  @override
  @protected
  Future<void> closeSession() async {
    final turn = _turn;
    turn?.closing = true;
    try {
      await super.closeSession();
    } catch (_) {
      turn?.closing = false;
      rethrow;
    }
    turn?.finish(TurnEnd.closed);
  }

  /// The model is closing under this session: a turn whose platform call
  /// fails from now on ends as [TurnEnd.closed].
  void modelClosing() => _turn?.closing = true;

  /// The model has closed: a turn still running ends as [TurnEnd.closed].
  void modelClosed() => _turn?.finish(TurnEnd.closed);
}

/// One structured turn: its text and how it ended, each settled once.
final class _StructuredTurn {
  final text = StreamController<String>();
  final end = Completer<TurnEnd>();
  bool stopRequested = false;
  bool closing = false;
  bool _ending = false;

  bool get ended => _ending || end.isCompleted;

  /// The end the consumer caused (a close before a stop), or null.
  TurnEnd? get askedEnd => closing
      ? TurnEnd.closed
      : stopRequested
      ? TurnEnd.stopped
      : null;

  /// Delivers [reply] (if any), closes the text, then reports [how].
  void finish(TurnEnd how, [String reply = '']) {
    if (ended) return;
    _ending = true;
    if (reply.isNotEmpty) text.add(reply);
    unawaited(_closeThenEnd(how));
  }

  /// Puts [error] on the text. A failed turn has no end of its own, and
  /// core's structured session reads none after an error; it is reported as
  /// [TurnEnd.closed], as core reports a turn that failed to start.
  void fail(Object error, StackTrace stack) {
    if (ended) return;
    _ending = true;
    text.addError(error, stack);
    unawaited(_closeThenEnd(TurnEnd.closed));
  }

  Future<void> _closeThenEnd(TurnEnd how) async {
    try {
      await text.close();
    } finally {
      end.complete(how);
    }
  }
}
