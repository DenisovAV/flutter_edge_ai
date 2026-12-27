// Images and audio on native ORT-GenAI: the load refusals, the take rule,
// the message refusals, the media a turn hands the worker and the encoder
// backends a model reports. The real processor runs in
// `onnx_multimodal_host_smoke_test.dart`.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/chat_messages.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_execution_providers.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_media.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';
import 'fakes/fake_gen_ai_worker.dart';

/// A PNG signature followed by [tag], the last byte, which the fake worker
/// logs.
Uint8List _png(int tag) => Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  tag,
]);

/// A JPEG start of image.
final _jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10]);

/// A GIF header: an image format ORT-GenAI's processor does not decode.
final _gif = Uint8List.fromList('GIF89a\x01\x00\x01\x00'.codeUnits);

/// A WAV header; the fake logs its last byte, a space (32).
final _wav = Uint8List.fromList('RIFF\x00\x00\x00\x00WAVEfmt '.codeUnits);

/// An Ogg page: an audio format ORT-GenAI does not decode.
final _ogg = Uint8List.fromList('OggS\x00\x02\x00\x00'.codeUnits);

Map<String, Object> _config(
  String type, {
  bool vision = true,
  bool speech = false,
  Object? visionOptions,
}) => {
  'model': {
    'type': type,
    'decoder': {'filename': 'decoder.onnx'},
    if (vision)
      'vision': {'filename': 'vision.onnx', 'session_options': ?visionOptions},
    if (speech) 'speech': {'filename': 'speech.onnx'},
  },
};

/// A pipelined Qwen2.5-VL-style config: `decoder.pipeline` set, which
/// makes ORT-GenAI 0.20.0 build a `Qwen2_5_VL_PipelineModel`; its vision
/// section has [visionOptions] and, when set, a three-stage [visionPipeline].
Map<String, Object> _pipelined({
  String type = 'qwen2_5_vl',
  Object? visionOptions,
  List<Object>? visionPipeline,
  bool visionFile = true,
  bool speech = false,
}) => {
  'model': {
    'type': type,
    'decoder': {
      'pipeline': [
        {'embedding': <String, Object>{}},
      ],
    },
    'vision': {
      if (visionFile) 'filename': 'vision.onnx',
      'session_options': ?visionOptions,
      'pipeline': ?visionPipeline,
    },
    if (speech) 'speech': {'filename': 'speech.onnx'},
  },
};

Map<String, Object> _webGpuOptions() => {
  'provider_options': [
    {'webgpu': <String, String>{}},
  ],
};

void main() {
  group('load refusals', () {
    test('images need a type with an image processor and a vision encoder', () {
      expect(onnxImageRefusal(_config('lfm2_vl'), '/m'), isNull);
      expect(onnxImageRefusal(_config('gemma4'), '/m'), isNull);
      expect(
        onnxImageRefusal(_config('qwen2'), '/m'),
        contains('no image processor for its model type qwen2'),
      );
      expect(
        onnxImageRefusal(_config('lfm2_vl', vision: false), '/m'),
        contains('model.vision.filename'),
      );
      expect(onnxImageRefusal(null, '/m'), contains('(none)'));
    });

    test('audio needs a type with an audio processor and a speech encoder', () {
      expect(onnxAudioRefusal(_config('gemma4', speech: true), '/m'), isNull);
      expect(
        onnxAudioRefusal(_config('lfm2_vl', speech: true), '/m'),
        contains('no audio processor for its model type lfm2_vl'),
      );
      expect(
        onnxAudioRefusal(_config('gemma4'), '/m'),
        contains('model.speech.filename'),
      );
    });

    test('a pipelined model takes images through its vision pipeline, and '
        'no audio: ORT-GenAI 0.20.0 drops its speech encoder', () {
      // Its encoder may be the vision pipeline alone.
      expect(
        onnxImageRefusal(
          _pipelined(
            visionFile: false,
            visionPipeline: [
              {'model_id': 'vision_attn'},
            ],
          ),
          '/m',
        ),
        isNull,
      );
      expect(
        onnxAudioRefusal(_pipelined(type: 'gemma4', speech: true), '/m'),
        contains('pipeline'),
      );
      // Without a decoder pipeline Gemma 4 is a MultiModalLanguageModel.
      expect(onnxAudioRefusal(_config('gemma4', speech: true), '/m'), isNull);
    });

    test('the markers each processor counts', () {
      expect(onnxMediaMarkers(_config('lfm2_vl')), ['<image>']);
      expect(
        onnxMediaMarkers(_config('gemma4')),
        containsAll(['<|image>', '<|image|>', '<|audio|>', '<|audio>']),
      );
      expect(onnxMediaMarkers(_config('lfm2_audio')), ['<|audio|>']);
      expect(onnxMediaMarkers(_config('phi4mm')), isEmpty);
    });

    test('Gemma 4 takes one clip per conversation, Phi-4-mm more', () {
      expect(onnxOneClipPerConversation(_config('gemma4')), isTrue);
      expect(onnxOneClipPerConversation(_config('phi4mm')), isFalse);
    });
  });

  group('take rule', () {
    test('a session takes a medium only when the model loaded it', () {
      expect(onnxSessionTakes(openedWith: null, loaded: true), isTrue);
      expect(onnxSessionTakes(openedWith: false, loaded: true), isFalse);
      expect(onnxSessionTakes(openedWith: true, loaded: false), isFalse);
      expect(onnxSessionTakes(openedWith: null, loaded: false), isFalse);
    });
  });

  group('message refusals', () {
    Error? refusal(
      Message m, {
      bool image = true,
      bool audio = true,
      int maxImages = 1,
      bool clipHeld = false,
      bool oneImage = false,
      int imagesHeld = 0,
      List<String> markers = const [],
    }) => onnxMessageRefusal(
      m,
      supportImage: image,
      supportAudio: audio,
      maxImages: maxImages,
      clipHeld: clipHeld,
      oneImage: oneImage,
      imagesHeld: imagesHeld,
      content: m.text,
      markers: markers,
    );

    test('JPEG, PNG and WAV pass', () {
      expect(
        refusal(Message.withImage(text: 'x', imageBytes: _jpeg, isUser: true)),
        isNull,
      );
      expect(
        refusal(
          Message.withImage(text: 'x', imageBytes: _png(1), isUser: true),
        ),
        isNull,
      );
      expect(
        refusal(Message.withAudio(text: 'x', audioBytes: _wav, isUser: true)),
        isNull,
      );
    });

    test('a medium the session does not take is an UnsupportedError', () {
      expect(
        refusal(
          Message.withImage(text: 'x', imageBytes: _png(1), isUser: true),
          image: false,
        ),
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('takes no image input'),
        ),
      );
      expect(
        refusal(
          Message.withAudio(text: 'x', audioBytes: _wav, isUser: true),
          audio: false,
        ),
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('enableAudioModality: true'),
        ),
      );
    });

    test('a format ORT-GenAI does not decode is an ArgumentError', () {
      expect(
        refusal(Message.withImage(text: 'x', imageBytes: _gif, isUser: true)),
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'message')
            // As LiteRT-LM: the error names the argument, never holds the
            // message and its bytes.
            .having((e) => e.invalidValue, 'invalidValue', isNull),
      );
      expect(
        refusal(Message.withAudio(text: 'x', audioBytes: _ogg, isUser: true)),
        isA<ArgumentError>().having((e) => e.name, 'name', 'message'),
      );
    });

    test('video is refused', () {
      expect(
        refusal(
          Message(text: 'x', isUser: true, videoFrames: [_png(1)], videoFps: 1),
        ),
        isA<UnsupportedError>(),
      );
    });

    test('more images than maxNumImages is an ArgumentError', () {
      final two = Message.withImages(
        text: 'x',
        imageBytes: [_png(1), _png(2)],
        isUser: true,
      );
      expect(
        refusal(two),
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('maxNumImages: 1'),
        ),
      );
      expect(refusal(two, maxImages: 2), isNull);
    });

    test('a second clip of a one-clip model is an UnsupportedError', () {
      expect(
        refusal(
          Message.withAudio(text: 'x', audioBytes: _wav, isUser: true),
          clipHeld: true,
        ),
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('already holds an audio clip'),
        ),
      );
    });

    test('a second image of a one-image encoder is an UnsupportedError', () {
      final one = Message.withImage(
        text: 'x',
        imageBytes: _png(1),
        isUser: true,
      );
      expect(refusal(one, oneImage: true), isNull);
      final held = refusal(one, oneImage: true, imagesHeld: 1);
      expect(
        held,
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('one image per prompt'),
        ),
      );
      expect(
        refusal(
          Message.withImages(
            text: 'x',
            imageBytes: [_png(1), _png(2)],
            isUser: true,
          ),
          oneImage: true,
          maxImages: 2,
        ),
        isA<UnsupportedError>(),
      );
      expect(refusal(one, imagesHeld: 3), isNull);
    });

    test('text holding a marker the processor counts is an ArgumentError', () {
      const markers = ['<|image>', '<|audio|>'];
      for (final text in ['see <|image> here', 'a <|audio|> b']) {
        expect(
          refusal(Message.text(text: text, isUser: true), markers: markers),
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'message')
              .having((e) => e.message, 'message', contains('remove it')),
          reason: text,
        );
      }
      expect(
        refusal(Message.text(text: '<image>', isUser: true), markers: markers),
        isNull,
      );
      // A session without media sends the text as it is.
      expect(
        refusal(
          Message.text(text: '<|image>', isUser: true),
          image: false,
          audio: false,
          markers: markers,
        ),
        isNull,
      );
    });

    test('images win over imageBytes', () {
      final m = Message(
        text: 'x',
        isUser: true,
        imageBytes: _png(9),
        images: [_png(1), _png(2)],
      );
      expect(onnxImagesOf(m).map((b) => b.last), [1, 2]);
      expect(
        onnxImagesOf(
          Message.withImage(text: 'x', imageBytes: _png(3), isUser: true),
        ).map((b) => b.last),
        [3],
      );
    });
  });

  group('template messages', () {
    test('media become content parts: images, text, audio', () {
      final messages = onnxTemplateMessages([
        {'role': 'system', 'content': 'Be brief.'},
        {
          'role': 'user',
          'content': 'What is this?',
          onnxImagesKey: [_png(1), _png(2)],
          onnxAudiosKey: [_wav],
        },
        {'role': 'assistant', 'content': 'A cat.'},
      ]);
      expect(messages, [
        {'role': 'system', 'content': 'Be brief.'},
        {
          'role': 'user',
          'content': [
            {'type': 'image'},
            {'type': 'image'},
            {'type': 'text', 'text': 'What is this?'},
            {'type': 'audio'},
          ],
        },
        {'role': 'assistant', 'content': 'A cat.'},
      ]);
    });

    test('merged user turns keep the media of both, in order', () {
      final merged = mergeOnnxChatRoles<Object>([
        {
          'role': 'user',
          'content': 'a',
          onnxImagesKey: [_png(1)],
        },
        {
          'role': 'user',
          'content': 'b',
          onnxImagesKey: [_png(2)],
          onnxAudiosKey: [_wav],
        },
      ]);
      expect(merged, hasLength(1));
      expect(merged.single['content'], 'a\n\nb');
      expect(onnxMediaOf(merged, onnxImagesKey).map((b) => b.last), [1, 2]);
      expect(onnxMediaOf(merged, onnxAudiosKey), [_wav]);
    });
  });

  group('encoder backends', () {
    test('a section with its own options keeps them; one without takes the '
        "decoder's", () {
      expect(
        onnxSectionBackend(
          _config('lfm2_vl', visionOptions: _webGpuOptions()),
          'vision',
          PreferredBackend.cpu,
        ),
        PreferredBackend.gpu,
      );
      expect(
        onnxSectionBackend(
          _config('lfm2_vl', visionOptions: {'provider_options': <Object>[]}),
          'vision',
          PreferredBackend.gpu,
        ),
        PreferredBackend.cpu,
      );
      expect(
        onnxSectionBackend(_config('lfm2_vl'), 'vision', PreferredBackend.gpu),
        PreferredBackend.gpu,
      );
      // Without a decoder pipeline a Qwen2.5-VL type is a
      // MultiModalLanguageModel too.
      expect(
        onnxSectionBackend(
          _config('qwen2_5_vl'),
          'vision',
          PreferredBackend.gpu,
        ),
        PreferredBackend.gpu,
      );
      expect(
        onnxSectionBackend(_config('lfm2_vl'), 'speech', PreferredBackend.cpu),
        isNull,
      );
    });

    test('a pipelined model places its vision encoder as '
        'Qwen2_5_VL_PipelineModel does', () {
      const gpu = PreferredBackend.gpu;
      // No options: the CPU, whatever the decoder runs on.
      expect(
        onnxSectionBackend(_pipelined(), 'vision', gpu),
        PreferredBackend.cpu,
      );
      expect(
        onnxSectionBackend(
          _pipelined(visionOptions: _webGpuOptions()),
          'vision',
          PreferredBackend.cpu,
        ),
        gpu,
      );
      // A vision pipeline: its attention stage decides.
      Map<String, Object> attn(Map<String, Object> stage) => _pipelined(
        visionPipeline: [
          {'model_id': 'patch_embed'},
          {'model_id': 'vision_attn', ...stage},
          {'model_id': 'patch_merger'},
        ],
      );
      expect(
        onnxSectionBackend(attn({'run_on_cpu': true}), 'vision', gpu),
        PreferredBackend.cpu,
      );
      expect(
        onnxSectionBackend(
          attn({'session_options': _webGpuOptions()}),
          'vision',
          PreferredBackend.cpu,
        ),
        gpu,
      );
      expect(onnxSectionBackend(attn({}), 'vision', gpu), gpu);
      // No speech session at all.
      expect(
        onnxSectionBackend(_pipelined(speech: true), 'speech', gpu),
        isNull,
      );
    });

    test('an encoder provider this package does not place refuses the CPU', () {
      final config = _config(
        'lfm2_vl',
        visionOptions: {
          'provider_options': [
            {'CoreML': <String, String>{}},
          ],
        },
      );
      expect(
        onnxSectionBackend(config, 'vision', PreferredBackend.cpu),
        isNull,
      );
      expect(
        onnxCpuOffReason(config),
        contains('the CoreML execution provider'),
      );
      expect(
        onnxCpuOffReason(
          _config('lfm2_vl', visionOptions: {'provider_options': <Object>[]}),
        ),
        isNull,
      );
    });

    test('an encoder that declares WebGPU skips the CPU', () {
      final config = _config('lfm2_vl', visionOptions: _webGpuOptions());
      final reason = onnxCpuOffReason(config);
      expect(reason, contains('model.vision'));
      expect(onnxCpuOffReason(_config('lfm2_vl')), isNull);

      final plan = planOnnxLoad(
        PreferredBackend.gpu,
        platform: 'macos',
        fallback: true,
        cpuOff: reason,
      );
      expect(plan.attempts.map((a) => a.backend), [PreferredBackend.gpu]);
      expect(plan.skipped[PreferredBackend.cpu], reason);
    });
  });

  group('turns through the worker', () {
    late Directory tmp;
    late OnnxInferenceModel model;

    /// [model] over a fake worker, loaded to take images and audio.
    Future<void> open({
      bool oneImage = false,
      List<String> markers = const [],
    }) async {
      final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
      await loadGenAiModel(
        client,
        tmp.path,
        contextWindow: 1024,
        providers: const [],
        image: true,
        audio: true,
      );
      model = createOnnxInferenceModel(
        client: client,
        maxTokens: 1024,
        modelType: ModelType.gemmaIt,
        activeBackend: PreferredBackend.cpu,
        fileType: ModelFileType.onnx,
        onClose: () {},
        media: (
          image: true,
          audio: true,
          maxImages: oneImage ? 1 : 2,
          oneClip: true,
          oneImage: oneImage,
          markers: markers,
          visionBackend: PreferredBackend.cpu,
          audioBackend: PreferredBackend.cpu,
        ),
      );
    }

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('onnx_media_test');
      File(
        '${tmp.path}/fake_config.json',
      ).writeAsStringSync(jsonEncode({'log': '${tmp.path}/worker.log'}));
      await open();
    });

    tearDown(() async {
      await model.close();
      tmp.deleteSync(recursive: true);
    });

    /// A clip whose text scripts the fake worker's turn.
    Message clip(Map<String, Object> script) => Message.withAudio(
      text: jsonEncode(script),
      audioBytes: _wav,
      isUser: true,
    );

    List<String> media() => [
      for (final line in File('${tmp.path}/worker.log').readAsLinesSync())
        if (line.startsWith('media:')) line,
    ];

    test('a turn hands the worker its images and clip, in order', () async {
      final session = await model.openSession();
      await session.addQueryChunk(
        Message(
          text: 'What is this?',
          isUser: true,
          images: [_png(1), _png(2)],
          audioBytes: _wav,
        ),
      );
      await session.getResponse();
      expect(media(), ['media:1:images=1,2:audios=32']);
      expect(model.activeVisionBackend, PreferredBackend.cpu);
      expect(model.activeAudioBackend, PreferredBackend.cpu);
    });

    test(
      'a replayed history seeds the fresh generator with its media',
      () async {
        final session = await model.openSession();
        for (final m in [
          Message.withImage(text: 'Look.', imageBytes: _png(7), isUser: true),
          Message.text(text: 'A cat.'),
          Message.text(
            text: jsonEncode({
              'chunks': ['ok'],
              'echoSeed': true,
            }),
            isUser: true,
          ),
        ]) {
          await session.addQueryChunk(m);
        }
        final reply = await session.getResponse();
        final seed = jsonDecode(
          RegExp(r'^\[seed=(.*)\]ok$').firstMatch(reply)!.group(1)!,
        );
        expect(seed, [
          {'role': 'user', 'content': 'Look.', 'images': '7'},
          {'role': 'assistant', 'content': 'A cat.'},
        ]);
      },
    );

    test(
      'a second clip on a one-clip model is refused before staging',
      () async {
        final session = await model.openSession();
        await session.addQueryChunk(
          Message.withAudio(text: 'Hear.', audioBytes: _wav, isUser: true),
        );
        await session.getResponse();
        expect(
          () => session.addQueryChunk(
            Message.withAudio(text: 'Again.', audioBytes: _wav, isUser: true),
          ),
          throwsUnsupportedError,
        );
      },
    );

    test(
      'a kept turn holds its clip, even one that streamed no text',
      () async {
        final session = await model.openSession();
        await session.addQueryChunk(clip({'chunks': <String>[]}));
        await session.getResponse();
        expect(
          () => session.addQueryChunk(
            clip({
              'chunks': ['x'],
            }),
          ),
          throwsUnsupportedError,
        );
      },
    );

    test('a turn the worker takes back gives its clip back', () async {
      final session = await model.openSession();
      // A failed turn: rewound, nothing of it kept.
      await session.addQueryChunk(clip({'throw': true}));
      await expectLater(session.getResponse(), throwsA(anything));
      await session.addQueryChunk(
        clip({'chunks': <String>[], 'end': 'stopped'}),
      );
      // A stop that streamed no text: taken back as well.
      await session.getResponse();
      await session.addQueryChunk(
        clip({
          'chunks': ['ok'],
        }),
      );
      expect(await session.getResponse(), 'ok');
      expect(
        () => session.addQueryChunk(
          clip({
            'chunks': ['x'],
          }),
        ),
        throwsUnsupportedError,
      );
    });

    test(
      'a one-image encoder refuses a second image, before staging',
      () async {
        await model.close();
        await open(oneImage: true);
        final session = await model.openSession();
        expect(
          () => session.addQueryChunk(
            Message.withImages(
              text: 'x',
              imageBytes: [_png(1), _png(2)],
              isUser: true,
            ),
          ),
          throwsUnsupportedError,
        );
        await session.addQueryChunk(
          Message.withImage(text: 'Look.', imageBytes: _png(1), isUser: true),
        );
        await session.getResponse();
        expect(
          () => session.addQueryChunk(
            Message.withImage(text: 'And?', imageBytes: _png(2), isUser: true),
          ),
          throwsUnsupportedError,
        );
        // Text goes on.
        await session.addQueryChunk(Message.text(text: 'More?', isUser: true));
        await session.getResponse();
        expect(media(), ['media:1:images=1:audios=']);
      },
    );

    test(
      'a marker in the app\'s text is refused, in a reply it is not',
      () async {
        await model.close();
        await open(markers: const ['<|image>']);
        final session = await model.openSession();
        expect(
          () => session.addQueryChunk(
            Message.text(text: 'a <|image> b', isUser: true),
          ),
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'message'),
          ),
        );
        // A reply the model wrote, replayed by core's rebuild, is taken as is:
        // refusing it would leave the chat unable to rebuild.
        await session.addQueryChunk(Message.text(text: 'said <|image>'));
      },
    );

    test('a marker in the system instruction is refused at open', () async {
      await model.close();
      await open(markers: const ['<|image>']);
      expect(
        () => model.openSession(systemInstruction: 'Use <|image> here.'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.name,
            'name',
            'systemInstruction',
          ),
        ),
      );
    });

    test('a session opened without images refuses them', () async {
      final session = await model.openSession(enableVisionModality: false);
      expect(
        () => session.addQueryChunk(
          Message.withImage(text: 'x', imageBytes: _png(1), isUser: true),
        ),
        throwsUnsupportedError,
      );
      final chat = model.resolveChatRequest(ChatRequest(supportImage: false));
      expect(chat.supportImage, isFalse);
      expect(chat.supportAudio, isTrue);
    });
  });

  group('clients without the FFI engine', () {
    test('a load with media is an UnsupportedError', () async {
      await expectLater(
        loadGenAiModel(
          FakeGenAiClient(),
          '/m',
          contextWindow: 1024,
          providers: const [],
          image: true,
        ),
        throwsUnsupportedError,
      );
    });

    test('a turn with media is an UnsupportedError', () {
      expect(
        () => startGenAiTurn(
          FakeGenAiClient(),
          const GenAiTurn(userContent: 'x', isFirstTurn: true),
          images: [_png(1)],
        ),
        throwsUnsupportedError,
      );
    });
  });

  group('OnnxEngine.createModel', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('onnx_media_engine'));
    tearDown(() {
      OnnxEngine.debugPlatform = null;
      tmp.deleteSync(recursive: true);
    });

    RuntimeConfig runtime({
      bool image = false,
      bool audio = false,
      PreferredBackend? backend,
    }) => RuntimeConfig(
      maxTokens: 1024,
      modelPath: '${tmp.path}/genai_config.json',
      preferredBackend: backend,
      supportImage: image,
      supportAudio: audio,
    );

    InferenceModelSpec spec() => InferenceModelSpec(
      name: 'onnx-media',
      modelSource: FileSource('${tmp.path}/genai_config.json'),
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.onnx,
    );

    void write(Map<String, Object> config) {
      File(
        '${tmp.path}/genai_config.json',
      ).writeAsStringSync(jsonEncode(config));
      File(
        '${tmp.path}/fake_config.json',
      ).writeAsStringSync(jsonEncode(<String, Object>{}));
    }

    test('images on a text model are refused before any load', () async {
      write(_config('qwen2', vision: false));
      final clients = <FakeGenAiClient>[];
      final engine = OnnxEngine(
        clientFactory: () => FakeGenAiClient()..also(clients.add),
      );
      await expectLater(
        engine.createModel(spec(), runtime(image: true)),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('takes no images'),
          ),
        ),
      );
      expect(clients, isEmpty);
    });

    test('audio on a vision model is refused before any load', () async {
      write(_config('lfm2_vl'));
      final engine = OnnxEngine(clientFactory: FakeGenAiClient.new);
      await expectLater(
        engine.createModel(spec(), runtime(audio: true)),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('takes no audio'),
          ),
        ),
      );
    });

    test('a CPU model with images reports its encoders on the CPU', () async {
      write(_config('gemma4', speech: true));
      final engine = OnnxEngine(
        clientFactory: () => GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
      );
      final model = await engine.createModel(
        spec(),
        runtime(image: true, audio: true, backend: PreferredBackend.cpu),
      );
      addTearDown(model.close);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(model.activeVisionBackend, PreferredBackend.cpu);
      expect(model.activeAudioBackend, PreferredBackend.cpu);
    });

    test('a model loaded without images reports no vision backend', () async {
      write(_config('lfm2_vl'));
      final engine = OnnxEngine(clientFactory: FakeGenAiClient.new);
      final model = await engine.createModel(
        spec(),
        runtime(backend: PreferredBackend.cpu),
      );
      addTearDown(model.close);
      expect(model.activeVisionBackend, isNull);
      expect(model.activeAudioBackend, isNull);
    });

    test('a CPU request on a folder whose encoder declares WebGPU is skipped '
        'with the reason', () async {
      OnnxEngine.debugPlatform = 'macos';
      write(_config('lfm2_vl', visionOptions: _webGpuOptions()));
      final engine = OnnxEngine(
        clientFactory: FakeGenAiClient.new,
        backendFallback: false,
      );
      await expectLater(
        engine.createModel(
          spec(),
          runtime(image: true, backend: PreferredBackend.cpu),
        ),
        throwsA(
          isA<BackendInitException>().having(
            (e) => '${e.attempts.single.error}',
            'error',
            contains('model.vision'),
          ),
        ),
      );
    });
  });
}

extension<T> on T {
  void also(void Function(T) f) => f(this);
}
