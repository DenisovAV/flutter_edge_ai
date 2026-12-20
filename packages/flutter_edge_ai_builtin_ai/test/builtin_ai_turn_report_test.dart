// What a chat reports after a turn (`lastTurnEnd`, `lastTurnMetrics`,
// `contextTokens()`) and what `clone()` copies, on a fake host and through
// core's openChat, as an app sees it.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_edge_ai/engine.dart'
    show
        InferenceChat,
        InferenceModelSession,
        Message,
        ModelResponse,
        RuntimeConfig,
        TextResponse,
        ToolChoice,
        TurnEnd;
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart'
    show BuiltInAiEngine, BuiltInAiModel, BuiltInAiSession;
import 'package:flutter_local_ai/flutter_local_ai.dart' show debugLocalAiHost;
import 'package:flutter_local_ai/testing.dart' show FakeLocalAiHost;
import 'package:flutter_test/flutter_test.dart';

import 'adapter_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeLocalAiHost host;

  void install(FakeLocalAiHost fake) {
    host = fake;
    debugLocalAiHost = fake;
    addTearDown(fake.dispose);
  }

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    install(FakeLocalAiHost());
  });

  tearDown(() {
    debugLocalAiHost = null;
    debugDefaultTargetPlatformOverride = null;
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

  int idOf(InferenceChat chat) =>
      (chat.session as BuiltInAiSession).localAiSession.sessionId;

  /// The id of the host session opened last.
  int lastId() => host.sessions.last.id;

  Message user(String text) => Message(text: text, isUser: true);

  /// Sends [text] and returns the running turn, once the host has it.
  Future<({List<String> chunks, Future<void> done})> send(
    InferenceChat chat,
    String text,
  ) async {
    await chat.addQueryChunk(user(text));
    final chunks = <String>[];
    final done = chat.generateChatResponseAsync().forEach(
      (ModelResponse r) => chunks.add((r as TextResponse).token),
    );
    // A failure is read by the test, later.
    unawaited(done.catchError((Object _) {}));
    await pumpEventQueue();
    return (chunks: chunks, done: done);
  }

  group('turn report', () {
    test('a completed turn has the time to its first text and no end, because '
        'the platform gives no reason', () async {
      final chat = await (await newModel()).openChat();
      final id = lastId();
      final turn = await send(chat, 'hi');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      host.emitToken(id, 'Hel');
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      host.emitToken(id, 'lo');
      host.emitDone(id);
      await turn.done;

      expect(turn.chunks.join(), 'Hello');
      expect(chat.lastTurnEnd, isNull);
      final metrics = chat.lastTurnMetrics!;
      expect(
        metrics.timeToFirstToken!.inMilliseconds,
        inInclusiveRange(55, 300),
      );
      expect(metrics.inputTokens, isNull);
      expect(metrics.outputTokens, isNull);
      expect(metrics.tokensPerSecond, isNull);
    });

    test('Windows, which sends the reply whole, reports no time', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final chat = await (await newModel()).openChat();
      final turn = await send(chat, 'hi');
      host.emitToken(lastId(), 'Hello');
      host.emitDone(lastId());
      await turn.done;

      expect(turn.chunks, ['Hello']);
      expect(chat.lastTurnMetrics, isNull);
    });

    test('a stopped turn ends stopped, without metrics, and the next one does '
        'not inherit it', () async {
      final chat = await (await newModel()).openChat();
      final id = lastId();
      var turn = await send(chat, 'hi');
      host.emitToken(id, 'Hel');
      await pumpEventQueue();
      await chat.stopGeneration();
      host.emitDone(id);
      await turn.done;
      expect(turn.chunks.join(), 'Hel');
      expect(chat.lastTurnEnd, TurnEnd.stopped);
      expect(chat.lastTurnMetrics, isNull);

      turn = await send(chat, 'again');
      host.emitToken(id, 'ok');
      host.emitDone(id);
      await turn.done;
      expect(chat.lastTurnEnd, isNull);
      expect(chat.lastTurnMetrics, isNotNull);
    });

    test('a cancelled turn ends stopped, without metrics', () async {
      final chat = await (await newModel()).openChat();
      await chat.addQueryChunk(user('hi'));
      final turn = chat.generateChatResponseAsync().listen((_) {});
      await pumpEventQueue();
      host.emitToken(lastId(), 'Hel');
      await pumpEventQueue();
      final cancelled = turn.cancel();
      // The chat's stream takes a cancel at its next chunk.
      host.emitToken(lastId(), 'lo');
      await cancelled;
      await pumpEventQueue();

      expect(chat.lastTurnEnd, TurnEnd.stopped);
      expect(chat.lastTurnMetrics, isNull);
    });

    test('a turn whose session closes ends closed, without metrics', () async {
      final chat = await (await newModel()).openChat();
      final id = lastId();
      final turn = await send(chat, 'hi');
      host.emitToken(id, 'Hel');
      await pumpEventQueue();
      final closing = chat.close();
      host.emitDone(id);
      await closing;
      // The chat keeps the partial reply and fails on the closed session.
      await expectLater(turn.done, throwsStateError);

      expect(chat.lastTurnEnd, TurnEnd.closed);
      expect(chat.lastTurnMetrics, isNull);
    });

    test('a failed turn reports nothing', () async {
      final chat = await (await newModel()).openChat();
      final turn = await send(chat, 'hi');
      host.emitToken(lastId(), 'Hel');
      host.emitError(lastId(), 'boom');
      await expectLater(turn.done, throwsA(anything));

      expect(chat.lastTurnEnd, isNull);
      expect(chat.lastTurnMetrics, isNull);
    });
  });

  group('contextTokens', () {
    test('is what the host counts', () async {
      install(ContextUsageHost()..usage = 321);
      final chat = await (await newModel()).openChat();
      expect(await chat.contextTokens(), 321);
    });

    test('is null on a host without a count, never an estimate', () async {
      final chat = await (await newModel()).openChat();
      expect(await chat.contextTokens(), isNull);
    });
  });

  group('clone', () {
    late SnapshotHost snapshots;

    setUp(() => install(snapshots = SnapshotHost()));

    Future<void> turn(InferenceChat chat, int id, String text) async {
      final running = await send(chat, text);
      host.emitToken(id, 'ok');
      host.emitDone(id);
      await running.done;
    }

    test('copies the conversation and the options; afterwards the two are '
        'independent', () async {
      final chat = await (await newModel()).openChat(
        temperature: 0.3,
        topK: 5,
        topP: 0.5,
        maxOutputTokens: 99,
        systemInstruction: 'Be brief.',
      );
      final id = lastId();
      await turn(chat, id, 'first');

      final copy = await chat.clone();
      final copyId = lastId();
      expect(copyId, isNot(id));
      expect(snapshots.held[copyId], contains('first'));
      expect(host.session(copyId)!.systemInstruction, 'Be brief.');
      expect(host.session(copyId)!.maxOutputTokens, 99);

      await turn(copy, copyId, 'second');
      expect(snapshots.held[copyId], contains('second'));
      expect(snapshots.held[id], isNot(contains('second')));
    });

    test('a copy can be copied again, with everything it was given', () async {
      final chat = await (await newModel()).openChat();
      await turn(chat, lastId(), 'first');
      final copy = await chat.clone();

      await copy.addQueryChunk(user('queued'));
      await expectLater(copy.clone(), throwsUnsupportedError);

      final second = await chat.clone();
      final third = await second.clone();
      expect(snapshots.held[idOf(third)], contains('first'));
    });

    test('messages queued before the first turn go to the copy too', () async {
      final chat = await (await newModel(
        const RuntimeConfig(maxTokens: 4096, modelPath: '', supportImage: true),
      )).openChat();
      final id = lastId();
      await chat.addQueryChunk(
        Message.withImage(
          text: 'queued',
          imageBytes: Uint8List.fromList([7]),
          isUser: true,
        ),
      );

      await chat.clone();
      expect(lastId(), isNot(id));
      expect(snapshots.queued(lastId()), snapshots.queued(id));
      expect(host.session(lastId())!.images, [
        [7],
      ]);
    });

    test(
      'a message queued after a turn is refused, and opens nothing',
      () async {
        final chat = await (await newModel()).openChat();
        await turn(chat, lastId(), 'first');
        await chat.addQueryChunk(user('queued'));

        await expectLater(
          chat.clone(),
          throwsA(
            isA<UnsupportedError>().having(
              (e) => e.message,
              'message',
              contains('queued'),
            ),
          ),
        );
        expect(host.sessions, hasLength(1));
      },
    );

    test(
      'a turn run through localAiSession is not left out silently',
      () async {
        final chat = await (await newModel()).openChat();
        final native = (chat.session as BuiltInAiSession).localAiSession;
        await native.addQueryChunk('native');
        final running = native.getResponseAsync().drain<void>();
        await pumpEventQueue();
        host.emitDone(native.sessionId);
        await running;
        await chat.addQueryChunk(user('queued'));

        await expectLater(chat.clone(), throwsUnsupportedError);
      },
    );

    test('a failed copy closes the session it opened', () async {
      final model = await newModel();
      final chat = await model.openChat();
      await turn(chat, lastId(), 'first');
      snapshots.restoreError = StateError('restore failed');

      await expectLater(chat.clone(), throwsStateError);
      expect(host.sessions, hasLength(2));
      expect(host.closedIds, [lastId()]);
      expect(model.sessions, hasLength(1));
    });

    test('counts toward maxConcurrentSessions', () async {
      final chat = await (await newModel(
        const RuntimeConfig(
          maxTokens: 4096,
          modelPath: '',
          maxConcurrentSessions: 1,
        ),
      )).openChat();
      await expectLater(chat.clone(), throwsStateError);
    });

    test('is refused on a host without snapshots', () async {
      install(FakeLocalAiHost());
      final chat = await (await newModel()).openChat();
      await expectLater(chat.clone(), throwsUnsupportedError);
      expect(host.sessions, hasLength(1));
    });
  });

  test(
    'options no OS model takes are refused before a session opens',
    () async {
      final model = await newModel();
      final opens = <Future<InferenceModelSession> Function()>[
        () => model.openSession(repetitionPenalty: 1.2),
        () => model.openSession(thinkingTokenBudget: 64, enableThinking: true),
        () => model.openSession(visualTokenBudget: 70),
      ];
      for (final open in opens) {
        await expectLater(open(), throwsUnsupportedError);
      }
      expect(host.sessions, isEmpty);

      final chat = await model.openChat();
      await chat.addQueryChunk(user('hi'));
      await expectLater(
        chat.generateChatResponse(toolChoice: ToolChoice.required),
        throwsA(anything),
      );
      expect(host.calls, isNot(contains('generateResponseAsync')));
    },
  );
}
