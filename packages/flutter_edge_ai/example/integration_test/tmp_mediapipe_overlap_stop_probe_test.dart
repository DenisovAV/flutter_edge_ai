// TEMPORARY probe for the flutter_edge_ai_mediapipe 1.4.0 review, not a
// regression test: delete it once its numbers are recorded.
//
// A streamed turn with a long prefill is stopped; the plugin holds the stop
// until the first text. The Dart side's wait for the native end is cut to
// 200 ms here, so the next turn starts while the first is still in its
// prefill (on a real device that wait is 60 s, and runs out the same way on a
// long enough prefill). The first generation must still stop at its first
// text: the session answers again about one prefill after the stop, not after
// the whole 2000-word reply.
//
// Model staged as for mediapipe_stop_test.dart:
//   flutter test integration_test/tmp_mediapipe_overlap_stop_probe_test.dart -d <id>
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
// ignore: implementation_imports
import 'package:flutter_edge_ai_mediapipe/src/mobile/mobile_inference_session.dart'
    as mediapipe
    show nativeStopWait;
import 'package:flutter_test/flutter_test.dart';

import 'inference_test_helpers.dart';
import 'voice_test_helpers.dart' show stagedModelPath;

const _task = String.fromEnvironment(
  'TASK',
  defaultValue: 'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task',
);

/// About 2,500 tokens of input, for a prefill that takes seconds.
final _longPrompt = Message(
  text:
      '${List.filled(60, 'The lighthouse keeper climbed the stairs every '
      'evening, lit the lamp and wrote the weather into his log book. ').join()}'
      '\nContinue this story in 2000 words.',
  isUser: true,
);

const _yes = Message(text: 'Say yes in one word.', isUser: true);

void main() {
  initIntegrationTest();

  testWidgets(
    'a stopped generation still stops at its first text when the next turn '
    'starts during its prefill',
    skip: !(Platform.isAndroid || Platform.isIOS),
    timeout: const Timeout(Duration(minutes: 30)),
    (_) async {
      await registerTestEngines();
      final path = await stagedModelPath(_task);
      expect(path, isNotNull, reason: '$_task is not staged on this device');
      await FlutterEdgeAi.installModel(
        modelType: ModelType.qwen,
        fileType: ModelFileType.task,
      ).fromFile(path!).install();
      final model = await FlutterEdgeAi.getActiveModel(
        maxTokens: 4096,
        preferredBackend: PreferredBackend.cpu,
      );
      final saved = mediapipe.nativeStopWait;
      try {
        // The prefill time here, from a turn that is not stopped early.
        final probe = await model.openSession(temperature: 0, topK: 1);
        await probe.addQueryChunk(_longPrompt);
        final clock = Stopwatch()..start();
        final firstText = Completer<Duration>();
        final sub = probe.getResponseAsync().listen((c) {
          if (c.isNotEmpty && !firstText.isCompleted) {
            firstText.complete(clock.elapsed);
          }
        });
        final prefill = await firstText.future.timeout(
          const Duration(minutes: 10),
        );
        await sub.cancel();
        await probe.close();
        print('[overlap] first text of the long prompt after $prefill');

        mediapipe.nativeStopWait = const Duration(milliseconds: 200);
        final s = await model.openSession(temperature: 0, topK: 1);
        try {
          await s.addQueryChunk(_longPrompt);
          final stoppedAt = Stopwatch()..start();
          final first = s.getResponseAsync().listen((_) {}, onError: (_) {});
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await first.cancel(); // the stop, held for the first text
          print('[overlap] cancel returned after ${stoppedAt.elapsed}');

          // The next turns start while the first may still prefill. Each one
          // the engine refuses is retried until one answers.
          var tries = 0;
          String? answer;
          Object? lastError;
          while (answer == null &&
              stoppedAt.elapsed < prefill * 3 + const Duration(minutes: 2)) {
            tries++;
            try {
              await s.addQueryChunk(_yes);
              final text = StringBuffer();
              await s.getResponseAsync().forEach(text.write);
              if (text.toString().trim().isNotEmpty) answer = text.toString();
            } catch (e) {
              lastError = e;
              await Future<void>.delayed(const Duration(milliseconds: 500));
            }
          }
          final recovered = stoppedAt.elapsed;
          print(
            '[overlap] answered "${answer?.trim()}" after $recovered, '
            '$tries tries, last error: $lastError',
          );
          expect(answer, isNotNull, reason: 'the session never answered again');
          expect(
            recovered,
            lessThan(prefill + const Duration(seconds: 15)),
            reason:
                'the stopped generation ran on past its first text '
                '(prefill $prefill)',
          );
        } finally {
          await s.close();
        }
      } finally {
        mediapipe.nativeStopWait = saved;
        await model.close();
      }
    },
  );
}
