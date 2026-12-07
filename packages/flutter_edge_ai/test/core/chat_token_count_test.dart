// How InferenceChat counts the tokens it holds and when it trims (#821): the
// user's text and every image are counted, the same figure is taken off when
// a message is dropped, and a message that would reach the limit trims before
// it is sent. One token per character, so every number below is a length.
// Turns run streamed unless a test says otherwise.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/structured/structured_session.dart'
    show StructuredSession;
import 'package:flutter_test/flutter_test.dart';

final _image = Uint8List.fromList([1, 2, 3]);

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
    if (_addFails?.call(message) ?? false) {
      // A session that stages part of a message before it refuses it.
      if (_addStagesFirst) staged.add(message);
      if (_addFailsLate) await Future<void>.delayed(Duration.zero);
      throw StateError('add failed');
    }
    staged.add(message);
    onQuery?.call(message);
  }

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  /// When set, close() fails with it after closing.
  Object? closeFails;

  @override
  Future<void> close() async {
    // A real gap, as a native close has: a caller that does not await it
    // sees the session still open.
    await Future<void>.delayed(Duration.zero);
    closed = true;
    if (closeFails case final error?) throw error;
  }
}

/// When set, the chats' sessionCreator throws it.
Object? _createFails;

/// How many sessions the chats asked for, failed ones included.
int _createCalls = 0;

/// When it returns true for a message, a session refuses to stage it.
bool Function(Message message)? _addFails;

/// Whether a refused message is staged before the refusal.
bool _addStagesFirst = false;

/// Whether a refusal comes a microtask after the message is given.
bool _addFailsLate = false;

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
  _addStagesFirst = false;
  _addFailsLate = false;
  final sessions = <_Session>[];
  late final _Watch watch;
  final chat = InferenceChat(
    sessionCreator: () async {
      _createCalls++;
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
    await _settle();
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
      check(window, 'event ${events.length}');
      if (window.kind == null) problems.add('an event without a kind');
      if (!window.isKnown) problems.add('an event with an unknown start');
    });
  }

  late final StreamSubscription<ChatContextWindow> _sub;
  final events = <ChatContextWindow>[];

  /// `session.add` for each message a session was given.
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

/// Lets [InferenceChat.contextWindowChanges], which delivers asynchronously,
/// deliver what it has.
Future<void> _settle() => Future<void>.delayed(Duration.zero);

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

    /// The one event [chat] has sent, once delivered.
    Future<ChatContextWindow> single(InferenceChat chat) async {
      await _settle();
      return _watchOf(chat).events.single;
    }

    group('a trim sends one event', () {
      test('before a turn: taken when the trim is made', () async {
        final (chat, sessions) = await trimmable(300);
        await _reply(chat);
        await _settle();
        expect(_watchOf(chat).events, isEmpty, reason: 'nothing moved yet');
        expect(chat.contextWindow.start, 0);

        final long = 'c' * 40;
        await chat.addQueryChunk(Message(text: long, isUser: true));
        final event = await single(chat);
        expect(event.kind, ChatContextWindowChangeKind.trimmed);
        expect(event.start, 1);
        expect([for (final m in event.forgotten!) m.text], ['a']);
        // Taken right after the rebuild, before the message was queued.
        expect([for (final m in event.messages!) m.text], ['bb']);
        expect(_texts(sessions.last), ['bb', long]);

        final now = chat.contextWindow;
        expect(now.start, 1);
        expect([for (final m in now.messages!) m.text], ['bb', long]);
        expect(now.kind, isNull, reason: 'a read, not a change');
      });

      for (final (name, structured) in [
        ('streamed', false),
        ('structured', true),
      ]) {
        test('after a $name reply', () async {
          final (chat, sessions) = await trimmable(260, structured: structured);
          await _reply(chat);
          expect(sessions, hasLength(2));
          final event = await single(chat);
          expect(event.kind, ChatContextWindowChangeKind.trimmed);
          expect(event.start, 1);
          expect(event.history, hasLength(2));
        });
      }

      test('after a {"message": ...} reply, the tools prompt kept', () async {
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
        await _reply(chat);
        expect(chat.fullHistory.last.text, 'hi');
        expect(_texts(sessions.last), [chat.createToolsPrompt(), 'hi']);
        final event = await single(chat);
        expect(event.start, 1);
        expect(event.kind, ChatContextWindowChangeKind.trimmed);
      });

      test('a trim put off by a message queued inside a stream: at the next '
          'turn', () async {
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
        await _settle();
        expect(watch.events.map((e) => e.kind), [
          ChatContextWindowChangeKind.cleared,
        ], reason: 'the trim waits for the stream');

        await chat.generateChatResponseAsync().first;
        await _settle();
        expect(watch.events, hasLength(2));
        final event = watch.events.last;
        expect(event.kind, ChatContextWindowChangeKind.trimmed);
        expect(event.start, 2, reason: 'the old exchange left');
        expect(sessions.length, greaterThan(2));
      });

      test('indices, not texts: a history of equal messages', () async {
        final (chat, _) = await _chat(maxTokens: 20);
        final q = 'q' * 4;
        final watch = _watchOf(chat);
        for (var i = 0; i < 3; i++) {
          await chat.addQuery(Message(text: q, isUser: true));
          await chat.generateChatResponse();
        }
        await _settle();
        expect(watch.events, isEmpty);
        // 22 reaches the limit: the first question goes.
        await chat.addQuery(Message(text: q, isUser: true));
        final first = await single(chat);
        expect(first.start, 1);
        expect(first.forgotten, hasLength(1));

        // Twice the same texts: the next trim drops by position again; what
        // it dropped is the earlier start to this one.
        await chat.generateChatResponse();
        await chat.addQuery(Message(text: q, isUser: true));
        await _settle();
        expect(watch.events, hasLength(2));
        final second = watch.events.last;
        expect(second.start, greaterThan(first.start!));
        expect(
          second.history.sublist(first.start!, second.start),
          hasLength(second.start! - first.start!),
        );
      });
    });

    group('a single-turn model\'s reset sends one event', () {
      for (final streamed in [true, false]) {
        test(streamed ? 'streamed' : 'blocking', () async {
          final (chat, sessions) = await _chat(
            maxTokens: 1000,
            modelType: ModelType.functionGemma,
          );
          await chat.addQuery(const Message(text: 'hi', isUser: true));
          if (streamed) {
            await _reply(chat);
          } else {
            await chat.generateChatResponse();
          }
          expect(sessions, hasLength(2));
          final event = await single(chat);
          expect(event.kind, ChatContextWindowChangeKind.singleTurnReset);
          expect(event.start, 2, reason: 'history.length');
          expect(event.messages, isEmpty);

          // The next turn starts at the end of the old history.
          await chat.addQuery(const Message(text: 'again', isUser: true));
          final now = chat.contextWindow;
          expect(now.start, 2);
          expect([for (final m in now.messages!) m.text], ['again']);
          await _settle();
          expect(_watchOf(chat).events, hasLength(1), reason: 'no change');
        });
      }
    });

    group('clearHistory', () {
      test('sends cleared, also when the window already starts at 0', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        await chat.clearHistory();
        final event = await single(chat);
        expect(event.kind, ChatContextWindowChangeKind.cleared);
        expect(event.start, 0);
        expect(event.history, isEmpty);
      });

      test('a replay sends one cleared, after the messages are in', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat); // trims after the reply
        await chat.clearHistory(
          replayHistory: const [
            Message(text: 'uu', isUser: true),
            Message(text: 'v'),
          ],
        );
        await _settle();
        final watch = _watchOf(chat);
        expect(watch.events.map((e) => e.kind), [
          ChatContextWindowChangeKind.trimmed,
          ChatContextWindowChangeKind.cleared,
        ]);
        final event = watch.events.last;
        expect(event.start, 0);
        expect([for (final m in event.history) m.text], ['uu', 'v']);
      });

      test('a clear whose new session fails still sends cleared: the history '
          'was reset', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        _createFails = StateError('no session');
        await expectLater(chat.clearHistory(), throwsStateError);
        await _settle();
        final event = _watchOf(chat).events.single;
        expect(event.kind, ChatContextWindowChangeKind.cleared);
        expect(event.history, isEmpty);
        expect(chat.fullHistory, isEmpty);
        _createFails = null;
      });

      test('a replay that fails starts over and sends one cleared', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        await chat.addQuery(const Message(text: 'a', isUser: true));
        await _reply(chat);
        _addFails = (m) => m.text == 'boom';
        await expectLater(
          chat.clearHistory(
            replayHistory: const [
              Message(text: 'a', isUser: true),
              Message(text: 'boom', isUser: true),
            ],
          ),
          throwsStateError,
        );
        await _settle();
        final event = _watchOf(chat).events.single;
        expect(event.kind, ChatContextWindowChangeKind.cleared);
        expect(event.history, isEmpty);
        expect(chat.contextWindow.start, 0);
        expect(chat.fullHistory, isEmpty);
      });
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
      await chat.addQuery(Message(text: 'a' * 4, isUser: true));
      expect(_texts(sessions.single), [prompt, '${'a' * 4} /no_think']);
      expect(chat.currentTokens, p + 4 + ' /no_think'.length);
      expect(
        [for (final m in chat.fullHistory) m.text],
        ['a' * 4],
        reason: 'the tools prompt is not history',
      );
      expect([for (final m in chat.contextWindow.messages!) m.text], ['a' * 4]);

      // Fill the window until the oldest goes.
      await _reply(chat);
      await chat.addQuery(Message(text: 'c' * 4, isUser: true));
      await _reply(chat);
      await chat.addQuery(Message(text: 'd' * 4, isUser: true));
      final event = await single(chat);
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
          final event = await single(chat);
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

    group('no event without a trim that dropped messages', () {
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
        await _settle();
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
        await _settle();
        expect(_watchOf(chat).events, isEmpty);
        expect(chat.contextWindow.start, 0);
      });

      test('a failed rebuild, before a turn and after a reply', () async {
        for (final afterReply in [false, true]) {
          final (chat, _) = await _chat(maxTokens: 10);
          await chat.addQuery(const Message(text: 'aa', isUser: true));
          await _reply(chat); // 4 of 10
          if (afterReply) {
            await chat.addQuery(const Message(text: 'cccc', isUser: true));
          }
          _createFails = StateError('no session');
          await expectLater(
            afterReply
                ? _reply(chat) // 10: rebuilds
                : chat.addQuery(Message(text: 'x' * 7, isUser: true)),
            throwsStateError,
          );
          await _settle();
          expect(_watchOf(chat).events, isEmpty, reason: 'after: $afterReply');
          expect(chat.contextWindow.start, greaterThan(0), reason: 'dropped');
          _createFails = null;
        }
      });

      group('a structured reply that fails its format while no session can '
          'be created', () {
        test('a failed trim stops there: no reset is tried', () async {
          final (chat, _) = await _chat(
            maxTokens: 10,
            reply: 'bbbbbb',
            structured: true,
            modelType: ModelType.functionGemma,
          );
          await chat.addQuery(const Message(text: 'aaaa', isUser: true));
          _createFails = StateError('no session');
          final calls = _createCalls;
          await expectLater(
            _reply(chat),
            throwsA(isA<NonConformingStructuredOutputException>()),
          );
          await _settle();
          expect(_createCalls - calls, 1, reason: 'the trim\'s session only');
          expect(_watchOf(chat).events, isEmpty);
          _createFails = null;
        });

        test('a failed single-turn reset sends no event', () async {
          final (chat, _) = await _chat(
            maxTokens: 1000,
            reply: 'bb',
            structured: true,
            modelType: ModelType.functionGemma,
          );
          await chat.addQuery(const Message(text: 'hi', isUser: true));
          _createFails = StateError('no session');
          await expectLater(
            _reply(chat),
            throwsA(isA<NonConformingStructuredOutputException>()),
          );
          await _settle();
          expect(_watchOf(chat).events, isEmpty);
          _createFails = null;
        });
      });

      for (final streamed in [true, false]) {
        test(
          'a failed single-turn reset (${streamed ? 'streamed' : 'blocking'})',
          () async {
            final (chat, _) = await _chat(
              maxTokens: 1000,
              modelType: ModelType.functionGemma,
            );
            await chat.addQuery(const Message(text: 'hi', isUser: true));
            _createFails = StateError('no session');
            await expectLater(
              streamed
                  ? chat.generateChatResponseAsync().drain<void>()
                  : chat.generateChatResponse(),
              throwsStateError,
            );
            await _settle();
            expect(_watchOf(chat).events, isEmpty);
            expect(chat.contextWindow.start, 2);
            _createFails = null;
          },
        );
      }
    });

    group('an engine\'s own value', () {
      test('goes through the hook: read by contextWindow, never an event '
          'by itself', () async {
        int? evicted;
        final hooks = _ReportHooks((core) => evicted ?? core);
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        await chat.addQuery(const Message(text: 'u1', isUser: true));
        await _reply(chat);
        expect(chat.contextWindow.start, 0);
        expect(hooks.coreStarts.last, 0);
        evicted = 1;
        await chat.addQuery(const Message(text: 'u2', isUser: true));
        await _reply(chat);
        expect(chat.contextWindow.start, 1);
        await _settle();
        expect(_watchOf(chat).events, isEmpty);
      });

      test('core\'s value is null when the engine keeps the transcript; an '
          'unknown start sends no event, a clear included', () async {
        final owned = [
          const Message(text: 'm1', isUser: true),
          const Message(text: 'm2'),
          const Message(text: 'm3', isUser: true),
        ];
        final hooks = _ReportHooks((core) => core, transcript: owned);
        final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
        await chat.addQuery(const Message(text: 'u', isUser: true));
        await _reply(chat);
        expect(chat.contextWindow.start, isNull);
        expect(chat.contextWindow.history, owned, reason: 'the transcript');
        expect(hooks.coreStarts, everyElement(isNull));
        await chat.clearHistory();
        await _settle();
        expect(_watchOf(chat).events, isEmpty);
      });

      test(
        'an engine that keeps the transcript may report its own start',
        () async {
          final owned = [
            const Message(text: 'm1', isUser: true),
            const Message(text: 'm2'),
            const Message(text: 'm3', isUser: true),
          ];
          final hooks = _ReportHooks((core) => 2, transcript: owned);
          final (chat, _) = await _chat(maxTokens: 1000, hooks: hooks);
          expect(chat.contextWindow.start, 2);
          expect(
            [for (final m in chat.contextWindow.messages!) m.text],
            ['m3'],
          );
        },
      );

      test(
        'a start outside the history is unknown, printed once per chat',
        () async {
          final lines = <String>[];
          await runZoned(
            () async {
              for (var n = 0; n < 2; n++) {
                final (chat, _) = await _chat(
                  maxTokens: 1000,
                  hooks: _ReportHooks((core) => 5),
                );
                await chat.addQuery(const Message(text: 'u', isUser: true));
                expect(chat.contextWindow.start, isNull);
                expect(chat.contextWindow.start, isNull);
              }
            },
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => lines.add(line),
            ),
          );
          final printed = lines.where((l) => l.contains('start of 5'));
          expect(printed, hasLength(2), reason: 'once for each of two chats');
          // A minified type name on the web says nothing.
          expect(printed.first, isNot(contains('_Session')));
        },
      );

      test('a hook that throws: reading throws; a change goes on and is '
          'printed', () async {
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
            expect(() => chat.contextWindow, throwsStateError);
            await chat.clearHistory();
            await chat.addQuery(const Message(text: 'u', isUser: true));
            expect(chat.fullHistory, hasLength(1));
            await _settle();
            expect(_watchOf(chat).events, isEmpty);
            fail = false;
          },
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => lines.add(line),
          ),
        );
        final printed = lines.where(
          (l) => l.contains('could not read the context'),
        );
        expect(printed, hasLength(1));
        expect(
          printed.single,
          contains('chat_token_count_test.dart'),
          reason: 'with the stack trace',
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

    group('the stream', () {
      test('is broadcast and asynchronous: every listener gets every event, '
          'never inside the call that sent it', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        expect(chat.contextWindowChanges.isBroadcast, isTrue);
        final first = <ChatContextWindow>[];
        final second = <ChatContextWindow>[];
        final stacks = <String>[];
        chat.contextWindowChanges.listen((w) {
          first.add(w);
          stacks.add(StackTrace.current.toString());
        });
        chat.contextWindowChanges.listen(second.add);
        await chat.clearHistory();
        await _settle();
        expect(first, hasLength(1));
        expect(second.single, same(first.single));
        expect(stacks.single, isNot(contains('_windowChanged')));
      });

      test('nobody listening: no snapshot is built', () async {
        final hooks = _ReportHooks((core) => core);
        final chat = InferenceChat(
          sessionCreator: () async => _Session('bb'),
          maxTokens: 1000,
          tokenBuffer: 0,
          turnHooks: hooks,
        );
        await chat.initSession();
        await chat.clearHistory();
        expect(hooks.coreStarts, isEmpty);
        chat.contextWindowChanges.listen((_) {});
        await chat.clearHistory();
        expect(hooks.coreStarts, hasLength(1));
      });

      test('a listener that throws goes to its zone, not the chat', () async {
        final uncaught = <Object>[];
        final (chat, sessions) = await trimmable(260);
        await runZonedGuarded(() async {
          chat.contextWindowChanges.listen((_) => throw StateError('mine'));
          await _reply(chat);
          await _settle();
        }, (error, _) => uncaught.add(error));
        expect(sessions, hasLength(2), reason: 'the rebuild finished');
        expect(uncaught.single, isA<StateError>());
        await chat.addQuery(const Message(text: 'next', isUser: true));
        expect(_texts(sessions.last), ['bb', 'next']);
      });

      test('close() closes the session, then the stream; later changes '
          'send nothing', () async {
        final (chat, sessions) = await trimmable(260);
        bool? sessionClosedAtDone;
        chat.contextWindowChanges.listen(
          (_) {},
          onDone: () => sessionClosedAtDone = sessions.single.closed,
        );
        await chat.close();
        await _settle();
        expect(sessionClosedAtDone, isTrue);
        // The chat may still be used to start over; it only has no events.
        await chat.clearHistory();
        await _settle();
        expect(_watchOf(chat).events, isEmpty);
      });

      test('a session close that throws still closes the stream', () async {
        final (chat, sessions) = await trimmable(260);
        var done = false;
        chat.contextWindowChanges.listen((_) {}, onDone: () => done = true);
        sessions.single.closeFails = StateError('close failed');
        await expectLater(chat.close(), throwsStateError);
        await _settle();
        expect(done, isTrue);
      });

      test('close() inside an await for over the stream returns', () async {
        final (chat, _) = await _chat(maxTokens: 1000);
        final closed = () async {
          await for (final _ in chat.contextWindowChanges) {
            await chat.close();
          }
        }();
        await chat.clearHistory();
        await closed.timeout(const Duration(seconds: 5));
      });

      test('a replay over the limit sends one cleared and no trim', () async {
        final (chat, _) = await _chat(maxTokens: 10);
        await chat.clearHistory(
          replayHistory: const [
            Message(text: 'aaaa', isUser: true),
            Message(text: 'bbbb'),
            Message(text: 'cccc', isUser: true),
          ],
        );
        await _settle();
        expect(_watchOf(chat).events.map((e) => e.kind), [
          ChatContextWindowChangeKind.cleared,
        ]);
        expect(chat.contextWindow.start, 0);
      });

      test('snapshots cannot be changed by a listener', () async {
        final (chat, _) = await trimmable(260);
        await _reply(chat);
        final event = await single(chat);
        expect(
          () => event.history.add(const Message(text: 'x')),
          throwsUnsupportedError,
        );
        expect(() => event.messages!.clear(), throwsUnsupportedError);
        expect(() => event.forgotten!.clear(), throwsUnsupportedError);
      });
    });
  });

  // A message the session refuses (a .litertlm model loaded without the
  // encoder its media needs) must leave the chat as it was: the trim it set
  // off, the tools prompt sent ahead of it and the take-back point undone,
  // and the session rebuilt, so nothing it staged of the message stays.
  group('a message the session refuses changes nothing', () {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    bool refusesImages(Message m) => m.hasImage;
    Message image() => Message(text: 'look', imageBytes: _image, isUser: true);

    test('the session is rebuilt, so what it staged of it is gone', () async {
      final (chat, sessions) = await _chat(maxTokens: 1000);
      await chat.addQuery(const Message(text: 'a', isUser: true));
      await _reply(chat);
      _addFails = refusesImages;
      _addStagesFirst = true;
      await expectLater(chat.addQuery(image()), throwsStateError);
      expect(sessions, hasLength(2));
      expect(sessions.first.closed, isTrue);
      expect(_texts(sessions.last), ['a', 'bb']);
      expect(chat.currentTokens, 3);
      expect(chat.fullHistory, hasLength(2));

      // The next turn's take-back point is the next message's.
      _addFails = null;
      await chat.addQuery(const Message(text: 'c', isUser: true));
      sessions.last.failWith = StateError('turn failed');
      await expectLater(_reply(chat), throwsStateError);
      expect(chat.fullHistory, hasLength(2));
      expect(chat.currentTokens, 3);
    });

    test('the tools prompt sent ahead of it is taken back', () async {
      final (chat, sessions) = await _chat(maxTokens: 100000, tools: [tool]);
      final prompt = chat.createToolsPrompt();
      _addFails = refusesImages;
      await expectLater(chat.addQuery(image()), throwsStateError);
      expect(chat.currentTokens, 0);
      expect(chat.fullHistory, isEmpty);
      expect(
        _texts(sessions.last),
        isEmpty,
        reason: 'the session holding the prompt was replaced by an empty one',
      );
      expect(sessions.first.closed, isTrue);

      _addFails = null;
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      expect(_texts(sessions.last), [prompt, 'hi']);
      expect(chat.currentTokens, prompt.length + 2);
    });

    test('the trim it set off is undone, with no event', () async {
      // 'a' and its image (258) and the reply 'bb' (2) hold 260 of 300.
      final (chat, sessions) = await _chat(maxTokens: 300);
      await chat.addQuery(Message(text: 'a', imageBytes: _image, isUser: true));
      await _reply(chat);
      await _settle();
      final long = 'c' * 40;
      _addFails = (m) => m.text == long;
      await expectLater(
        chat.addQuery(Message(text: long, isUser: true)),
        throwsStateError,
      );
      await _settle();
      expect(_watchOf(chat).events, isEmpty);
      expect(chat.contextWindow.start, 0);
      expect(chat.currentTokens, 260);
      expect(chat.fullHistory, hasLength(2));
      expect(sessions, hasLength(3), reason: 'trimmed, then rebuilt as it was');
      expect(_texts(sessions.last), ['a', 'bb']);
      expect(sessions.last.staged.first.imageBytes, _image);

      // A failed turn takes back to the next message, not to the trim's
      // take-back point.
      _addFails = null;
      await chat.addQuery(const Message(text: 'd', isUser: true));
      sessions.last.failWith = StateError('turn failed');
      await expectLater(_reply(chat), throwsStateError);
      expect(chat.currentTokens, 260);
      expect(chat.fullHistory, hasLength(2));
      expect(chat.contextWindow.start, 0);

      // Accepted, the same message trims as before.
      await chat.addQuery(Message(text: long, isUser: true));
      expect(_texts(sessions.last), ['bb', long]);
      expect(chat.currentTokens, 2 + 40);
      await _settle();
      final event = _watchOf(chat).events.single;
      expect(event.kind, ChatContextWindowChangeKind.trimmed);
      expect([for (final m in event.messages!) m.text], ['bb']);
    });

    test('a trim and a tools prompt in one call are both undone', () async {
      final p = InferenceChat(
        sessionCreator: null,
        maxTokens: 1,
        supportsFunctionCalls: true,
        tools: [tool],
      ).createToolsPrompt().length;
      // 'a' + image (258) and the reply 'bb' (2), sent with tools off, then
      // a message the tools prompt goes out with, which must trim.
      final (chat, sessions) = await _chat(maxTokens: p + 270, tools: [tool]);
      final prompt = chat.createToolsPrompt();
      await chat.addQueryChunk(
        Message(text: 'a', imageBytes: _image, isUser: true),
        true,
      );
      await _reply(chat);
      expect(chat.currentTokens, 260);
      final long = 'c' * 20;
      _addFails = (m) => m.text == long;
      await expectLater(
        chat.addQuery(Message(text: long, isUser: true)),
        throwsStateError,
      );
      await _settle();
      expect(_watchOf(chat).events, isEmpty);
      expect(chat.currentTokens, 260);
      expect(sessions, hasLength(3));
      expect(_texts(sessions.last), ['a', 'bb']);

      _addFails = null;
      await chat.addQuery(Message(text: long, isUser: true));
      expect(_texts(sessions.last), ['bb', prompt, long]);
      expect(chat.currentTokens, 2 + p + 20);
    });

    test('a reply committed while the refusal is on its way is kept', () async {
      final (chat, sessions) = await _chat(maxTokens: 100000);
      await chat.addQuery(const Message(text: 'q', isUser: true));
      _addFails = refusesImages;
      _addFailsLate = true;
      Future<void>? refused;
      final done = Completer<void>();
      chat.generateChatResponseAsync().listen(
        (_) => refused ??= chat.addQuery(image()),
        onDone: done.complete,
      );
      await done.future;
      await expectLater(refused!, throwsStateError);
      await _settle();
      expect(chat.fullHistory, hasLength(2));
      expect(chat.contextWindow.start, 0);
      expect(chat.currentTokens, 3, reason: "'q' and the reply 'bb'");

      // The rebuild put off by the stream holds both.
      _addFails = null;
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      expect(_texts(sessions.last), ['q', 'bb', 'hi']);
    });

    test('during a streamed turn the session is rebuilt at the next '
        'message', () async {
      final (chat, sessions) = await _chat(maxTokens: 100000, tools: [tool]);
      final prompt = chat.createToolsPrompt();
      // No tools prompt with the first message.
      await chat.addQueryChunk(const Message(text: 'q', isUser: true), true);
      await for (final _ in chat.generateChatResponseAsync()) {
        _addFails = refusesImages;
        await expectLater(chat.addQuery(image()), throwsStateError);
        expect(sessions, hasLength(1), reason: 'the stream reads it');
      }
      expect(chat.currentTokens, 3);
      _addFails = null;
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      expect(sessions, hasLength(2));
      expect(_texts(sessions.last), ['q', 'bb', prompt, 'hi']);
      await _reply(chat);
      expect(sessions, hasLength(2), reason: 'rebuilt once');
      expect(chat.fullHistory, hasLength(4));
    });

    test('a rebuild that fails is printed and thrown by the next call; '
        'clearHistory recovers', () async {
      final (chat, sessions) = await _chat(maxTokens: 1000);
      await chat.addQuery(const Message(text: 'a', isUser: true));
      _addFails = refusesImages;
      _createFails = StateError('no session');
      final printed = <String>[];
      await runZoned(
        () => expectLater(
          chat.addQuery(image()),
          throwsA(
            isA<StateError>().having((e) => e.message, 'message', 'add failed'),
          ),
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(
        printed.where((l) => l.contains('could not rebuild its session')),
        hasLength(1),
      );
      _addFails = null;
      await expectLater(
        chat.addQuery(const Message(text: 'b', isUser: true)),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'no session'),
        ),
      );
      _createFails = null;
      await chat.clearHistory();
      await chat.addQuery(const Message(text: 'c', isUser: true));
      expect(_texts(sessions.last), ['c']);
    });

    test('a refusal in a clearHistory replay does not poison the chat it '
        'starts over on', () async {
      final (chat, sessions) = await _chat(maxTokens: 100000, tools: [tool]);
      _addFails = refusesImages;
      final before = sessions.length;
      await expectLater(
        chat.clearHistory(replayHistory: [image()]),
        throwsStateError,
      );
      expect(
        sessions.length - before,
        2,
        reason: 'the replay session, then the empty one; no rebuild between',
      );
      _addFails = null;
      await chat.addQuery(const Message(text: 'hi', isUser: true));
      expect(_texts(sessions.last), [chat.createToolsPrompt(), 'hi']);
    });
  });
}

/// Hooks that queue a message the engine's way, as llama's do.
final class _QueueHooks extends ChatTurnHooks {
  @override
  Future<void>? addQueryChunk(InferenceModelSession session, Message message) =>
      Future.value();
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
  _ReportHooks(this.report, {this.transcript});

  final int? Function(int? coreStart) report;

  /// The transcript the engine keeps itself, when it does.
  final List<Message>? transcript;

  final coreStarts = <int?>[];

  @override
  List<Message>? history(InferenceModelSession session) => transcript;

  @override
  int? contextWindowStart(
    InferenceModelSession session, {
    required int? coreStart,
  }) {
    coreStarts.add(coreStart);
    return report(coreStart);
  }
}

/// Hooks whose session counts [tokens] whatever the chat holds.
final class _CountHooks extends ChatTurnHooks {
  _CountHooks(this.tokens);

  final int tokens;

  @override
  int? tokenCount(InferenceModelSession session) => tokens;
}
