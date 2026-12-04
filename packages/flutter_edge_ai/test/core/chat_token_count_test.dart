// How InferenceChat counts the tokens it holds and when it trims (#821): the
// user's text and every image are counted, the same figure is taken off when
// a message is dropped, and a message that would reach the limit trims before
// it is sent. One token per character, so every number below is a length.
// Turns run streamed unless a test says otherwise.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/structured/structured_session.dart'
    show StructuredSession;
import 'package:flutter_test/flutter_test.dart';

final _image = Uint8List.fromList([1, 2, 3]);
const _user = Message(text: 'u', isUser: true);

/// A session that counts one token per character and records what it gets.
final class _Session extends InferenceModelSession with RawSdkResponseSession {
  _Session(this.reply, {this.chunks, this.raw});

  /// When set, the turn streams these instead of [reply] in one piece.
  final List<String>? chunks;

  /// What an SDK that parses tool calls itself reports for the turn.
  final String? raw;

  @override
  String? get lastRawResponse => raw;

  /// What the next turn answers.
  String reply;

  /// When set, the next turn fails with it before any text.
  Object? failWith;

  /// When set, the next turn streams its chunks and then fails with it.
  Object? failAfterChunks;

  /// When it returns true for a text, sizeInTokens fails on it.
  bool Function(String text)? sizeFails;
  final staged = <Message>[];
  int sizeCalls = 0;
  bool closed = false;

  /// Whether each turn says how it ended, as a structured one needs.
  bool endsTurns = false;

  /// Called with each message the session is given, after it is staged.
  void Function(Message message)? onQuery;

  /// Called when a turn starts.
  void Function()? onTurn;

  void _checkOpen() {
    if (closed) throw StateError('session closed');
  }

  @override
  EngineTurn startTurn() {
    onTurn?.call();
    final failure = failWith;
    failWith = null;
    final late = failAfterChunks;
    failAfterChunks = null;
    if (late != null) {
      return EngineTurn(
        text: () async* {
          yield* Stream.fromIterable(chunks ?? [reply]);
          throw late;
        }(),
        end: null,
      );
    }
    return EngineTurn(
      text: failure == null
          ? Stream.fromIterable(chunks ?? [reply])
          : Stream<String>.error(failure),
      end: endsTurns ? Future.value(TurnEnd.endOfSequence) : null,
    );
  }

  @override
  Stream<String> getResponseAsync() => startTurn().text;

  @override
  Future<String> getResponse() => getResponseAsync().join();

  @override
  Future<int> sizeInTokens(String text) async {
    _checkOpen();
    sizeCalls++;
    if (sizeFails?.call(text) ?? false) throw StateError('count failed');
    return text.length;
  }

  @override
  Future<void> addQueryChunk(Message message) async {
    _checkOpen();
    if (_addFails?.call(message) ?? false) throw StateError('add failed');
    staged.add(message);
    onQuery?.call(message);
  }

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> close() async => closed = true;
}

/// When set, the chats' sessionCreator throws it.
Object? _createFails;

/// When it returns true for a message, a session refuses to stage it.
bool Function(Message message)? _addFails;

/// A chat over [_Session]s that all answer [reply]; [sessions] lists them in
/// the order the chat opened them.
Future<(InferenceChat, List<_Session>)> _chat({
  required int maxTokens,
  String reply = 'bb',
  List<String>? chunks,
  String? raw,
  ChatTurnHooks? hooks,
  List<Tool> tools = const [],
  ModelType modelType = ModelType.gemmaIt,
  ModelFileType fileType = ModelFileType.task,
  bool structured = false,
}) async {
  _createFails = null;
  _addFails = null;
  final sessions = <_Session>[];
  late final _Watch watch;
  final chat = InferenceChat(
    sessionCreator: () async {
      if (_createFails case final error?) throw error;
      final s = _Session(reply, chunks: chunks, raw: raw)
        ..endsTurns = structured;
      s.onQuery = (_) => watch.log.add('session.add');
      sessions.add(s);
      // Core's structured session over the engine's, as openChat builds it.
      return structured
          ? StructuredSession(
              s,
              ResponseFormat.jsonObject() as JsonSchemaResponseFormat,
              engine: _Session,
            )
          : s;
    },
    maxTokens: maxTokens,
    tokenBuffer: 0,
    supportImage: true,
    supportsFunctionCalls: tools.isNotEmpty,
    tools: tools,
    turnHooks: hooks,
    modelType: modelType,
    fileType: fileType,
  );
  watch = _Watch(chat);
  _watches[chat] = watch;
  // Every snapshot of every test holds the window's invariant: the events as
  // they were delivered, and the chat's own at the end.
  addTearDown(() async {
    watch.check(chat.contextWindow, 'the last snapshot');
    expect(watch.problems, isEmpty);
    await watch.cancel();
  });
  await chat.initSession();
  return (chat, sessions);
}

/// What a chat's [InferenceChat.contextWindowChanges] delivered, and the
/// order of what happened around it.
final class _Watch {
  _Watch(InferenceChat chat) {
    _sub = chat.contextWindowChanges.listen((window) {
      events.add(window);
      log.add('event');
      check(window, 'event ${events.length}');
      final change = window.change;
      if (change == null) {
        problems.add('an event without a change');
      } else if ((change.droppedStart == null) != (change.droppedEnd == null)) {
        // One range or none: a half of it says nothing.
        problems.add('event ${events.length}: droppedStart/droppedEnd differ');
      }
    });
  }

  late final StreamSubscription<ChatContextWindow> _sub;
  final events = <ChatContextWindow>[];

  /// `session.add` for each message a session was given, `event` for each
  /// event; a test adds its own marks.
  final log = <String>[];
  final problems = <String>[];

  Future<void> cancel() => _sub.cancel();

  /// The invariant of every snapshot: a known start is one contiguous
  /// suffix of the history.
  void check(ChatContextWindow w, String where) {
    final start = w.start;
    if (w.isKnown != (start != null)) problems.add('$where: isKnown');
    if (start == null) {
      if (w.messages != null || w.forgotten != null) {
        problems.add('$where: an unknown start has messages');
      }
      return;
    }
    if (start < 0 || start > w.history.length) {
      problems.add('$where: start $start of ${w.history.length}');
      return;
    }
    if (!_same(w.forgotten!, w.history.sublist(0, start))) {
      problems.add('$where: forgotten is not history[0, start)');
    }
    if (!_same(w.messages!, w.history.sublist(start))) {
      problems.add('$where: messages is not history[start..]');
    }
  }

  static bool _same(List<Message> a, List<Message> b) =>
      a.length == b.length &&
      [
        for (var i = 0; i < a.length; i++) identical(a[i], b[i]),
      ].every((x) => x);
}

final _watches = Expando<_Watch>();
_Watch _watchOf(InferenceChat chat) => _watches[chat]!;

/// One streamed turn, the path that counts the reply; its text.
Future<String> _reply(InferenceChat chat) async => [
  await for (final r in chat.generateChatResponseAsync())
    if (r is TextResponse) r.token,
].join();

/// The tokens of what [s] was sent: one per character.
int _held(_Session s) => s.staged.fold<int>(0, (sum, m) => sum + m.text.length);

List<String> _texts(_Session s) => [for (final m in s.staged) m.text];

void main() {
  test('the user\'s text is counted when it is queued', () async {
    final (chat, _) = await _chat(maxTokens: 1024);
    await chat.addQuery(const Message(text: 'hello', isUser: true));
    expect(chat.currentTokens, 5);
    await _reply(chat);
    expect(chat.currentTokens, 5 + 2, reason: 'and the reply after it');
  });

  test('every image is counted, read as the engines read them', () async {
    for (final (message, want) in [
      (Message(text: '', images: [_image, _image], isUser: true), 514),
      (Message(text: '', imageBytes: _image, isUser: true), 257),
      // images, when set, are the message's images; imageBytes is not added.
      (
        Message(text: '', imageBytes: _image, images: [_image], isUser: true),
        257,
      ),
      (Message(text: 'ab', images: [_image], isUser: true), 2 + 257),
    ]) {
      final (chat, _) = await _chat(maxTokens: 1024);
      await chat.addQuery(message);
      expect(chat.currentTokens, want, reason: '$message');
    }
  });

  test('the tools prompt is counted once, when it is sent', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    final (chat, _) = await _chat(maxTokens: 100000, tools: [tool]);
    await chat.addQuery(const Message(text: 'hi', isUser: true));
    expect(chat.currentTokens, chat.createToolsPrompt().length + 2);
  });

  test('a message that would reach the limit trims before it is sent, and a '
      'dropped message takes off what it added', () async {
    // 'a' and its image (258) and the reply 'bb' (2) hold 260 of 300.
    final (chat, sessions) = await _chat(maxTokens: 300);
    await chat.addQuery(Message(text: 'a', imageBytes: _image, isUser: true));
    await _reply(chat);
    expect(chat.currentTokens, 260);

    // 40 more reach 300: the first message is dropped before this one is
    // sent, image included, and the reply is kept.
    final long = 'c' * 40;
    await chat.addQuery(Message(text: long, isUser: true));
    expect(sessions, hasLength(2));
    expect(_texts(sessions.first), [
      'a',
    ], reason: 'the old session never got it');
    expect(_texts(sessions.last), ['bb', long]);
    expect(chat.currentTokens, 2 + 40);
    expect(chat.fullHistory, hasLength(3), reason: 'fullHistory keeps all');
  });

  test('the trim after a reply takes off the same figure', () async {
    // 'a' + image (258), reply 'bb' (2): 260 reaches 260, so the first
    // message is dropped; what is left is the reply alone.
    final (chat, sessions) = await _chat(maxTokens: 260);
    await chat.addQuery(Message(text: 'a', imageBytes: _image, isUser: true));
    await _reply(chat);
    expect(sessions, hasLength(2));
    expect(_texts(sessions.last), ['bb']);
    expect(chat.currentTokens, 2);
  });

  test('messages queued for the coming turn are never dropped, and a failed '
      'turn after the trim takes back exactly its own', () async {
    final (chat, sessions) = await _chat(maxTokens: 21);
    await chat.addQuery(const Message(text: 'aa', isUser: true));
    await _reply(chat); // 'bb': 4 of 21
    final queued = 'c' * 15;
    await chat.addQueryChunk(Message(text: queued, isUser: true)); // 19
    // 5 more reach 24: dropping 'aa' leaves 22, still at the limit, so 'bb'
    // goes too; the queued chunk, which would have gone next, stays.
    await chat.addQueryChunk(const Message(text: 'ddddd', isUser: true));
    expect(_texts(sessions.last), [queued, 'ddddd']);
    expect(chat.currentTokens, 20);

    sessions.last.failWith = StateError('engine failed');
    await expectLater(_reply(chat), throwsStateError);
    // Taken back to before the two chunks: the trim took 'aa' and 'bb' from
    // the model's history, fullHistory still has them.
    expect(chat.currentTokens, 0);
    expect([for (final m in chat.fullHistory) m.text], ['aa', 'bb']);

    // The next turn goes out on its own.
    await chat.addQuery(const Message(text: 'e', isUser: true));
    expect(await _reply(chat), 'bb');
    expect(chat.currentTokens, 1 + 2);
  });

  test('a chat whose engine queues messages itself is not counted', () async {
    final (chat, sessions) = await _chat(maxTokens: 2, hooks: _QueueHooks());
    await chat.addQuery(const Message(text: 'hello', isUser: true));
    expect(sessions.single.sizeCalls, 0);
    expect(sessions.single.staged, isEmpty);
    expect(chat.currentTokens, 0);
  });

  test(
    'the blocking path counts its reply, and the next message trims',
    () async {
      final (chat, sessions) = await _chat(maxTokens: 20);
      final q = 'q' * 4;
      for (var i = 0; i < 3; i++) {
        await chat.addQuery(Message(text: q, isUser: true));
        await chat.generateChatResponse();
      }
      // Three questions (4) and three replies (2).
      expect(chat.currentTokens, 18);
      expect(sessions, hasLength(1));

      // 4 more reach 22: the first question goes before this one is sent.
      await chat.addQuery(Message(text: q, isUser: true));
      expect(sessions, hasLength(2));
      expect(_texts(sessions.last), ['bb', q, 'bb', q, 'bb', q]);
      expect(chat.currentTokens, 18);
    },
  );

  test('a message that cannot fit drops nothing; the engine refuses it and '
      'the history stays', () async {
    final (chat, sessions) = await _chat(maxTokens: 30);
    await chat.addQuery(Message(text: 'a' * 10, isUser: true));
    await _reply(chat); // 12 of 30
    // 40 over a limit of 30: dropping all 12 would still not make room.
    await chat.addQuery(Message(text: 'x' * 40, isUser: true));
    expect(sessions, hasLength(1));
    expect(_texts(sessions.single), ['a' * 10, 'x' * 40]);
    expect(chat.currentTokens, 52);

    sessions.single.failWith = const ContextLimitException('too long');
    await expectLater(_reply(chat), throwsA(isA<ContextLimitException>()));
    expect(chat.currentTokens, 12);
    expect([for (final m in chat.fullHistory) m.text], ['a' * 10, 'bb']);
  });

  test('nor does it drop messages queued for the turn to make room', () async {
    final (chat, sessions) = await _chat(maxTokens: 20);
    await chat.addQuery(const Message(text: 'aa', isUser: true));
    await _reply(chat); // 4 of 20
    final queued = 'c' * 15;
    await chat.addQueryChunk(Message(text: queued, isUser: true)); // 19
    // 24: dropping 'aa' and 'bb' leaves 20, still at the limit; only the
    // queued chunk would make room, and it stays.
    await chat.addQueryChunk(const Message(text: 'ddddd', isUser: true));
    expect(sessions, hasLength(1));
    expect(chat.currentTokens, 24);
  });

  test('a replayed history can be trimmed, and a failed turn after it takes '
      'back only its own message', () async {
    final (chat, sessions) = await _chat(maxTokens: 30);
    final replay = [
      for (var i = 0; i < 6; i++) ...[
        const Message(text: 'uuuu', isUser: true),
        const Message(text: 'mm'),
      ],
    ];
    await chat.clearHistory(replayHistory: replay); // 36 of 30
    expect(chat.currentTokens, 36);
    final replayed = sessions.length;

    await chat.addQuery(const Message(text: 'z', isUser: true));
    expect(sessions, hasLength(replayed + 1), reason: 'trimmed before z');
    // 'uuuu', 'mm', 'uuuu' dropped: 26 left, then 'z'.
    expect(chat.currentTokens, 27);

    sessions.last.failWith = StateError('engine failed');
    await expectLater(_reply(chat), throwsStateError);
    expect(chat.currentTokens, 26);
    expect(chat.fullHistory, hasLength(12));
  });

  test('a tool response never loses the call it answers', () async {
    const call = FunctionCallResponse(name: 'get_time', args: {});
    final callMessage = Message.toolCall(text: 'c' * 10, calls: const [call]);
    final response = Message.toolResponse(
      toolName: 'get_time',
      response: {'r': 'x' * 30},
    );
    final (chat, sessions) = await _chat(maxTokens: 40);
    await chat.clearHistory(
      replayHistory: [
        Message(text: 'u' * 10, isUser: true),
        callMessage,
      ],
    ); // 20 of 40
    final replayed = sessions.length;
    // 20 + 38 reach 58: dropping the question leaves 48, over the limit, and
    // the call it would take next is the one being answered: nothing goes.
    await chat.addQueryChunk(response);
    expect(sessions, hasLength(replayed));
    expect(sessions.last.staged.last, same(response));
    expect(
      sessions.last.staged[sessions.last.staged.length - 2].type,
      MessageType.toolCall,
    );
  });

  test('nor the call an earlier response already answered', () async {
    // Two calls, one answered: the second response must find the call too.
    const first = FunctionCallResponse(name: 'a', args: {});
    const second = FunctionCallResponse(name: 'b', args: {});
    final (chat, sessions) = await _chat(maxTokens: 40);
    await chat.clearHistory(
      replayHistory: [
        Message(text: 'u' * 10, isUser: true),
        Message.toolCall(text: 'c' * 10, calls: const [first, second]),
        Message.toolResponse(toolName: 'a', response: {'r': 'x'}),
      ],
    ); // 10 + 10 + 9 = 29 of 40
    final replayed = sessions.length;
    final answer = Message.toolResponse(
      toolName: 'b',
      response: {'r': 'y' * 20},
    );
    // 29 + 28 reach 57: dropping the question leaves 47, over the limit, and
    // the call with its first response is all that is left to drop.
    await chat.addQueryChunk(answer);
    expect(sessions, hasLength(replayed));
    expect(sessions.last.staged.last, same(answer));
  });

  test('a trim drops a tool call together with its responses', () async {
    const call = FunctionCallResponse(name: 'get_time', args: {});
    final (chat, sessions) = await _chat(maxTokens: 30);
    await chat.clearHistory(
      replayHistory: [
        Message(text: 'u' * 5, isUser: true),
        Message.toolCall(text: 'c' * 5, calls: const [call]),
        Message.toolResponse(toolName: 'get_time', response: {'r': 'x'}),
        Message(text: 'v' * 5, isUser: true),
        const Message(text: 'bb'),
      ],
    ); // 5 + 5 + 9 + 5 + 2 = 26 of 30
    final w = 'w' * 12;
    await chat.addQuery(Message(text: w, isUser: true));
    // Dropping 'uuuuu' leaves 33 with 'w'; the call and its response go
    // together, which leaves 19: the rebuilt session starts with no orphan.
    expect(_texts(sessions.last), ['v' * 5, 'bb', w]);
    expect(chat.currentTokens, 19);
  });

  test('the tools prompt is sized before anything is sent', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    final (chat, sessions) = await _chat(maxTokens: 100000, tools: [tool]);
    final prompt = chat.createToolsPrompt();
    sessions.single.sizeFails = (text) => text == prompt;
    await expectLater(
      chat.addQuery(const Message(text: 'hi', isUser: true)),
      throwsStateError,
    );
    expect(sessions.single.staged, isEmpty, reason: 'nothing was sent');
    expect(chat.currentTokens, 0);

    sessions.single.sizeFails = null;
    await chat.addQuery(const Message(text: 'hi', isUser: true));
    expect(_texts(sessions.single), [prompt, 'hi']);
    expect(chat.currentTokens, prompt.length + 2);
  });

  test('the tools prompt going out with a message counts toward the room '
      'that message needs', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    final probe = InferenceChat(
      sessionCreator: null,
      maxTokens: 1,
      supportsFunctionCalls: true,
      tools: [tool],
    );
    final p = probe.createToolsPrompt().length;
    // A replayed model message (10) and room for p + 11: 'hi' (2) alone
    // fits, with the prompt sent before it (p) it does not.
    final (chat, sessions) = await _chat(maxTokens: p + 11, tools: [tool]);
    await chat.clearHistory(replayHistory: [Message(text: 'm' * 10)]);
    final replayed = sessions.length;
    await chat.addQuery(const Message(text: 'hi', isUser: true));
    expect(sessions, hasLength(replayed + 1));
    expect(_texts(sessions.last), [chat.createToolsPrompt(), 'hi']);
    expect(chat.currentTokens, p + 2);
  });

  test(
    'Qwen3\'s /no_think is counted, and taken off with its message',
    () async {
      final (chat, sessions) = await _chat(
        maxTokens: 20,
        modelType: ModelType.qwen3,
      );
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      expect(chat.currentTokens, 'hi /no_think'.length);
      await _reply(chat); // 14 of 20
      await chat.addQuery(const Message(text: 'yo', isUser: true));
      // 26: 'hi /no_think' goes; 'bb' and 'yo /no_think' are left.
      expect(_texts(sessions.last), ['bb', 'yo /no_think']);
      expect(chat.currentTokens, 2 + 12);
    },
  );

  test('a session that keeps the transcript is not trimmed by core', () async {
    final (chat, sessions) = await _chat(
      maxTokens: 5,
      hooks: _TranscriptHooks(),
    );
    await chat.clearHistory(
      replayHistory: [const Message(text: 'aaaa', isUser: true)],
    );
    final replayed = sessions.length;
    await chat.addQuery(const Message(text: 'bbbb', isUser: true)); // 8 of 5
    expect(sessions, hasLength(replayed));
  });

  test('a count that fails inside the trim changes nothing', () async {
    final (chat, sessions) = await _chat(maxTokens: 10);
    await chat.addQuery(const Message(text: 'aa', isUser: true));
    await _reply(chat); // 4 of 10
    sessions.single.sizeFails = (text) => text == 'aa';
    final x = 'x' * 7;
    await expectLater(
      chat.addQuery(Message(text: x, isUser: true)),
      throwsStateError,
    );
    expect(sessions, hasLength(1));
    expect(chat.currentTokens, 4);

    sessions.single.sizeFails = null;
    await chat.addQuery(Message(text: x, isUser: true));
    expect(_texts(sessions.last), ['bb', x]);
    expect(chat.currentTokens, 2 + 7);
  });

  for (final streamed in [true, false]) {
    final path = streamed ? 'streamed' : 'blocking';
    test('$path: a tool call is counted as the session holds it', () async {
      const tool = Tool(name: 'get_time', description: 'Tells the time');
      const call = '{"name": "get_time", "parameters": {}}';
      final (chat, sessions) = await _chat(
        maxTokens: 100000,
        reply: call,
        tools: [tool],
      );
      await chat.addQuery(const Message(text: 'time?', isUser: true));
      final reply = streamed
          ? await chat.generateChatResponseAsync().last
          : await chat.generateChatResponse();
      expect(reply, isA<FunctionCallResponse>());
      expect(chat.fullHistory.last.type, MessageType.toolCall);
      // The tools prompt and the question, as sent, and the call it holds.
      final held = [
        for (final m in sessions.single.staged) m.text.length,
      ].fold<int>(0, (a, b) => a + b);
      expect(chat.currentTokens, held + call.length);
    });
  }

  test('a blocking tool call whose count fails is not committed', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    const call = '{"name": "get_time", "parameters": {}}';
    final (chat, sessions) = await _chat(
      maxTokens: 100000,
      reply: call,
      tools: [tool],
    );
    await chat.addQuery(const Message(text: 'time?', isUser: true));
    sessions.single.sizeFails = (text) => text == call;
    await expectLater(chat.generateChatResponse(), throwsStateError);
    expect(
      [for (final m in chat.fullHistory) m.type],
      isNot(contains(MessageType.toolCall)),
      reason: 'no call left waiting for an answer',
    );
  });

  group('a rebuild never lands between a call and its response', () {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    const call = '{"name": "get_time", "parameters": {}}';
    final response = Message.toolResponse(
      toolName: 'get_time',
      response: const {'time': '12:00'},
    );
    const old = [
      Message(text: 'an old question', isUser: true),
      Message(text: 'an old answer'),
    ];

    /// A chat over an old exchange the trim may drop, asked a question its
    /// model answers with [call]; [extra] tokens past the count after the
    /// call is the limit.
    Future<(InferenceChat, List<_Session>)> nearLimit(int extra) async {
      Future<(InferenceChat, List<_Session>)> build(int maxTokens) async {
        final (chat, sessions) = await _chat(
          maxTokens: maxTokens,
          reply: call,
          tools: [tool],
        );
        await chat.clearHistory(replayHistory: old);
        await chat.addQuery(const Message(text: 'time?', isUser: true));
        return (chat, sessions);
      }

      final (dry, _) = await build(100000);
      await dry.generateChatResponse();
      return build(dry.currentTokens + extra);
    }

    /// The texts [s] holds, the call and the response next to each other.
    void expectTogether(_Session s) {
      final texts = _texts(s);
      final at = texts.indexOf(call);
      expect(at, greaterThanOrEqualTo(0), reason: 'the call is gone: $texts');
      expect(texts.sublist(at), [call, response.text]);
      expect(texts, isNot(contains(old.first.text)), reason: 'not trimmed');
    }

    test('a streamed call is trimmed with its response, as a blocking '
        'one is', () async {
      final sessionsPerPath = <bool, int>{};
      for (final streamed in [true, false]) {
        final (chat, sessions) = await nearLimit(0);
        if (streamed) {
          await chat.generateChatResponseAsync().drain<void>();
        } else {
          await chat.generateChatResponse();
        }
        await chat.addQueryChunk(response);
        expectTogether(sessions.last);
        sessionsPerPath[streamed] = sessions.length;
      }
      expect(sessionsPerPath[true], sessionsPerPath[false]);
    });

    for (final nextStreamed in [true, false]) {
      final next = nextStreamed ? 'streamed' : 'blocking';
      test('a response queued inside the stream waits for it to end '
          '($next next turn)', () async {
        final (chat, sessions) = await nearLimit(1);
        final reading = sessions.last;
        final responses = <ModelResponse>[];
        await for (final r in chat.generateChatResponseAsync()) {
          responses.add(r);
          if (r is FunctionCallResponse) {
            await chat.addQueryChunk(response);
            expect(sessions.last, same(reading), reason: 'rebuilt mid-stream');
            expect(reading.closed, isFalse);
          }
        }
        expect(responses.single, isA<FunctionCallResponse>());
        expect(chat.fullHistory.last.text, response.text);
        // The next turn runs the trim the response put off.
        if (nextStreamed) {
          await chat.generateChatResponseAsync().drain<void>();
        } else {
          await chat.generateChatResponse();
        }
        expect(reading.closed, isTrue);
        expectTogether(sessions.last);
      });
    }

    test('a deferred trim whose count fails runs again on the retry', () async {
      final (chat, sessions) = await nearLimit(1);
      final reading = sessions.last;
      await for (final r in chat.generateChatResponseAsync()) {
        if (r is FunctionCallResponse) await chat.addQueryChunk(response);
      }
      reading.sizeFails = (_) => true;
      await expectLater(
        chat.generateChatResponseAsync().drain<void>(),
        throwsA(anything),
      );
      expect(reading.closed, isFalse, reason: 'nothing dropped');
      reading.sizeFails = null;
      await chat.generateChatResponseAsync().drain<void>();
      expect(reading.closed, isTrue, reason: 'the retry did not trim');
      expectTogether(sessions.last);
    });

    test('a streamed turn that fails after a response was queued inside it '
        'is taken back whole', () async {
      // The call completes mid-stream, so the response is queued before the
      // engine fails.
      final (chat, sessions) = await _chat(
        maxTokens: 100000,
        reply: call,
        chunks: ['{"name": "get_time", ', '"parameters": {}}', ' and more'],
        tools: [tool],
      );
      // A failed turn takes back what was queued for it, the question too.
      final before = [...chat.fullHistory];
      await chat.addQuery(const Message(text: 'time?', isUser: true));
      final engineError = StateError('engine failed');
      sessions.last.failAfterChunks = engineError;
      var answered = false;
      await expectLater(() async {
        await for (final r in chat.generateChatResponseAsync()) {
          if (r is FunctionCallResponse) {
            await chat.addQueryChunk(response);
            answered = true;
          }
        }
      }(), throwsA(same(engineError)));
      expect(answered, isTrue);
      expect(chat.fullHistory, before);
      // A second failed turn is taken back the same way, not to a staged
      // point the shorter history no longer reaches.
      final again = StateError('failed again');
      await chat.addQuery(const Message(text: 'and now?', isUser: true));
      sessions.last.failWith = again;
      await expectLater(
        chat.generateChatResponseAsync().drain<void>(),
        throwsA(same(again)),
      );
      expect(chat.fullHistory, before);
    });
  });

  group('a consumer that stops at a streamed call', () {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    for (final (name, chunks, modelType, fileType) in [
      (
        'mid-stream',
        ['{"name": "get_time", ', '"parameters": {}}', ' and more'],
        ModelType.gemmaIt,
        ModelFileType.task,
      ),
      (
        'at the end of the stream',
        ['{"name": "get_time", "parameters": {}}'],
        ModelType.gemmaIt,
        ModelFileType.task,
      ),
      (
        'parsed by the SDK',
        [
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
              '{"name":"get_time","arguments":{}}}]}',
        ],
        ModelType.gemma4,
        ModelFileType.litertlm,
      ),
    ]) {
      test('$name: the call is counted', () async {
        final (chat, sessions) = await _chat(
          maxTokens: 100000,
          reply: chunks.join(),
          chunks: chunks,
          raw: fileType == ModelFileType.litertlm ? chunks.join() : null,
          tools: [tool],
          modelType: modelType,
          fileType: fileType,
        );
        await chat.addQuery(const Message(text: 'time?', isUser: true));
        expect(
          await chat.generateChatResponseAsync().first,
          isA<FunctionCallResponse>(),
        );
        final call = chat.fullHistory.last;
        expect(call.type, MessageType.toolCall);
        expect(chat.currentTokens, _held(sessions.single) + call.text.length);
      });
    }
  });

  group('FunctionGemma counts a call the same streamed and blocking', () {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    const wire =
        '<start_function_call>call:get_time{tz:<escape>CST<escape>}'
        '<end_function_call>';
    for (final (name, chunks) in [
      (
        'in pieces',
        [
          '<start_function_call>',
          'call:get_time',
          '{tz:<escape>CST<escape>}',
          '<end_function_call>',
        ],
      ),
      (
        'prefix with the call',
        [
          '<start_function_call>call:get_time{tz:<escape>CST<escape>}',
          '<end_function_call>',
        ],
      ),
      (
        'prefix as text',
        [
          '<start_function_call>call:get_time',
          '{tz:<escape>CST<escape>}<end_function_call>',
        ],
      ),
      ('one chunk', [wire]),
      // The history keeps the call with its closing tag, the prose before
      // it as neither path's call.
      (
        'no closing tag',
        ['<start_function_call>call:get_time', '{tz:<escape>CST<escape>}'],
      ),
      ('prose before the call', ['Sure. ', wire]),
    ]) {
      test(name, () async {
        final counted = <bool, (int, String)>{};
        for (final streamed in [true, false]) {
          final (chat, _) = await _chat(
            maxTokens: 100000,
            reply: chunks.join(),
            chunks: chunks,
            tools: [tool],
            modelType: ModelType.functionGemma,
          );
          await chat.addQuery(const Message(text: 'time?', isUser: true));
          final before = chat.currentTokens;
          final reply = streamed
              ? await chat.generateChatResponseAsync().last
              : await chat.generateChatResponse();
          expect(reply, isA<FunctionCallResponse>());
          final kept = chat.fullHistory.last;
          expect(kept.type, MessageType.toolCall);
          counted[streamed] = (chat.currentTokens - before, kept.text);
        }
        expect(counted[true], counted[false]);
        expect(counted[true]!.$2, wire);
      });
    }
  });

  test('streamed: a {"message": ...} reply is counted', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    final (chat, sessions) = await _chat(
      maxTokens: 100000,
      reply: '{"message": "hi"}',
      tools: [tool],
    );
    await chat.addQuery(const Message(text: 'time?', isUser: true));
    await chat.generateChatResponseAsync().drain<void>();
    expect(chat.fullHistory.last.text, 'hi');
    expect(chat.currentTokens, _held(sessions.single) + 2);
  });

  test('streamed: a call that arrives in two chunks is counted', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    final (chat, sessions) = await _chat(
      maxTokens: 100000,
      chunks: ['{"name": "get_time", ', '"parameters": {}}'],
      tools: [tool],
    );
    await chat.addQuery(const Message(text: 'time?', isUser: true));
    expect(
      await chat.generateChatResponseAsync().last,
      isA<FunctionCallResponse>(),
    );
    final call = chat.fullHistory.last;
    expect(call.type, MessageType.toolCall);
    expect(chat.currentTokens, _held(sessions.single) + call.text.length);
  });

  for (final streamed in [true, false]) {
    final path = streamed ? 'streamed' : 'blocking';
    test('$path: a call the SDK parsed is counted as committed', () async {
      const tool = Tool(name: 'runIntent', description: 'Runs an intent');
      const raw =
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
          '{"name":"runIntent","arguments":{"intent":"x"}}}]}';
      final (chat, sessions) = await _chat(
        maxTokens: 100000,
        reply: raw,
        raw: raw,
        tools: [tool],
        modelType: ModelType.gemma4,
        // Gemma 4 is SDK passthrough on .litertlm and .bin only (#901).
        fileType: ModelFileType.litertlm,
      );
      await chat.addQuery(const Message(text: 'go', isUser: true));
      final reply = streamed
          ? await chat.generateChatResponseAsync().last
          : await chat.generateChatResponse();
      expect(reply, isA<FunctionCallResponse>());
      final call = chat.fullHistory.last;
      expect(call.type, MessageType.toolCall);
      expect(chat.currentTokens, _held(sessions.single) + call.text.length);
    });
  }

  test('a rebuild that fails after a reply is thrown by it and by the next '
      'call', () async {
    final (chat, _) = await _chat(maxTokens: 10);
    await chat.addQuery(const Message(text: 'aa', isUser: true));
    await _reply(chat); // 4 of 10
    await chat.addQuery(const Message(text: 'cccc', isUser: true)); // 8
    final failure = StateError('no session');
    _createFails = failure;
    // The reply reaches 10, and the rebuild after it fails.
    await expectLater(_reply(chat), throwsA(same(failure)));
    _createFails = null;
    await expectLater(
      chat.addQuery(const Message(text: 'y', isUser: true)),
      throwsA(same(failure)),
      reason: 'not the closed session\'s error',
    );
  });

  test('a rebuild that fails in the trim is thrown by every later call, '
      'until clearHistory', () async {
    final (chat, _) = await _chat(maxTokens: 10);
    await chat.addQuery(const Message(text: 'aa', isUser: true));
    await _reply(chat); // 4 of 10
    final failure = StateError('no session');
    _createFails = failure;
    await expectLater(
      chat.addQuery(Message(text: 'x' * 7, isUser: true)),
      throwsA(same(failure)),
    );
    _createFails = null;
    await expectLater(
      chat.addQuery(const Message(text: 'y', isUser: true)),
      throwsA(same(failure)),
      reason: 'not the closed session\'s error',
    );
    await expectLater(chat.generateChatResponse(), throwsA(same(failure)));
    await expectLater(
      chat.generateChatResponseAsync().drain<void>(),
      throwsA(same(failure)),
    );
    await chat.clearHistory();
    await chat.addQuery(const Message(text: 'y', isUser: true));
    expect(chat.currentTokens, 1);
  });

  // The context window (#821, PR 2): which of fullHistory the model holds,
  // and the events that say it moved. Every test of this file also checks
  // the invariant on every snapshot (see _chat's tear-down).
  group('the context window', () {
    const tool = Tool(name: 'get_time', description: 'Tells the time');

    /// 'a' with an image (258) and the reply 'bb' hold 260 of [maxTokens].
    Future<(InferenceChat, List<_Session>)> trimmable(
      int maxTokens, {
      bool structured = false,
    }) async {
      final (chat, sessions) = await _chat(
        maxTokens: maxTokens,
        reply: structured ? '{}' : 'bb',
        structured: structured,
      );
      await chat.addQuery(Message(text: 'a', imageBytes: _image, isUser: true));
      return (chat, sessions);
    }

    /// The indices of [event] as `[droppedStart, droppedEnd)`.
    List<int?> dropped(ChatContextWindow w) => [
      w.change!.droppedStart,
      w.change!.droppedEnd,
    ];

    group('a trim sends one event, before the call that caused it is done', () {
      test('before a turn: before addQueryChunk\'s future', () async {
        final (chat, sessions) = await trimmable(300);
        await _reply(chat);
        final watch = _watchOf(chat);
        expect(watch.events, isEmpty, reason: 'nothing moved yet');
        expect(chat.contextWindow.start, 0);
        watch.log.clear();

        final long = 'c' * 40;
        final done = chat
            .addQueryChunk(Message(text: long, isUser: true))
            .then((_) => watch.log.add('future'));
        await done;
        // The trim replays 'bb' into the new session, tells, and only then
        // does the message go out.
        expect(watch.log, ['session.add', 'event', 'session.add', 'future']);

        final event = watch.events.single;
        expect(event.start, 1);
        expect([for (final m in event.forgotten!) m.text], ['a']);
        expect([for (final m in event.messages!) m.text], ['bb']);
        expect(event.change!.kind, ChatContextWindowChangeKind.trimmed);
        expect(dropped(event), [0, 1]);
        expect(event.change!.tokensBefore, 260);
        expect(event.tokens, 2, reason: 'what the new session holds');
        expect(event.maxTokens, 300);
        expect(_texts(sessions.last), ['bb', long]);

        // The window now: the queued message is in it, the event's was not.
        final now = chat.contextWindow;
        expect(now.start, 1);
        expect([for (final m in now.messages!) m.text], ['bb', long]);
        expect(now.change, isNull, reason: 'a fresh snapshot has no change');
      });

      test('after a streamed reply: before the stream is done', () async {
        final (chat, sessions) = await trimmable(260);
        final watch = _watchOf(chat)..log.clear();
        final done = Completer<void>();
        chat.generateChatResponseAsync().listen(
          (_) {},
          onDone: () {
            watch.log.add('done');
            done.complete();
          },
        );
        await done.future;
        expect(watch.log, ['session.add', 'event', 'done']);
        expect(sessions, hasLength(2));
        final event = watch.events.single;
        expect(event.start, 1);
        expect(event.change!.kind, ChatContextWindowChangeKind.trimmed);
        expect(dropped(event), [0, 1]);
        expect(event.change!.tokensBefore, 260);
        expect([for (final m in event.history) m.text], ['a', 'bb']);
      });

      test('after a structured reply: before the stream is done', () async {
        final (chat, sessions) = await trimmable(260, structured: true);
        final watch = _watchOf(chat)..log.clear();
        final done = Completer<void>();
        chat.generateChatResponseAsync().listen(
          (_) {},
          onDone: () {
            watch.log.add('done');
            done.complete();
          },
        );
        await done.future;
        expect(watch.log, ['session.add', 'event', 'done']);
        expect(sessions, hasLength(2));
        final event = watch.events.single;
        expect(event.start, 1);
        expect(dropped(event), [0, 1]);
        expect(event.change!.kind, ChatContextWindowChangeKind.trimmed);
        expect(event.change!.tokensBefore, 260);
      });

      test('after a streamed {"message": ...} reply: before the stream is '
          'done', () async {
        final p = InferenceChat(
          sessionCreator: null,
          maxTokens: 1,
          supportsFunctionCalls: true,
          tools: [tool],
        ).createToolsPrompt().length;
        // The tools prompt (p), 'a' + image (258) and 'hi' (2).
        final (chat, sessions) = await _chat(
          maxTokens: p + 260,
          reply: '{"message": "hi"}',
          tools: [tool],
        );
        await chat.addQuery(
          Message(text: 'a', imageBytes: _image, isUser: true),
        );
        final watch = _watchOf(chat);
        watch.log.clear();
        final done = Completer<void>();
        chat.generateChatResponseAsync().listen(
          (_) {},
          onDone: () {
            watch.log.add('done');
            done.complete();
          },
        );
        await done.future;
        expect(chat.fullHistory.last.text, 'hi');
        // The rebuild replays the tools prompt, then 'hi'.
        expect(watch.log, ['session.add', 'session.add', 'event', 'done']);
        expect(_texts(sessions.last), [chat.createToolsPrompt(), 'hi']);
        final event = watch.events.single;
        expect(event.start, 1);
        expect(event.change!.kind, ChatContextWindowChangeKind.trimmed);
        expect(event.change!.tokensBefore, p + 260);
        expect(sessions, hasLength(2));
      });

      test('a trim put off by a message queued inside a stream: before the '
          'next turn starts', () async {
        const call = '{"name": "get_time", "parameters": {}}';
        final response = Message.toolResponse(
          toolName: 'get_time',
          response: const {'time': '12:00'},
        );
        Future<(InferenceChat, List<_Session>)> build(int maxTokens) async {
          final (chat, sessions) = await _chat(
            maxTokens: maxTokens,
            reply: call,
            tools: [tool],
          );
          await chat.clearHistory(
            replayHistory: const [
              Message(text: 'an old question', isUser: true),
              Message(text: 'an old answer'),
            ],
          );
          await chat.addQuery(const Message(text: 'time?', isUser: true));
          return (chat, sessions);
        }

        final (dry, _) = await build(100000);
        await dry.generateChatResponse();
        final (chat, sessions) = await build(dry.currentTokens + 1);
        final watch = _watchOf(chat);
        await for (final r in chat.generateChatResponseAsync()) {
          if (r is FunctionCallResponse) await chat.addQueryChunk(response);
        }
        expect(watch.events, isEmpty, reason: 'the trim waits for the stream');
        watch.log.clear();

        await chat.generateChatResponseAsync().first;
        expect(watch.log.first, 'session.add', reason: 'the rebuild replays');
        expect(watch.log, contains('event'));
        final event = watch.events.single;
        expect(event.change!.kind, ChatContextWindowChangeKind.trimmed);
        expect(event.start, 2, reason: 'the old exchange left');
        expect(dropped(event), [0, 2]);
        expect(sessions.length, greaterThan(2));
      });
    });

    group('a single-turn model\'s reset', () {
      test('streamed: before the stream is done', () async {
        final (chat, sessions) = await _chat(
          maxTokens: 1000,
          modelType: ModelType.functionGemma,
        );
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        final watch = _watchOf(chat);
        final done = Completer<void>();
        chat.generateChatResponseAsync().listen(
          (_) {},
          onDone: () {
            watch.log.add('done');
            done.complete();
          },
        );
        await done.future;
        expect(watch.log, ['session.add', 'event', 'done']);
        expect(sessions, hasLength(2));
        final event = watch.events.single;
        expect(event.change!.kind, ChatContextWindowChangeKind.singleTurnReset);
        expect(event.start, 2, reason: 'history.length');
        expect(event.messages, isEmpty);
        expect(dropped(event), [0, 2]);
        expect(event.change!.tokensBefore, 4);
        expect(event.tokens, 0);

        // The next turn starts at the end of the old history.
        await chat.addQuery(const Message(text: 'again', isUser: true));
        final now = chat.contextWindow;
        expect(now.start, 2);
        expect([for (final m in now.messages!) m.text], ['again']);
        expect(watch.events, hasLength(1), reason: 'nothing moved');
      });

      test('blocking: before the future is done', () async {
        final (chat, sessions) = await _chat(
          maxTokens: 1000,
          modelType: ModelType.functionGemma,
        );
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        final watch = _watchOf(chat);
        await chat.generateChatResponse().then((_) => watch.log.add('future'));
        expect(watch.log, ['session.add', 'event', 'future']);
        expect(sessions, hasLength(2));
        final event = watch.events.single;
        expect(event.change!.kind, ChatContextWindowChangeKind.singleTurnReset);
        expect(event.start, 2);
        expect(dropped(event), [0, 2]);
        expect(event.change!.tokensBefore, 4);
      });
    });

    group('clearHistory', () {
      test('sends cleared, with no range of the new history', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat); // trims after the reply: start 1
        final watch = _watchOf(chat);
        expect(watch.events.single.start, 1);
        watch.log.clear();

        await chat.clearHistory();
        expect(watch.log, ['event']);
        final event = watch.events.last;
        expect(event.start, 0);
        expect(event.history, isEmpty);
        expect(event.change!.kind, ChatContextWindowChangeKind.cleared);
        expect(dropped(event), [null, null]);
        expect(event.change!.tokensBefore, 2);
        expect(chat.contextWindow.start, 0);
      });

      test('sends nothing when the window already starts at 0', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        await chat.clearHistory();
        expect(_watchOf(chat).events, isEmpty);
      });

      test('a replay sends one cleared, after the messages are in', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat);
        final watch = _watchOf(chat);
        expect(watch.events.single.start, 1);
        final before = chat.currentTokens;
        watch.log.clear();
        await chat.clearHistory(
          replayHistory: const [
            Message(text: 'uu', isUser: true),
            Message(text: 'v'),
          ],
        );
        expect(watch.events, hasLength(2), reason: 'the trim, then one clear');
        final event = watch.events.last;
        expect(event.change!.kind, ChatContextWindowChangeKind.cleared);
        expect(event.start, 0);
        expect(event.history, hasLength(2), reason: 'after the replay');
        expect(dropped(event), [null, null]);
        expect(event.change!.tokensBefore, before, reason: 'before the clear');
        expect(event.tokens, 3);
        expect(watch.log, ['session.add', 'session.add', 'event']);
        expect(chat.contextWindow.start, 0);
        expect(chat.contextWindow.history, hasLength(2));
      });

      test('a replay that moves nothing sends nothing', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        await chat.clearHistory(
          replayHistory: const [Message(text: 'u', isUser: true)],
        );
        expect(_watchOf(chat).events, isEmpty);
      });

      test(
        'a start the engine moves forward across a clear has no range',
        () async {
          final hooks = _MoveHooks();
          final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
          await chat.addQuery(const Message(text: 'u', isUser: true));
          final watch = _watchOf(chat);
          expect(watch.events, isEmpty, reason: 'start 0 throughout');
          hooks.reported = 2;
          await chat.clearHistory(
            replayHistory: const [
              Message(text: 'm1', isUser: true),
              Message(text: 'm2'),
              Message(text: 'm3', isUser: true),
            ],
          );
          final event = watch.events.single;
          expect(event.start, 2);
          expect(dropped(event), [
            null,
            null,
          ], reason: 'indices of another history');
        },
      );

      test('a clear whose new session fails still says cleared', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat); // trims after the reply: start 1
        final watch = _watchOf(chat);
        expect(watch.events.single.start, 1);
        final before = chat.currentTokens;
        _createFails = StateError('no session');
        await expectLater(chat.clearHistory(), throwsStateError);
        final event = watch.events.last;
        expect(watch.events, hasLength(2));
        expect(event.change!.kind, ChatContextWindowChangeKind.cleared);
        expect(event.start, 0);
        expect(event.history, isEmpty);
        expect(event.change!.tokensBefore, before);
      });

      test('a failed replay whose restart fails still says cleared', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat); // trims after the reply: start 1
        final watch = _watchOf(chat);
        expect(watch.events.single.start, 1);
        // The replay fails on 'boom'; the restart after it cannot open a
        // session.
        _addFails = (m) {
          if (m.text != 'boom') return false;
          _createFails = StateError('no session');
          return true;
        };
        await expectLater(
          chat.clearHistory(
            replayHistory: const [
              Message(text: 'x', isUser: true),
              Message(text: 'boom', isUser: true),
            ],
          ),
          throwsStateError,
        );
        final event = watch.events.last;
        expect(watch.events, hasLength(2));
        expect(event.change!.kind, ChatContextWindowChangeKind.cleared);
        expect(event.start, 0);
        expect(event.history, isEmpty);
      });

      test('a replay that fails starts over, says so once, and the replayed '
          'messages send nothing on the way', () async {
        // The engine says one message is gone once it holds two, as an
        // engine that evicts by itself would.
        late final InferenceChat self;
        final hooks = _ReportHooks(
          (core) => self.fullHistory.length >= 2 ? 1 : core,
        );
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        self = chat;
        final watch = _watchOf(chat);
        await chat.addQuery(const Message(text: 'a', isUser: true));
        await _reply(chat);
        expect(watch.events.single.start, 1, reason: 'the engine\'s');
        final before = chat.currentTokens;
        _addFails = (m) => m.text == 'boom';
        await expectLater(
          chat.clearHistory(
            replayHistory: const [
              Message(text: 'a', isUser: true),
              Message(text: 'b'),
              Message(text: 'boom', isUser: true),
            ],
          ),
          throwsStateError,
        );
        expect(watch.events.map((e) => e.change!.kind), [
          ChatContextWindowChangeKind.engineReported,
          ChatContextWindowChangeKind.cleared,
        ]);
        expect(watch.events.last.start, 0);
        expect(watch.events.last.history, isEmpty);
        expect(watch.events.last.change!.tokensBefore, before);
        expect(chat.contextWindow.start, 0);
        expect(chat.fullHistory, isEmpty);
      });
    });

    test('indices, not texts: a history of equal messages', () async {
      final (chat, _) = await _chat(maxTokens: 20);
      final q = 'q' * 4;
      final watch = _watchOf(chat);
      for (var i = 0; i < 3; i++) {
        await chat.addQuery(Message(text: q, isUser: true));
        await chat.generateChatResponse();
      }
      expect(watch.events, isEmpty);
      // 22 reaches the limit: the first question goes.
      await chat.addQuery(Message(text: q, isUser: true));
      var event = watch.events.single;
      expect(event.start, 1);
      expect(dropped(event), [0, 1]);
      expect(event.forgotten, hasLength(1));
      expect(event.messages, hasLength(event.history.length - 1));

      // Twice the same texts: the next trim drops by position again.
      await chat.generateChatResponse();
      await chat.addQuery(Message(text: q, isUser: true));
      event = watch.events.last;
      expect(watch.events, hasLength(2));
      expect(event.start, greaterThan(1));
      expect(dropped(event), [1, event.start]);
      expect(event.forgotten!.length, event.start);
      expect(
        [for (final m in event.history) m.text].where((t) => t == q),
        hasLength(4),
      );
    });

    test('neither /no_think nor the tools prompt is in messages; the tools '
        'prompt is in the session, outside the history, survives a trim and '
        'is counted', () async {
      final probe = InferenceChat(
        sessionCreator: null,
        maxTokens: 1,
        supportsFunctionCalls: true,
        tools: [tool],
        modelType: ModelType.qwen3,
      );
      final prompt = probe.createToolsPrompt();
      final p = prompt.length;
      final (chat, sessions) = await _chat(
        maxTokens: p + 40,
        tools: [tool],
        modelType: ModelType.qwen3,
      );
      final watch = _watchOf(chat);
      await chat.addQuery(Message(text: 'a' * 4, isUser: true));
      expect(_texts(sessions.single), [prompt, '${'a' * 4} /no_think']);
      expect(chat.currentTokens, p + 4 + ' /no_think'.length);
      expect(
        [for (final m in chat.fullHistory) m.text],
        ['a' * 4],
        reason: 'the tools prompt is not history',
      );
      expect([for (final m in chat.contextWindow.messages!) m.text], ['a' * 4]);
      expect(chat.currentTokens, greaterThan(p), reason: 'counted');

      // Fill the window until the oldest goes.
      await _reply(chat);
      await chat.addQuery(Message(text: 'c' * 4, isUser: true));
      await _reply(chat);
      await chat.addQuery(Message(text: 'd' * 4, isUser: true));
      final event = watch.events.single;
      expect(event.start, greaterThan(0));
      expect(event.history.map((m) => m.text), isNot(contains(prompt)));
      for (final m in [...event.messages!, ...event.forgotten!]) {
        expect(m.text, isNot(contains('/no_think')));
        expect(m.text, isNot(prompt));
      }
      // The tools prompt leads the new session; then the messages in
      // history order, as the model received them.
      final held = _texts(sessions.last);
      expect(held.first, prompt);
      expect(held.skip(1).map((t) => t.replaceAll(' /no_think', '')).toList(), [
        for (final m in chat.contextWindow.messages!) m.text,
      ]);
      expect(
        chat.currentTokens,
        _held(sessions.last),
        reason: 'the prompt is counted after a rebuild too',
      );
    });

    group('prefix: true is an ordinary message', () {
      // ignore_for_file: deprecated_member_use_from_same_package
      test(
        'kept at its position, counted, trimmed away and not replayed',
        () async {
          final (chat, sessions) = await _chat(maxTokens: 300);
          final watch = _watchOf(chat);
          // [pinned, image message]: the flag changes nothing about either.
          await chat.addQueryChunk(
            const Message(text: 'pinned', isUser: true),
            false,
            true,
          );
          await chat.addQueryChunk(
            Message(text: 'a', imageBytes: _image, isUser: true),
          );
          expect([for (final m in chat.fullHistory) m.text], ['pinned', 'a']);
          expect(chat.currentTokens, 6 + 258);
          await _reply(chat);
          // 'pinned' (6), 'a' (258), 'bb' (2); 40 more reach 300: the oldest go.
          final long = 'c' * 40;
          await chat.addQuery(Message(text: long, isUser: true));
          final event = watch.events.single;
          expect(event.start, 2, reason: 'pinned and a left, in order');
          expect([for (final m in event.forgotten!) m.text], ['pinned', 'a']);
          expect(_texts(sessions.last), ['bb', long]);
          expect(_texts(sessions.last), isNot(contains('pinned')));
        },
      );

      test('replayed in order: not moved to the front', () async {
        final (chat, sessions) = await _chat(maxTokens: 300);
        await chat.addQuery(
          Message(text: 'a', imageBytes: _image, isUser: true),
        );
        await _reply(chat);
        await chat.addQueryChunk(
          const Message(text: 'pinned', isUser: true),
          false,
          true,
        );
        // 'a' (258), 'bb', 'pinned' (6) and 40: only 'a' goes.
        final long = 'c' * 40;
        await chat.addQuery(Message(text: long, isUser: true));
        expect(_texts(sessions.last), ['bb', 'pinned', long]);
        expect(chat.contextWindow.start, 1);
        expect(
          [for (final m in chat.contextWindow.messages!) m.text],
          ['bb', 'pinned', long],
        );
      });

      test('a failed turn that staged one takes it back whole', () async {
        final (chat, sessions) = await _chat(maxTokens: 300);
        await chat.addQuery(
          Message(text: 'a', imageBytes: _image, isUser: true),
        );
        await _reply(chat); // 260
        final before = [...chat.fullHistory];
        await chat.addQueryChunk(
          const Message(text: 'pinned', isUser: true),
          false,
          true,
        );
        sessions.last.failWith = StateError('engine failed');
        await expectLater(_reply(chat), throwsStateError);
        expect(chat.fullHistory, before);
        expect(chat.currentTokens, 260);
        // Nothing of it is left to replay: the next trim rebuilds without it.
        final long = 'c' * 40;
        await chat.addQuery(Message(text: long, isUser: true));
        expect(_texts(sessions.last), ['bb', long]);
      });

      test('a saved history replays it as an ordinary message', () async {
        final (chat, sessions) = await _chat(maxTokens: 1000);
        await chat.addQueryChunk(
          const Message(text: 'pinned', isUser: true),
          false,
          true,
        );
        await _reply(chat);
        final saved = [...chat.fullHistory];
        await chat.clearHistory(replayHistory: saved);
        expect(_texts(sessions.last), ['pinned', 'bb']);
        expect(chat.fullHistory, saved);
      });
    });

    test('messages round-trip through the codec and clearHistory', () async {
      Future<(InferenceChat, List<_Session>)> build() =>
          _chat(maxTokens: 300, modelType: ModelType.qwen3);
      final (chat, sessions) = await build();
      await chat.addQuery(Message(text: 'a', imageBytes: _image, isUser: true));
      await _reply(chat);
      await chat.addQuery(Message(text: 'c' * 40, isUser: true));
      await _reply(chat);
      final window = chat.contextWindow;
      expect(window.start, 1);

      const codec = MessageTranscriptCodec();
      final json = jsonDecode(jsonEncode(await codec.encode(window.history)));
      final saved = await codec.decode(json);
      // After a restart: a new chat, the saved history from the saved start.
      final (restored, restoredSessions) = await build();
      await restored.clearHistory(replayHistory: saved.sublist(window.start!));

      expect(
        [for (final m in restored.fullHistory) m.text],
        [for (final m in window.messages!) m.text],
      );
      expect(
        _texts(restoredSessions.last),
        [..._texts(sessions.last), 'bb'],
        reason:
            'the same window (the last reply came from the session), '
            'one /no_think each',
      );
      expect(restored.contextWindow.start, 0);
    });

    group('no event when nothing was dropped', () {
      test('a rebuild that dropped nothing', () async {
        // The engine's count is over the limit, core's is not: the session
        // is rebuilt after every reply, from the same history.
        final (chat, sessions) = await _chat(
          maxTokens: 100,
          hooks: _CountHooks(1000),
        );
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        await _reply(chat);
        expect(sessions, hasLength(2), reason: 'rebuilt');
        expect(_texts(sessions.last), ['hi', 'bb']);
        expect(_watchOf(chat).events, isEmpty);
        expect(chat.contextWindow.start, 0);
      });

      test('a message that cannot fit and the refusal of it', () async {
        final (chat, sessions) = await _chat(maxTokens: 30);
        await chat.addQuery(Message(text: 'a' * 10, isUser: true));
        await _reply(chat);
        await chat.addQuery(Message(text: 'x' * 40, isUser: true));
        sessions.single.failWith = const ContextLimitException('too long');
        await expectLater(_reply(chat), throwsA(isA<ContextLimitException>()));
        expect(_watchOf(chat).events, isEmpty);
        expect(chat.contextWindow.start, 0);
      });

      test('a turn that trims nothing', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        await _reply(chat);
        await chat.generateChatResponse().onError(
          (_, _) => const TextResponse(''),
        );
        expect(_watchOf(chat).events, isEmpty);
      });
    });

    group('a failed rebuild sends no event, and the window reads as it is', () {
      test('in the trim before a turn', () async {
        final (chat, _) = await _chat(maxTokens: 10);
        await chat.addQuery(const Message(text: 'aa', isUser: true));
        await _reply(chat); // 4 of 10
        final watch = _watchOf(chat);
        _createFails = StateError('no session');
        await expectLater(
          chat.addQuery(Message(text: 'x' * 7, isUser: true)),
          throwsStateError,
        );
        expect(watch.events, isEmpty);
        expect(chat.contextWindow.start, 1, reason: 'what it dropped');
        _createFails = null;
        await chat.clearHistory();
        expect(
          watch.events.single.change!.kind,
          ChatContextWindowChangeKind.cleared,
        );
        expect(watch.events.single.start, 0);
      });

      test('after a reply', () async {
        final (chat, _) = await _chat(maxTokens: 10);
        await chat.addQuery(const Message(text: 'aa', isUser: true));
        await _reply(chat); // 4 of 10
        await chat.addQuery(const Message(text: 'cccc', isUser: true)); // 8
        final watch = _watchOf(chat);
        _createFails = StateError('no session');
        await expectLater(_reply(chat), throwsStateError); // 10: rebuilds
        expect(watch.events, isEmpty);
        expect(chat.contextWindow.start, greaterThan(0));
        _createFails = null;
        await chat.clearHistory();
        expect(watch.events.single.start, 0);
      });

      for (final streamed in [true, false]) {
        test(
          'a single-turn reset (${streamed ? 'streamed' : 'blocking'})',
          () async {
            final (chat, _) = await _chat(
              maxTokens: 1000,
              modelType: ModelType.functionGemma,
            );
            await chat.addQuery(const Message(text: 'hi', isUser: true));
            final watch = _watchOf(chat);
            _createFails = StateError('no session');
            await expectLater(
              streamed
                  ? chat.generateChatResponseAsync().drain<void>()
                  : chat.generateChatResponse(),
              throwsStateError,
            );
            expect(watch.events, isEmpty);
            expect(chat.contextWindow.start, 2);
            _createFails = null;
            await chat.clearHistory();
            expect(watch.events.single.start, 0);
          },
        );
      }
    });

    group('an engine\'s own value', () {
      late _ReportHooks hooks;
      int? evicted;

      Future<InferenceChat> reporting({bool queues = false}) async {
        evicted = null;
        hooks = queues
            ? _QueueReportHooks((core) => evicted ?? core)
            : _ReportHooks((core) => evicted ?? core);
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        await chat.addQuery(const Message(text: 'u1', isUser: true));
        await _reply(chat);
        await chat.addQuery(const Message(text: 'u2', isUser: true));
        return chat;
      }

      void expectReported(_Watch watch) {
        final event = watch.events.single;
        expect(event.change!.kind, ChatContextWindowChangeKind.engineReported);
        expect(event.start, 1);
        expect(dropped(event), [0, 1]);
      }

      test('after a message queued the core way', () async {
        final chat = await reporting();
        final watch = _watchOf(chat)..log.clear();
        evicted = 1;
        await chat.addQuery(const Message(text: 'u3', isUser: true));
        expectReported(watch);
        expect(watch.log, ['session.add', 'event']);
      });

      test('after a message the engine queued', () async {
        final chat = await reporting(queues: true);
        final watch = _watchOf(chat)..log.clear();
        evicted = 1;
        final done = chat
            .addQuery(const Message(text: 'u3', isUser: true))
            .then((_) => watch.log.add('future'));
        await done;
        expectReported(watch);
        expect(watch.log, ['event', 'future']);
      });

      test('after a streamed turn: before the stream is done', () async {
        final chat = await reporting();
        final watch = _watchOf(chat)..log.clear();
        evicted = 1;
        final done = Completer<void>();
        chat.generateChatResponseAsync().listen(
          (_) {},
          onDone: () {
            watch.log.add('done');
            done.complete();
          },
        );
        await done.future;
        expectReported(watch);
        expect(watch.log, ['event', 'done']);
      });

      test('after a blocking turn: before the future is done', () async {
        final chat = await reporting();
        final watch = _watchOf(chat)..log.clear();
        evicted = 1;
        await chat.generateChatResponse().then((_) => watch.log.add('future'));
        expectReported(watch);
        expect(watch.log, ['event', 'future']);
      });

      test('after a turn the engine ran (streamed and blocking)', () async {
        for (final streamed in [true, false]) {
          evicted = null;
          final hooked = _ReportHooks((core) => evicted ?? core, runs: true);
          final (chat, _) = await _chat(maxTokens: 1000, hooks: hooked);
          await chat.addQuery(const Message(text: 'u1', isUser: true));
          await chat.addQuery(const Message(text: 'u2', isUser: true));
          final watch = _watchOf(chat)..log.clear();
          evicted = 1;
          final done = Completer<void>();
          if (streamed) {
            chat.generateChatResponseAsync().listen(
              (_) {},
              onDone: () {
                watch.log.add('done');
                done.complete();
              },
            );
          } else {
            unawaited(
              chat.generateChatResponse().then((_) {
                watch.log.add('done');
                done.complete();
              }),
            );
          }
          await done.future;
          expectReported(watch);
          expect(watch.log, ['event', 'done'], reason: 'streamed: $streamed');
        }
      });

      test('core\'s value goes to the hook; null when the engine keeps the '
          'transcript', () async {
        final chat = await reporting();
        expect(hooks.coreStarts, isNotEmpty);
        expect(hooks.coreStarts, everyElement(0));
        await chat.addQuery(const Message(text: 'u4', isUser: true));
        expect(hooks.coreStarts.last, 0);

        final owned = [
          const Message(text: 'm1', isUser: true),
          const Message(text: 'm2'),
          const Message(text: 'm3', isUser: true),
        ];
        final transcript = _ReportHooks((core) => core, transcript: owned);
        final (other, _) = await _chat(maxTokens: 1000, hooks: transcript);
        await other.addQuery(const Message(text: 'u', isUser: true));
        await _reply(other);
        expect(transcript.coreStarts, isNotEmpty);
        expect(transcript.coreStarts, everyElement(isNull));
        expect(other.contextWindow.start, isNull);
        expect(other.contextWindow.history, owned, reason: 'the transcript');
        expect(_watchOf(other).events, isEmpty);
      });

      test(
        'an engine that keeps the transcript may report its own start',
        () async {
          final owned = [
            const Message(text: 'm1', isUser: true),
            const Message(text: 'm2'),
            const Message(text: 'm3', isUser: true),
          ];
          int? reported;
          final hooks = _ReportHooks((core) => reported, transcript: owned);
          final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
          await chat.addQuery(const Message(text: 'u', isUser: true));
          expect(_watchOf(chat).events, isEmpty, reason: 'unknown to unknown');
          reported = 2;
          await chat.addQuery(const Message(text: 'u', isUser: true));
          final event = _watchOf(chat).events.single;
          expect(event.start, 2);
          expect([for (final m in event.messages!) m.text], ['m3']);
          expect(dropped(event), [null, null], reason: 'from unknown');
          // And back to unknown: a change too.
          reported = null;
          await chat.addQuery(const Message(text: 'u', isUser: true));
          expect(_watchOf(chat).events.last.start, isNull);
          expect(_watchOf(chat).events.last.messages, isNull);
          expect(_watchOf(chat).events, hasLength(2));
        },
      );

      test('a trim the engine also moved is the engine\'s report', () async {
        var extra = 0;
        final (chat, _) = await _chat(
          maxTokens: 300,
          hooks: _ReportHooks((core) => core == null ? null : core + extra),
        );
        await chat.addQuery(
          Message(text: 'a', imageBytes: _image, isUser: true),
        );
        await _reply(chat); // 260 of 300, 'bb' too
        extra = 1;
        await chat.addQuery(Message(text: 'c' * 40, isUser: true)); // trims 'a'
        final event = _watchOf(chat).events.single;
        expect(event.change!.kind, ChatContextWindowChangeKind.engineReported);
        expect(event.start, 2, reason: 'core dropped 1, the engine 1 more');
        expect(dropped(event), [0, 2]);
      });

      test('an engine that reports unknown: no start, no events', () async {
        final (chat, _) = await _chat(
          maxTokens: 260,
          hooks: _ReportHooks((_) => null),
        );
        await chat.addQuery(
          Message(text: 'a', imageBytes: _image, isUser: true),
        );
        await _reply(chat); // trims after the reply
        final window = chat.contextWindow;
        expect(window.start, isNull);
        expect(window.isKnown, isFalse);
        expect(window.messages, isNull);
        expect(window.forgotten, isNull);
        expect(window.history, hasLength(2));
        expect(_watchOf(chat).events, isEmpty);
      });

      test('a start outside the history is unknown, and said once', () async {
        final lines = <String>[];
        await runZoned(
          () async {
            final (chat, _) = await _chat(
              maxTokens: 1000,
              hooks: _ReportHooks((_) => 99),
            );
            await chat.addQuery(const Message(text: 'u', isUser: true));
            await chat.addQuery(const Message(text: 'v', isUser: true));
            expect(chat.contextWindow.start, isNull);
          },
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => lines.add(line),
          ),
        );
        expect(
          lines.where((l) => l.contains('treated as unknown')),
          hasLength(1),
        );
      });

      test('a first read that failed: the next good one is the baseline, '
          'with no event', () async {
        await runZoned(() async {
          var calls = 0;
          final (chat, _) = await _chat(
            maxTokens: 1000,
            hooks: _ReportHooks((core) {
              // The engine cannot answer at initSession or at the first
              // message's baseline read, then can.
              if (++calls <= 2) throw StateError('not ready');
              return core;
            }),
          );
          final watch = _watchOf(chat);
          await chat.addQuery(const Message(text: 'u', isUser: true));
          await _reply(chat);
          expect(chat.contextWindow.start, 0);
          expect(watch.events, isEmpty, reason: 'the start never moved');
        }, zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}));
      });

      test('a check asks for the engine\'s transcript once', () async {
        final hooks = _CountingHooks();
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        _watchOf(chat);
        hooks.historyCalls = 0;
        hooks.startCalls = 0;
        await chat.addQuery(const Message(text: 'u', isUser: true));
        // One check: the baseline is already read, one sync after the message.
        expect(hooks.startCalls, 1);
        expect(hooks.historyCalls, 1);
      });

      test('an event and contextWindow read the transcript once: history and '
          'start come from the same read', () async {
        final hooks = _GrowingHooks();
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        final watch = _watchOf(chat);
        var calls = hooks.historyCalls;
        await chat.addQuery(const Message(text: 'u', isUser: true));
        expect(hooks.historyCalls, calls + 1);
        final event = watch.events.single;
        expect(event.start, event.history.length - 1);

        calls = hooks.historyCalls;
        final window = chat.contextWindow;
        expect(hooks.historyCalls, calls + 1);
        expect(window.start, window.history.length - 1);
      });

      test('a hook that throws does not break the turn; reading the window '
          'throws', () async {
        final lines = <String>[];
        await runZoned(
          () async {
            var fail = false;
            final (chat, _) = await _chat(
              maxTokens: 1000,
              hooks: _ReportHooks((core) {
                if (fail) throw StateError('hook failed');
                return core;
              }),
            );
            fail = true;
            await chat.addQuery(const Message(text: 'u', isUser: true));
            await _reply(chat);
            expect(chat.fullHistory, hasLength(2));
            expect(() => chat.contextWindow, throwsStateError);
            fail = false;
          },
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => lines.add(line),
          ),
        );
        expect(
          lines.any((l) => l.contains('could not read the context')),
          isTrue,
        );
      });

      test('the default hook returns core\'s value', () async {
        final (_, sessions) = await _chat(maxTokens: 1000);
        expect(
          ChatTurnHooks().contextWindowStart(sessions.single, coreStart: 3),
          3,
        );
        expect(
          ChatTurnHooks().contextWindowStart(sessions.single, coreStart: null),
          isNull,
        );
      });
    });

    group('the baseline is read before the first change', () {
      final owned = [
        const Message(text: 'm1', isUser: true),
        const Message(text: 'm2'),
        const Message(text: 'm3', isUser: true),
      ];

      test('at initSession: the first engine report is an event', () async {
        // Unknown at the start, 2 from the first message on: the first change
        // is not lost to a baseline read after it.
        final hooks = _MoveHooks(transcript: owned);
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        hooks.reported = 2;
        await chat.addQuery(const Message(text: 'u', isUser: true));
        final event = _watchOf(chat).events.single;
        expect(event.start, 2);
        expect(event.change!.kind, ChatContextWindowChangeKind.engineReported);
        expect(dropped(event), [null, null], reason: 'from unknown');
      });

      test(
        'a baseline outside the history is unknown, as a start is',
        () async {
          final lines = <String>[];
          await runZoned(
            () async {
              final hooks = _MoveHooks()..reported = 99;
              final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
              await chat.addQuery(const Message(text: 'u', isUser: true));
              expect(chat.contextWindow.start, isNull);
              expect(
                _watchOf(chat).events,
                isEmpty,
                reason: 'unknown before and after is no change',
              );
            },
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => lines.add(line),
            ),
          );
          expect(
            lines.where((l) => l.contains('treated as unknown')),
            hasLength(1),
          );
        },
      );

      // A chat given its session directly, as a test or a subclass builds one:
      // nothing runs initSession, so every way in must read the baseline
      // itself, before the engine's value changes inside the call. The engine
      // says 1 until then and 2 after.
      for (final (name, queues, runs, op)
          in <(String, bool, bool, Future<void> Function(InferenceChat))>[
            ('addQueryChunk', false, false, (c) => c.addQuery(_user)),
            (
              'addQueryChunk the engine queues',
              true,
              false,
              (c) => c.addQuery(_user),
            ),
            (
              'generateChatResponse',
              false,
              false,
              (c) => c.generateChatResponse(),
            ),
            ('generateChatResponseAsync', false, false, (c) => _reply(c)),
            (
              'generateChatResponse the engine runs',
              false,
              true,
              (c) => c.generateChatResponse(),
            ),
            (
              'generateChatResponseAsync the engine runs',
              false,
              true,
              (c) => c.generateChatResponseAsync().drain<void>(),
            ),
            ('clearHistory', false, false, (c) => c.clearHistory()),
          ]) {
        test('on its own: $name', () async {
          final hooks = _MoveHooks(
            transcript: owned,
            queues: queues,
            runs: runs,
          )..reported = 1;
          void flip() => hooks.reported = 2;
          hooks.onQueue = flip;
          hooks.onRun = flip;
          final first = _Session('bb')
            ..onQuery = ((_) => flip())
            ..onTurn = flip;
          final chat = InferenceChat(
            sessionCreator: () async {
              flip();
              return _Session('bb');
            },
            maxTokens: 1000,
            tokenBuffer: 0,
            turnHooks: hooks,
          )..session = first;
          final watch = _Watch(chat);
          await op(chat);
          await watch.cancel();
          expect(watch.problems, isEmpty);
          final event = watch.events.single;
          expect(event.start, 2);
          // A clear starts a new history, whose indices are not the old one's.
          expect(
            dropped(event),
            name == 'clearHistory' ? [null, null] : [1, 2],
            reason: 'from what it was before',
          );
        });
      }
    });

    group('tokensBefore is the count before the change', () {
      /// [act] moves the engine's start to 1 from a chat holding three
      /// messages; the event's tokensBefore is what [InferenceChat.currentTokens]
      /// said before the call, and its tokens what it says after.
      Future<void> expectBefore(
        _MoveHooks hooks,
        Future<void> Function(InferenceChat) act,
      ) async {
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        await chat.addQuery(const Message(text: 'u1', isUser: true));
        await _reply(chat);
        await chat.addQuery(const Message(text: 'u2', isUser: true));
        final watch = _watchOf(chat)..log.clear();
        hooks.reported = 1;
        final before = chat.currentTokens;
        await act(chat);
        final event = watch.events.single;
        expect(event.start, 1);
        expect(event.change!.tokensBefore, before);
        expect(event.tokens, isNot(before), reason: 'the call changed it');
        expect(event.tokens, chat.currentTokens);
      }

      test('a message queued the core way', () async {
        await expectBefore(
          _MoveHooks(),
          (c) => c.addQuery(const Message(text: 'u3', isUser: true)),
        );
      });

      test('a message the engine queued', () async {
        final hooks = _MoveHooks(queues: true)..tokens = 10;
        hooks.onQueue = () => hooks.tokens = hooks.tokens! + 5;
        await expectBefore(
          hooks,
          (c) => c.addQuery(const Message(text: 'u3', isUser: true)),
        );
      });

      test('a blocking turn', () async {
        await expectBefore(_MoveHooks(), (c) => c.generateChatResponse());
      });

      test('a streamed turn', () async {
        await expectBefore(_MoveHooks(), (c) => _reply(c));
      });

      test('a blocking turn the engine ran', () async {
        final hooks = _MoveHooks(runs: true)..tokens = 10;
        hooks.onRun = () => hooks.tokens = hooks.tokens! + 3;
        await expectBefore(hooks, (c) => c.generateChatResponse());
      });

      test('a streamed turn the engine ran', () async {
        final hooks = _MoveHooks(runs: true)..tokens = 10;
        hooks.onRun = () => hooks.tokens = hooks.tokens! + 3;
        await expectBefore(
          hooks,
          (c) => c.generateChatResponseAsync().drain<void>(),
        );
      });

      for (final (name, error, printed) in [
        (
          'a closed session (StateError): core\'s count, quietly',
          StateError('closed'),
          false,
        ),
        (
          'any other failure: core\'s count, printed',
          UnsupportedError('x'),
          true,
        ),
      ]) {
        test('a count that fails: $name', () async {
          final lines = <String>[];
          await runZoned(
            () async {
              final hooks = _FailingCountHooks();
              final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
              await chat.addQuery(const Message(text: 'u', isUser: true));
              await _reply(chat);
              hooks.error = error;
              // Read only for the event's tokensBefore; the clear goes on.
              await chat.clearHistory();
              await chat.clearHistory();
              expect(chat.fullHistory, isEmpty);
              hooks.error = null;
            },
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => lines.add(line),
            ),
          );
          expect(
            lines.where((l) => l.contains('could not read the token count')),
            hasLength(printed ? 1 : 0),
            reason: 'printed once per chat',
          );
        });
      }
    });

    group('a closed chat reads nothing from the engine', () {
      test(
        'not on its way through clearHistory, a message or a turn',
        () async {
          final hooks = _MoveHooks();
          final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
          await chat.close();
          final reads = hooks.coreStarts.length;
          await chat.clearHistory(); // may still start over
          await chat.addQuery(const Message(text: 'u', isUser: true));
          await chat.generateChatResponse();
          await _reply(chat);
          expect(hooks.coreStarts, hasLength(reads));
          expect(_watchOf(chat).events, isEmpty);
        },
      );

      test('not when it first meets the engine closed', () async {
        final hooks = _MoveHooks();
        final chat = InferenceChat(
          sessionCreator: () async => _Session('bb'),
          maxTokens: 1000,
          tokenBuffer: 0,
          turnHooks: hooks,
        )..session = _Session('bb');
        await chat.close();
        chat.session = _Session('bb');
        await chat.addQuery(const Message(text: 'u', isUser: true));
        expect(hooks.coreStarts, isEmpty);
      });

      test('not when a rebuild failed', () async {
        final hooks = _MoveHooks();
        final (chat, _) = await _chat(maxTokens: 10, hooks: hooks);
        await chat.close();
        await chat.clearHistory();
        await chat.addQuery(const Message(text: 'aa', isUser: true));
        await _reply(chat); // 4 of 10
        final reads = hooks.coreStarts.length;
        _createFails = StateError('no session');
        await expectLater(
          chat.addQuery(Message(text: 'x' * 7, isUser: true)),
          throwsStateError,
        );
        expect(hooks.coreStarts, hasLength(reads));
      });
    });

    group('a change holds both ends of its range or none', () {
      test('every kind of event', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat); // a trim: both
        await chat.clearHistory(); // a clear: none
        final events = _watchOf(chat).events;
        expect(events, hasLength(2));
        for (final e in events) {
          expect(
            e.change!.droppedStart == null,
            e.change!.droppedEnd == null,
            reason: '${e.change!.kind}',
          );
        }
        expect(dropped(events.first), [0, 1]);
        expect(dropped(events.last), [null, null]);
      });
    });

    test('nobody listening: no copy of the history per message', () async {
      final transcript = _CopyCountingList();
      final hooks = _MoveHooks(transcript: transcript);
      final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
      await _watchOf(chat).cancel();
      transcript.copies = 0;
      for (final reported in [0, 1, 1]) {
        hooks.reported = reported;
        transcript.add(Message(text: 'm$reported', isUser: true));
        await chat.addQuery(const Message(text: 'u', isUser: true));
      }
      expect(transcript.copies, 0, reason: 'a moved start, nobody listening');
      // With a listener and an event, the snapshot is the one copy.
      final seen = <ChatContextWindow>[];
      final sub = chat.contextWindowChanges.listen(seen.add);
      hooks.reported = 2;
      await chat.addQuery(const Message(text: 'u', isUser: true));
      expect(seen, hasLength(1));
      expect(transcript.copies, 1);
      await sub.cancel();
    });

    group('the stream', () {
      test('is broadcast; every listener gets every event', () async {
        final (chat, _) = await trimmable(260);
        expect(chat.contextWindowChanges.isBroadcast, isTrue);
        final second = <ChatContextWindow>[];
        chat.contextWindowChanges.listen(second.add);
        await _reply(chat);
        expect(second, hasLength(1));
        expect(_watchOf(chat).events, hasLength(1));
        expect(second.single, same(_watchOf(chat).events.single));
      });

      test(
        'a listener that throws is reported and does not break the turn',
        () async {
          final lines = <String>[];
          final uncaught = <Object>[];
          final later = <ChatContextWindow>[];
          await runZonedGuarded(
            () async {
              final (chat, sessions) = await trimmable(260);
              chat.contextWindowChanges.listen((_) => throw StateError('mine'));
              chat.contextWindowChanges.listen(later.add);
              await _reply(chat);
              expect(sessions, hasLength(2), reason: 'the rebuild finished');
              expect(chat.fullHistory.last.text, 'bb');
              await chat.addQuery(const Message(text: 'next', isUser: true));
              expect(_texts(sessions.last), ['bb', 'next']);
            },
            (error, _) => uncaught.add(error),
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => lines.add(line),
            ),
          );
          expect(uncaught, isEmpty);
          expect(later, hasLength(1), reason: 'the others still hear it');
          expect(lines.where((l) => l.contains('listener')), hasLength(1));
          expect(lines.single, contains('mine'));
        },
      );

      test('close() closes it, and later changes send nothing', () async {
        final (chat, _) = await trimmable(260);
        var done = false;
        chat.contextWindowChanges.listen((_) {}, onDone: () => done = true);
        await chat.close();
        expect(done, isTrue);
        // The chat may still be used to start over; it only has no events.
        await chat.clearHistory();
        expect(_watchOf(chat).events, isEmpty);
      });

      test('snapshots cannot be changed by a listener', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat);
        final event = _watchOf(chat).events.single;
        expect(
          () => event.history.add(const Message(text: 'x')),
          throwsUnsupportedError,
        );
        expect(() => event.messages!.clear(), throwsUnsupportedError);
        expect(() => event.forgotten!.clear(), throwsUnsupportedError);
      });
    });
  });
}

/// Hooks that queue a message the engine's way, as llama's do.
final class _QueueHooks extends ChatTurnHooks {
  @override
  Future<void>? addQueryChunk(InferenceModelSession session, Message message) =>
      Future.value();
}

/// Counts how often core asks for the engine's transcript and its start.
base class _CountingHooks extends ChatTurnHooks {
  var historyCalls = 0;
  var startCalls = 0;

  @override
  List<Message>? history(InferenceModelSession session) {
    historyCalls++;
    return null;
  }

  @override
  int? contextWindowStart(
    InferenceModelSession session, {
    required int? coreStart,
  }) {
    startCalls++;
    return coreStart;
  }
}

/// Hooks for a session that keeps the transcript itself; core still queues
/// the messages.
final class _TranscriptHooks extends ChatTurnHooks {
  @override
  List<Message>? history(InferenceModelSession session) => const [];
}

/// Hooks that report the window's start, as an engine that evicts by itself
/// would; [coreStarts] is what core said each time.
base class _ReportHooks extends ChatTurnHooks {
  _ReportHooks(this.report, {this.transcript, this.runs = false});

  final int? Function(int? coreStart) report;

  /// The transcript the engine keeps itself, when it does.
  final List<Message>? transcript;

  /// The engine runs the whole turn ([ChatTurnHooks.responses]).
  final bool runs;
  final coreStarts = <int?>[];

  @override
  List<Message>? history(InferenceModelSession session) => transcript;

  @override
  Stream<ModelResponse>? responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) => runs ? Stream.value(const TextResponse('x')) : null;

  @override
  int? contextWindowStart(
    InferenceModelSession session, {
    required int? coreStart,
  }) {
    coreStarts.add(coreStart);
    return report(coreStart);
  }
}

/// [_ReportHooks] that also queue messages the engine's way.
final class _QueueReportHooks extends _ReportHooks {
  _QueueReportHooks(super.report);

  @override
  Future<void>? addQueryChunk(InferenceModelSession session, Message message) =>
      Future.value();
}

/// Hooks whose session counts [tokens] whatever the chat holds.
final class _CountHooks extends ChatTurnHooks {
  _CountHooks(this.tokens);

  final int tokens;

  @override
  int? tokenCount(InferenceModelSession session) => tokens;
}

/// A hook whose engine reports [reported] (core's value when null on a chat
/// that owns its history), queues messages and runs turns when asked, and
/// says [tokens] when set; [onQueue] and [onRun] are called as it does.
final class _MoveHooks extends ChatTurnHooks {
  _MoveHooks({this.transcript, this.queues = false, this.runs = false});

  final List<Message>? transcript;
  final bool queues;
  final bool runs;
  int? reported;
  int? tokens;
  void Function()? onQueue;
  void Function()? onRun;

  /// What core said each time it asked.
  final coreStarts = <int?>[];

  @override
  List<Message>? history(InferenceModelSession session) => transcript;

  @override
  int? tokenCount(InferenceModelSession session) => tokens;

  @override
  Future<void>? addQueryChunk(InferenceModelSession session, Message message) {
    if (!queues) return null;
    onQueue?.call();
    return Future.value();
  }

  @override
  Stream<ModelResponse>? responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) {
    if (!runs) return null;
    return () async* {
      onRun?.call();
      yield const TextResponse('x');
    }();
  }

  @override
  int? contextWindowStart(
    InferenceModelSession session, {
    required int? coreStart,
  }) {
    coreStarts.add(coreStart);
    return transcript == null ? (reported ?? coreStart) : reported;
  }
}

/// Hooks whose engine keeps a transcript one message longer at every ask
/// and reports the start as its last index, so a start and a history read
/// apart from each other disagree.
final class _GrowingHooks extends ChatTurnHooks {
  var historyCalls = 0;

  @override
  List<Message>? history(InferenceModelSession session) {
    historyCalls++;
    return [
      for (var i = 0; i < historyCalls; i++)
        Message(text: 'm$i', isUser: i.isEven),
    ];
  }

  @override
  int? contextWindowStart(
    InferenceModelSession session, {
    required int? coreStart,
  }) => historyCalls - 1;
}

/// A transcript that counts the times it is read whole (a copy); its length
/// alone is not counted.
final class _CopyCountingList extends ListBase<Message> {
  final _messages = <Message>[];
  var copies = 0;

  @override
  int get length => _messages.length;

  @override
  set length(int value) => _messages.length = value;

  @override
  Message operator [](int index) {
    if (index == 0) copies++;
    return _messages[index];
  }

  @override
  void operator []=(int index, Message value) => _messages[index] = value;

  @override
  void add(Message element) => _messages.add(element);

  @override
  Iterator<Message> get iterator {
    copies++;
    return _messages.iterator;
  }
}

/// Hooks whose token count throws [error] while it is set.
final class _FailingCountHooks extends ChatTurnHooks {
  Object? error;

  @override
  int? tokenCount(InferenceModelSession session) {
    if (error case final e?) throw e;
    return null;
  }
}
