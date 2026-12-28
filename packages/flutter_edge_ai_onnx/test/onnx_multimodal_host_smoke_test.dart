// Host smoke test: REAL ORT-GenAI images and audio through `OnnxEngine`, the
// worker isolate and the multimodal processor. Skipped unless the libraries
// and a model folder are given:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=<dir with libonnxruntime + -genai>
//   ONNX_SMOKE_BACKEND=cpu|gpu                     (default cpu)
// Images (an lfm2_vl or gemma4 vision export, e.g. litetune's smolvlm2 `cpu-int4`):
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
import 'dart:convert';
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
  ModelType modelType = ModelType.general,
}) {
  final watch = Stopwatch()..start();
  return const OnnxEngine()
      .createModel(
        InferenceModelSpec(
          name: 'smoke',
          modelSource: FileSource('$dir/genai_config.json'),
          modelType: modelType,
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

/// Each test's limit. A real model's first CPU image turn is slow (Gemma 4
/// E2B `Q4_K_M` on an M5 Pro: about 37 s to the first token, 117 s for two
/// images), past the test runner's 30 s.
const _realModelTimeout = Timeout(Duration(minutes: 10));

/// A test on a real model, with [_realModelTimeout].
void _realTest(String description, dynamic Function() body, {Object? skip}) =>
    test(description, body, skip: skip, timeout: _realModelTimeout);

/// Whether the folder's KV cache shares one buffer between past and present
/// (`search.past_present_share_buffer`). Without it ORT-GenAI cannot rewind
/// a stopped turn, and the engine warns once and rebuilds the context from
/// the conversation.
///
/// This is the test's guess, not the engine's signal: the engine never reads
/// the flag, it tries `OgaGenerator_RewindTo` and rebuilds when that throws.
/// ORT-GenAI 0.20.0 also refuses to rewind by model type (`lfm2_vl` among
/// them) and with beams or a windowed cache, so a shared buffer is needed
/// but not enough. The test asks only of the audio folders, which are
/// `gemma4`, and a wrong guess can only turn it red, never falsely green.
bool _sharesKvBuffer(String dir) {
  final config = jsonDecode(File('$dir/genai_config.json').readAsStringSync());
  return config is Map &&
      config['search'] is Map &&
      (config['search'] as Map)['past_present_share_buffer'] == true;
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

    _realTest('the encoders run where the folder says', () {
      expect(model.activeBackend, _backend);
      expect(model.activeVisionBackend, _backend);
    });

    _realTest('one image, then a text follow-up on the same session', () async {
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

    _realTest('two images in one message', () async {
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

    _realTest('a second image on the second turn', () async {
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
      await _ask(
        session,
        const Message(
          text: 'What colour is the sign? Answer with one word.',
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
        return;
      }
      final reply = await _ask(session, second);
      // smolvlm2 500M answers about the first image here ("Octagon."), and
      // so does Python onnxruntime-genai 0.20.0 given the same conversation:
      // the check is that the turn runs on both images — the whole
      // conversation, the first image and the text turn included, plus the
      // second.
      expect(reply.trim(), isNotEmpty);
      expect(
        session.getSessionMetrics().inputTokens,
        greaterThan(first + _imageTokens),
      );
    });

    _realTest('a stopped image turn, then a text turn', () async {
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
  });

  group('audio', skip: audioSkip, () {
    _realTest('a clip answers greedily, and ORT-GenAI refuses a second clip in '
        'the conversation', () async {
      final model = await _load(
        audioDir!,
        audio: true,
        modelType: ModelType.gemma4,
      );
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
      // Gemma 4's processor takes one clip a prompt
      // (gemma4_multimodal_processor.cpp 207-211), and a media turn replays
      // the conversation.
      final refused = await _ask(
        session,
        Message.withAudio(text: 'Again.', audioBytes: clip, isUser: true),
      ).then<Object?>((_) => null, onError: (Object e) => e);
      _say('second clip: $refused');
      expect(
        refused,
        isA<ArgumentError>().having(
          (e) => '${e.message}',
          'message',
          contains('audio'),
        ),
      );
    });

    _realTest(
      'a stopped clip turn stays, and the conversation goes on',
      () async {
        final model = await _load(
          audioDir!,
          audio: true,
          modelType: ModelType.gemma4,
        );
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
        final clipTokens = session.getSessionMetrics().inputTokens;
        final reply = await _ask(
          session,
          const Message(text: 'Say it again.', isUser: true),
        );
        expect(reply, isNotEmpty);
        final followUp = session.getSessionMetrics().inputTokens;
        if (_sharesKvBuffer(audioDir)) {
          // The stopped turn was closed in place: the text turn was appended
          // to the generator that holds the clip, so its prompt is the new
          // text alone.
          expect(followUp, lessThan(30));
        } else {
          // ORT-GenAI cannot rewind here: the engine dropped the generator and
          // rebuilt the context from the conversation, the stopped clip turn
          // included, so the clip is prefilled again.
          expect(followUp, greaterThan(clipTokens));
        }
      },
    );

    _realTest('a history with a clip, replayed, runs the clip again', () async {
      final model = await _load(
        audioDir!,
        audio: true,
        modelType: ModelType.gemma4,
      );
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

    _realTest(
      'an image and a clip in one message',
      skip: _env('ONNX_SMOKE_AUDIO_IMAGE') == null
          ? 'set ONNX_SMOKE_AUDIO_IMAGE'
          : null,
      () async {
        final model = await _load(
          audioDir!,
          image: true,
          audio: true,
          modelType: ModelType.gemma4,
        );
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
