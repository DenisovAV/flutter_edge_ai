// ONNX images and audio on a phone or simulator (Android, iOS): the ORT-GenAI
// build the app bundles runs an LFM2-VL folder's vision encoder and a Gemma 4
// folder's speech encoder, on the CPU, through `OnnxEngine` as an app loads
// them. The device run of `flutter_edge_ai_onnx`'s
// `test/onnx_multimodal_host_smoke_test.dart`.
//
// Staged under `onnx_mm/` in the staging root: on Android
// /data/local/tmp/flutter_gemma_test (the suites' `stagedModelPath` root,
// readable by the app after `chmod -R a+rX`), on iOS the app's Documents:
//   vlm/     an lfm2_vl ORT-GenAI folder (litetune's smolvlm2 `cpu-int4`)
//   audio/   a gemma4 folder with vision and speech encoders (e2b-f32m)
//   media/   stop.png (a stop sign), circle.png, tone.wav, pic.png
//   media/audio_expected.txt, media/image_audio_expected.txt  optional: the
//            greedy replies Python onnxruntime-genai 0.20.0 gives
// iOS simulator: `xcrun simctl get_app_container <sim>
// dev.flutterberlin.flutterGemmaExample5 data`/Documents/onnx_mm. A group
// whose folder is not staged is skipped with the reason, unless
// ONNX_MM_REQUIRE_STAGED=true, which fails it: on DDP (`run_instrumented.sh`,
// `am instrument`) a run that skipped everything would read as passed.
//
//   flutter test integration_test/onnx_multimodal_device_test.dart -d <device> \
//     --no-uninstall
//   run_instrumented.sh integration_test/onnx_multimodal_device_test.dart \
//     ONNX_MM_REQUIRE_STAGED=true        (Android on DDP)
//
// Prints each reply and its timing.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
// ignore: implementation_imports — builds the model through the ONNX engine from a staged folder, as the host smoke does
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

/// More prompt tokens than one image adds at the least (smolvlm2: 64).
const _imageTokens = 32;

void _say(String line) {
  // ignore: avoid_print
  print('[onnx multimodal device] $line');
}

const _requireStaged = bool.fromEnvironment('ONNX_MM_REQUIRE_STAGED');

Future<String> _root() async => Platform.isAndroid
    ? '/data/local/tmp/flutter_gemma_test/onnx_mm'
    : '${(await getApplicationDocumentsDirectory()).path}/onnx_mm';

/// The staged folder [name] under `onnx_mm/`, or null (the test marked
/// skipped) when it has no `genai_config.json`.
Future<String?> _folder(String name) async {
  final dir = '${await _root()}/$name';
  if (File('$dir/genai_config.json').existsSync()) return dir;
  if (_requireStaged) fail('no ORT-GenAI folder staged at $dir');
  markTestSkipped('no ORT-GenAI folder staged at $dir; see the file header');
  return null;
}

Future<Uint8List> _media(String name) async {
  final file = File('${await _root()}/media/$name');
  expect(file.existsSync(), isTrue, reason: 'stage ${file.path}');
  return file.readAsBytesSync();
}

Future<String?> _expected(String name) async {
  final file = File('${await _root()}/media/$name');
  return file.existsSync() ? file.readAsStringSync() : null;
}

final _models = <String, InferenceModel>{};

/// The model of [dir], loaded once per folder and media, on the CPU.
Future<InferenceModel> _load(
  String dir, {
  bool image = false,
  bool audio = false,
  ModelType modelType = ModelType.general,
}) async {
  final key = '$dir:$image:$audio';
  if (_models[key] case final model?) return model;
  final watch = Stopwatch()..start();
  final model = await const OnnxEngine().createModel(
    InferenceModelSpec(
      name: 'onnx-mm',
      modelSource: FileSource('$dir/genai_config.json'),
      modelType: modelType,
      fileType: ModelFileType.onnx,
    ),
    RuntimeConfig(
      maxTokens: 4096,
      modelPath: '$dir/genai_config.json',
      preferredBackend: PreferredBackend.cpu,
      supportImage: image,
      supportAudio: audio,
      maxNumImages: 2,
    ),
  );
  _say(
    'loaded $dir in ${watch.elapsedMilliseconds} ms: decoder '
    '${model.activeBackend?.name}, vision ${model.activeVisionBackend?.name}, '
    'audio ${model.activeAudioBackend?.name}',
  );
  return _models[key] = model;
}

Future<String> _ask(InferenceModelSession session, Message message) async {
  final watch = Stopwatch()..start();
  await session.addQueryChunk(message);
  final out = StringBuffer();
  int? firstMs;
  await for (final piece in session.getResponseAsync()) {
    firstMs ??= watch.elapsedMilliseconds;
    out.write(piece);
  }
  final metrics = session.getSessionMetrics();
  _say(
    '${message.text} -> "${out.toString().trim()}" (first ${firstMs ?? '-'} '
    'ms, total ${watch.elapsedMilliseconds} ms, prompt ${metrics.inputTokens}, '
    'output ${metrics.outputTokens})',
  );
  return '$out';
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  tearDownAll(() async {
    for (final model in _models.values) {
      await model.close();
    }
  });

  const timeout = Timeout(Duration(minutes: 15));

  group('images (lfm2_vl)', () {
    testWidgets('a stop sign, a text follow-up, a second image', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final dir = await _folder('vlm');
        if (dir == null) return;
        final stop = await _media('stop.png');
        final circle = await _media('circle.png');
        final model = await _load(dir, image: true);
        expect(model.activeVisionBackend, PreferredBackend.cpu);
        final session = await model.openSession(topK: 1, maxOutputTokens: 48);
        addTearDown(session.close);

        final word = await _ask(
          session,
          Message.withImage(
            text: 'What word is written on the sign? Answer with the word.',
            imageBytes: stop,
            isUser: true,
          ),
        );
        expect(word.toUpperCase(), contains('STOP'));
        final first = session.getSessionMetrics().inputTokens;

        final colour = await _ask(
          session,
          const Message(
            text: 'What colour is the sign? Answer with one word.',
            isUser: true,
          ),
        );
        expect(colour.trim(), isNotEmpty);

        final shape = await _ask(
          session,
          Message.withImage(
            text: 'What shape is shown in this new image? Answer in one word.',
            imageBytes: circle,
            isUser: true,
          ),
        );
        expect(shape.trim(), isNotEmpty);
        // The turn replays the whole conversation, the first image and the
        // text turn included, plus the second image.
        expect(
          session.getSessionMetrics().inputTokens,
          greaterThan(first + _imageTokens),
        );
      });
    }, timeout: timeout);
  });

  group('audio (gemma4)', () {
    testWidgets('a clip answers as Python does, and a second clip in the '
        'conversation is an ArgumentError', (tester) async {
      await tester.runAsync(() async {
        final dir = await _folder('audio');
        if (dir == null) return;
        final clip = await _media('tone.wav');
        final model = await _load(
          dir,
          audio: true,
          modelType: ModelType.gemma4,
        );
        expect(model.activeAudioBackend, PreferredBackend.cpu);
        final session = await model.openSession(topK: 1, maxOutputTokens: 16);
        addTearDown(session.close);
        final reply = await _ask(
          session,
          Message.withAudio(
            text: 'Transcribe this audio.',
            audioBytes: clip,
            isUser: true,
          ),
        );
        if (await _expected('audio_expected.txt') case final expected?) {
          expect(reply, expected);
        } else {
          expect(reply, isNotEmpty);
        }
        // Gemma 4's processor takes one clip a prompt, and a media turn
        // replays the conversation: ORT-GenAI's own refusal.
        final refused = await _ask(
          session,
          Message.withAudio(text: 'Again.', audioBytes: clip, isUser: true),
        ).then<Object?>((_) => null, onError: (Object e) => e);
        _say('second clip: $refused');
        expect(refused, isA<ArgumentError>());
      });
    }, timeout: timeout);

    testWidgets('an image and a clip in one message answer as Python does', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final dir = await _folder('audio');
        if (dir == null) return;
        final picture = await _media('pic.png');
        final clip = await _media('tone.wav');
        final model = await _load(
          dir,
          image: true,
          audio: true,
          modelType: ModelType.gemma4,
        );
        expect(model.activeVisionBackend, PreferredBackend.cpu);
        final session = await model.openSession(topK: 1, maxOutputTokens: 16);
        addTearDown(session.close);
        final reply = await _ask(
          session,
          Message(
            text: 'Describe the picture and the sound.',
            isUser: true,
            imageBytes: picture,
            audioBytes: clip,
          ),
        );
        if (await _expected('image_audio_expected.txt') case final expected?) {
          expect(reply, expected);
        } else {
          expect(reply, isNotEmpty);
        }
      });
    }, timeout: timeout);
  });
}
