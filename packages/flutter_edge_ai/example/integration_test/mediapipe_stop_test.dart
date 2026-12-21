// A stop on a MediaPipe `.task` session (flutter_edge_ai_mediapipe 1.4.0):
// MediaPipe 0.10.35 aborts the process when a cancel reaches a generation
// within milliseconds of its start, so the plugin holds a stop until the first
// text and sends it then. These check that a stop right after a start neither
// aborts nor loses the turn, on the blocking and the streamed call, and that a
// blocking turn stopped after its first text returns that text.
//
// Model: a Qwen 2.5 `.task`, staged by name (`stagedModelPath`): on Android in
// /data/local/tmp/flutter_gemma_test/, on iOS in the app's Documents:
//   flutter test integration_test/mediapipe_stop_test.dart -d <id> \
//     --dart-define=TASK=Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'inference_test_helpers.dart';
import 'voice_test_helpers.dart' show stagedModelPath;

const _task = String.fromEnvironment(
  'TASK',
  defaultValue: 'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task',
);

const _long = Message(
  text: 'Write a long story about a lighthouse keeper, 800 words.',
  isUser: true,
);

/// The session still answers after the stop.
Future<void> _answers(InferenceModelSession s, String tag) async {
  await s.addQueryChunk(
    const Message(text: 'Say yes in one word.', isUser: true),
  );
  final text = StringBuffer();
  await s.getResponseAsync().forEach(text.write);
  print('[stop] $tag: next turn "${text.toString().trim()}"');
  expect(
    text.toString().trim(),
    isNotEmpty,
    reason: '$tag: no answer after the stop',
  );
}

void main() {
  initIntegrationTest();

  final mobile = Platform.isAndroid || Platform.isIOS;

  late InferenceModel model;

  Future<void> open() async {
    await registerTestEngines();
    final path = await stagedModelPath(_task);
    expect(path, isNotNull, reason: '$_task is not staged on this device');
    await FlutterEdgeAi.installModel(
      modelType: ModelType.qwen,
      fileType: ModelFileType.task,
    ).fromFile(path!).install();
    model = await FlutterEdgeAi.getActiveModel(
      maxTokens: 4096,
      preferredBackend: PreferredBackend.cpu,
    );
  }

  testWidgets(
    'a blocking turn stopped after its first text returns that text',
    skip: !mobile,
    timeout: const Timeout(Duration(minutes: 20)),
    (_) async {
      await open();
      try {
        // How long the first text takes here, from a streamed turn.
        final probe = await model.openSession(temperature: 0, topK: 1);
        await probe.addQueryChunk(_long);
        final clock = Stopwatch()..start();
        final firstText = Completer<Duration>();
        final sub = probe.getResponseAsync().listen((c) {
          if (c.isNotEmpty && !firstText.isCompleted) {
            firstText.complete(clock.elapsed);
          }
        });
        final first = await firstText.future.timeout(
          const Duration(minutes: 5),
        );
        await sub.cancel();
        await probe.close();
        print('[stop] first text after $first');

        final s = await model.openSession(temperature: 0, topK: 1);
        try {
          await s.addQueryChunk(_long);
          final watch = Stopwatch()..start();
          final reply = s.getResponse();
          await Future<void>.delayed(first + const Duration(seconds: 1));
          await s.stopGeneration();
          final text = await reply.timeout(const Duration(minutes: 3));
          print(
            '[stop] blocking reply after ${watch.elapsed}: '
            '${text.length} chars',
          );
          expect(text, isNotEmpty, reason: 'the text before the stop was lost');
          await _answers(s, 'blocking, stopped after the first text');
        } finally {
          await s.close();
        }
      } finally {
        await model.close();
      }
    },
  );

  for (final blocking in [true, false]) {
    final lane = blocking ? 'blocking' : 'streamed';
    testWidgets(
      'a stop within milliseconds of a $lane start neither aborts nor '
      'loses the turn',
      skip: !mobile,
      timeout: const Timeout(Duration(minutes: 30)),
      (_) async {
        await open();
        try {
          for (final delayMs in [5, 20, 50]) {
            final s = await model.openSession(temperature: 0, topK: 1);
            try {
              await s.addQueryChunk(_long);
              final watch = Stopwatch()..start();
              final Future<String> turn;
              if (blocking) {
                turn = s.getResponse();
              } else {
                final text = StringBuffer();
                turn = s
                    .getResponseAsync()
                    .forEach(text.write)
                    .then((_) => text.toString());
              }
              await Future<void>.delayed(Duration(milliseconds: delayMs));
              await s.stopGeneration();
              final text = await turn.timeout(const Duration(minutes: 3));
              print(
                '[stop] $lane, stop at $delayMs ms: ended after '
                '${watch.elapsed}, ${text.length} chars',
              );
              await _answers(s, '$lane, stop at $delayMs ms');
            } finally {
              await s.close();
            }
          }
        } finally {
          await model.close();
        }
      },
    );
  }
}
