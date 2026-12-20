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
    exactEnd: Future.value(TurnEnd.endOfSequence),
    metrics: Future.value(const TurnMetrics(outputTokens: 1)),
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
  _Model({this.canClone = true, this.hooked = false, this.injects = false});

  final bool canClone;
  final bool hooked;

  /// The runtime renders the tool declarations.
  final bool injects;
  final engineOpened = <_Session>[];
  final hooks = <ChatTurnHooks>[];
  final requests = <SessionRequest>[];

  /// Holds the next session open when set.
  Future<void>? openGate;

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
    requests.add(request);
    await openGate;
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
  ResolvedChatRequest resolveChatRequest(ChatRequest request) {
    final r = super.resolveChatRequest(request);
    return ResolvedChatRequest(
      modelType: r.modelType,
      supportImage: r.supportImage,
      supportAudio: r.supportAudio,
      supportsFunctionCalls: r.supportsFunctionCalls,
      tools: r.tools,
      maxFunctionBufferLength: r.maxFunctionBufferLength,
      runtimeInjectsToolDeclarations: injects,
      temperature: r.temperature,
      randomSeed: r.randomSeed,
      topK: r.topK,
      topP: r.topP,
      tokenBuffer: r.tokenBuffer,
      loraPath: r.loraPath,
      enableThinking: r.enableThinking,
      toolChoice: r.toolChoice,
      systemInstruction: r.systemInstruction,
      maxOutputTokens: r.maxOutputTokens,
      responseFormat: r.responseFormat,
    );
  }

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

/// Not the closed session's StateError, which a rebuild would give too.
final _whileATurnRuns = throwsA(
  isA<StateError>().having(
    (e) => e.message,
    'message',
    contains('while a turn runs'),
  ),
);

void main() {
  _Model model({
    bool canClone = true,
    bool hooked = false,
    bool injects = false,
  }) {
    final model = _Model(canClone: canClone, hooked: hooked, injects: injects);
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
      expect(copy.runtimeInjectsToolDeclarations, isFalse);
      expect(chat.lastTurnEnd, TurnEnd.endOfSequence);
      expect(chat.lastTurnMetrics?.outputTokens, 1);
      expect(copy.lastTurnEnd, isNull);
      expect(copy.lastTurnMetrics, isNull);

      final session = copy.session as _Session;
      expect(m.engineOpened, [chat.session, session]);
      expect(session.staged, (chat.session as _Session).staged);
      expect(identical(m.hooks[0], m.hooks[1]), isFalse);
    });

    test('the copy keeps who renders the tools, and a session it rebuilds '
        'gets the original\'s request', () async {
      final m = model(injects: true);
      final chat = await m.openChat(
        supportsFunctionCalls: true,
        tools: const [Tool(name: 'get_time', description: 'Time.')],
        systemInstruction: 'Be brief.',
        temperature: 0.3,
      );
      final copy = await chat.clone();
      expect(copy.runtimeInjectsToolDeclarations, isTrue);
      await copy.clearHistory(replayHistory: const [_question]);
      expect((copy.session as _Session).staged, [_question]);
      for (final request in m.requests) {
        expect(request.systemInstruction, 'Be brief.');
        expect(request.temperature, 0.3);
        expect(request.tools.single.name, 'get_time');
      }
      expect(m.requests, hasLength(2));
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

      test('is copied without a rebuild; each chat rebuilds its own '
          'session at its next call, from the original\'s request', () async {
        final m = model();
        final chat = await replayed(m);
        await fail(chat);
        final failed = chat.session;
        final copy = await chat.clone();
        expect(chat.session, same(failed));
        expect((failed as _Session).closed, isFalse);
        final cloned = copy.session;
        for (final (one, before) in [(copy, cloned), (chat, failed)]) {
          await one.addQueryChunk(_question);
          expect(one.session, isNot(same(before)));
          final staged = (one.session as _Session).staged;
          expect(staged, hasLength(4), reason: 'tools prompt, old, a, q');
          expect(staged.skip(1), [...replay, _question]);
          await one.generateChatResponse();
          expect(one.fullHistory, hasLength(4));
        }
        expect(m.requests, hasLength(4));
        expect(m.requests.map((r) => r.tools.single.name).toSet(), {
          'get_time',
        });
      });

      test('cannot be cloned while a streamed turn rebuilds it', () async {
        final m = model();
        final chat = await replayed(m);
        await fail(chat);
        final gate = Completer<void>();
        m.openGate = gate.future;
        final turn = chat.generateChatResponseAsync().drain<void>();
        await pumpEventQueue();
        final opened = m.engineOpened.length;
        await expectLater(chat.clone(), _whileATurnRuns);
        expect(m.engineOpened, hasLength(opened));
        gate.complete();
        await turn;
        await chat.clone();
      });

      test('whose rebuild failed too cannot be cloned, and contextTokens '
          'fails, with the rebuild\'s error', () async {
        final m = model();
        final chat = await replayed(m);
        await fail(chat);
        m.openGate = Future.error(const FormatException('no session'))
          ..ignore();
        await expectLater(chat.addQueryChunk(_question), throwsFormatException);
        await expectLater(chat.clone(), throwsFormatException);
        await expectLater(chat.contextTokens(), throwsFormatException);
        m.openGate = null;
        await chat.clearHistory();
        await chat.clone();
        expect(await chat.contextTokens(), 10);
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
        await expectLater(chat.clone(), _whileATurnRuns);
        expect(m.engineOpened, hasLength(1));
        text.add('Hi');
        await text.close();
        await turn;
        await chat.clone();
      });
    }

    test('StateError in the same tick as a listen, and while the stream is '
        'paused', () async {
      for (final hooked in [false, true]) {
        final m = model(hooked: hooked);
        final chat = await m.openChat();
        await chat.addQueryChunk(_question);
        final text = StreamController<String>();
        if (hooked) {
          (m.hooks.single as _Hooks).stream = text.stream.map(TextResponse.new);
        } else {
          (chat.session as _Session).nextText = text.stream;
        }
        final done = Completer<void>();
        final turn = chat.generateChatResponseAsync().listen(
          (_) {},
          onDone: done.complete,
        );
        await expectLater(chat.clone(), _whileATurnRuns);
        text.add('Hi');
        await pumpEventQueue();
        turn.pause();
        await expectLater(chat.clone(), _whileATurnRuns);
        expect(m.engineOpened, hasLength(1));
        turn.resume();
        await text.close();
        await done.future;
        await chat.clone();
      }
    });

    for (final blocking in [true, false]) {
      test('StateError while a ${blocking ? 'blocking' : 'streaming'} '
          'structured turn runs, fine after it', () async {
        final m = model();
        final chat = await m.openChat(
          responseFormat: ResponseFormat.jsonSchema({
            'type': 'object',
            'properties': {},
          }),
        );
        final text = StreamController<String>();
        m.engineOpened.single.nextText = text.stream;
        final turn = blocking
            ? chat.generateChatResponse()
            : chat.generateChatResponseAsync().drain<void>();
        await pumpEventQueue();
        await expectLater(chat.clone(), _whileATurnRuns);
        text.add('{}');
        await text.close();
        await turn;
        await chat.clone();
      });
    }

    test('a trim put off by a streamed turn: refused while the next turn runs '
        'it, and a copy made before does its own', () async {
      final m = model();
      // 46 tokens (characters) fit.
      final chat = await m.openChat(tokenBuffer: 4050);
      await chat.addQueryChunk(Message(text: 'a' * 16, isUser: true));
      final text = StreamController<String>();
      (chat.session as _Session).nextText = text.stream;
      final streamed = chat.generateChatResponseAsync().listen((_) {});
      await pumpEventQueue();
      await chat.addQueryChunk(Message(text: 'b' * 16, isUser: true));
      await chat.addQueryChunk(Message(text: 'c' * 16, isUser: true));
      // A cancelled turn does not count its reply, so nothing trimmed yet.
      final cancelled = streamed.cancel();
      text.add('d');
      await cancelled;

      final copy = await chat.clone();
      final gate = Completer<void>();
      m.openGate = gate.future;
      final turn = chat.generateChatResponseAsync().drain<void>();
      await pumpEventQueue();
      await expectLater(chat.clone(), _whileATurnRuns);
      gate.complete();
      await turn;
      await chat.clone();

      final cloned = copy.session;
      await copy.generateChatResponse();
      expect(copy.session, isNot(same(cloned)));
      expect(
        (copy.session as _Session).staged.map((m) => m.text[0]),
        isNot(contains('a')),
      );
    });

    group('works after', () {
      for (final hooked in [false, true]) {
        final kind = hooked ? 'hooked' : 'core';
        Future<(InferenceChat, StreamController<String>)> open() async {
          final m = model(hooked: hooked);
          final chat = await m.openChat(
            supportsFunctionCalls: true,
            tools: const [Tool(name: 'get_time', description: 'Time.')],
          );
          await chat.addQueryChunk(_question);
          final text = StreamController<String>();
          if (hooked) {
            (m.hooks.single as _Hooks).stream = text.stream.map(
              TextResponse.new,
            );
          } else {
            (chat.session as _Session).nextText = text.stream;
          }
          return (chat, text);
        }

        test('a cancelled $kind stream', () async {
          final (chat, text) = await open();
          final turn = chat.generateChatResponseAsync().listen((_) {});
          text.add('Hi');
          await pumpEventQueue();
          final cancelled = turn.cancel();
          if (!hooked) text.add(' there');
          await cancelled;
          await chat.clone();
        });

        for (final blocking in [true, false]) {
          test('a failed ${blocking ? 'blocking' : 'streaming'} $kind '
              'turn', () async {
            final (chat, text) = await open();
            text.addError(StateError('broken'));
            unawaited(text.close());
            await expectLater(
              blocking
                  ? chat.generateChatResponse()
                  : chat.generateChatResponseAsync().drain<void>(),
              throwsStateError,
            );
            await chat.clone();
          });

          test('a refused option of a ${blocking ? 'blocking' : 'streaming'} '
              '$kind turn', () async {
            final (chat, _) = await open();
            for (final allowed in [null, <String>{}]) {
              await expectLater(
                blocking
                    ? chat.generateChatResponse(
                        toolChoice: ToolChoice.required,
                        allowedTools: allowed,
                      )
                    : chat
                          .generateChatResponseAsync(
                            toolChoice: ToolChoice.required,
                            allowedTools: allowed,
                          )
                          .drain<void>(),
                throwsA(isA<Error>()),
              );
              await chat.clone();
            }
          });
        }

        test('a $kind stream nobody listened to', () async {
          final (chat, _) = await open();
          chat.generateChatResponseAsync();
          await chat.clone();
        });
      }
    });

    test('StateError in the same tick as a listen to '
        'generateChatResponseWithTools', () async {
      final m = model();
      final chat = await m.openChat(
        supportsFunctionCalls: true,
        tools: const [Tool(name: 'get_time', description: 'Time.')],
      );
      await chat.addQueryChunk(_question);
      final text = StreamController<String>();
      (chat.session as _Session).nextText = text.stream;
      final done = Completer<void>();
      chat
          .generateChatResponseWithTools(onToolCall: (_) async => const {})
          .listen((_) {}, onDone: done.complete);
      await expectLater(chat.clone(), _whileATurnRuns);
      expect(m.engineOpened, hasLength(1));
      text.add('Hi');
      await text.close();
      await done.future;
      await chat.clone();
    });

    test('works inside onToolCall: the round before it has ended', () async {
      final chat = await model().openChat(
        supportsFunctionCalls: true,
        tools: const [Tool(name: 'get_time', description: 'Time.')],
      );
      await chat.addQueryChunk(_question);
      (chat.session as _Session).nextText = Stream.value(
        '{"name": "get_time", "parameters": {}}',
      );
      InferenceChat? copy;
      await chat
          .generateChatResponseWithTools(
            onToolCall: (_) async {
              (chat.session as _Session).nextText = null;
              copy = await chat.clone();
              return const {'time': 'noon'};
            },
          )
          .drain<void>();
      expect(copy!.fullHistory.map((m) => m.type), [
        MessageType.text,
        MessageType.toolCall,
      ]);
      expect(chat.fullHistory, hasLength(4));
    });

    for (final structured in [false, true]) {
      test('a ${structured ? 'structured ' : ''}chat closed while the copy is '
          'made: its session closes after the engine made it', () async {
        final m = model();
        final chat = await m.openChat(
          responseFormat: structured
              ? ResponseFormat.jsonSchema({'type': 'object', 'properties': {}})
              : null,
        );
        final source = m.engineOpened.single;
        final gate = Completer<void>();
        source.cloneGate = gate.future;
        final cloning = chat.clone();
        await pumpEventQueue();
        final closing = chat.close();
        await pumpEventQueue();
        expect(source.closed, isFalse);
        gate.complete();
        final copy = await cloning;
        await closing;
        expect(source.closed, isTrue);
        expect(m.engineOpened.last.closed, isFalse);
        await copy.addQueryChunk(_question);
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
