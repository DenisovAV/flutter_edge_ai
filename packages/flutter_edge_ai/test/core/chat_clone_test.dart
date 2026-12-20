import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// A session whose context is its [staged] messages.
final class _Session extends InferenceModelSession {
  _Session(this.model, [List<Message> staged = const []])
    : staged = [...staged];

  final _Model model;
  final List<Message> staged;
  var closed = false;
  Stream<String>? nextText;
  Future<void>? cloneGate;

  @override
  Future<void> addQueryChunk(Message message) async => staged.add(message);

  @override
  Stream<String> getResponseAsync() => nextText ?? Stream.value('{"a":1}');

  @override
  EngineTurn startTurn() => EngineTurn(
    text: getResponseAsync(),
    end: Future.value(TurnEnd.endOfSequence),
  );

  @override
  Future<String> getResponse() => getResponseAsync().join();

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<int?> contextTokens() async => 10 + staged.length;

  @override
  Future<InferenceModelSession> cloneSession() async {
    if (!model.canClone) return super.cloneSession();
    await cloneGate;
    final copy = _Session(model, staged);
    model.engineOpened.add(copy);
    return copy;
  }

  @override
  Future<void> closeSession() async => closed = true;
}

final class _Hooks extends ChatTurnHooks {
  Stream<ModelResponse>? stream;

  @override
  Stream<ModelResponse>? responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) => stream;
}

final class _Model extends InferenceModel {
  _Model({this.canClone = true, this.hooked = false});

  final bool canClone;
  final bool hooked;
  final engineOpened = <_Session>[];
  final hooks = <ChatTurnHooks>[];

  @override
  InferenceModelSession? get session => null;

  @override
  int get maxTokens => 4096;

  @override
  ModelFileType get fileType => ModelFileType.task;

  @override
  PreferredBackend? get activeBackend => null;

  @override
  Future<InferenceModelSession> createSession({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    String? loraPath,
    bool? enableVisionModality,
    bool? enableAudioModality,
    String? systemInstruction,
    bool enableThinking = false,
    List<Tool> tools = const [],
    int? maxOutputTokens,
  }) async => _Session(this);

  @override
  StructuredOutputSupport get engineStructuredOutputSupport =>
      const StructuredOutputSupport(keywords: ResponseFormat.dialect);

  @override
  Future<InferenceModelSession> openEngineSession(
    SessionRequest request,
  ) async {
    final session = _Session(this);
    engineOpened.add(session);
    return session;
  }

  @override
  List<InferenceModelSession> get engineSessions => [
    for (final s in engineOpened)
      if (!s.closed) s,
  ];

  @override
  ChatTurnHooks createChatTurnHooks(ResolvedChatRequest request) {
    final made = hooked ? _Hooks() : super.createChatTurnHooks(request);
    hooks.add(made);
    return made;
  }

  @override
  Future<void> closeModel() async {}
}

const _question = Message(text: 'q', isUser: true);

void main() {
  _Model model({bool canClone = true, bool hooked = false}) {
    final model = _Model(canClone: canClone, hooked: hooked);
    addTearDown(model.close);
    return model;
  }

  group('clone', () {
    test('the copy has the history, the options and the engine\'s context, '
        'without a replay', () async {
      final m = model();
      final chat = await m.openChat(
        modelType: ModelType.qwen3,
        enableThinking: true,
        supportsFunctionCalls: true,
        supportImage: true,
        supportAudio: true,
        toolChoice: ToolChoice.required,
        tools: const [Tool(name: 'get_time', description: 'Time.')],
        tokenBuffer: 77,
        maxFunctionBufferLength: 99,
      );
      await chat.addQueryChunk(_question);
      await chat.generateChatResponse();
      await chat.addQueryChunk(const Message(text: 'queued', isUser: true));
      final copy = await chat.clone();

      expect(copy.fullHistory, chat.fullHistory);
      expect(copy.contextWindow.start, chat.contextWindow.start);
      expect(copy.currentTokens, chat.currentTokens);
      expect(copy.modelType, ModelType.qwen3);
      expect(copy.enableThinking, isTrue);
      expect(copy.supportsFunctionCalls, isTrue);
      expect(copy.supportImage, isTrue);
      expect(copy.supportAudio, isTrue);
      expect(copy.toolChoice, ToolChoice.required);
      expect(copy.tools, chat.tools);
      expect(copy.tokenBuffer, 77);
      expect(copy.maxFunctionBufferLength, 99);
      expect(copy.maxTokens, chat.maxTokens);
      expect(copy.fileType, chat.fileType);
      expect(copy.lastTurnEnd, isNull);

      final session = copy.session as _Session;
      expect(m.engineOpened, [chat.session, session]);
      expect(session.staged, (chat.session as _Session).staged);
      expect(identical(m.hooks[0], m.hooks[1]), isFalse);
    });

    test('afterwards the two are independent', () async {
      final m = model();
      final chat = await m.openChat();
      await chat.addQueryChunk(_question);
      final copy = await chat.clone();
      await copy.addQueryChunk(const Message(text: 'b', isUser: true));
      await copy.generateChatResponse();
      expect(chat.fullHistory, [_question]);
      expect((chat.session as _Session).staged, [_question]);
      await chat.close();
      expect((copy.session as _Session).closed, isFalse);
      expect(copy.fullHistory, hasLength(3));
      final again = await copy.clone();
      expect(again.fullHistory, copy.fullHistory);
      await copy.clearHistory();
      expect(copy.session, isNot(same(m.engineOpened[1])));
      expect(copy.fullHistory, isEmpty);
    });

    group('a chat whose turn failed after a replay', () {
      const replay = [Message(text: 'old', isUser: true), Message(text: 'a')];

      // General models get the tools prompt as a message of its own.
      Future<InferenceChat> replayed(_Model m) async {
        final chat = await m.openChat(
          supportsFunctionCalls: true,
          tools: const [Tool(name: 'get_time', description: 'Time.')],
        );
        await chat.clearHistory(replayHistory: replay);
        await chat.addQueryChunk(_question);
        return chat;
      }

      Future<void> fail(InferenceChat chat) async {
        (chat.session as _Session).nextText = Stream.error(
          StateError('broken'),
        );
        await expectLater(chat.generateChatResponse(), throwsStateError);
      }

      test('is rebuilt before it is copied', () async {
        final m = model();
        final chat = await replayed(m);
        await fail(chat);
        final copy = await chat.clone();
        final staged = (copy.session as _Session).staged;
        expect(staged, hasLength(3), reason: 'tools prompt, old, a');
        expect(staged, (chat.session as _Session).staged);
        expect(staged.skip(1), replay);
      });

      test('a copy that fails is rebuilt with the tools prompt, sent '
          'once', () async {
        final m = model();
        final copy = await (await replayed(m)).clone();
        final failed = copy.session;
        await fail(copy);
        await copy.addQueryChunk(_question);
        expect(copy.session, isNot(same(failed)));
        final staged = (copy.session as _Session).staged;
        expect(staged, hasLength(4), reason: 'tools prompt, old, a, q');
        expect(staged.first.text, contains('get_time'));
        expect(staged.skip(1), [...replay, _question]);
      });

      test('a copy does not send the tools prompt again', () async {
        final copy = await (await replayed(model())).clone();
        final staged = (copy.session as _Session).staged;
        final before = staged.length;
        await copy.addQueryChunk(_question);
        expect(staged, hasLength(before + 1));
      });
    });

    test('a turn that fails takes the queued message out of each chat on '
        'its own', () async {
      final chat = await model().openChat();
      await chat.addQueryChunk(_question);
      final copy = await chat.clone();
      (copy.session as _Session).nextText = Stream.error(StateError('broken'));
      await expectLater(copy.generateChatResponse(), throwsStateError);
      expect(copy.fullHistory, isEmpty);
      expect(chat.fullHistory, [_question]);
    });

    test('the model lists and closes the copy\'s session', () async {
      final m = model();
      final chat = await m.openChat();
      final copy = await chat.clone();
      expect(m.sessions, [chat.session, copy.session]);
      await m.close();
      expect((copy.session as _Session).closed, isTrue);
    });

    test('a structured chat\'s copy is structured', () async {
      final m = model();
      final chat = await m.openChat(
        responseFormat: ResponseFormat.jsonSchema({
          'type': 'object',
          'properties': {
            'a': {'type': 'integer'},
          },
          'required': ['a'],
        }),
      );
      await chat.addQueryChunk(_question);
      final copy = await chat.clone();
      expect(copy.responseFormat, same(chat.responseFormat));
      expect(copy.session, isNot(isA<_Session>()));
      expect(m.sessions, [chat.session, copy.session]);
      expect(m.engineOpened.last.staged, [_question]);
      await copy.generateChatResponse();
      await copy.close();
      expect(m.engineOpened.map((s) => s.closed), [false, true]);
      expect(m.sessions, [chat.session]);
    });

    test('a hooked chat\'s copy gets hooks of its own', () async {
      final m = model(hooked: true);
      final chat = await m.openChat();
      final copy = await chat.clone();
      await copy.clone();
      expect(m.hooks, hasLength(3));
      (m.hooks[1] as _Hooks).stream = Stream.value(const TextResponse('own'));
      final reply = await copy.generateChatResponse();
      expect((reply as TextResponse).token, 'own');
    });

    test('UnsupportedError: an engine that cannot, and a chat that is not '
        'from openChat; nothing is opened', () async {
      final cannot = model(canClone: false);
      final chat = await cannot.openChat();
      await expectLater(
        chat.clone(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('_Session'),
          ),
        ),
      );
      expect(cannot.sessions, [chat.session]);

      final m = model();
      final legacy = InferenceChat(
        sessionCreator: () => m.createSession(),
        maxTokens: 4096,
      );
      await legacy.initSession();
      await expectLater(legacy.clone(), throwsUnsupportedError);

      final ownHooks = InferenceChat(
        sessionCreator: () => m.openSession(),
        maxTokens: 4096,
        turnHooks: _Hooks(),
      );
      await ownHooks.initSession();
      await expectLater(ownHooks.clone(), throwsUnsupportedError);
      expect(m.sessions, [ownHooks.session]);
    });

    test('StateError after close, of the chat, its session or the '
        'model', () async {
      final m = model();
      final chat = await m.openChat();
      await chat.close();
      await expectLater(
        chat.clone(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('chat'),
          ),
        ),
      );
      final second = await m.openChat();
      await second.session.close();
      await expectLater(second.clone(), throwsStateError);
      final third = await m.openChat();
      await m.close();
      await expectLater(third.clone(), throwsStateError);
      expect(m.engineOpened, hasLength(3));
    });

    for (final (name, hooked, blocking) in [
      ('blocking', false, true),
      ('streaming', false, false),
      ('hooked blocking', true, true),
      ('hooked streaming', true, false),
    ]) {
      test('StateError while a $name turn runs, fine after it', () async {
        final m = model(hooked: hooked);
        final chat = await m.openChat();
        await chat.addQueryChunk(_question);
        final text = StreamController<String>();
        if (hooked) {
          (m.hooks.single as _Hooks).stream = text.stream.map(TextResponse.new);
        } else {
          (chat.session as _Session).nextText = text.stream;
        }
        final turn = blocking
            ? chat.generateChatResponse()
            : chat.generateChatResponseAsync().drain<void>();
        await pumpEventQueue();
        await expectLater(chat.clone(), throwsStateError);
        expect(m.engineOpened, hasLength(1));
        text.add('Hi');
        await text.close();
        await turn;
        await chat.clone();
      });
    }

    test('a model closed while the copy is made closes it', () async {
      final m = model();
      final chat = await m.openChat();
      final gate = Completer<void>();
      (chat.session as _Session).cloneGate = gate.future;
      final copy = expectLater(chat.clone(), throwsStateError);
      await pumpEventQueue();
      final closing = m.close();
      gate.complete();
      await copy;
      await closing;
      expect(m.engineOpened.map((s) => s.closed), everyElement(isTrue));
    });
  });

  group('contextTokens', () {
    test('is the engine\'s count, through a chat and a structured '
        'session', () async {
      final m = model();
      final chat = await m.openChat();
      expect(await chat.contextTokens(), 10);
      await chat.addQueryChunk(_question);
      expect(await chat.contextTokens(), 11);
      final structured = await m.openChat(
        responseFormat: ResponseFormat.jsonSchema({
          'type': 'object',
          'properties': {},
        }),
      );
      expect(await structured.contextTokens(), 10);
    });

    test('is null when the engine cannot say', () async {
      expect(await _Silent().contextTokens(), isNull);
    });
  });
}

final class _Silent extends InferenceModelSession {
  @override
  Future<void> addQueryChunk(Message message) async {}

  @override
  Stream<String> getResponseAsync() => const Stream.empty();

  @override
  Future<String> getResponse() async => '';

  @override
  Future<int> sizeInTokens(String text) async => 0;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> closeSession() async {}
}
