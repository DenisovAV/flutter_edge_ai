// Host smoke test: REAL ORT-GenAI images and audio through `OnnxEngine`, the
// worker isolate and the multimodal processor. Skipped unless the libraries
// and a model folder are given:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=<dir with libonnxruntime + -genai>
//   ONNX_SMOKE_BACKEND=cpu|gpu                     (default cpu)
// Images (a vision export, e.g. litetune's smolvlm2 `cpu-int4`):
//   ONNX_SMOKE_VLM_DIR=<folder>
//   ONNX_SMOKE_IMAGE_A=<a stop sign, PNG or JPEG>
//   ONNX_SMOKE_IMAGE_B=<a red circle, PNG or JPEG>
//   ONNX_SMOKE_ONE_IMAGE=1   for a folder whose vision encoder takes one
//                            image (InternVL3): the second image is refused
// Audio (an export with a speech encoder, e.g. a Gemma 4 folder):
//   ONNX_SMOKE_AUDIO_DIR=<folder>
//   ONNX_SMOKE_AUDIO=<WAV>
//   ONNX_SMOKE_AUDIO_EXPECTED=<file>  optional: the greedy reply Python
//                                     onnxruntime-genai gives the same prompt
//   ONNX_SMOKE_AUDIO_IMAGE=<PNG>      optional: an image sent with the clip
//                                     (a folder with a vision encoder too)
//   ONNX_SMOKE_AUDIO_IMAGE_EXPECTED=<file>  optional: Python's greedy reply
// The CPU refusal of a folder whose encoders declare WebGPU:
//   ONNX_SMOKE_WEBGPU_DIR=<a webgpu-* folder>
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_test/flutter_test.dart';

String? _env(String name) => switch (Platform.environment[name]) {
  final value? when value.isNotEmpty => value,
  _ => null,
};

PreferredBackend get _backend => _env('ONNX_SMOKE_BACKEND') == 'gpu'
    ? PreferredBackend.gpu
    : PreferredBackend.cpu;

Future<InferenceModel> _load(
  String dir, {
  bool image = false,
  bool audio = false,
  int? maxNumImages,
  PreferredBackend? backend,
}) {
  final watch = Stopwatch()..start();
  return const OnnxEngine()
      .createModel(
        InferenceModelSpec(
          name: 'smoke',
          modelSource: FileSource('$dir/genai_config.json'),
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ),
        RuntimeConfig(
          maxTokens: 4096,
          modelPath: '$dir/genai_config.json',
          preferredBackend: backend ?? _backend,
          supportImage: image,
          supportAudio: audio,
          maxNumImages: maxNumImages,
        ),
      )
      .then((model) {
        _say(
          'loaded $dir in ${watch.elapsedMilliseconds} ms: '
          'decoder ${model.activeBackend?.name}, '
          'vision ${model.activeVisionBackend?.name}, '
          'audio ${model.activeAudioBackend?.name}',
        );
        return model;
      });
}

void _say(String line) {
  // ignore: avoid_print
  print('[multimodal smoke] $line');
}

/// More prompt tokens than one image adds at the least: smolvlm2 gives an
/// image 64, Gemma 4 E2B about 260.
const _imageTokens = 32;

/// [message] sent on [session], the reply streamed; with [stopAfterFirst],
/// stopped at its first chunk.
Future<String> _ask(
  InferenceModelSession session,
  Message message, {
  bool stopAfterFirst = false,
}) async {
  final watch = Stopwatch()..start();
  await session.addQueryChunk(message);
  final out = StringBuffer();
  int? firstMs;
  await for (final piece in session.getResponseAsync()) {
    firstMs ??= watch.elapsedMilliseconds;
    out.write(piece);
    if (stopAfterFirst && out.isNotEmpty) {
      await session.stopGeneration();
    }
  }
  final metrics = session.getSessionMetrics();
  _say(
    '${message.text.split('\n').first} -> "${out.toString().trim()}" '
    '(first ${firstMs ?? '-'} ms, total ${watch.elapsedMilliseconds} ms, '
    'prompt ${metrics.inputTokens}, output ${metrics.outputTokens})',
  );
  return '$out';
}

void main() {
  final libs = _env(genAiLibsDirEnvVar);
  final vlmDir = _env('ONNX_SMOKE_VLM_DIR');
  final imageA = _env('ONNX_SMOKE_IMAGE_A');
  final imageB = _env('ONNX_SMOKE_IMAGE_B');
  final audioDir = _env('ONNX_SMOKE_AUDIO_DIR');
  final audio = _env('ONNX_SMOKE_AUDIO');
  final webGpuDir = _env('ONNX_SMOKE_WEBGPU_DIR');

  final oneImage = _env('ONNX_SMOKE_ONE_IMAGE') == '1';
  final vlmSkip =
      libs == null || vlmDir == null || imageA == null || imageB == null
      ? 'set $genAiLibsDirEnvVar, ONNX_SMOKE_VLM_DIR, ONNX_SMOKE_IMAGE_A and '
            'ONNX_SMOKE_IMAGE_B'
      : null;
  final audioSkip = libs == null || audioDir == null || audio == null
      ? 'set $genAiLibsDirEnvVar, ONNX_SMOKE_AUDIO_DIR and ONNX_SMOKE_AUDIO'
      : null;

  group('images', skip: vlmSkip, () {
    late InferenceModel model;
    late Uint8List stop;
    late Uint8List circle;

    setUpAll(() async {
      stop = File(imageA!).readAsBytesSync();
      circle = File(imageB!).readAsBytesSync();
      model = await _load(vlmDir!, image: true, maxNumImages: 2);
    });
    tearDownAll(() => model.close());

    Future<InferenceModelSession> open() =>
        model.openSession(topK: 1, maxOutputTokens: 48);

    test('the encoders run where the folder says', () {
      expect(model.activeBackend, _backend);
      expect(model.activeVisionBackend, _backend);
    });

    test('one image, then a text follow-up on the same session', () async {
      final session = await open();
      addTearDown(session.close);
      final first = await _ask(
        session,
        Message.withImage(
          text: 'What word is written on the sign? Answer with the word.',
          imageBytes: stop,
          isUser: true,
        ),
      );
      expect(first.toLowerCase(), contains('stop'));
      final second = await _ask(
        session,
        const Message(
          text: 'What colour is the sign? Answer with one word.',
          isUser: true,
        ),
      );
      expect(second.toLowerCase(), contains('red'));
    });

    const describe = 'Describe each image in a few words.';

    /// The prompt tokens of [describe] with [stop] alone, on a new session.
    Future<int> oneImageTokens() async {
      final session = await open();
      addTearDown(session.close);
      await _ask(
        session,
        Message.withImage(text: describe, imageBytes: stop, isUser: true),
      );
      return session.getSessionMetrics().inputTokens;
    }

    test('two images in one message', () async {
      final session = await open();
      addTearDown(session.close);
      final two = Message.withImages(
        text: describe,
        imageBytes: [stop, circle],
        isUser: true,
      );
      if (oneImage) {
        expect(() => session.addQueryChunk(two), throwsUnsupportedError);
        return;
      }
      final single = await oneImageTokens();
      final reply = await _ask(session, two);
      expect(reply.trim(), isNotEmpty);
      // The second image reached the model, not only the text.
      expect(
        session.getSessionMetrics().inputTokens,
        greaterThan(single + _imageTokens),
      );
    });

    test('a second image on the second turn', () async {
      final session = await open();
      addTearDown(session.close);
      await _ask(
        session,
        Message.withImage(
          text: 'What word is written on the sign?',
          imageBytes: stop,
          isUser: true,
        ),
      );
      final first = session.getSessionMetrics().inputTokens;
      final second = Message.withImage(
        text: 'What shape is shown in this new image? Answer in one word.',
        imageBytes: circle,
        isUser: true,
      );
      if (oneImage) {
        expect(() => session.addQueryChunk(second), throwsUnsupportedError);
        // The conversation goes on in text.
        final reply = await _ask(
          session,
          const Message(
            text: 'What colour is the sign? Answer with one word.',
            isUser: true,
          ),
        );
        expect(reply.toLowerCase(), contains('red'));
        return;
      }
      final reply = await _ask(session, second);
      // smolvlm2 500M answers about the first image here ("Octagon."), and
      // so does Python onnxruntime-genai 0.20.0 given the same conversation:
      // the check is that the turn runs on both images — the whole
      // conversation, the first image included, plus the second.
      expect(reply.trim(), isNotEmpty);
      expect(
        session.getSessionMetrics().inputTokens,
        greaterThan(first + _imageTokens),
      );
    });

    test('a stopped image turn, then a text turn', () async {
      final session = await open();
      addTearDown(session.close);
      await _ask(
        session,
        Message.withImage(
          text: 'Describe this image in detail.',
          imageBytes: stop,
          isUser: true,
        ),
        stopAfterFirst: true,
      );
      final reply = await _ask(
        session,
        const Message(
          text: 'What word is written on the sign? Answer with the word.',
          isUser: true,
        ),
      );
      expect(reply.toLowerCase(), contains('stop'));
    });

    test('a GIF and a third image are refused before anything runs', () async {
      final session = await open();
      addTearDown(session.close);
      final gif = Uint8List.fromList('GIF89a\x01\x00\x01\x00'.codeUnits);
      expect(
        () => session.addQueryChunk(
          Message.withImage(text: 'x', imageBytes: gif, isUser: true),
        ),
        throwsArgumentError,
      );
      expect(
        () => session.addQueryChunk(
          Message.withImages(
            text: 'x',
            imageBytes: [stop, circle, stop],
            isUser: true,
          ),
        ),
        oneImage ? throwsUnsupportedError : throwsArgumentError,
      );
    });
  });

  group('audio', skip: audioSkip, () {
    test('a clip answers greedily, and a second clip is refused', () async {
      final model = await _load(audioDir!, audio: true);
      addTearDown(model.close);
      expect(model.activeAudioBackend, _backend);
      final session = await model.openSession(topK: 1, maxOutputTokens: 16);
      addTearDown(session.close);
      final clip = File(audio!).readAsBytesSync();
      final reply = await _ask(
        session,
        Message.withAudio(
          text: 'Transcribe this audio.',
          audioBytes: clip,
          isUser: true,
        ),
      );
      if (_env('ONNX_SMOKE_AUDIO_EXPECTED') case final expected?) {
        expect(reply, File(expected).readAsStringSync());
      }
      expect(
        () => session.addQueryChunk(
          Message.withAudio(text: 'Again.', audioBytes: clip, isUser: true),
        ),
        throwsUnsupportedError,
      );
    });

    test('a stopped clip turn stays, and the conversation goes on', () async {
      final model = await _load(audioDir!, audio: true);
      addTearDown(model.close);
      final session = await model.openSession(topK: 1, maxOutputTokens: 16);
      addTearDown(session.close);
      final clip = File(audio!).readAsBytesSync();
      final stopped = await _ask(
        session,
        Message.withAudio(
          text: 'Transcribe this audio.',
          audioBytes: clip,
          isUser: true,
        ),
        stopAfterFirst: true,
      );
      expect(stopped, isNotEmpty);
      final reply = await _ask(
        session,
        const Message(text: 'Say it again.', isUser: true),
      );
      expect(reply, isNotEmpty);
      // The text turn was appended to the generator that holds the clip:
      // its prompt is the new text alone. That holds only on an export that
      // can rewind the stopped turn (e2b-f32m's shared-buffer KV cache); one
      // that cannot rebuilds the conversation with its clip, and this bound
      // does not apply.
      expect(session.getSessionMetrics().inputTokens, lessThan(30));
      // The stopped turn kept its clip, so the conversation holds one.
      expect(
        () => session.addQueryChunk(
          Message.withAudio(text: 'Again.', audioBytes: clip, isUser: true),
        ),
        throwsUnsupportedError,
      );
    });

    test('a history with a clip, replayed, runs the clip again', () async {
      final model = await _load(audioDir!, audio: true);
      addTearDown(model.close);
      final clip = File(audio!).readAsBytesSync();
      final first = await model.openSession(topK: 1, maxOutputTokens: 16);
      addTearDown(first.close);
      final heard = await _ask(
        first,
        Message.withAudio(
          text: 'Transcribe this audio.',
          audioBytes: clip,
          isUser: true,
        ),
      );
      final clipTokens = first.getSessionMetrics().inputTokens;
      // What core's chat does when it rebuilds a session: the history,
      // then the new message, on a session of its own.
      final rebuilt = await model.openSession(topK: 1, maxOutputTokens: 16);
      addTearDown(rebuilt.close);
      await rebuilt.addQueryChunk(
        Message.withAudio(
          text: 'Transcribe this audio.',
          audioBytes: clip,
          isUser: true,
        ),
      );
      await rebuilt.addQueryChunk(Message(text: heard));
      final reply = await _ask(
        rebuilt,
        const Message(text: 'Say it again.', isUser: true),
      );
      expect(reply, isNotEmpty);
      expect(rebuilt.getSessionMetrics().inputTokens, greaterThan(clipTokens));
    });

    test(
      'an image and a clip in one message',
      skip: _env('ONNX_SMOKE_AUDIO_IMAGE') == null
          ? 'set ONNX_SMOKE_AUDIO_IMAGE'
          : null,
      () async {
        final model = await _load(audioDir!, image: true, audio: true);
        addTearDown(model.close);
        expect(model.activeVisionBackend, _backend);
        final session = await model.openSession(topK: 1, maxOutputTokens: 16);
        addTearDown(session.close);
        final reply = await _ask(
          session,
          Message(
            text: 'Describe the picture and the sound.',
            isUser: true,
            imageBytes: File(_env('ONNX_SMOKE_AUDIO_IMAGE')!).readAsBytesSync(),
            audioBytes: File(audio!).readAsBytesSync(),
          ),
        );
        if (_env('ONNX_SMOKE_AUDIO_IMAGE_EXPECTED') case final expected?) {
          expect(reply, File(expected).readAsStringSync());
        }
      },
    );
  });

  test(
    'a CPU load of a folder whose encoders declare WebGPU is refused',
    skip: libs == null || webGpuDir == null
        ? 'set $genAiLibsDirEnvVar and ONNX_SMOKE_WEBGPU_DIR'
        : null,
    () async {
      await expectLater(
        _load(webGpuDir!, image: true, backend: PreferredBackend.cpu),
        throwsA(
          isA<BackendInitException>().having(
            (e) => '${e.attempts.single.error}',
            'error',
            contains('model.vision'),
          ),
        ),
      );
    },
  );
}
