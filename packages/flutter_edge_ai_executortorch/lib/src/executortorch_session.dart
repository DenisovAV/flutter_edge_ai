// The session callback is named `onClose` in the public signature; the field
// it fills stays private.
// ignore_for_file: prefer_initializing_formals
import 'dart:async';

import 'package:flutter_edge_ai/engine.dart' show EngineTurn;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;

import 'executortorch_channel.dart';
import 'llama_chat_template.dart';

/// A turn failed inside the ExecuTorch runtime; the plugin reported it on the
/// turn lane as the turn's terminal event.
final class ExecuTorchTurnException implements Exception {
  /// The failure reason the plugin reported.
  const ExecuTorchTurnException(this.message);

  /// The failure reason the plugin reported.
  final String message;

  @override
  String toString() => 'ExecuTorchTurnException: $message';
}

/// One conversation with a loaded `.pte` model.
///
/// The conversation lives on this side: messages accumulate in [history],
/// and every turn renders the whole history through the Llama 3 template
/// before the platform call — the ExecuTorch program carries no template and
/// keeps no message state of its own (the LLM extension keeps the KV cache
/// for one rendered prompt; a fresh prompt re-prefills).
final class ExecuTorchSession implements edge.InferenceModelSession {
  /// Builds one conversation; [onClose] unregisters it from the model.
  ExecuTorchSession({
    required this.platform,
    required this.sessionId,
    required this.modelType,
    required this.maxOutputTokens,
    this.temperature,
    this.topK,
    this.randomSeed,
    this.systemInstruction,
    required void Function(ExecuTorchSession) onClose,
  }) : _onClose = onClose;

  /// The platform seam the turns run through.
  final ExecuTorchPlatform platform;

  /// The plugin-side conversation id, unique within the process.
  final int sessionId;

  /// Family the provider resolved sampling defaults for.
  final edge.ModelType modelType;

  /// Cap on GENERATED tokens of a turn.
  final int maxOutputTokens;

  /// Turn sampling temperature; null is the resolved family default.
  final double? temperature;

  /// Turn nucleus cutoff; null is the resolved family default.
  final int? topK;

  /// Turn greedy seed; null is the resolved family default.
  final int? randomSeed;

  /// Instruction rendered as the system header of every turn.
  final String? systemInstruction;

  final void Function(ExecuTorchSession) _onClose;
  final List<edge.Message> _history = [];
  bool _closed = false;

  /// The reply text of the turn in progress, for metrics and history.
  final StringBuffer _reply = StringBuffer();
  final Stopwatch _turn = Stopwatch();
  int _tokens = 0;

  /// Whether teardown started; further turns throw [StateError].
  bool get isClosed => _closed;

  /// The accumulated conversation, oldest first.
  List<edge.Message> get history => List.unmodifiable(_history);

  @override
  Future<void> addQueryChunk(edge.Message message) async {
    if (_closed) throw StateError('The session is closed.');
    if (message.images.isNotEmpty || message.imageBytes != null) {
      throw UnsupportedError(
        'ExecuTorch text programs take text turns only; install a text model.',
      );
    }
    if (message.audioBytes != null) {
      throw UnsupportedError('This engine takes text turns only.');
    }
    _history.add(message);
  }

  @override
  Stream<String> getResponseAsync() {
    if (_closed) throw StateError('The session is closed.');
    final prompt = renderLlamaChatTemplate(
      _history,
      systemInstruction: systemInstruction,
    );
    _reply
      ..clear()
      ..write('');
    _turn
      ..reset()
      ..start();

    // One merged turn, explicit rather than async*: the lane's events and the
    // `generate` method result race to end the turn, and whichever arrives
    // first wins — a runtime without token streaming sends no lane events at
    // all, so its result must be able to end the turn alone.
    final lane = platform.openTurn(sessionId);
    final replyFuture = platform.generate(
      sessionId,
      prompt,
      ExecuTorchTurnParams(
        maxOutputTokens: maxOutputTokens,
        temperature: temperature,
        topK: topK,
        randomSeed: randomSeed,
      ),
    );
    late StreamController<String> output;
    late StreamSubscription<ExecuTorchTurnEvent> laneEvents;
    var ended = false;

    Future<void> endTurn(
      String methodReply, [
      Object? error,
      StackTrace? stack,
    ]) async {
      if (ended) return;
      ended = true;
      await laneEvents.cancel();
      if (error != null) {
        output.addError(ExecuTorchTurnException('$error'), stack);
      } else if (_reply.isEmpty && methodReply.isNotEmpty) {
        // The non-streaming runtime's whole reply arrives here; a streamed
        // reply was already emitted token by token.
        _reply.write(methodReply);
        output.add(methodReply);
      }
      _turn.stop();
      // Record the reply so the next turn renders it as assistant content.
      final recorded = _reply.toString();
      if (recorded.isNotEmpty) _history.add(edge.Message(text: recorded));
      await output.close();
    }

    output = StreamController<String>(
      onListen: () {
        laneEvents = lane.listen(
          (event) {
            if (ended) return;
            final turnError = event.error;
            if (turnError != null) {
              endTurn('', turnError);
              return;
            }
            final token = event.token;
            if (token != null && token.isNotEmpty) {
              _reply.write(token);
              _tokens++;
              output.add(token);
            }
            if (event.done) endTurn('');
          },
          onError: (Object error, StackTrace stack) => endTurn('', error, stack),
          onDone: () => endTurn(''),
        );
        // The method result ends the turn only when the lane produced
        // NOTHING: a streaming runtime owns the turn until its done event
        // (the plugin guarantees one — a failure is an error event with
        // done), and a result arriving mid-delivery must not cut the
        // remaining tokens off. A result over a silent lane is the
        // non-streaming runtime's whole reply.
        replyFuture.then(
          (full) {
            if (!ended && _tokens == 0) endTurn(full);
          },
          onError: (Object error, StackTrace stack) {
            endTurn('', error, stack);
          },
        );
      },
      onCancel: () {
        ended = true;
        _turn.stop();
        return laneEvents.cancel();
      },
    );
    return output.stream;
  }

  @override
  Future<String> getResponse() async {
    final buffer = StringBuffer();
    await for (final chunk in getResponseAsync()) {
      buffer.write(chunk);
    }
    return buffer.toString();
  }

  @override
  Future<int> sizeInTokens(String text) async => estimateTokens(text);

  @override
  Future<void> stopGeneration() async {
    if (_closed) return;
    await platform.stop(sessionId);
  }

  @override
  edge.SessionMetrics getSessionMetrics() {
    final inputTokens = estimateTokens(
      renderLlamaChatTemplate(_history, systemInstruction: systemInstruction),
    );
    final seconds = _turn.elapsedMilliseconds / 1000.0;
    return edge.SessionMetrics(
      inputTokens: inputTokens,
      outputTokens: _tokens,
      totalTokens: inputTokens + _tokens,
      timeToFirstTokenMs: _tokens > 0
          ? _turn.elapsedMilliseconds.toDouble()
          : null,
      tokensPerSecond: seconds > 0 && _tokens > 0 ? _tokens / seconds : null,
    );
  }

  /// The streamed turn as an engine turn, for host-driven chat plumbing.
  @override
  EngineTurn startTurn() => EngineTurn(text: getResponseAsync(), end: null);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await platform.close(sessionId);
    } finally {
      _onClose(this);
    }
  }
}
