// A first turn that replays a history opens the session's conversation again
// from it. When that fails, the session must not be left holding the closed
// conversation it had: the turns after it would fail with "closed", a cause
// that is not the failure, and the history that was staged is gone. The
// session fails every later turn with the original error instead.
import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

import 'ffi_test_support.dart';

final class _CreateRefused implements Exception {
  @override
  String toString() => 'CreateRefused: no room for the history';
}

/// A conversation that refuses a send once it is closed, as a deleted one
/// does.
class _Handle implements ConversationHandle {
  final turns = NativeTurns<String>(cancelNative: (_) {}, deleteNative: (_) {});
  bool closed = false;
  int cancels = 0;
  int sentCount = 0;
  bool failClose = false;

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) {
    sentCount++;
    if (closed) throw lm.ConversationClosedException('Conversation is closed');
    return const Stream.empty();
  }

  @override
  void cancelGeneration() => cancels++;

  @override
  Future<void> close() async {
    if (failClose) throw _CreateRefused();
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Handle first;
  late FfiInferenceModelSession session;
  late Completer<void> gate;

  setUp(() {
    gate = Completer<void>()..complete();
    first = _Handle();
    session = ffiSessionForHandle(
      handle: first,
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
      supportImage: false,
      supportAudio: false,
      tools: [lm.Tool(name: 'get_weather')],
      reopenWith: (_) async {
        await gate.future;
        throw _CreateRefused();
      },
      onClose: () {},
    );
  });

  Future<void> stageHistory() async {
    await session.addQueryChunk(const Message(text: 'Hi', isUser: true));
    await session.addQueryChunk(const Message(text: 'Hello.'));
    await session.addQueryChunk(const Message(text: 'And Rome?', isUser: true));
  }

  test('a refused reopen fails the turn, and every later one, with the '
      'original error', () async {
    await stageHistory();
    await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
    expect(first.closed, isTrue, reason: 'the singleton lane holds one');
    // The session holds no live conversation now: asking again must say why,
    // not that the conversation is closed.
    await session.addQueryChunk(const Message(text: 'Again?', isUser: true));
    await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
    await session.addQueryChunk(const Message(text: 'Once more', isUser: true));
    await expectLater(
      session.getResponse(),
      throwsA(
        isA<_CreateRefused>().having(
          (e) => e.toString(),
          'message',
          contains('no room for the history'),
        ),
      ),
    );
  });

  test('stopping a session whose reopen failed is a no-op', () async {
    await stageHistory();
    await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
    final before = first.cancels;
    await session.stopGeneration();
    // The closed conversation is cancelled as a no-op by the handle; the
    // session itself asks nothing of a conversation it does not hold.
    expect(first.cancels - before, lessThanOrEqualTo(1));
    await session.addQueryChunk(const Message(text: 'x', isUser: true));
    await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
    expect(first.sentCount, 0, reason: 'nothing reached a conversation');
  });

  test('a turn queued while the reopen is pending gets the original error, '
      'not "closed"', () async {
    gate = Completer<void>();
    await stageHistory();
    final firstTurn = session.getResponse();
    await pumpEventQueue();
    await session.addQueryChunk(const Message(text: 'Again?', isUser: true));
    final queued = session.getResponse();
    await pumpEventQueue();
    gate.complete();
    await expectLater(firstTurn, throwsA(isA<_CreateRefused>()));
    await expectLater(queued, throwsA(isA<_CreateRefused>()));
  });

  test('closing a session whose reopen failed completes', () async {
    await stageHistory();
    await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
    await session.close();
  });

  test(
    'a close that fails before the reopen is the session\'s failure too',
    () async {
      first.failClose = true;
      await stageHistory();
      await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
      first.failClose = false;
      await session.addQueryChunk(const Message(text: 'Again?', isUser: true));
      await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
      expect(first.sentCount, 0);
    },
  );
}
