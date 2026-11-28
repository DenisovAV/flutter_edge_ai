import 'dart:async';

import 'package:flutter_edge_ai_executortorch/flutter_edge_ai_executortorch.dart';

/// A scripted platform seam: records calls, replays a token script per turn.
///
/// Turn events are routed directly into the lane [openTurn] handed out — the
/// same direct delivery the MethodChannel implementation's permanent tap
/// gives, with no broadcast subscription in the hot path.
final class FakeExecuTorchPlatform implements ExecuTorchPlatform {
  FakeExecuTorchPlatform({this.report, this.streamsTokens = true});

  /// The load report; defaults to the streaming extension runtime.
  ExecuTorchLoadReport? report;

  /// Whether turns stream tokens on the lane; false = the whole reply
  /// arrives as the `generate` result only.
  bool streamsTokens;

  final List<String> generatePrompts = [];
  final List<ExecuTorchTurnParams> generateParams = [];
  final List<int> stopped = [];
  final List<int> closed = [];
  int loads = 0;
  int unloads = 0;

  /// The tokens the next turn emits, in order. When [streamsTokens] is
  /// false the turn emits none and [fullReply] is the method result.
  List<String> nextTurnTokens = ['Hello', ' world'];
  String fullReply = 'Hello world';

  final _lanes = <int, StreamController<ExecuTorchTurnEvent>>{};
  final _early = <int, List<ExecuTorchTurnEvent>>{};
  final _failing = <int>{};
  final _failureMessages = <int, String>{};

  void _emit(ExecuTorchTurnEvent event) {
    final lane = _lanes[event.sessionId];
    if (lane == null || lane.isClosed) {
      if (!event.done) (_early[event.sessionId] ??= []).add(event);
      return;
    }
    lane.add(event);
    if (event.done || event.error != null) {
      _lanes.remove(event.sessionId);
      lane.close();
    }
  }

  @override
  Stream<ExecuTorchTurnEvent> openTurn(int sessionId) {
    final lane = StreamController<ExecuTorchTurnEvent>(
      onCancel: () => _lanes.remove(sessionId),
    );
    _lanes[sessionId] = lane;
    final early = _early.remove(sessionId);
    if (early != null) {
      for (final event in early) {
        if (lane.isClosed) break;
        lane.add(event);
      }
    }
    return lane.stream;
  }

  @override
  Future<ExecuTorchLoadReport> load({
    required String modelPath,
    String? tokenizerPath,
    required ExecuTorchBackend backend,
  }) async {
    loads++;
    return report ??
        ExecuTorchLoadReport(runtime: 'extension-llm', backend: backend.wireName);
  }

  @override
  Future<String> generate(
    int sessionId,
    String prompt,
    ExecuTorchTurnParams params,
  ) async {
    generatePrompts.add(prompt);
    generateParams.add(params);
    if (streamsTokens) {
      // Emitted synchronously, all before the method reply — the real
      // runtime's ordering: the plugin streams every token through the event
      // channel while generating and the method result lands last.
      for (final token in nextTurnTokens) {
        _emit(ExecuTorchTurnEvent(sessionId: sessionId, token: token));
      }
      if (!_failing.contains(sessionId)) {
        _emit(ExecuTorchTurnEvent(sessionId: sessionId, done: true));
      }
    }
    // The reply completes a pump later, like a real method-channel reply
    // trailing the streamed events — late enough that a test that flags the
    // turn failing right after starting it is honoured.
    return Future<String>(() {
      final failure = _failureMessages[sessionId];
      if (failure != null) return Future.error(StateError(failure));
      return fullReply;
    });
  }

  /// Marks [sessionId]'s turn failing: the lane gets the error event and the
  /// method reply errors, as the plugin does (`result.error` + error event).
  void failNextTurn(int sessionId, String message) {
    _failing.add(sessionId);
    _failureMessages[sessionId] = message;
    scheduleMicrotask(() {
      _emit(ExecuTorchTurnEvent.failure(sessionId, message));
    });
  }

  @override
  Future<void> stop(int sessionId) async {
    stopped.add(sessionId);
  }

  @override
  Future<void> close(int sessionId) async {
    closed.add(sessionId);
  }

  @override
  Future<void> unload() async {
    unloads++;
  }
}
