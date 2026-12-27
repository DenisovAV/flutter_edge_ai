// A ConversationHandle whose native side the test plays, shared by the
// Conversation suites.
import 'dart:async';
import 'dart:convert';

import 'package:litertlm_dart/internal_io.dart';

/// A handle whose native side the test plays: each send is a real
/// [NativeTurnStream], and the test posts its chunks and its end.
class ScriptedHandle implements ConversationHandle {
  ScriptedHandle({this.trackPause = false});

  /// Whether each send's stream goes through a controller that records a
  /// pause at listen ([pausedAtListen]).
  final bool trackPause;

  final turns = NativeTurns<String>(cancelNative: (_) {}, deleteNative: (_) {});
  final sends = <NativeTurnStream<String>>[];
  final messages = <Map<String, Object?>>[];
  final thinking = <bool>[];
  final options = <SendOptions>[];
  int cancels = 0;
  bool closed = false;
  NativeLastTurnEnd? turnEnd;

  /// The index of the send that throws instead of starting.
  int? throwOnSend;

  /// Whether each send's stream was paused when it was listened to, with
  /// [trackPause].
  final pausedAtListen = <bool>[];

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) {
    messages.add(jsonDecode(messageJson) as Map<String, Object?>);
    if (messages.length - 1 == throwOnSend) {
      throw StateError('the handle refused the send');
    }
    thinking.add(enableThinking);
    this.options.add(options);
    final send = NativeTurnStream(turns, 'c${sends.length}');
    sends.add(send);
    if (!trackPause) return send.stream;
    final index = pausedAtListen.length;
    pausedAtListen.add(false);
    late final StreamController<String> out;
    out = StreamController<String>(
      onListen: () =>
          send.stream.listen(out.add, onError: out.addError, onDone: out.close),
      onPause: () => pausedAtListen[index] = true,
    );
    return out.stream;
  }

  @override
  void cancelGeneration() {
    cancels++;
    if (sends.isNotEmpty) turns.cancel('c${sends.length - 1}');
  }

  @override
  Future<void> close() async {
    closed = true;
    for (var i = 0; i < sends.length; i++) {
      turns.release('c$i');
    }
  }

  @override
  Future<int?> tokenCount(String text) async => text.length;

  @override
  BenchmarkInfo getSessionMetrics() => const BenchmarkInfo(outputTokens: 3);

  @override
  NativeBenchmark? getNativeBenchmark() => null;

  @override
  NativeLastTurnEnd? get lastTurnEnd => turnEnd;

  @override
  int? get lastTurnCode => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A [ScriptedHandle] that can read its own state: what it was asked, and
/// what it answers.
class ScriptedStateHandle extends ScriptedHandle
    implements ConversationStateAccess {
  final rendered = <String>[];
  final clones = <ScriptedStateHandle>[];

  @override
  Future<int> kvTokenCount() async => 42;

  @override
  Future<String> renderMessage(String messageJson) async {
    rendered.add(messageJson);
    return '<user>$messageJson';
  }

  @override
  Future<String> renderPreface() async => '<preface>';

  @override
  Future<ConversationHandle> cloneHandle() async {
    final clone = ScriptedStateHandle();
    clones.add(clone);
    return clone;
  }
}

/// An assistant reply of [text], as the native layer streams it.
String assistantText(String text) => jsonEncode({
  'role': 'assistant',
  'content': [
    {'type': 'text', 'text': text},
  ],
});

/// A handle whose sends answer fixed chunks, one list per send, each turn
/// completed.
class CannedHandle implements ConversationHandle {
  CannedHandle(this._rounds);

  final List<List<String>> _rounds;
  int _index = 0;

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) => Stream.fromIterable(_rounds[_index++]);

  @override
  void cancelGeneration() {}

  @override
  Future<int?> tokenCount(String text) async => 1;

  @override
  NativeLastTurnEnd? get lastTurnEnd => NativeLastTurnEnd.completed;

  @override
  int? get lastTurnCode => 0;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
