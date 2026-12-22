// These tests cover the legacy singleton lane alongside open sessions.
// ignore_for_file: deprecated_member_use
// The experimental context window is what these tests read.
// ignore_for_file: experimental_member_use

// The model is where the two flutter_edge_ai session lanes meet flutter_local_ai:
// `createSession` keeps a singleton (replacing and closing its predecessor)
// while `openSession` returns detached sessions. Both lanes are newly routed
// through `LocalAiModel`, so the bookkeeping on each side has to agree —
// `model.sessions` here, `host.sessions`/`host.closedIds` at the host.

import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride, kIsWeb;
import 'package:flutter_edge_ai/engine.dart'
    show ChatRequest, ChatTurnHooks, Message, ModelType, RuntimeConfig, Tool;
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart'
    show BuiltInAiEngine;
import 'package:flutter_edge_ai_builtin_ai/src/builtin_ai_model.dart'
    show BuiltInAiChatTurnHooks, BuiltInAiModel, resetSamplingWarnings;
import 'package:flutter_local_ai/flutter_local_ai.dart'
    show
        LocalAiModel,
        LocalAiTool,
        LocalAiContextOverflowEvent,
        LocalAiHostEvent,
        debugLocalAiHost;
import 'package:flutter_local_ai/testing.dart' show FakeLocalAiHost;
import 'package:flutter_test/flutter_test.dart';

import 'adapter_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeLocalAiHost host;

  setUp(() {
    host = FakeLocalAiHost();
    debugLocalAiHost = host;
    resetSamplingWarnings();
  });

  tearDown(() async {
    debugLocalAiHost = null;
    await host.dispose();
  });

  Future<BuiltInAiModel> newModel([
    RuntimeConfig config = builtInConfig,
  ]) async {
    final model =
        await const BuiltInAiEngine().createModel(builtInSpec(), config)
            as BuiltInAiModel;
    addTearDown(model.close);
    return model;
  }

  group('context overflow', () {
    final web = BuiltInAiChatTurnHooks(web: true);

    Future<void> overflow(int id) async {
      host.emit(LocalAiContextOverflowEvent(sessionId: id));
      await pumpEventQueue();
    }

    test(
      'only the affected session becomes unknown and stays unknown',
      () async {
        final model = await newModel();
        final first = await model.openSession();
        final second = await model.openSession();
        expect(web.contextWindowStart(first, coreStart: null), isNull);
        expect(web.contextWindowStart(first, coreStart: 3), 3);
        await overflow(host.sessions.last.id);
        expect(web.contextWindowStart(first, coreStart: 3), 3);
        expect(web.contextWindowStart(second, coreStart: 3), isNull);
        expect(
          BuiltInAiChatTurnHooks(
            web: false,
          ).contextWindowStart(second, coreStart: 3),
          3,
        );
        await second.addQueryChunk(const Message(text: 'hi', isUser: true));
        await second.getResponse();
        expect(web.contextWindowStart(second, coreStart: 3), isNull);
      },
    );

    test('an overflow stream error makes the window unknown', () async {
      await host.dispose();
      final errorHost = _OverflowErrorHost();
      host = errorHost;
      debugLocalAiHost = errorHost;
      final model = await newModel();
      final session = await model.openSession();

      expect(web.contextWindowStart(session, coreStart: 0), 0);
      errorHost.emitStreamError(StateError('overflow stream failed'));
      await pumpEventQueue();
      expect(web.contextWindowStart(session, coreStart: 0), isNull);
    });

    test('a failed close still ends the session: it leaves the model\'s '
        'sessions, and the model\'s close releases the OS model', () async {
      final model = await newModel();
      final session = await model.openSession();
      host.closeSessionError = StateError('close failed');
      await expectLater(session.close(), throwsStateError);
      host.closeSessionError = null;
      expect(session.isClosed, isTrue);
      expect(model.sessions, isEmpty);
      await model.close();
      expect(host.calls, contains('closeModel'));
    });

    test('clearHistory replaces an overflowed session', () async {
      final model = await newModel();
      final chat = await model.openChat();
      final oldId = host.sessions.single.id;
      await overflow(oldId);
      expect(
        web.contextWindowStart(model.sessions.single, coreStart: 0),
        isNull,
      );
      expect(chat.contextWindow.start, kIsWeb ? isNull : 0);
      await chat.clearHistory();
      expect(chat.contextWindow.start, 0);
      expect(host.closedIds, contains(oldId));
      expect(web.contextWindowStart(model.sessions.single, coreStart: 0), 0);
      await overflow(oldId);
      expect(web.contextWindowStart(model.sessions.single, coreStart: 0), 0);
    });

    test('overflow during replacement replay stays unknown', () async {
      await host.dispose();
      host = _ReplayOverflowHost();
      debugLocalAiHost = host;
      final model = await newModel();
      final chat = await model.openChat();
      await chat.clearHistory(
        replayHistory: [const Message(text: 'replay', isUser: true)],
      );
      await pumpEventQueue();
      expect(chat.contextWindow.start, kIsWeb ? isNull : 0);
      expect(
        web.contextWindowStart(model.sessions.single, coreStart: 0),
        isNull,
      );
    });

    test(
      'a trim replaces the overflowed session with a known window',
      () async {
        final model = await newModel(
          const RuntimeConfig(maxTokens: 1024, modelPath: ''),
        );
        host.countTokensResult = 200;
        final chat = await model.openChat();
        await chat.addQuery(const Message(text: 'first', isUser: true));
        final reply = chat.generateChatResponse();
        await pumpEventQueue();
        host.emitDone(host.sessions.last.id, text: 'reply');
        await reply;
        final oldId = host.sessions.last.id;
        await overflow(oldId);
        expect(
          web.contextWindowStart(model.sessions.single, coreStart: 0),
          isNull,
        );
        host.countTokensResult = 600;
        await chat.addQuery(const Message(text: 'next', isUser: true));
        expect(host.sessions.last.id, isNot(oldId));
        expect(host.closedIds, contains(oldId));
        expect(chat.contextWindow.start, greaterThan(0));
        expect(
          web.contextWindowStart(
            model.sessions.single,
            coreStart: chat.contextWindow.start,
          ),
          chat.contextWindow.start,
        );
      },
    );
  });

  group('sampling', () {
    test('unset values keep flutter_local_ai\'s 0.8 / topK 1', () async {
      final model = await newModel();
      await model.createSession();
      expect(host.sessions.single.temperature, 0.8);
      expect(host.sessions.single.topK, 1);
      expect(host.sessions.single.topP, isNull);
    });

    test('values the caller sets reach the host', () async {
      final model = await newModel();
      await model.createSession(temperature: 0.3, topK: 5, topP: 0.9);
      expect(host.sessions.single.temperature, 0.3);
      expect(host.sessions.single.topK, 5);
      expect(host.sessions.single.topP, 0.9);
    });

    test('temperature 0 is greedy whatever topK is set', () async {
      final model = await newModel();
      await model.createSession(temperature: 0, topK: 5);
      expect(host.sessions.single.temperature, 0);
      expect(host.sessions.single.topK, 1);
    });

    test('warns once when topP is unsupported', () async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final model = await newModel();
      final lines = <String>[];
      Future<void> open(TargetPlatform platform) async {
        debugDefaultTargetPlatformOverride = platform;
        await runZoned(
          () => model.openSession(topK: 5, topP: 0.9),
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => lines.add(line),
          ),
        );
      }

      await open(TargetPlatform.windows);
      // A Windows platform override does not turn Chrome into native Windows.
      expect(
        lines.where((l) => l.contains('topP is ignored')),
        hasLength(kIsWeb ? 1 : 0),
      );
      await open(TargetPlatform.android);
      expect(
        lines.where((l) => l.contains('topP is ignored')),
        hasLength(kIsWeb ? 1 : 0),
      );
      await open(TargetPlatform.iOS);
      expect(lines.where((l) => l.contains('topP is ignored')), hasLength(1));
    });

    test('an invalid value throws before the live session is closed', () async {
      final model = await newModel();
      final live = await model.createSession();

      await expectLater(model.createSession(topK: 0), throwsArgumentError);
      expect(host.closedIds, isEmpty);
      expect(model.session, same(live));
    });

    test('openSession throws on an invalid value and opens nothing', () async {
      final model = await newModel();
      await expectLater(model.openSession(topP: 1.5), throwsArgumentError);
      expect(host.sessions, isEmpty);
    });

    test('says once that a temperature without topK stays greedy', () async {
      final model = await newModel();
      final lines = <String>[];
      await runZoned(
        () async {
          await model.openSession(temperature: 0.9);
          await model.openSession(temperature: 0.9, randomSeed: 3);
          await model.openSession(randomSeed: 4);
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => lines.add(line),
        ),
      );
      expect(lines.where((l) => l.contains('decodes greedily')), hasLength(1));
      expect(lines.where((l) => l.contains('randomSeed')), hasLength(1));
    });
  });

  group('session lanes', () {
    test('a model whose close has started opens no session; isClosed once '
        'the close has ended', () async {
      final model = await newModel();
      expect(model.isClosed, isFalse);

      final closing = model.close();
      await expectLater(model.openSession(), throwsStateError);
      await closing;
      expect(model.isClosed, isTrue);
    });

    test('the OS model is released before the close listeners fire', () async {
      // Core builds the next model once the listeners fire.
      final model = await newModel();
      bool? releasedFirst;
      model.addCloseListener(
        () => releasedFirst = host.calls.contains('closeModel'),
      );

      await model.close();
      expect(releasedFirst, isTrue);
    });

    test('createSession replaces and closes the previous singleton', () async {
      final model = await newModel();

      final first = await model.createSession();
      final second = await model.createSession();

      // The superseded session's native context must be released, not leaked.
      expect(host.closedIds, [1]);
      expect(model.session, same(second));
      expect(model.sessions, [second]);
      expect(first, isNot(same(second)));
    });

    test(
      'concurrent createSession leaves only the latest session open',
      () async {
        final model = await newModel();

        final sessions = await Future.wait([
          model.createSession(),
          model.createSession(),
        ]);

        expect(model.session, same(sessions.last));
        expect(model.sessions, hasLength(1));
        expect(host.sessions.first.closed, isTrue);
      },
    );

    test('openSession leaves the singleton lane alone', () async {
      final model = await newModel();

      final singleton = await model.createSession();
      final detached = await model.openSession();

      expect(model.session, same(singleton));
      expect(model.sessions, containsAll([singleton, detached]));
      expect(host.closedIds, isEmpty);
    });

    test('closing an open session removes it from sessions', () async {
      final model = await newModel();
      final detached = await model.openSession();

      await detached.close();

      expect(model.sessions, isNot(contains(detached)));
    });

    test('maxConcurrentSessions caps open sessions and the slot frees on '
        'close', () async {
      final model = await newModel(
        const RuntimeConfig(
          maxTokens: 4096,
          modelPath: '',
          maxConcurrentSessions: 1,
        ),
      );

      final first = await model.openSession();
      await expectLater(model.openSession(), throwsStateError);

      await first.close();
      // The cap is a live count, not a high-water mark.
      await model.openSession();
    });

    test(
      'openChat takes the model\'s own type, as createChat does (D8)',
      () async {
        final model = await newModel();
        final chat = await model.openChat();
        expect(chat.modelType, ModelType.general);
        expect(chat.supportAudio, isFalse);
        expect(model.sessions, contains(chat.session));
        expect(model.session, isNull);
      },
    );

    test(
      'openChat on a model loaded with image support supports images',
      () async {
        final model = await newModel(
          const RuntimeConfig(
            maxTokens: 4096,
            modelPath: '',
            supportImage: true,
          ),
        );
        final chat = await model.openChat();
        expect(chat.supportImage, isTrue);
      },
    );

    test(
      'openChat reports core\'s own context window start before overflow',
      () async {
        final model = await newModel();
        final chat = await model.openChat();
        await chat.addQuery(const Message(text: 'hi', isUser: true));
        expect(chat.contextWindow.start, 0);
        expect(chat.contextWindow.messages, hasLength(1));

        final session = model.sessions.single;
        expect(
          BuiltInAiChatTurnHooks().contextWindowStart(session, coreStart: 3),
          3,
        );
        final web = BuiltInAiChatTurnHooks(web: true);
        expect(web.contextWindowStart(session, coreStart: 3), 3);
        expect(web.contextWindowStart(session, coreStart: 0), 0);
        expect(web, isA<ChatTurnHooks>());
        // The model hands them to every chat it opens.
        expect(
          // ignore: invalid_use_of_protected_member
          model.createChatTurnHooks(model.resolveChatRequest(ChatRequest())),
          isA<BuiltInAiChatTurnHooks>(),
        );
      },
    );

    test('openChat refuses audio, as createChat does', () async {
      final model = await newModel();
      await expectLater(
        model.openChat(supportAudio: true),
        throwsArgumentError,
      );
      expect(model.sessions, isEmpty);
    });

    test('audio is rejected rather than silently dropped', () async {
      final model = await newModel();

      await expectLater(
        model.createSession(enableAudioModality: true),
        throwsUnsupportedError,
      );
    });

    test('LoRA is refused on both session lanes', () async {
      final model = await newModel();

      await expectLater(
        model.createSession(loraPath: '/tmp/adapter.bin'),
        throwsUnsupportedError,
      );
      await expectLater(
        model.openSession(loraPath: '/tmp/adapter.bin'),
        throwsUnsupportedError,
      );
    });

    test(
      'systemInstruction, temperature and maxOutputTokens reach the host',
      () async {
        final model = await newModel();

        await model.createSession(
          systemInstruction: 'Be terse.',
          maxOutputTokens: 128,
          temperature: 0.3,
        );

        expect(host.sessions.single.systemInstruction, 'Be terse.');
        expect(host.sessions.single.maxOutputTokens, 128);
        expect(host.sessions.single.temperature, 0.3);
      },
    );

    test(
      'flutter_edge_ai tools are not handed to the native tool runner',
      () async {
        final model = await newModel();

        // InferenceChat owns function calling on this engine: it weaves the
        // declarations into the prompt and parses the calls back out. Passing
        // them natively as well would run two tool loops for one turn, so the
        // tools handed in here must NOT reach the host's native tool API.
        await model.createSession(
          tools: const [
            Tool(
              name: 'getWeather',
              description: 'Current conditions for a city.',
              parameters: {
                'type': 'object',
                'properties': {
                  'city': {'type': 'string'},
                },
              },
            ),
          ],
        );

        expect(host.sessions.single.toolNames, isEmpty);
      },
    );
  });

  group('escape hatch', () {
    test(
      'localAiModel exposes the underlying flutter_local_ai model',
      () async {
        final model = await newModel();

        expect(model.localAiModel, isA<LocalAiModel>());
      },
    );

    test('native tools preserve their schema through localAiModel', () async {
      final model = await newModel();
      // The capability flutter_edge_ai's interface has no slot for: Apple's
      // native tool calling, driven through flutter_local_ai's own API while
      // the flutter_edge_ai lane keeps its prompt-woven tools.
      final native = await model.localAiModel.openSession(
        tools: [
          LocalAiTool(
            name: 'lookup',
            description: 'Local lookup',
            parameterSchema: const {
              'type': 'object',
              'properties': {
                'query': {'type': 'string'},
                'kind': {
                  'type': 'string',
                  'enum': ['city', 'country'],
                },
              },
              'required': ['query', 'kind'],
            },
            onCall: (arguments) async => {'found': arguments['query']},
          ),
        ],
      );
      addTearDown(native.close);

      expect(host.session(native.sessionId)!.toolNames, ['lookup']);
      expect(host.session(native.sessionId)!.toolSchemas['lookup'], {
        'type': 'object',
        'properties': {
          'query': {'type': 'string'},
          'kind': {
            'type': 'string',
            'enum': ['city', 'country'],
          },
        },
        'required': ['query', 'kind'],
      });
      expect(
        await host.invokeTool(native.sessionId, 'lookup', {
          'query': 'Rome',
          'kind': 'city',
        }),
        '{"found":"Rome"}',
      );
    });
  });

  group('close', () {
    test(
      'closing the model closes it at the host and empties sessions',
      () async {
        final model = await newModel();
        await model.createSession();

        await model.close();

        expect(host.modelClosed, isTrue);
        expect(model.sessions, isEmpty);
      },
    );

    test('close listeners fire so core can reset its bookkeeping', () async {
      final model = await newModel();
      var notified = false;
      model.addCloseListener(() => notified = true);

      await model.close();

      expect(notified, isTrue);
    });
  });
}

class _OverflowErrorHost extends FakeLocalAiHost {
  final _stream = StreamController<LocalAiHostEvent>.broadcast();

  @override
  Stream<LocalAiHostEvent> get events => _stream.stream;

  void emitStreamError(Object error) => _stream.addError(error);

  @override
  Future<void> dispose() async {
    await _stream.close();
    await super.dispose();
  }
}

class _ReplayOverflowHost extends FakeLocalAiHost {
  @override
  Future<void> addQueryChunk({
    required int sessionId,
    required String text,
  }) async {
    await super.addQueryChunk(sessionId: sessionId, text: text);
    emit(LocalAiContextOverflowEvent(sessionId: sessionId));
  }
}
