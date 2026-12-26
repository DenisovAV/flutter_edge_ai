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

const _hi = Message(text: 'Hi', isUser: true);

final class _Session extends InferenceModelSession {
  bool closed = false;

  /// When set, the next turn fails before any text.
  bool failTurn = false;

  /// Whether addQueryChunk refuses a closed session, as most engines do,
  /// rather than buffer the message for the next turn.
  bool checksClosed = true;

  /// When set, addQueryChunk throws it (a message the engine refuses).
  Object? refuseWith;

  /// When set, addQueryChunk completes [addEntered] and waits for it.
  Completer<void>? addGate;
  final addEntered = Completer<void>();

  /// When set, closeSession completes [closeEntered] and waits for it.
  Completer<void>? closeGate;
  final closeEntered = Completer<void>();

  @override
  EngineTurn startTurn() {
    return EngineTurn(
      text: failTurn
          ? Stream<String>.error(StateError('turn failed'))
          : const Stream<String>.empty(),
      end: null,
    );
  }

  @override
  void validateMessage(Message message) {}

  @override
  Future<void> addQueryChunk(Message message) async {
    final gate = addGate;
    if (gate != null) {
      addEntered.complete();
      await gate.future;
    }
    // An engine's own error, not the chat's StateError.
    if (checksClosed && closed) throw Exception('session closed');
    if (refuseWith case final error?) throw error;
  }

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
  Future<void> closeSession() async {
    final gate = closeGate;
    if (gate != null) {
      closeEntered.complete();
      await gate.future;
    }
    closed = true;
  }
}

/// A chat over sessions recorded in [opened]; [beforeOpen], when set, runs
/// before each open and may wait.
({InferenceChat chat, List<_Session> opened}) _chat({
  Future<void> Function()? Function()? beforeOpen,
  Completer<void>? Function()? addGate,
  void Function(_Session session)? setUp,
}) {
  final opened = <_Session>[];
  final chat = InferenceChat(
    sessionCreator: () async {
      await beforeOpen?.call()?.call();
      final session = _Session()..addGate = addGate?.call();
      setUp?.call(session);
      opened.add(session);
      return session;
    },
    maxTokens: 1024,
    fileType: ModelFileType.litertlm,
  );
  return (chat: chat, opened: opened);
}

void main() {
  test('clearHistory after close throws, opens no session and keeps the '
      'history', () async {
    final (:chat, :opened) = _chat();
    await chat.initSession();
    await chat.addQueryChunk(_hi);
    await chat.close();

    await expectLater(chat.clearHistory(), throwsStateError);
    await expectLater(
      chat.clearHistory(replayHistory: [_hi]),
      throwsStateError,
    );
    expect(opened, hasLength(1));
    expect(opened.single.closed, isTrue);
    expect(chat.fullHistory, [_hi]);
  });

  test(
    'a close while clearHistory closes the old session opens none',
    () async {
      final (:chat, :opened) = _chat();
      await chat.initSession();
      final first = opened.single..closeGate = Completer<void>();

      final clearing = chat.clearHistory();
      await first.closeEntered.future;
      final closing = chat.close();
      first.closeGate!.complete();

      await expectLater(clearing, throwsStateError);
      await closing;
      expect(opened, hasLength(1));
      expect(first.closed, isTrue);
    },
  );

  test('a close while clearHistory opens its session closes that session '
      'and throws', () async {
    Completer<void>? gate;
    final entered = Completer<void>();
    final (:chat, :opened) = _chat(
      beforeOpen: () => gate == null
          ? null
          : () {
              entered.complete();
              return gate!.future;
            },
    );
    await chat.initSession();

    gate = Completer<void>();
    final clearing = chat.clearHistory();
    await entered.future;
    await chat.close();
    gate.complete();

    await expectLater(clearing, throwsStateError);
    expect(opened, hasLength(2));
    expect(opened.every((s) => s.closed), isTrue);
  });

  for (final checksClosed in [true, false]) {
    test('a close while clearHistory replays throws and opens no other '
        'session (engine ${checksClosed ? 'refuses' : 'buffers'} a message '
        'on a closed session)', () async {
      Completer<void>? gate;
      final (:chat, :opened) = _chat(
        addGate: () => gate,
        setUp: (session) => session.checksClosed = checksClosed,
      );
      await chat.initSession();
      gate = Completer<void>();

      final clearing = chat.clearHistory(replayHistory: [_hi]);
      while (opened.length < 2) {
        await Future<void>.delayed(Duration.zero);
      }
      await opened.last.addEntered.future;
      await chat.close();
      gate!.complete();

      await expectLater(clearing, throwsStateError);
      expect(opened, hasLength(2));
      expect(opened.every((s) => s.closed), isTrue);
    });
  }

  test('a close while a failed replay starts over closes the new session '
      'and reports only the replay error', () async {
    final refused = Exception('message refused');
    final gate = Completer<void>();
    final entered = Completer<void>();
    late final List<_Session> sessions;
    final (:chat, :opened) = _chat(
      // The third open: the start over after the refused replay.
      beforeOpen: () => sessions.length != 2
          ? null
          : () {
              entered.complete();
              return gate.future;
            },
      setUp: (session) => session.refuseWith = refused,
    );
    sessions = opened;
    await chat.initSession();
    opened.single.refuseWith = null;
    final printed = <String>[];

    await runZoned(
      () async {
        final clearing = chat.clearHistory(replayHistory: [_hi]);
        await entered.future;
        await chat.close();
        gate.complete();
        await expectLater(clearing, throwsA(same(refused)));
      },
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );

    expect(opened, hasLength(3));
    expect(opened.every((s) => s.closed), isTrue);
    expect(printed.where((line) => line.contains('WARNING')), isEmpty);
  });

  test('a close while clearHistory waits for a rebuild opens no session '
      'and keeps the history', () async {
    Completer<void>? gate;
    final entered = Completer<void>();
    final (:chat, :opened) = _chat(
      beforeOpen: () => gate == null
          ? null
          : () {
              entered.complete();
              return gate!.future;
            },
    );
    await chat.initSession();
    // A replay not sent yet, then a turn that fails: the next call rebuilds.
    await chat.clearHistory(replayHistory: [_hi]);
    opened.last.failTurn = true;
    await expectLater(chat.generateChatResponse(), throwsStateError);
    expect(opened, hasLength(2));

    gate = Completer<void>();
    final turn = chat.generateChatResponseAsync().drain<void>();
    await entered.future;
    final clearing = chat.clearHistory();
    await chat.close();
    gate.complete();

    await expectLater(clearing, throwsStateError);
    await expectLater(turn, throwsStateError);
    // The rebuild's session, closed by it; clearHistory opened none.
    expect(opened, hasLength(3));
    expect(opened.every((s) => s.closed), isTrue);
    expect(chat.fullHistory, [_hi]);
  });
}
