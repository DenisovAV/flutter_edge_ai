// InferenceChat.contextWindow on a LiteRT-LM session after a turn core takes
// back (#913). A trim, a rebuild or a clearHistory(replayHistory:) replays
// the history into a new session, and this session stages what it is given
// until the next turn sends it as one message: a refused turn takes the
// replay with it. A turn stopped before any text is kept by native (§16
// prefills the stopped exchange), while core takes its message back. Either
// way the next call rebuilds the session, so the model holds what the window
// counts.
// ignore_for_file: experimental_member_use
import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;

import 'ffi_test_support.dart';

/// A conversation that answers each send by itself: a refusal for a full
/// window when [refuseNext] is set, else 'ok'; with [holdNext] it waits for
/// a stop. It records the text of each message sent, and what the model
/// holds: each answered message with its reply. A refused one is never
/// added, as native drops it, and neither is one stopped before any text,
/// which native rewinds out (Rule A).
class _Handle implements ConversationHandle {
  final turns = NativeTurns<String>(cancelNative: (_) {}, deleteNative: (_) {});
  final sent = <String>[];
  final held = <String>[];
  bool refuseNext = false;
  bool holdNext = false;
  ({NativeTurnStream<String> send, String text})? _held;

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) {
    final text = sentMessage(messageJson).text;
    sent.add(text);
    final send = NativeTurnStream(turns, 'c');
    final refuse = refuseNext;
    refuseNext = false;
    if (holdNext) {
      holdNext = false;
      _held = (send: send, text: text);
      return send.stream;
    }
    scheduleMicrotask(() {
      if (refuse) {
        send.failed(
          Exception(
            'Stream error: RESOURCE_EXHAUSTED: Max number of tokens reached, '
            'the context window is full.',
          ),
        );
      } else {
        held
          ..add(text)
          ..add('ok');
        send
          ..chunk('ok')
          ..finished();
      }
    });
    return send.stream;
  }

  @override
  void cancelGeneration() {
    turns.cancel('c');
    if (_held case (:final send, text: _)) {
      _held = null;
      send.cancelled();
    }
  }

  @override
  Future<void> close() async => turns.release('c');

  @override
  Future<int?> tokenCount(String text) async => text.length;

  @override
  BenchmarkInfo getSessionMetrics() => const BenchmarkInfo();

  @override
  NativeLastTurnEnd? get lastTurnEnd => null;

  @override
  int? get lastTurnCode => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A chat over LiteRT-LM sessions on [_Handle]s, one per session the chat
/// opens, in order; one token per character.
Future<(InferenceChat, List<_Handle>)> _chat({int maxTokens = 1024}) async {
  final handles = <_Handle>[];
  final chat = InferenceChat(
    sessionCreator: () async {
      final handle = _Handle();
      handles.add(handle);
      return ffiSessionForHandle(
        handle: handle,
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.litertlm,
        supportImage: false,
        supportAudio: false,
        onClose: () {},
      );
    },
    maxTokens: maxTokens,
    tokenBuffer: 0,
    modelType: ModelType.gemmaIt,
    fileType: ModelFileType.litertlm,
  );
  await chat.initSession();
  return (chat, handles);
}

Future<void> _turn(InferenceChat chat, String text) async {
  await chat.addQueryChunk(Message(text: text, isUser: true));
  await chat.generateChatResponse();
}

/// The last session's model holds exactly what the window counts: one
/// message carrying every message before the last reply, as this session
/// sends what it was given, and that reply.
void _expectWindowHeld(InferenceChat chat, _Handle last) {
  final window = chat.contextWindow;
  expect(window.isKnown, isTrue);
  final texts = [for (final m in window.messages!) m.text];
  expect(texts.last, 'ok');
  expect(last.held, [texts.sublist(0, texts.length - 1).join(), 'ok']);
}

void main() {
  test('a refused first turn after a trim: the next turn gives the model the '
      'messages the window counts', () async {
    final (chat, handles) = await _chat(maxTokens: 20);
    await _turn(chat, 'aaaa'); // 4 + 2
    await _turn(chat, 'bbbb'); // 12
    expect(handles, hasLength(1));

    // 12 + 10 reaches 20: 'aaaa' is dropped and the rest replayed into a
    // new session, staged there with the new message; the turn is refused.
    await chat.addQueryChunk(Message(text: 'c' * 10, isUser: true));
    expect(handles, hasLength(2), reason: 'the trim rebuilt the session');
    handles.last.refuseNext = true;
    await expectLater(
      chat.generateChatResponse(),
      throwsA(isA<ContextLimitException>()),
    );
    expect(chat.contextWindow.start, 1);
    expect(chat.lastTurnEnd, TurnEnd.contextLimit);

    await _turn(chat, 'dd');
    expect(chat.contextWindow.start, 1);
    _expectWindowHeld(chat, handles.last);
  });

  test('a refused first turn after a restore: the next turn gives the model '
      'the restored messages', () async {
    final (chat, handles) = await _chat();
    await chat.clearHistory(
      replayHistory: const [
        Message(text: 'aaaa', isUser: true),
        Message(text: 'reply', isUser: false),
      ],
    );
    await chat.addQueryChunk(const Message(text: 'cc', isUser: true));
    handles.last.refuseNext = true;
    await expectLater(
      chat.generateChatResponse(),
      throwsA(isA<ContextLimitException>()),
    );
    expect(chat.contextWindow.start, 0);
    expect(chat.contextWindow.messages!.map((m) => m.text), ['aaaa', 'reply']);

    await _turn(chat, 'dd');
    _expectWindowHeld(chat, handles.last);
  });

  test('a restore that ends on the user\'s message, answered at once and '
      'refused: the next turn gives the model the restored messages', () async {
    final (chat, handles) = await _chat();
    await chat.clearHistory(
      replayHistory: const [
        Message(text: 'aaaa', isUser: true),
        Message(text: 'reply', isUser: false),
        Message(text: 'bbbb', isUser: true),
      ],
    );
    handles.last.refuseNext = true;
    await expectLater(
      chat.generateChatResponse(),
      throwsA(isA<ContextLimitException>()),
    );
    // The restored messages are history, not the refused turn's: they stay.
    expect(chat.contextWindow.messages, hasLength(3));

    await _turn(chat, 'dd');
    _expectWindowHeld(chat, handles.last);
  });

  test('a turn stopped before any text after a restore: the next turn gives '
      'the model the restored messages', () async {
    final (chat, handles) = await _chat();
    await chat.clearHistory(
      replayHistory: const [
        Message(text: 'aaaa', isUser: true),
        Message(text: 'reply', isUser: false),
      ],
    );
    await chat.addQueryChunk(const Message(text: 'xx', isUser: true));
    handles.last.holdNext = true;
    final turn = chat.generateChatResponse();
    await pumpEventQueue();
    await chat.stopGeneration();
    expect(((await turn) as TextResponse).token, isEmpty);
    expect(chat.fullHistory.map((m) => m.text), ['aaaa', 'reply']);

    await _turn(chat, 'dd');
    _expectWindowHeld(chat, handles.last);
  });

  test('a turn stopped before any text on a session that was never '
      'replayed changes no session: native rewinds it out', () async {
    final (chat, handles) = await _chat();
    await _turn(chat, 'aaaa');
    await chat.addQueryChunk(const Message(text: 'xx', isUser: true));
    handles.last.holdNext = true;
    final turn = chat.generateChatResponse();
    await pumpEventQueue();
    await chat.stopGeneration();
    expect(((await turn) as TextResponse).token, isEmpty);
    await _turn(chat, 'dd');
    expect(handles, hasLength(1));
    expect(handles.single.held, ['aaaa', 'ok', 'dd', 'ok']);
  });
}
