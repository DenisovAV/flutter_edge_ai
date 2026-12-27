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
    }) => onnxMessageRefusal(
      m,
      supportImage: image,
      supportAudio: audio,
      maxImages: maxImages,
      clipHeld: clipHeld,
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
        isA<ArgumentError>().having((e) => e.name, 'name', 'message'),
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
      expect(
        onnxSectionBackend(
          _config('qwen2_5_vl'),
          'vision',
          PreferredBackend.gpu,
        ),
        PreferredBackend.cpu,
      );
      expect(
        onnxSectionBackend(_config('lfm2_vl'), 'speech', PreferredBackend.cpu),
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
    late GenAiFfiClient client;
    late OnnxInferenceModel model;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('onnx_media_test');
      client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
      File(
        '${tmp.path}/fake_config.json',
      ).writeAsStringSync(jsonEncode({'log': '${tmp.path}/worker.log'}));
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
          maxImages: 2,
          oneClip: true,
          visionBackend: PreferredBackend.cpu,
          audioBackend: PreferredBackend.cpu,
        ),
      );
    });

    tearDown(() async {
      await model.close();
      tmp.deleteSync(recursive: true);
    });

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
