// Host smoke test: REAL ORT-GenAI images and audio through `OnnxEngine`, the
// worker isolate and the multimodal processor. Skipped unless the libraries
// and a model folder are given:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=<dir with libonnxruntime + -genai>
//   ONNX_SMOKE_BACKEND=cpu|gpu                     (default cpu; the images
//                                                  and audio groups)
// Images (an lfm2_vl or gemma4 vision export, e.g. litetune's smolvlm2 `cpu-int4`):
//   ONNX_SMOKE_VLM_DIR=<folder>
//   ONNX_SMOKE_IMAGE_A=<a stop sign, PNG or JPEG>
//   ONNX_SMOKE_IMAGE_B=<a red circle, PNG or JPEG>
//   ONNX_SMOKE_ONE_IMAGE=1   for a folder whose vision encoder takes one
//                            image (InternVL3): the second image is refused,
//                            as it is for a gemma4 folder on the GPU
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
// A reply is checked against its *_EXPECTED file, else, for a bundled
// fixture (the example app's assets/eg2_vision/ and assets/eg2_audio/),
// for a word it must hold. Any other file fails the test, unless
//   ONNX_SMOKE_CONTENT_UNCHECKED=1   checks such a reply for being there only
// A group with some of its variables set and others missing fails instead
// of being skipped.
//
// A real model's first CPU image turn is slow (Gemma 4 E2B `Q4_K_M` on an
// M5 Pro: about 37 s to the first token, 117 s for two images), past the
// test runner's 30 s: every test here has 10 minutes. A `setUpAll` (the
// images group loads its model there) is not governed by this annotation:
// test_api gives every `setUpAll` a fixed 12 minutes (declarer.dart).
@Timeout(Duration(minutes: 10))
library;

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

PreferredBackend get _backend => switch (_env('ONNX_SMOKE_BACKEND')) {
  'gpu' => PreferredBackend.gpu,
  _ => PreferredBackend.cpu,
};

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

/// What a reply to one of the bundled fixtures (the example app's
/// `assets/eg2_vision/` and `assets/eg2_audio/`) says, by file name: a word
/// it holds, one of several.
const _fixtureWords = {
  'stop_sign.png': ['stop', 'red', 'octagon', 'octagonal'],
  'circle.png': ['circle', 'circular', 'red', 'round'],
  'weather_paris.wav': ['paris'],
};

/// Whether [text] holds [word] as a whole word, in any case.
bool _hasWord(String text, String word) =>
    RegExp('\\b${RegExp.escape(word)}\\b', caseSensitive: false).hasMatch(text);

/// Checks that [reply] holds [word] as a whole word.
void _expectWord(String reply, String word) =>
    expect(_hasWord(reply, word), isTrue, reason: '"$reply" lacks "$word"');

/// Whether a reply nothing can check passes for being there
/// (`ONNX_SMOKE_CONTENT_UNCHECKED=1`).
final _contentUncheckedAllowed = _env('ONNX_SMOKE_CONTENT_UNCHECKED') == '1';

/// Checks [reply] to a message carrying [files]: equal to the file
/// [expected] names when one is set (Python onnxruntime-genai's greedy
/// reply); otherwise not empty, and for each bundled fixture among [files]
/// holding one of its [_fixtureWords] as a whole word. A file that is
/// neither fails the test, unless `ONNX_SMOKE_CONTENT_UNCHECKED=1`, which
/// checks only that the reply is there and says so.
void _expectAnswers(String reply, List<String> files, {String? expected}) {
  expect(reply.trim(), isNotEmpty);
  if (expected != null) {
    expect(reply, File(expected).readAsStringSync());
    return;
  }
  for (final file in files) {
    final words = _fixtureWords[file.split(Platform.pathSeparator).last];
    if (words == null) {
      const why = 'is not a bundled fixture and no *_EXPECTED file is set';
      if (!_contentUncheckedAllowed) {
        fail(
          '$file $why: set its *_EXPECTED file, use a bundled fixture, or '
          'set ONNX_SMOKE_CONTENT_UNCHECKED=1 to check only that a reply '
          'is there',
        );
      }
      _say(
        'CONTENT NOT CHECKED: $file $why; only a non-empty reply is checked',
      );
      continue;
    }
    expect(
      words.any((word) => _hasWord(reply, word)),
      isTrue,
      reason: '"$reply" names none of $words ($file)',
    );
  }
}

/// [message] sent on [session], the reply streamed; with [stopAfterFirst],
/// stopped at its first chunk.
Future<String> _ask(
  InferenceModelSession session,
  Message message, {
  bool stopAfterFirst = false,
}) async =>
    (await _askTurn(session, message, stopAfterFirst: stopAfterFirst)).text;

/// [_ask], with how the turn ended.
Future<({String text, TurnEnd? end})> _askTurn(
  InferenceModelSession session,
  Message message, {
  bool stopAfterFirst = false,
}) async {
  final watch = Stopwatch()..start();
  await session.addQueryChunk(message);
  final out = StringBuffer();
  int? firstMs;
  // How the turn ended is the engine's report, read as core's chat does.
  // ignore: invalid_use_of_protected_member
  final turn = session.startTurn();
  await for (final piece in turn.text) {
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
  return (text: '$out', end: await turn.end);
}

/// Why a group whose variables are [vars] (name: value) cannot run: null
/// when all are set; the skip reason when none of [own] is set; otherwise
/// a failure, so a half-set run does not pass as a skipped one.
({String? skip, String? failure}) _config(
  Map<String, String?> vars, {
  required Set<String> own,
}) {
  final missing = [
    for (final MapEntry(:key, :value) in vars.entries)
      if (value == null) key,
  ];
  if (missing.isEmpty) return (skip: null, failure: null);
  final set = [
    for (final MapEntry(:key, :value) in vars.entries)
      if (value != null && own.contains(key)) key,
  ];
  final reason = 'set ${vars.keys.join(', ')}';
  return set.isEmpty
      ? (skip: reason, failure: null)
      : (
          skip: null,
          failure: '${set.join(', ')} set, but ${missing.join(', ')} not',
        );
}

/// [body] as a group, skipped or failed as [config] says.
void _configuredGroup(
  String name,
  ({String? skip, String? failure}) config,
  void Function() body,
) {
  if (config.failure case final failure?) {
    test(name, () => fail(failure));
    return;
  }
  group(name, skip: config.skip, body);
}

void main() {
  final libs = _env(genAiLibsDirEnvVar);
  final vlmDir = _env('ONNX_SMOKE_VLM_DIR');
  final imageA = _env('ONNX_SMOKE_IMAGE_A');
  final imageB = _env('ONNX_SMOKE_IMAGE_B');
  final audioDir = _env('ONNX_SMOKE_AUDIO_DIR');
  final audio = _env('ONNX_SMOKE_AUDIO');
  final webGpuDir = _env('ONNX_SMOKE_WEBGPU_DIR');

  final audioImage = _env('ONNX_SMOKE_AUDIO_IMAGE');
  final audioImageExpected = _env('ONNX_SMOKE_AUDIO_IMAGE_EXPECTED');

  final oneImageVar = _env('ONNX_SMOKE_ONE_IMAGE');
  final imagesConfig = _config(
    {
      genAiLibsDirEnvVar: libs,
      'ONNX_SMOKE_VLM_DIR': vlmDir,
      'ONNX_SMOKE_IMAGE_A': imageA,
      'ONNX_SMOKE_IMAGE_B': imageB,
    },
    own: {'ONNX_SMOKE_VLM_DIR', 'ONNX_SMOKE_IMAGE_A', 'ONNX_SMOKE_IMAGE_B'},
  );
  final audioConfig = _config(
    {
      genAiLibsDirEnvVar: libs,
      'ONNX_SMOKE_AUDIO_DIR': audioDir,
      'ONNX_SMOKE_AUDIO': audio,
    },
    own: {'ONNX_SMOKE_AUDIO_DIR', 'ONNX_SMOKE_AUDIO'},
  );
  final webGpuConfig = _config(
    {genAiLibsDirEnvVar: libs, 'ONNX_SMOKE_WEBGPU_DIR': webGpuDir},
    own: {'ONNX_SMOKE_WEBGPU_DIR'},
  );
  // The optional variables need the group they belong to.
  for (final (name, value, needs, config) in [
    ('ONNX_SMOKE_ONE_IMAGE', oneImageVar, 'images', imagesConfig),
    (
      'ONNX_SMOKE_AUDIO_EXPECTED',
      _env('ONNX_SMOKE_AUDIO_EXPECTED'),
      'audio',
      audioConfig,
    ),
    ('ONNX_SMOKE_AUDIO_IMAGE', audioImage, 'audio', audioConfig),
    (
      'ONNX_SMOKE_AUDIO_IMAGE_EXPECTED',
      audioImageExpected,
      'ONNX_SMOKE_AUDIO_IMAGE',
      audioImage == null ? (skip: 'unset', failure: null) : audioConfig,
    ),
    // The webgpu folder group loads on the CPU whatever this says.
    (
      'ONNX_SMOKE_BACKEND',
      _env('ONNX_SMOKE_BACKEND'),
      'the images or audio group',
      imagesConfig.skip != null && audioConfig.skip != null
          ? (skip: 'none', failure: null)
          : (skip: null, failure: null),
    ),
    (
      'ONNX_SMOKE_CONTENT_UNCHECKED',
      _env('ONNX_SMOKE_CONTENT_UNCHECKED'),
      'the images or audio group',
      imagesConfig.skip != null && audioConfig.skip != null
          ? (skip: 'none', failure: null)
          : (skip: null, failure: null),
    ),
  ]) {
    if (value != null && config.skip != null) {
      test('$name set', () => fail('$name set, but $needs is not set up'));
    }
  }
  for (final name in ['ONNX_SMOKE_ONE_IMAGE', 'ONNX_SMOKE_CONTENT_UNCHECKED']) {
    if (_env(name) case final value? when value != '1') {
      test(name, () => fail('$name is $value: set 1, or leave it unset'));
    }
  }
  if (_env('ONNX_SMOKE_BACKEND') case final backend?
      when backend != 'cpu' && backend != 'gpu') {
    test(
      'ONNX_SMOKE_BACKEND',
      () => fail('ONNX_SMOKE_BACKEND is $backend: set cpu or gpu'),
    );
  }

  _configuredGroup('images', imagesConfig, () {
    InferenceModel? loaded;
    InferenceModel model() => loaded!;
    late Uint8List stop;
    late Uint8List circle;

    /// Whether an image is refused while the context holds one, and how:
    /// a one-image encoder (InternVL3) or a gemma4 one on the GPU.
    late bool refusesSecondImage;
    late Matcher refusal;

    setUpAll(() async {
      stop = File(imageA!).readAsBytesSync();
      circle = File(imageB!).readAsBytesSync();
      loaded = await _load(vlmDir!, image: true, maxNumImages: 2);
      final type =
          (jsonDecode(File('$vlmDir/genai_config.json').readAsStringSync())
              as Map)['model']?['type'];
      final gemma4Gpu =
          type == 'gemma4' &&
          loaded!.activeVisionBackend == PreferredBackend.gpu;
      refusesSecondImage = oneImageVar == '1' || gemma4Gpu;
      refusal = isA<UnsupportedError>().having(
        (e) => '${e.message}',
        'message',
        gemma4Gpu ? contains('Reshape_node_1734') : contains('one image'),
      );
    });
    // A setUpAll that failed loaded nothing to close.
    tearDownAll(() => loaded?.close());

    Future<InferenceModelSession> open() =>
        model().openSession(topK: 1, maxOutputTokens: 48);

    test('the encoders run where the folder says', () {
      expect(model().activeBackend, _backend);
      expect(model().activeVisionBackend, _backend);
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
      _expectWord(first, 'stop');
      final second = await _ask(
        session,
        const Message(
          text: 'What colour is the sign? Answer with one word.',
          isUser: true,
        ),
      );
      _expectWord(second, 'red');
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
      if (refusesSecondImage) {
        final refused = await session
            .addQueryChunk(two)
            .then<Object?>((_) => null, onError: (Object e) => e);
        _say('second image refused: $refused');
        expect(refused, refusal);
        // Refused before anything reached ORT: the session goes on.
        _expectAnswers(
          await _ask(
            session,
            Message.withImage(text: describe, imageBytes: stop, isUser: true),
          ),
          [imageA!],
        );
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
      const signQuestion = 'What word is written on the sign?';
      const colourQuestion = 'What colour is the sign? Answer with one word.';
      final signReply = await _ask(
        session,
        Message.withImage(text: signQuestion, imageBytes: stop, isUser: true),
      );
      final colourReply = await _ask(
        session,
        const Message(text: colourQuestion, isUser: true),
      );
      final second = Message.withImage(
        text: 'What shape is shown in this new image? Answer in one word.',
        imageBytes: circle,
        isUser: true,
      );
      if (refusesSecondImage) {
        final refused = await session
            .addQueryChunk(second)
            .then<Object?>((_) => null, onError: (Object e) => e);
        _say('second image refused: $refused');
        expect(refused, refusal);
        // Refused before anything reached ORT: the session goes on.
        expect(
          (await _ask(
            session,
            const Message(text: 'And its shape? One word.', isUser: true),
          )).trim(),
          isNotEmpty,
        );
        return;
      }
      final reply = await _ask(session, second);
      // smolvlm2 500M answers about the first image here ("Octagon."), and
      // so does Python onnxruntime-genai 0.20.0 given the same conversation:
      // the check is that the turn runs on both images — the whole
      // conversation, the first image and the text turn included, plus the
      // second.
      expect(reply.trim(), isNotEmpty);
      final both = session.getSessionMetrics().inputTokens;
      // The same conversation with the first message's image left out, as
      // a session replays it: the turn with both images must prefill an
      // image more, so a replay that dropped the first image fails here.
      final control = await open();
      addTearDown(control.close);
      for (final message in [
        const Message(text: signQuestion, isUser: true),
        Message(text: signReply),
        const Message(text: colourQuestion, isUser: true),
        Message(text: colourReply),
      ]) {
        await control.addQueryChunk(message);
      }
      await _ask(control, second);
      expect(
        both,
        greaterThan(control.getSessionMetrics().inputTokens + _imageTokens),
      );
    });

    test('a stopped image turn, then a text turn', () async {
      final session = await open();
      addTearDown(session.close);
      final stopped = await _askTurn(
        session,
        Message.withImage(
          text: 'Describe this image in detail.',
          imageBytes: stop,
          isUser: true,
        ),
        stopAfterFirst: true,
      );
      expect(stopped.end, TurnEnd.stopped);
      final reply = await _ask(
        session,
        const Message(
          text: 'What word is written on the sign? Answer with the word.',
          isUser: true,
        ),
      );
      _expectWord(reply, 'stop');
    });
  });

  _configuredGroup('audio', audioConfig, () {
    test('a clip answers greedily, and ORT-GenAI refuses a second clip in '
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
      _expectAnswers(reply, [
        audio,
      ], expected: _env('ONNX_SMOKE_AUDIO_EXPECTED'));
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

    test('a stopped clip turn stays, and the conversation goes on', () async {
      final model = await _load(
        audioDir!,
        audio: true,
        modelType: ModelType.gemma4,
      );
      addTearDown(model.close);
      final session = await model.openSession(topK: 1, maxOutputTokens: 16);
      addTearDown(session.close);
      final clip = File(audio!).readAsBytesSync();
      final stopped = await _askTurn(
        session,
        Message.withAudio(
          text: 'Transcribe this audio.',
          audioBytes: clip,
          isUser: true,
        ),
        stopAfterFirst: true,
      );
      expect(stopped.text, isNotEmpty);
      expect(stopped.end, TurnEnd.stopped);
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
    });

    test('a history with a clip, replayed, runs the clip again', () async {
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

    test(
      'an image and a clip in one message',
      skip: audioImage == null ? 'set ONNX_SMOKE_AUDIO_IMAGE' : null,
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
        const text = 'Describe the picture and the sound.';
        final picture = File(audioImage!).readAsBytesSync();
        final reply = await _ask(
          session,
          Message(
            text: text,
            isUser: true,
            imageBytes: picture,
            audioBytes: File(audio!).readAsBytesSync(),
          ),
        );
        // Sixteen tokens describe the picture first.
        _expectAnswers(reply, [audioImage], expected: audioImageExpected);
        // The clip reached the model: the same message without it is a
        // shorter prompt (Gemma 4 E2B: 362 tokens with the 3 s clip, about
        // 285 without).
        final withClip = session.getSessionMetrics().inputTokens;
        final alone = await model.openSession(topK: 1, maxOutputTokens: 16);
        addTearDown(alone.close);
        await _ask(
          alone,
          Message.withImage(text: text, imageBytes: picture, isUser: true),
        );
        expect(
          withClip,
          greaterThan(alone.getSessionMetrics().inputTokens + 10),
        );
      },
    );
  });

  _configuredGroup('webgpu folder', webGpuConfig, () {
    test(
      'a CPU load of a folder whose encoders declare WebGPU is refused',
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
  });
}
