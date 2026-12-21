// What a MediaPipe `.task` chat reports after a turn on a phone (core 2.9.4):
// the time to the first text, which holds the wait for another chat's turn
// (two chats of one model, each counting its tokens while the other runs);
// no exact end and no token counts, which MediaPipe does not report; and the
// requests it refuses, after which the chat still answers.
//
// On iOS a token count does not wait for the other chat's turn (Android's
// does), so only its timing is not asked there.
//
// Model: any Qwen 2.5 `.task`, on the CPU, staged by name (`stagedModelPath`):
// on Android in /data/local/tmp/flutter_gemma_test, on iOS in the app's
// Documents:
//   flutter test integration_test/mediapipe_turn_report_test.dart -d <id> \
//     --dart-define=TASK=Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'inference_test_helpers.dart';
import 'voice_test_helpers.dart' show awaitSimulatorSemantics, stagedModelPath;

const _task = String.fromEnvironment(
  'TASK',
  defaultValue: 'Qwen2.5-0.5B-Instruct_multi-prefill-seq_q8_ekv1280.task',
);

Message _user(String text) => Message(text: text, isUser: true);

void main() {
  initIntegrationTest();
  setUpAll(awaitSimulatorSemantics);

  testWidgets(
    'a MediaPipe chat reports the time to the first text and refuses what '
    'the engine has not',
    // The `.task` engine has no desktop build.
    skip: !(Platform.isAndroid || Platform.isIOS),
    timeout: const Timeout(Duration(minutes: 20)),
    (_) async {
      await registerTestEngines();
      final path = await stagedModelPath(_task);
      expect(path, isNotNull, reason: '$_task is not staged on this device');
      await FlutterEdgeAi.installModel(
        modelType: ModelType.qwen,
        fileType: ModelFileType.task,
      ).fromFile(path!).install();
      final model = await FlutterEdgeAi.getActiveModel(
        maxTokens: 1024,
        preferredBackend: PreferredBackend.cpu,
      );
      try {
        final chat = await model.openChat(temperature: 0, topK: 1);
        final other = await model.openChat(temperature: 0, topK: 1);

        final watch = Stopwatch()..start();
        await chat.addQueryChunk(_user('What is the capital of France?'));
        final reply = await chat.generateChatResponse();
        final total = watch.elapsed;
        final metrics = chat.lastTurnMetrics!;
        print('[report] $reply in $total: $metrics');
        expect((reply as TextResponse).token, contains('Paris'));
        expect(metrics.timeToFirstToken, greaterThan(Duration.zero));
        expect(metrics.timeToFirstToken, lessThan(total));
        expect(metrics.outputTokens, isNull);
        expect(chat.lastTurnEnd, isNull);
        expect(await chat.contextTokens(), isNull);

        await expectLater(
          chat.addQueryChunk(
            Message.withVideo(
              text: 'What happens?',
              frames: [
                Uint8List.fromList([1]),
              ],
              isUser: true,
            ),
          ),
          throwsUnsupportedError,
        );
        await expectLater(chat.clone(), throwsUnsupportedError);
        await expectLater(
          model.openSession(repetitionPenalty: 1.2),
          throwsUnsupportedError,
        );

        // Two chats on one model: `other` sends its message and asks for its
        // reply while `chat` generates, and each counts its tokens while the
        // other one runs.
        await chat.addQueryChunk(_user('Count from 1 to 40.'));
        final started = Completer<void>();
        final counted = Completer<void>();
        chat.generateChatResponseAsync().listen(
          (_) => started.isCompleted ? null : started.complete(),
          onDone: counted.complete,
          onError: counted.completeError,
        );
        await started.future;
        // The premise: `chat`'s turn is still running when `other` adds.
        expect(
          counted.isCompleted,
          isFalse,
          reason: 'the first turn ended early',
        );
        final sent = Stopwatch()..start();
        final waited = counted.future.then((_) => sent.elapsed);
        await other.addQueryChunk(_user('What is the capital of Italy?'));
        // The chat counted the message's tokens, which on Android waited for
        // `chat`'s turn.
        final added = sent.elapsed;
        final second = await other.generateChatResponse();
        final wait = await waited;
        print(
          '[report] added in $added, waited $wait: $second '
          '${other.lastTurnMetrics} ${chat.lastTurnMetrics}',
        );
        expect((second as TextResponse).token, contains('Rome'));
        if (Platform.isAndroid) {
          expect(added, greaterThan(wait - const Duration(milliseconds: 200)));
        }
        expect(
          other.lastTurnMetrics!.timeToFirstToken,
          greaterThan(Duration.zero),
        );
        expect(
          chat.lastTurnMetrics!.timeToFirstToken,
          greaterThan(Duration.zero),
        );

        // A stopped turn: its end is known, and it has no numbers.
        await chat.addQueryChunk(_user('Count from 1 to 100.'));
        await for (final _ in chat.generateChatResponseAsync()) {
          unawaited(chat.stopGeneration());
        }
        print('[report] stopped: ${chat.lastTurnEnd} ${chat.lastTurnMetrics}');
        expect(chat.lastTurnEnd, TurnEnd.stopped);
        expect(chat.lastTurnMetrics, isNull);

        // A reply abandoned mid-way (the consumer stops listening): native is
        // stopped before the next turn, so the other chat answers at once.
        await chat.addQueryChunk(_user('Count from 1 to 200.'));
        await for (final _ in chat.generateChatResponseAsync()) {
          break;
        }
        print('[report] abandoned: ${chat.lastTurnEnd}');
        expect(chat.lastTurnEnd, TurnEnd.stopped);
        await other.addQueryChunk(_user('What is the capital of Spain?'));
        final third = await other.generateChatResponse();
        print('[report] after the abandoned turn: $third');
        expect((third as TextResponse).token, contains('Madrid'));
      } finally {
        await model.close();
      }
    },
  );
}
