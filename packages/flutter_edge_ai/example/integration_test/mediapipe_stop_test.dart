// A stop on a MediaPipe `.task` session (flutter_edge_ai_mediapipe 1.4.0):
// MediaPipe 0.10.35 aborts the process when a cancel reaches a generation
// within milliseconds of its start, so the plugin holds a stop until the first
// text and sends it then. These check that a stop right after a start neither
// aborts, loses the turn nor is lost itself (the story, thousands of
// characters when it runs out, stays short), on the blocking and the streamed call of an
// open session, on the single-session lane and through a chat, whose turn ends
// as TurnEnd.stopped; and that a blocking turn stopped after its first text
// returns that text.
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
import 'voice_test_helpers.dart' show awaitSimulatorSemantics, stagedModelPath;

const _task = String.fromEnvironment(
  'TASK',
  defaultValue: 'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task',
);

const _long = Message(
  text: 'Write a long story about a lighthouse keeper, 800 words.',
  isUser: true,
);

/// A stop held for the first text ends the turn within a few tokens of it.
const _shortReply = 200;

/// A turn stopped about a second after its first text, well under the story.
const _partialReply = 1500;

/// How long after a stop its turn may take to end: a prefill of a short prompt
/// and a few tokens.
const _stopTakes = Duration(seconds: 20);

/// [turn] ended soon after [sinceStop] began, with some text but not the
/// story: a stop that was lost lets it run to its end.
Future<String> _stopped(
  Future<String> turn,
  Stopwatch sinceStop,
  String tag, {
  int maxChars = _shortReply,
}) async {
  final text = await turn.timeout(const Duration(minutes: 3));
  final took = sinceStop.elapsed;
  print('[stop] $tag: ended $took after the stop, ${text.length} chars');
  expect(text, isNotEmpty, reason: '$tag: the text before the stop was lost');
  expect(text.length, lessThan(maxChars), reason: '$tag: the stop was lost');
  expect(took, lessThan(_stopTakes), reason: '$tag: the stop was lost');
  return text;
}

/// The whole of a streamed turn.
Future<String> _joined(Stream<String> stream) async {
  final text = StringBuffer();
  await stream.forEach(text.write);
  return text.toString();
}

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
  setUpAll(awaitSimulatorSemantics);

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
          final reply = s.getResponse();
          await Future<void>.delayed(first + const Duration(seconds: 1));
          final sinceStop = Stopwatch()..start();
          await s.stopGeneration();
          const tag = 'blocking, stopped after the first text';
          await _stopped(reply, sinceStop, tag, maxChars: _partialReply);
          await _answers(s, tag);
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
              final turn = blocking
                  ? s.getResponse()
                  : _joined(s.getResponseAsync());
              await Future<void>.delayed(Duration(milliseconds: delayMs));
              final sinceStop = Stopwatch()..start();
              await s.stopGeneration();
              final tag = '$lane, stop at $delayMs ms';
              await _stopped(turn, sinceStop, tag);
              await _answers(s, tag);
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

  testWidgets(
    'a stop right after a start on the single-session lane is not lost',
    skip: !mobile,
    timeout: const Timeout(Duration(minutes: 20)),
    (_) async {
      await open();
      try {
        final s = await model.createSession(temperature: 0, topK: 1);
        try {
          for (final blocking in [true, false]) {
            await s.addQueryChunk(_long);
            final turn = blocking
                ? s.getResponse()
                : _joined(s.getResponseAsync());
            await Future<void>.delayed(const Duration(milliseconds: 20));
            final sinceStop = Stopwatch()..start();
            await s.stopGeneration();
            final tag =
                'single session, ${blocking ? 'blocking' : 'streamed'}, '
                'stop at 20 ms';
            await _stopped(turn, sinceStop, tag);
            await _answers(s, tag);
          }
        } finally {
          await s.close();
        }
      } finally {
        await model.close();
      }
    },
  );

  testWidgets(
    'a stopped chat turn ends as TurnEnd.stopped and keeps its text',
    skip: !mobile,
    timeout: const Timeout(Duration(minutes: 20)),
    (_) async {
      await open();
      try {
        final chat = await model.openChat(temperature: 0, topK: 1);
        try {
          await chat.addQueryChunk(_long);
          final turn = _joined(
            chat.generateChatResponseAsync().map(
              (r) => r is TextResponse ? r.token : '',
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          final sinceStop = Stopwatch()..start();
          await chat.stopGeneration();
          await _stopped(turn, sinceStop, 'chat, stop at 20 ms');
          expect(chat.lastTurnEnd, TurnEnd.stopped);
        } finally {
          await chat.close();
        }
      } finally {
        await model.close();
      }
    },
  );
}
