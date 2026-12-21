// TEMPORARY probe for the flutter_edge_ai_mediapipe 1.4.0 review, not a
// regression test: delete it once its answers are recorded.
//
// On iOS every turn runs on a clone of the session, and a second clone is taken
// with the turn's input queued. Two questions, each with its own model:
//
//   [close] a session closed in its prefill: the next session's turn waits for
//           it instead of failing, on open sessions and on the single-session
//           lane, and a model closed in a prefill can be loaded again at once.
//           Any text model:
//             --dart-define=TASK=Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task
//   [media] a clone with an image or audio queued: an image turn, a text
//           follow-up about the image, an over-long input after it (a context
//           limit that must keep the image), the follow-up again, and an audio
//           turn if the bundle has an audio encoder:
//             --dart-define=MEDIA_TASK=gemma-3n-E2B-it-int4.task
//           On the CPU, or with --dart-define=MEDIA_BACKEND=gpu.
//
// Both files are staged in the app's Documents (iOS) or
// /data/local/tmp/flutter_gemma_test/ (Android). A part whose file is not
// staged is skipped and says so.
//   flutter test integration_test/tmp_mediapipe_media_clone_test.dart -d <id>
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'inference_test_helpers.dart';
import 'voice_test_helpers.dart' show awaitSimulatorSemantics, stagedModelPath;

const _task = String.fromEnvironment(
  'TASK',
  defaultValue: 'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.task',
);
const _mediaTask = String.fromEnvironment(
  'MEDIA_TASK',
  defaultValue: 'gemma-3n-E2B-it-int4.task',
);

/// `cpu` or `gpu`, for the `[media]` part.
const _mediaBackend = String.fromEnvironment(
  'MEDIA_BACKEND',
  defaultValue: 'cpu',
);
const _maxTokens = int.fromEnvironment('MAX_TOKENS', defaultValue: 4096);

/// How many times the filler sentence is repeated: 60 is about 1,400 tokens.
const _repeats = int.fromEnvironment('REPEATS', defaultValue: 60);

final _long = Message(
  text:
      '${List.filled(_repeats, 'The lighthouse keeper climbed the stairs '
      'every evening, lit the lamp and wrote the weather into his log book. ').join()}'
      '\nContinue this story in 2000 words.',
  isUser: true,
);
const _short = Message(text: 'Say yes in one word.', isUser: true);

final _skipped = !(Platform.isAndroid || Platform.isIOS);

/// One streamed turn, printed: its text, or null when it failed.
Future<String?> _turn(InferenceModelSession s, Message m, String tag) async {
  final clock = Stopwatch()..start();
  Duration? first;
  final text = StringBuffer();
  try {
    await s.addQueryChunk(m);
    await for (final part in s.getResponseAsync()) {
      if (part.isNotEmpty) first ??= clock.elapsed;
      text.write(part);
    }
  } catch (e) {
    print('$tag: FAILED after ${clock.elapsed}: ${e.runtimeType} $e');
    return null;
  }
  print('$tag: first text $first, end ${clock.elapsed}, "$text"');
  return text.toString();
}

/// Starts the long turn on [s] and returns while it is in its prefill.
Future<void> _prefill(InferenceModelSession s, String tag) async {
  final clock = Stopwatch()..start();
  var chars = 0;
  await s.addQueryChunk(_long);
  s.getResponseAsync().listen(
    (part) => chars += part.length,
    onError: (Object e) => print('$tag: ended at ${clock.elapsed}: $e'),
    onDone: () => print('$tag: ended at ${clock.elapsed}, $chars chars'),
  );
  await Future<void>.delayed(const Duration(milliseconds: 400));
  expect(chars, 0, reason: '$tag: not in the prefill any more');
}

Future<bool> _install(String file, ModelType type, String tag) async {
  await registerTestEngines();
  final path = await stagedModelPath(file);
  if (path == null) {
    print('$tag $file is not staged: skipped');
    markTestSkipped('$file is not staged');
    return false;
  }
  await FlutterEdgeAi.installModel(
    modelType: type,
    fileType: ModelFileType.task,
  ).fromFile(path).install();
  return true;
}

void main() {
  initIntegrationTest();
  setUpAll(awaitSimulatorSemantics);

  testWidgets(
    'a session or a model closed in its prefill does not fail the next turn',
    skip: _skipped,
    timeout: const Timeout(Duration(minutes: 30)),
    (_) async {
      if (!await _install(_task, ModelType.qwen, '[close]')) return;
      Future<InferenceModel> load() => FlutterEdgeAi.getActiveModel(
        maxTokens: _maxTokens,
        preferredBackend: PreferredBackend.cpu,
      );
      var model = await load();
      final failed = <String>[];
      Future<void> next(InferenceModelSession s, String tag) async {
        final text = await _turn(s, _short, '[close] $tag');
        if (text == null || text.isEmpty) failed.add(tag);
      }

      try {
        for (var i = 1; i <= 3; i++) {
          final a = await model.openSession(topK: 1);
          final b = await model.openSession(topK: 1);
          await _prefill(a, '[close] open $i, A');
          final clock = Stopwatch()..start();
          await a.close();
          print('[close] open $i: A closed in ${clock.elapsed}');
          await next(b, 'open $i, B');
          await next(b, 'open $i, B again');
          await b.close();
        }
        for (var i = 1; i <= 3; i++) {
          final a = await model.createSession(topK: 1);
          await _prefill(a, '[close] single $i, A');
          final clock = Stopwatch()..start();
          await a.close();
          print('[close] single $i: A closed in ${clock.elapsed}');
          final b = await model.createSession(topK: 1);
          await next(b, 'single $i, B');
          await b.close();
        }
        for (var i = 1; i <= 2; i++) {
          final a = await model.openSession(topK: 1);
          await _prefill(a, '[close] model $i, A');
          final clock = Stopwatch()..start();
          await model.close();
          print('[close] model $i: closed in ${clock.elapsed}');
          model = await load();
          print('[close] model $i: loaded again at ${clock.elapsed}');
          final b = await model.openSession(topK: 1);
          await next(b, 'model $i, B');
          await b.close();
        }
      } finally {
        await model.close();
      }
      expect(failed, isEmpty);
    },
  );

  testWidgets(
    'an image turn, turns about the image, a refused one and an audio turn',
    skip: _skipped,
    timeout: const Timeout(Duration(minutes: 30)),
    (_) async {
      if (!await _install(_mediaTask, ModelType.gemmaIt, '[media]')) return;
      Future<InferenceModel> load({required bool audio}) =>
          FlutterEdgeAi.getActiveModel(
            maxTokens: _maxTokens,
            preferredBackend: PreferredBackend.values.byName(_mediaBackend),
            supportImage: true,
            maxNumImages: 1,
            supportAudio: audio,
          );
      final failed = <String>[];

      final model = await load(audio: false);
      try {
        final image = await rootBundle.load('assets/eg2_vision/stop_sign.png');
        final InferenceModelSession s;
        try {
          s = await model.openSession(topK: 1, enableVisionModality: true);
        } catch (e) {
          print('[media] image: $_mediaBackend refuses an image session: $e');
          rethrow;
        }
        for (final (tag, message) in [
          (
            'image',
            Message.withImage(
              text: 'What is in this picture? One sentence.',
              imageBytes: image.buffer.asUint8List(),
              isUser: true,
            ),
          ),
          (
            'follow-up',
            const Message(
              text: 'What colour is the sign in the picture? One word.',
              isUser: true,
            ),
          ),
        ]) {
          final text = await _turn(s, message, '[media] $tag');
          if (text == null || text.isEmpty) failed.add(tag);
        }
        final clock = Stopwatch()..start();
        try {
          await s.addQueryChunk(
            Message(
              text: 'The keeper lit the lamp. ' * _maxTokens,
              isUser: true,
            ),
          );
          final text = await s.getResponseAsync().join();
          failed.add('over-long');
          print('[media] over-long: not refused: "$text"');
        } on ContextLimitException catch (e) {
          print('[media] over-long: refused after ${clock.elapsed}: $e');
        }
        final text = await _turn(
          s,
          const Message(
            text: 'What word is written on the sign in the picture? One word.',
            isUser: true,
          ),
          '[media] after the refusal',
        );
        if (text == null || text.isEmpty) failed.add('after the refusal');
        await s.close();
      } finally {
        await model.close();
      }

      // A bundle without an audio encoder refuses the load or the session.
      InferenceModel? hearing;
      InferenceModelSession? s;
      try {
        hearing = await load(audio: true);
        s = await hearing.openSession(topK: 1, enableAudioModality: true);
      } catch (e) {
        print('[media] audio: no audio in this bundle: $e');
      }
      try {
        if (s != null) {
          final audio = await rootBundle.load(
            'assets/eg2_audio/kitchen_lights.wav',
          );
          final text = await _turn(
            s,
            Message.withAudio(
              text: 'Write down what is said in this recording.',
              audioBytes: audio.buffer.asUint8List(),
              isUser: true,
            ),
            '[media] audio',
          );
          if (text == null || text.isEmpty) failed.add('audio');
          await s.close();
        }
      } finally {
        await hearing?.close();
      }
      expect(failed, isEmpty);
    },
  );
}
