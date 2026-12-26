// InferenceChat.clearHistory on a closed chat (#1085 review): it opens no
// session, and a session it opened while the chat was being closed is
// closed, so no engine session (a KV cache, a maxConcurrentSessions slot) is
// left open with nobody to close it.
import 'dart:async';

import 'package:flutter_edge_ai/src/chat.dart';
import 'package:flutter_edge_ai/src/interface.dart';
import 'package:flutter_edge_ai/src/message.dart';
import 'package:flutter_edge_ai/src/model.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Session extends InferenceModelSession {
  bool closed = false;

  @override
  EngineTurn startTurn() => EngineTurn(text: getResponseAsync(), end: null);

  @override
  void validateMessage(Message message) {}

  @override
  Future<void> addQueryChunk(Message message) async {}

  @override
  Future<String> getResponse() async => '';

  @override
  Stream<String> getResponseAsync() => const Stream<String>.empty();

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> closeSession() async => closed = true;
}

void main() {
  test('clearHistory after close throws and opens no session', () async {
    final opened = <_Session>[];
    final chat = InferenceChat(
      sessionCreator: () async => _open(opened),
      maxTokens: 1024,
      fileType: ModelFileType.litertlm,
    );
    await chat.initSession();
    await chat.close();

    await expectLater(chat.clearHistory(), throwsStateError);
    await expectLater(
      chat.clearHistory(
        replayHistory: const [Message(text: 'Hi', isUser: true)],
      ),
      throwsStateError,
    );
    expect(opened, hasLength(1));
    expect(opened.single.closed, isTrue);
  });

  test('a close while clearHistory opens its session closes that session '
      'and throws', () async {
    final opened = <_Session>[];
    Completer<void>? gate;
    final chat = InferenceChat(
      sessionCreator: () async {
        await gate?.future;
        return _open(opened);
      },
      maxTokens: 1024,
      fileType: ModelFileType.litertlm,
    );
    await chat.initSession();

    gate = Completer<void>();
    final clearing = chat.clearHistory();
    // clearHistory has closed the first session and waits on the open.
    await pumpEventQueue();
    expect(opened, hasLength(1));
    await chat.close();
    gate.complete();

    await expectLater(clearing, throwsStateError);
    expect(opened, hasLength(2));
    expect(opened.every((s) => s.closed), isTrue);
  });
}

_Session _open(List<_Session> opened) {
  final session = _Session();
  opened.add(session);
  return session;
}
