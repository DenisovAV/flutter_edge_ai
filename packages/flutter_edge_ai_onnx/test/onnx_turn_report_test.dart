// What core 2.9.4 asks of a session, on the REAL `GenAiFfiClient` and worker
// loop over the scripted engine (`test/fakes/fake_gen_ai_worker.dart`): a
// turn's exact end and its numbers, the context's length, the repetition
// penalty, and what ORT-GenAI has no way to do, refused.
// ignore_for_file: invalid_use_of_protected_member

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';
import 'fakes/fake_gen_ai_worker.dart';

Future<void> _waitForLine(File log, String line) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!log.existsSync() || !log.readAsLinesSync().contains(line)) {
    if (DateTime.now().isAfter(deadline)) {
      fail('the worker never logged "$line"');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory tmp;
  late File log;
  late GenAiFfiClient client;
  late OnnxInferenceModel model;

  OnnxInferenceModel modelOn(GenAiClient client) {
    final model = OnnxInferenceModel(
      client: client,
      maxTokens: 1024,
      modelType: ModelType.general,
      activeBackend: null,
      onClose: () {},
    );
    addTearDown(model.close);
    return model;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('onnx_turn');
    addTearDown(() => tmp.delete(recursive: true));
    log = File('${tmp.path}/worker.log');
    client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
    await client.load(jsonEncode({'log': log.path}));
    model = modelOn(client);
  });

  /// Sends [script] (see the fake's header) as one turn of [session].
  Future<EngineTurn> start(
    InferenceModelSession session,
    Map<String, Object?> script,
  ) async {
    await session.addQueryChunk(
      Message(text: jsonEncode(script), isUser: true),
    );
    return session.startTurn();
  }

  group('a turn reports', () {
    test('its exact end and the worker\'s numbers', () async {
      final session = await model.openSession();
      for (final end in [
        TurnEnd.endOfSequence,
        TurnEnd.outputLimit,
        TurnEnd.contextLimit,
      ]) {
        final turn = await start(session, {
          'chunks': ['a', 'b', 'c', 'd'],
          'end': end.name,
        });
        await turn.text.drain<void>();
        expect(await turn.exactEnd, end);
        final metrics = (await turn.metrics)!;
        // The scripted engine: a prompt token per chunk, 1 ms per token.
        expect(metrics.inputTokens, 4);
        expect(metrics.outputTokens, 4);
        // Four tokens, three of them decoded in the timed 4 ms.
        expect(metrics.tokensPerSecond, 750);
        expect(metrics.timeToFirstToken, isNotNull);
      }
    });

    test('no decode speed for one token', () async {
      final turn = await start(await model.openSession(), {
        'chunks': ['a'],
      });
      await turn.text.drain<void>();
      expect((await turn.metrics)!.tokensPerSecond, isNull);
    });

    test('no first-token time for a reply without text', () async {
      final turn = await start(await model.openSession(), {'chunks': const []});
      await turn.text.drain<void>();
      final metrics = (await turn.metrics)!;
      expect(metrics.outputTokens, 0);
      expect(metrics.timeToFirstToken, isNull);
    });

    test('a first-token time from the send, another session\'s turn '
        'included, and not the whole reply', () async {
      final a = await model.openSession();
      final b = await model.openSession();
      final first = await start(a, {
        'chunks': ['a', 'b'],
        'delayMs': 150,
      });
      final second = await start(b, {
        'chunks': ['x', 'y', 'z'],
        'delayMs': 100,
      });
      await Future.wait([first.text.drain<void>(), second.text.drain<void>()]);
      final time = (await second.metrics)!.timeToFirstToken!;
      // 2 x 150 ms of the other turn, 100 ms to its own first token; its
      // whole reply takes 200 ms more.
      expect(time, greaterThanOrEqualTo(const Duration(milliseconds: 380)));
      final whole = (await first.metrics)!.timeToFirstToken!;
      expect(whole, lessThan(const Duration(milliseconds: 290)));
    });

    test('a stop exactly and without numbers, also by a cancelled '
        'subscription', () async {
      final session = await model.openSession();
      Future<EngineTurn> running() => start(session, {
        'chunks': ['a', 'b'],
        'untilStopped': true,
      });
      final stopped = await running();
      final text = stopped.text.join();
      await _waitForLine(log, 'generate:1');
      await session.stopGeneration();
      await text;

      final cancelled = await running();
      await cancelled.text.first;

      for (final turn in [stopped, cancelled]) {
        expect(await turn.end, TurnEnd.stopped);
        expect(await turn.exactEnd, TurnEnd.stopped);
        expect(await turn.metrics, isNull);
      }
    });

    test('a close exactly and without numbers', () async {
      final session = await model.openSession();
      final turn = await start(session, {
        'chunks': ['a'],
        'untilStopped': true,
      });
      final text = turn.text.join();
      await _waitForLine(log, 'generate:1');
      await session.close();
      await text;
      expect(await turn.exactEnd, TurnEnd.closed);
      expect(await turn.metrics, isNull);
    });

    test('a close without numbers, also when the reply had just '
        'ended', () async {
      final session = await model.openSession();
      final turn = await start(session, {
        'chunks': ['a'],
        'gateAtTail': true,
      });
      final text = turn.text.join();
      await _waitForLine(log, 'tail');
      final closed = session.close();
      File('${log.path}.release').writeAsStringSync('');
      await text;
      await closed;
      expect(await turn.exactEnd, TurnEnd.closed);
      expect(await turn.metrics, isNull);
    });

    test('nothing for a turn that failed', () async {
      final turn = await start(await model.openSession(), {'throw': true});
      await expectLater(turn.text.join(), throwsStateError);
      expect(await turn.exactEnd, isNull);
      expect(await turn.metrics, isNull);
    });

    test('contextLimit and no numbers for a refused prompt', () async {
      final turn = await start(await model.openSession(), {
        'contextFull': true,
      });
      await expectLater(
        turn.text.join(),
        throwsA(isA<ContextLimitException>()),
      );
      expect(await turn.exactEnd, TurnEnd.contextLimit);
      expect(await turn.metrics, isNull);
    });

    test('no numbers for a turn stopped before it ran', () async {
      final a = await model.openSession();
      final b = await model.openSession();
      final running = await start(a, {
        'chunks': ['a'],
        'untilStopped': true,
      });
      final text = running.text.join();
      await _waitForLine(log, 'generate:1');
      final waiting = await start(b, {
        'chunks': ['b'],
      });
      final waitingText = waiting.text.join();
      await b.stopGeneration();
      await a.stopGeneration();
      await text;
      await waitingText;
      expect(await waiting.exactEnd, TurnEnd.stopped);
      expect(await waiting.metrics, isNull);
    });

    test('nothing on a client that reports nothing', () async {
      final fake = FakeGenAiClient();
      await fake.load('m');
      final turn = await start(await modelOn(fake).openSession(), {'a': 1});
      await turn.text.drain<void>();
      expect(turn.exactEnd, isNull);
      expect(turn.metrics, isNull);
    });

    test('to the app through the chat', () async {
      final chat = await model.openChat();
      await chat.addQueryChunk(
        Message(
          text: jsonEncode({
            'chunks': ['a', 'b'],
            'end': 'outputLimit',
          }),
          isUser: true,
        ),
      );
      await chat.generateChatResponse();
      expect(chat.lastTurnEnd, TurnEnd.outputLimit);
      expect(chat.lastTurnMetrics!.outputTokens, 2);
    });
  });

  group('contextTokens', () {
    Map<String, Object?> one({bool drop = false}) => {
      'chunks': ['a'],
      'dropGenerator': drop,
    };

    test('is 0 before the first turn, then the generator\'s count, per '
        'session', () async {
      final a = await model.openSession();
      final b = await model.openSession();
      expect(await a.contextTokens(), 0);
      await (await start(a, one())).text.drain<void>();
      await (await start(a, one())).text.drain<void>();
      expect(await a.contextTokens(), 20);
      expect(await b.contextTokens(), 0);
    });

    test('is null when the context has to be rebuilt', () async {
      final session = await model.openSession();
      await (await start(session, one(drop: true))).text.drain<void>();
      expect(await session.contextTokens(), isNull);
    });

    test('waits for the turn in flight', () async {
      final session = await model.openSession();
      final turn = await start(session, {
        'chunks': ['a', 'b'],
        'delayMs': 50,
      });
      final text = turn.text.drain<void>();
      expect(await session.contextTokens(), 10);
      await text;
    });

    test('is an error when the session closes while it waits', () async {
      final session = await model.openSession();
      final other = await model.openSession();
      final turn = await start(other, {
        'chunks': ['a'],
        'untilStopped': true,
      });
      final text = turn.text.drain<void>();
      await _waitForLine(log, 'generate:2');
      final tokens = expectLater(session.contextTokens(), throwsStateError);
      final closed = session.close();
      await other.stopGeneration();
      await text;
      await closed;
      await tokens;
    });

    test('is null on another client, an error once closed', () async {
      final fake = FakeGenAiClient();
      await fake.load('m');
      final other = await modelOn(fake).openSession();
      expect(await other.contextTokens(), isNull);
      final session = await model.openSession();
      await session.close();
      await expectLater(session.contextTokens(), throwsStateError);
    });
  });

  group('repetitionPenalty', () {
    test('reaches the generator\'s search options; unset sends none', () async {
      for (final (penalty, expected) in [
        (1.3, {'repetition_penalty': 1.3}),
        (null, const <String, Object?>{}),
      ]) {
        final session = await model.openSession(repetitionPenalty: penalty);
        final turn = await start(session, {'echoOptions': true});
        expect(jsonDecode(await turn.text.join()), expected);
      }
    });

    test('is refused on a client not known to apply it', () async {
      final fake = FakeGenAiClient();
      await fake.load('m');
      await expectLater(
        modelOn(fake).openSession(repetitionPenalty: 1.3),
        throwsUnsupportedError,
      );
    });
  });

  group('refused', () {
    test('video, before the message is queued', () async {
      final session = await model.openSession();
      await expectLater(
        session.addQueryChunk(
          Message.withVideo(
            text: 'what happens?',
            frames: [
              Uint8List.fromList([1]),
            ],
            isUser: true,
          ),
        ),
        throwsUnsupportedError,
      );
      final turn = await start(session, {
        'chunks': ['ok'],
      });
      expect(await turn.text.join(), 'ok');
    });

    test('a thinking budget, an image budget, a tool choice for one message, '
        'a clone', () async {
      await expectLater(
        model.openSession(enableThinking: true, thinkingTokenBudget: 10),
        throwsUnsupportedError,
      );
      await expectLater(
        model.openSession(visualTokenBudget: 70),
        throwsUnsupportedError,
      );
      final session = await model.openSession();
      expect(
        () => session.startTurnWith(
          const TurnOptions(toolChoice: ToolChoice.required),
        ),
        throwsUnsupportedError,
      );
      await expectLater(session.cloneSession(), throwsUnsupportedError);
    });
  });
}
