// Images and audio on native ORT-GenAI: what a folder takes, the message
// refusals, how media reach the chat template, the media a turn hands the
// worker and the encoder backends a model reports. The real processor runs
// in `onnx_multimodal_host_smoke_test.dart`.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/chat_messages.dart';
import 'package:flutter_edge_ai_onnx/src/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/onnx_execution_providers.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_media.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/runtime_types.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';
import 'fakes/fake_gen_ai_worker.dart';

/// A PNG signature followed by [tag], the last byte, which the fake worker
/// logs.
Uint8List _png(int tag) => Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  tag,
]);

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

/// What a `gemma4` folder with both encoders takes, loaded with both.
OnnxMedia _media({
  String type = 'gemma4',
  bool image = true,
  bool audio = true,
  int maxImages = 1,
  OnnxOneImage? oneImage,
}) => onnxModelMedia(
  _config(type, speech: true),
  supportImage: image,
  supportAudio: audio,
  maxImages: maxImages,
  oneImage: oneImage,
);

/// The refusal of a second image, whose message holds [reason].
Matcher _oneImageRefused(String reason) => throwsA(
  isA<UnsupportedError>().having(
    (e) => '${e.message}',
    'message',
    allOf(contains('one image'), contains(reason)),
  ),
);

void main() {
  group('what a folder takes', () {
    test('a medium without its encoder or processor is left out, with the '
        'reason', () {
      final text = onnxModelMedia(
        _config('qwen2', vision: false),
        supportImage: true,
        supportAudio: true,
        maxImages: 1,
        oneImage: null,
      );
      expect(text.image, isFalse);
      expect(text.audio, isFalse);
      expect(text.imageMissing, contains('not one this package sends images'));
      expect(text.audioMissing, contains('not one this package sends audio'));
      // A type ORT-GenAI has a processor for but this package does not send
      // media to loads as text too.
      expect(onnxImageMissing(_config('phi3v')), contains('phi3v'));
      expect(onnxAudioMissing(_config('lfm2_vl', speech: true)), isNotNull);
      expect(
        onnxImageMissing(_config('lfm2_vl', vision: false)),
        contains('model.vision.filename'),
      );
      expect(onnxAudioMissing(_config('gemma4')), contains('speech.filename'));
      expect(_media().image && _media().audio, isTrue);
    });

    test('a pipelined decoder takes no media, and its sections place and '
        'refuse nothing', () {
      final config = _config(
        'gemma4',
        speech: true,
        visionOptions: _webGpuOptions(),
      );
      (config['model']! as Map)['decoder'] = {
        'pipeline': [
          {'embedding': <String, Object>{}},
        ],
      };
      final media = onnxModelMedia(
        config,
        supportImage: true,
        supportAudio: true,
        maxImages: 1,
        oneImage: null,
      );
      expect((media.image, media.audio), (false, false));
      expect(media.imageMissing, contains('model.decoder.pipeline'));
      expect(media.audioMissing, contains('model.decoder.pipeline'));
      expect(onnxSectionBackend(config, 'vision', RuntimeBackend.gpu), isNull);
      expect(onnxCpuOffReason(config), isNull);
      expect(
        onnxEncoderBackendRefusal(
          config,
          'vision',
          option: 'preferredVisionBackend',
          requested: RuntimeBackend.cpu,
          decoder: RuntimeBackend.cpu,
        ),
        isNull,
      );
    });

    test('every image or audio type has the markers its processor reads', () {
      for (final type in {...onnxImageModelTypes, ...onnxAudioModelTypes}) {
        expect(_media(type: type).markers, isNotEmpty, reason: type);
      }
      expect(
        onnxMarkerIn('see <image> here', _media(type: 'lfm2_vl')),
        '<image>',
      );
      expect(onnxMarkerIn('see <image> here', _media()), isNull);
    });
  });

  group('message refusals', () {
    Error? refusal(
      Message m, {
      OnnxMedia? media,
      int imagesInTurn = 0,
      int imagesHeld = 0,
    }) => onnxMessageRefusal(
      m,
      media: media ?? _media(),
      imagesInTurn: imagesInTurn,
      imagesHeld: imagesHeld,
      content: m.text,
    );

    test('media a folder has no encoder for: a vision or speech export is '
        'needed', () {
      final text = onnxModelMedia(
        _config('qwen2', vision: false),
        supportImage: true,
        supportAudio: true,
        maxImages: 1,
        oneImage: null,
      );
      expect(
        refusal(
          Message.withImage(text: 'x', imageBytes: _png(1), isUser: true),
          media: text,
        ),
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(contains('vision export'), isNot(contains('supportImage'))),
        ),
      );
      expect(
        refusal(
          Message.withAudio(text: 'x', audioBytes: _wav, isUser: true),
          media: text,
        ),
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('speech export'),
        ),
      );
    });

    test('a medium the session was not opened with names the options', () {
      expect(
        refusal(
          Message.withAudio(text: 'x', audioBytes: _wav, isUser: true),
          media: onnxSessionMedia(_media(), audio: false),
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

    test('a turn of more than maxNumImages images is an ArgumentError, '
        'merged messages of one role counted together', () {
      final one = Message.withImage(
        text: 'x',
        imageBytes: _png(1),
        isUser: true,
      );
      expect(
        refusal(one, media: _media(maxImages: 2), imagesInTurn: 1),
        isNull,
      );
      expect(
        refusal(one, media: _media(maxImages: 2), imagesInTurn: 2),
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('maxNumImages: 2'),
        ),
      );
    });

    test('a second image of a one-image encoder is an UnsupportedError', () {
      final one = Message.withImage(
        text: 'x',
        imageBytes: _png(1),
        isUser: true,
      );
      expect(
        refusal(
          one,
          media: _media(oneImage: OnnxOneImage.fixedBatch),
          imagesHeld: 1,
        ),
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('one image per prompt'),
            contains('it would hold 2'),
            contains('clearHistory()'),
          ),
        ),
      );
    });

    test('a second image of a Gemma 4 encoder on the GPU is an '
        'UnsupportedError naming the measured failure', () {
      final one = Message.withImage(
        text: 'x',
        imageBytes: _png(1),
        isUser: true,
      );
      final media = _media(maxImages: 2, oneImage: OnnxOneImage.gemma4Gpu);
      expect(refusal(one, media: media), isNull);
      for (final (message, held) in [
        (one, 1),
        (
          Message.withImages(
            text: 'x',
            imageBytes: [_png(1), _png(2)],
            isUser: true,
          ),
          0,
        ),
      ]) {
        expect(
          refusal(message, media: media, imagesHeld: held),
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('ORT-GenAI 0.20.0'),
              contains('Reshape_node_1734'),
              // From the sum: none was held when one message brings two.
              contains('with this message it would hold 2'),
              contains('clearHistory()'),
            ),
          ),
        );
      }
    });

    test('only a Gemma 4 vision encoder on the GPU holds one image', () {
      expect(
        onnxGpuOneImage(_config('gemma4'), RuntimeBackend.gpu),
        OnnxOneImage.gemma4Gpu,
      );
      expect(onnxGpuOneImage(_config('gemma4'), RuntimeBackend.cpu), isNull);
      expect(onnxGpuOneImage(_config('gemma4'), null), isNull);
      expect(onnxGpuOneImage(_config('lfm2_vl'), RuntimeBackend.gpu), isNull);
    });

    test('text holding a marker the processor reads is an ArgumentError, '
        'in a session that takes media only', () {
      for (final text in ['see <|image> here', 'a <|audio|> b']) {
        expect(
          refusal(Message.text(text: text)),
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'message')
              .having((e) => e.message, 'message', contains('remove it')),
          reason: text,
        );
      }
      expect(refusal(Message.text(text: '<image>', isUser: true)), isNull);
      expect(
        refusal(
          Message.text(text: '<|image>', isUser: true),
          media: onnxSessionMedia(_media(), image: false, audio: false),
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
    });
  });

  group('template messages', () {
    final conversation = [
      {
        'role': 'user',
        'content': 'Look.',
        onnxImagesKey: [_png(1), _png(2)],
      },
      {'role': 'assistant', 'content': 'Two cats.'},
      {
        'role': 'user',
        'content': 'And?',
        onnxImagesKey: [_png(3)],
        onnxAudiosKey: [_wav],
      },
    ];

    test('a message with media becomes content parts: images, text, audio; '
        'one without keeps its text', () {
      expect(onnxTemplateMessages(conversation), [
        {
          'role': 'user',
          'content': [
            {'type': 'image'},
            {'type': 'image'},
            {'type': 'text', 'text': 'Look.'},
          ],
        },
        {'role': 'assistant', 'content': 'Two cats.'},
        {
          'role': 'user',
          'content': [
            {'type': 'image'},
            {'type': 'text', 'text': 'And?'},
            {'type': 'audio'},
          ],
        },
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
          RuntimeBackend.cpu,
        ),
        RuntimeBackend.gpu,
      );
      expect(
        onnxSectionBackend(
          _config('lfm2_vl', visionOptions: {'provider_options': <Object>[]}),
          'vision',
          RuntimeBackend.gpu,
        ),
        RuntimeBackend.cpu,
      );
      expect(
        onnxSectionBackend(_config('lfm2_vl'), 'vision', RuntimeBackend.gpu),
        RuntimeBackend.gpu,
      );
      expect(
        onnxSectionBackend(_config('lfm2_vl'), 'speech', RuntimeBackend.cpu),
        isNull,
      );
    });

    test('an explicit encoder backend other than where the section runs is '
        'refused, naming the section', () {
      String? refusal(
        Map<String, Object> config,
        RuntimeBackend requested, {
        RuntimeBackend? decoder,
      }) => onnxEncoderBackendRefusal(
        config,
        'vision',
        option: 'preferredVisionBackend',
        requested: requested,
        decoder: decoder,
      );
      final webGpu = _config('lfm2_vl', visionOptions: _webGpuOptions());
      expect(refusal(webGpu, RuntimeBackend.gpu), isNull);
      expect(
        refusal(webGpu, RuntimeBackend.cpu),
        allOf(
          contains('model.vision'),
          contains('the webgpu execution provider'),
          contains("sets only the decoder's execution providers"),
        ),
      );
      // Without options of its own it follows the decoder.
      expect(
        refusal(
          _config('lfm2_vl'),
          RuntimeBackend.gpu,
          decoder: RuntimeBackend.gpu,
        ),
        isNull,
      );
      expect(
        refusal(
          _config('lfm2_vl'),
          RuntimeBackend.gpu,
          decoder: RuntimeBackend.cpu,
        ),
        contains('runs where the decoder runs'),
      );
    });

    test('an encoder that declares another provider refuses the CPU', () {
      expect(
        onnxCpuOffReason(
          _config(
            'lfm2_vl',
            visionOptions: {
              'provider_options': [
                {'CoreML': <String, String>{}},
              ],
            },
          ),
        ),
        contains('the CoreML execution provider'),
      );
      expect(
        onnxCpuOffReason(_config('lfm2_vl', visionOptions: _webGpuOptions())),
        contains('model.vision'),
      );
      expect(onnxCpuOffReason(_config('lfm2_vl')), isNull);
      expect(
        onnxCpuOffReason(
          _config('lfm2_vl', visionOptions: {'provider_options': <Object>[]}),
        ),
        isNull,
      );
    });
  });

  group('turns through the worker', () {
    late Directory tmp;
    late OnnxInferenceModel model;

    /// [model] over a fake worker, loaded as a Gemma 4 folder that takes
    /// images and audio.
    Future<void> open({OnnxOneImage? oneImage, int maxImages = 2}) async {
      final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
      final media = _media(maxImages: maxImages, oneImage: oneImage);
      await loadGenAiModel(
        client,
        tmp.path,
        contextWindow: 1024,
        providers: const [],
        media: media,
      );
      model = createOnnxInferenceModel(
        client: client,
        maxTokens: 1024,
        modelType: ModelType.gemmaIt,
        activeBackend: PreferredBackend.cpu,
        fileType: ModelFileType.onnx,
        onClose: () {},
        media: (
          image: media.image,
          audio: media.audio,
          imageMissing: media.imageMissing,
          audioMissing: media.audioMissing,
          maxImages: media.maxImages,
          oneImage: media.oneImage,
          markers: media.markers,
          visionBackend: RuntimeBackend.cpu,
          audioBackend: RuntimeBackend.cpu,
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

    /// An image whose text scripts the fake worker's turn.
    Message image(Map<String, Object> script, [int tag = 1]) =>
        Message.withImage(
          text: jsonEncode(script),
          imageBytes: _png(tag),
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

    /// Waits until the worker log holds [entry], [times] times.
    Future<void> logged(String entry, {int times = 1}) async {
      final log = File('${tmp.path}/worker.log');
      while (!log.existsSync() ||
          entry.allMatches(log.readAsStringSync()).length < times) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    void release() => File('${tmp.path}/worker.log.release').createSync();

    // A prompt the worker takes back gives back its own images only: the
    // replayed seed, image included, stays in the worker's history, however
    // the prompt ends.
    for (final (name, script, outcome) in [
      (
        'refused (context full)',
        {'contextFull': true},
        throwsA(isA<ContextLimitException>()),
      ),
      (
        'failed',
        {'throw': true},
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('fake generation failed'),
          ),
        ),
      ),
      (
        'refused for its media',
        {'badMedia': 'fake image not decoded'},
        throwsA(isA<ArgumentError>()),
      ),
      ('stopped before any text', {'untilStopped': true}, null),
    ]) {
      test('a $name prompt after a replayed image gives back its own '
          'images only: the seed keeps its image in the worker', () async {
        await model.close();
        await open(oneImage: OnnxOneImage.gemma4Gpu);
        final session = await model.openSession();
        for (final m in [
          Message.withImage(text: 'Look.', imageBytes: _png(7), isUser: true),
          Message.text(text: 'A cat.'),
          Message.text(text: jsonEncode(script), isUser: true),
        ]) {
          await session.addQueryChunk(m);
        }
        if (outcome != null) {
          await expectLater(session.getResponse(), outcome);
        } else {
          // ignore: invalid_use_of_protected_member
          final turn = session.startTurn();
          final text = turn.text.join();
          await logged('generate:');
          await session.stopGeneration();
          expect(await text, isEmpty);
          expect(await turn.end, TurnEnd.stopped);
        }
        await expectLater(
          session.addQueryChunk(
            Message.withImage(text: 'And?', imageBytes: _png(2), isUser: true),
          ),
          _oneImageRefused('Reshape_node_1734'),
        );
      });
    }

    test('a turn the model ends at once with no text keeps its image, a '
        'stop that lands after it included', () async {
      await model.close();
      await open(oneImage: OnnxOneImage.gemma4Gpu);
      final session = await model.openSession();
      await session.addQueryChunk(
        image({'chunks': <String>[], 'gateAtTail': true}),
      );
      // ignore: invalid_use_of_protected_member
      final turn = session.startTurn();
      final text = turn.text.join();
      await logged('tail');
      // The worker has ended the turn; the stop reaches no live turn.
      await session.stopGeneration();
      release();
      expect(await text, isEmpty);
      expect(await turn.end, TurnEnd.endOfSequence);
      await expectLater(
        session.addQueryChunk(
          Message.withImage(text: 'And?', imageBytes: _png(2), isUser: true),
        ),
        _oneImageRefused('Reshape_node_1734'),
      );
    });

    test(
      'a replay stopped while it waits behind another session is never '
      'sent: its images are given back and nothing of it is staged again',
      () async {
        await model.close();
        await open(oneImage: OnnxOneImage.gemma4Gpu);
        final busy = await model.openSession();
        final session = await model.openSession(systemInstruction: 'be brief');
        await busy.addQueryChunk(
          Message.text(
            text: jsonEncode({
              'chunks': ['ok'],
              'gate': true,
            }),
            isUser: true,
          ),
        );
        final busyReply = busy.getResponse();
        await logged('generate:');
        // The replayed history holds the image; the prompt is text.
        for (final m in [
          image({'chunks': <String>[]}, 7),
          Message.text(text: 'Hi.'),
          Message.text(text: 'And now?', isUser: true),
        ]) {
          await session.addQueryChunk(m);
        }
        // ignore: invalid_use_of_protected_member
        final turn = session.startTurn();
        final text = turn.text.join();
        await session.stopGeneration();
        release();
        expect(await busyReply, 'ok');
        expect(await text, isEmpty);
        expect(await turn.end, TurnEnd.stopped);
        expect(media(), isEmpty);
        // Nothing reached the worker, so another image is taken, and the
        // session puts nothing back: core's chat replays a taken-back turn
        // into a new session.
        await session.addQueryChunk(image({'echoSeed': true}, 3));
        final next = await session.getResponse();
        expect(next, isNot(contains('"content":"Hi."')));
        expect(media(), [startsWith('media:')]);
      },
    );

    /// A turn of [busy] that holds the worker until [release], once the
    /// worker runs it: the [times]th `generate:` entry of the log.
    Future<({Future<String> reply})> hold(
      InferenceModelSession busy, {
      int times = 1,
    }) async {
      await busy.addQueryChunk(
        Message.text(
          text: jsonEncode({
            'chunks': ['ok'],
            'gate': true,
          }),
          isUser: true,
        ),
      );
      final reply = busy.getResponse();
      await logged('generate:', times: times);
      return (reply: reply);
    }

    /// The next turn's script: what the worker got as the first-turn flag
    /// and the system instruction.
    Message fresh() => Message.text(
      text: jsonEncode({'echoIsFirstTurn': true, 'echoSystem': true}),
      isUser: true,
    );

    test('a first turn stopped while it waits is never sent: the next turn '
        'is the first, with the system instruction', () async {
      final busy = await model.openSession();
      final session = await model.openSession(systemInstruction: 'be brief');
      final (reply: busyReply) = await hold(busy);
      await session.addQueryChunk(
        Message.text(text: jsonEncode({'chunks': <String>[]}), isUser: true),
      );
      // ignore: invalid_use_of_protected_member
      final turn = session.startTurn();
      final text = turn.text.join();
      await session.stopGeneration();
      release();
      expect(await busyReply, 'ok');
      expect(await text, isEmpty);
      expect(await turn.end, TurnEnd.stopped);
      await session.addQueryChunk(fresh());
      expect(
        await session.getResponse(),
        allOf(contains('[isFirstTurn=true]'), contains('[system=be brief]')),
      );
    });

    test(
      'a turn started before a never-sent first turn is reported goes on '
      'from it: the turn after it does not start the session again',
      () async {
        final busy = await model.openSession();
        final session = await model.openSession(systemInstruction: 'be brief');
        final (reply: busyReply) = await hold(busy);
        await session.addQueryChunk(
          Message.text(text: jsonEncode({'chunks': <String>[]}), isUser: true),
        );
        // ignore: invalid_use_of_protected_member
        final first = session.startTurn();
        final firstText = first.text.join();
        await session.stopGeneration();
        // Started before the first turn's report, which comes once [busy] ends.
        await session.addQueryChunk(
          Message.text(
            text: jsonEncode({
              'chunks': ['two'],
            }),
            isUser: true,
          ),
        );
        // ignore: invalid_use_of_protected_member
        final secondText = session.startTurn().text.join();
        release();
        expect(await busyReply, 'ok');
        expect(await firstText, isEmpty);
        expect(await first.end, TurnEnd.stopped);
        expect(await secondText, 'two');
        // The second turn's context is kept: the third is its next turn.
        await session.addQueryChunk(
          Message.text(
            text: jsonEncode({'echoIsFirstTurn': true, 'echoSession': true}),
            isUser: true,
          ),
        );
        expect(
          await session.getResponse(),
          allOf(contains('turn=2]'), contains('[isFirstTurn=false]')),
        );
      },
    );

    /// The next turn's script: the session and turn the worker ran it as,
    /// and the system message the session's context holds.
    Message context([Map<String, Object> more = const {}]) => Message.text(
      text: jsonEncode({'echoSession': true, 'echoSystem': true, ...more}),
      isUser: true,
    );

    test('a turn started before a never-sent first turn is reported starts the '
        'session in the worker: it and every later turn hold the system '
        'instruction once', () async {
      final busy = await model.openSession();
      final session = await model.openSession(systemInstruction: 'be brief');
      final (reply: busyReply) = await hold(busy);
      await session.addQueryChunk(
        Message.text(text: jsonEncode({'chunks': <String>[]}), isUser: true),
      );
      // ignore: invalid_use_of_protected_member
      final first = session.startTurn();
      final firstText = first.text.join();
      await session.stopGeneration();
      // Started before the first turn's report, which comes once [busy]
      // ends: it goes out as a continuation of a turn the worker never ran.
      await session.addQueryChunk(context());
      // ignore: invalid_use_of_protected_member
      final secondText = session.startTurn().text.join();
      release();
      expect(await busyReply, 'ok');
      expect(await firstText, isEmpty);
      expect(await first.end, TurnEnd.stopped);
      expect(await secondText, '[session=2 turn=1][system=be brief]');
      for (final turn in [2, 3]) {
        await session.addQueryChunk(context());
        expect(
          await session.getResponse(),
          '[session=2 turn=$turn][system=be brief]',
        );
      }
    });

    test('a later turn stopped while it waits leaves the session as it was: '
        'the next turn is not the first', () async {
      final busy = await model.openSession();
      final session = await model.openSession(systemInstruction: 'be brief');
      await session.addQueryChunk(context());
      expect(
        await session.getResponse(),
        '[session=2 turn=1][system=be brief]',
      );
      final (reply: busyReply) = await hold(busy);
      await session.addQueryChunk(
        Message.text(text: jsonEncode({'chunks': <String>[]}), isUser: true),
      );
      // ignore: invalid_use_of_protected_member
      final second = session.startTurn();
      final secondText = second.text.join();
      await session.stopGeneration();
      release();
      expect(await busyReply, 'ok');
      expect(await secondText, isEmpty);
      expect(await second.end, TurnEnd.stopped);
      await session.addQueryChunk(context({'echoIsFirstTurn': true}));
      expect(
        await session.getResponse(),
        '[session=2 turn=2][isFirstTurn=false][system=be brief]',
      );
    });

    test('openSession and createSession: every turn holds the system '
        'instruction once', () async {
      final open = await model.openSession(systemInstruction: 'be brief');
      for (final turn in [1, 2, 3]) {
        await open.addQueryChunk(context());
        expect(
          await open.getResponse(),
          '[session=1 turn=$turn][system=be brief]',
        );
      }
      final legacy = await model.createSession(systemInstruction: 'be terse');
      for (final turn in [1, 2, 3]) {
        await legacy.addQueryChunk(context());
        expect(
          await legacy.getResponse(),
          '[session=null turn=$turn][system=be terse]',
        );
      }
      final plain = await model.openSession();
      await plain.addQueryChunk(context());
      await plain.getResponse();
      await plain.addQueryChunk(context());
      expect(await plain.getResponse(), '[session=2 turn=2][system=null]');
    });

    test('a failed turn, a dropped generator and a stopped turn keep the '
        'system instruction once', () async {
      final session = await model.openSession(systemInstruction: 'be brief');
      await session.addQueryChunk(context({'throw': true}));
      await expectLater(session.getResponse(), throwsA(isA<StateError>()));
      // The turn numbers say no turn after the first starts the session
      // again: a restart would lose the context (turn=1 again), even though
      // the restarted session would hold the instruction too.
      await session.addQueryChunk(context({'dropGenerator': true}));
      expect(
        await session.getResponse(),
        '[session=1 turn=2][system=be brief]',
      );
      await session.addQueryChunk(context({'untilStopped': true}));
      // ignore: invalid_use_of_protected_member
      final stopped = session.startTurn();
      final text = stopped.text.join();
      await logged('generate:1', times: 3);
      await session.stopGeneration();
      expect(await text, '[session=1 turn=3][system=be brief]');
      // The stopped turn streamed no reply and is taken back: the next one
      // is turn 3 again, on the same session.
      for (final turn in [3, 4]) {
        await session.addQueryChunk(context());
        expect(
          await session.getResponse(),
          '[session=1 turn=$turn][system=be brief]',
        );
      }
    });

    test('core\'s chat: every turn, and a rebuilt session\'s, holds the '
        'system instruction once', () async {
      final chat = await model.openChat(systemInstruction: 'be brief');
      Future<String> reply() async {
        final response = await chat.generateChatResponse();
        return (response as TextResponse).token;
      }

      for (final turn in [1, 2]) {
        await chat.addQueryChunk(context());
        expect(await reply(), '[session=1 turn=$turn][system=be brief]');
      }
      await chat.clearHistory(
        replayHistory: const [
          Message(text: 'Hi.', isUser: true),
          Message(text: 'Hello.'),
        ],
      );
      for (final turn in [1, 2]) {
        await chat.addQueryChunk(context());
        expect(
          await reply(),
          allOf(contains('turn=$turn]'), endsWith('[system=be brief]')),
        );
      }
    });

    test(
      'createSession: the turns of a closed legacy session still waiting are '
      'never sent, and the next session holds its own image only',
      () async {
        await model.close();
        await open(oneImage: OnnxOneImage.gemma4Gpu);
        final busy = await model.openSession();
        final (reply: busyReply) = await hold(busy);
        // Two turns of the legacy session wait behind [busy]; the second
        // brings an image.
        final old = await model.createSession();
        await old.addQueryChunk(
          Message.text(
            text: jsonEncode({
              'chunks': ['a'],
            }),
            isUser: true,
          ),
        );
        final closed = throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('closed'),
          ),
        );
        // ignore: invalid_use_of_protected_member
        final first = expectLater(old.startTurn().text.join(), closed);
        await old.addQueryChunk(
          image({
            'chunks': ['b'],
          }, 7),
        );
        // ignore: invalid_use_of_protected_member
        final second = expectLater(old.startTurn().text.join(), closed);
        final next = model.createSession(systemInstruction: 'be brief');
        release();
        expect(await busyReply, 'ok');
        await first;
        await second;
        final session = await next;
        expect(media(), isEmpty);
        await session.addQueryChunk(
          Message.withImage(
            text: jsonEncode({'echoIsFirstTurn': true, 'echoSystem': true}),
            imageBytes: _png(3),
            isUser: true,
          ),
        );
        expect(
          await session.getResponse(),
          allOf(contains('[isFirstTurn=true]'), contains('[system=be brief]')),
        );
        expect(media(), ['media:null:images=3:audios=']);
        await expectLater(
          session.addQueryChunk(
            Message.withImage(text: 'And?', imageBytes: _png(2), isUser: true),
          ),
          _oneImageRefused('Reshape_node_1734'),
        );
      },
    );
    test('createSession: a stop of the next legacy session stops its own '
        'waiting turn, not one of the closed session before it', () async {
      final busy = await model.openSession();
      final (reply: busyReply) = await hold(busy);
      final old = await model.createSession();
      await old.addQueryChunk(
        Message.text(text: jsonEncode({'chunks': <String>[]}), isUser: true),
      );
      // ignore: invalid_use_of_protected_member
      final oldText = old.startTurn().text.join();
      final oldDone = expectLater(oldText, throwsA(isA<StateError>()));
      // The worker cannot acknowledge the reset while [busy] holds it, so
      // the next session opens once the client stops waiting for it.
      final session = await model.createSession();
      await session.addQueryChunk(
        Message.text(
          text: jsonEncode({
            'chunks': ['sent'],
          }),
          isUser: true,
        ),
      );
      // ignore: invalid_use_of_protected_member
      final turn = session.startTurn();
      final text = turn.text.join();
      await session.stopGeneration();
      release();
      expect(await busyReply, 'ok');
      await oldDone;
      expect(await text, isEmpty);
      expect(await turn.end, TurnEnd.stopped);
    });

    test('createSession: a stop of a closed legacy session does not stop the '
        'next session\'s turn', () async {
      final old = await model.createSession();
      final session = await model.createSession();
      expect(old.isClosed, isTrue);
      final busy = await model.openSession();
      final (reply: busyReply) = await hold(busy);
      await session.addQueryChunk(
        Message.text(
          text: jsonEncode({
            'chunks': ['sent'],
          }),
          isUser: true,
        ),
      );
      // ignore: invalid_use_of_protected_member
      final turn = session.startTurn();
      final text = turn.text.join();
      // The new session's turn waits behind [busy], on the legacy session's
      // lane: a stop filed there would stop it.
      await old.stopGeneration();
      release();
      expect(await busyReply, 'ok');
      expect(await text, 'sent');
      expect(await turn.end, TurnEnd.endOfSequence);
    });

    // The text ends only once the worker's count is in, so a message staged
    // right after it is checked against the new count.
    for (final (name, script) in [
      ('stopped with no text', {'untilStopped': true}),
      ('failed', {'throw': true}),
    ]) {
      test('right after the text of a turn $name ends, its image is given '
          'back', () async {
        await model.close();
        await open(oneImage: OnnxOneImage.gemma4Gpu);
        final session = await model.openSession();
        await session.addQueryChunk(image(script));
        // ignore: invalid_use_of_protected_member
        final turn = session.startTurn();
        final text = turn.text.join();
        if (script['untilStopped'] == true) {
          await logged('generate:');
          await session.stopGeneration();
          expect(await text, isEmpty);
        } else {
          await expectLater(text, throwsA(isA<StateError>()));
        }
        await session.addQueryChunk(
          image({
            'chunks': ['ok'],
          }, 2),
        );
        expect(await session.getResponse(), 'ok');
      });
    }

    test("one session's image does not count against another's", () async {
      await model.close();
      await open(oneImage: OnnxOneImage.gemma4Gpu);
      final first = await model.openSession();
      final second = await model.openSession();
      await first.addQueryChunk(
        image({
          'chunks': ['one'],
        }),
      );
      expect(await first.getResponse(), 'one');
      // A text turn first, so the second session's count is the worker's.
      await second.addQueryChunk(
        Message.text(
          text: jsonEncode({
            'chunks': ['hi'],
          }),
          isUser: true,
        ),
      );
      expect(await second.getResponse(), 'hi');
      await second.addQueryChunk(
        image({
          'chunks': ['two'],
        }, 2),
      );
      expect(await second.getResponse(), 'two');
      for (final session in [first, second]) {
        await expectLater(
          session.addQueryChunk(
            Message.withImage(text: 'And?', imageBytes: _png(3), isUser: true),
          ),
          _oneImageRefused('Reshape_node_1734'),
        );
      }
    });

    test('a failed turn whose text is never listened to gives its image '
        'back', () async {
      await model.close();
      await open(oneImage: OnnxOneImage.fixedBatch);
      final session = await model.openSession();
      await session.addQueryChunk(image({'throw': true}));
      // ignore: invalid_use_of_protected_member
      final turn = session.startTurn();
      expect(await turn.end, TurnEnd.closed);
      await session.addQueryChunk(
        image({
          'chunks': ['ok'],
        }, 2),
      );
      expect(await session.getResponse(), 'ok');
    });

    test('while the context holds its one image, an image on a message the '
        'model never sees is neither counted nor refused', () async {
      await model.close();
      await open(oneImage: OnnxOneImage.gemma4Gpu);
      final session = await model.openSession();
      await session.addQueryChunk(
        image({
          'chunks': ['ok'],
        }),
      );
      expect(await session.getResponse(), 'ok');
      for (final note in [
        Message.systemInfo(text: 'note'),
        Message.thinking(text: 'hmm'),
      ]) {
        await session.addQueryChunk(note.copyWith(imageBytes: _png(3)));
      }
      await expectLater(
        session.addQueryChunk(
          Message.withImage(text: 'And?', imageBytes: _png(2), isUser: true),
        ),
        _oneImageRefused('Reshape_node_1734'),
      );
    });

    test('an image on a message the model never sees does not use up the '
        'one image', () async {
      await model.close();
      await open(oneImage: OnnxOneImage.gemma4Gpu);
      final session = await model.openSession();
      await session.addQueryChunk(
        Message.systemInfo(text: 'note').copyWith(imageBytes: _png(3)),
      );
      await session.addQueryChunk(
        image({
          'chunks': ['ok'],
        }),
      );
      expect(await session.getResponse(), 'ok');
      expect(media(), ['media:1:images=1:audios=']);
    });

    test(
      'an image list changed after staging is sent as it was staged',
      () async {
        await model.close();
        await open(oneImage: OnnxOneImage.gemma4Gpu);
        final session = await model.openSession();
        final images = [_png(1)];
        await session.addQueryChunk(
          Message(
            text: jsonEncode({
              'chunks': ['ok'],
            }),
            isUser: true,
            images: images,
          ),
        );
        images.add(_png(2));
        await session.getResponse();
        expect(media(), ['media:1:images=1:audios=']);
      },
    );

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

    test('consecutive user messages are one turn for maxNumImages', () async {
      final session = await model.openSession();
      await session.addQueryChunk(
        Message.withImages(
          text: 'a',
          imageBytes: [_png(1), _png(2)],
          isUser: true,
        ),
      );
      expect(
        () => session.addQueryChunk(
          Message.withImage(text: 'b', imageBytes: _png(3), isUser: true),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('maxNumImages: 2'),
          ),
        ),
      );
    });

    test('media ORT-GenAI cannot load reach the app as an ArgumentError on '
        'message', () async {
      final session = await model.openSession();
      await session.addQueryChunk(
        image({'badMedia': 'OgaLoadImagesFromBuffers: cannot decode'}),
      );
      await expectLater(
        session.getResponse(),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'message')
              .having(
                (e) => e.message,
                'message',
                contains('OgaLoadImagesFromBuffers'),
              ),
        ),
      );
    });

    test(
      'a consumer cancel before the first chunk lands at that chunk: '
      'the worker keeps the stopped turn, and so does the image count',
      () async {
        await model.close();
        await open(oneImage: OnnxOneImage.fixedBatch);
        final session = await model.openSession();
        await session.addQueryChunk(
          image({
            'chunks': ['a', 'b', 'c'],
            'delayMs': 50,
          }),
        );
        final sub = session.getResponseAsync().listen((_) {});
        final log = File('${tmp.path}/worker.log');
        while (!log.existsSync() ||
            !log.readAsStringSync().contains('generate:1')) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await sub.cancel();
        expect(
          () => session.addQueryChunk(
            Message.withImage(text: 'And?', imageBytes: _png(2), isUser: true),
          ),
          _oneImageRefused('fixed batch of 1'),
        );
      },
    );

    test(
      'a one-image encoder holds one image in the context at a time; a turn taken '
      'back gives it back',
      () async {
        await model.close();
        await open(oneImage: OnnxOneImage.fixedBatch);
        final session = await model.openSession();
        // A failed turn and a stop that streamed no text are taken back.
        await session.addQueryChunk(image({'throw': true}));
        await expectLater(
          session.getResponse(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('fake generation failed'),
            ),
          ),
        );
        await session.addQueryChunk(
          image({'chunks': <String>[], 'end': 'stopped'}),
        );
        await session.getResponse();
        await session.addQueryChunk(
          image({
            'chunks': ['ok'],
          }),
        );
        expect(await session.getResponse(), 'ok');
        expect(
          () => session.addQueryChunk(
            Message.withImage(text: 'And?', imageBytes: _png(2), isUser: true),
          ),
          _oneImageRefused('fixed batch of 1'),
        );
        // Text goes on.
        await session.addQueryChunk(Message.text(text: 'More?', isUser: true));
        await session.getResponse();
      },
    );

    test('a marker is refused in every message of the history and in the '
        'system instruction', () async {
      final session = await model.openSession();
      for (final message in [
        Message.text(text: 'a <|image> b', isUser: true),
        Message.text(text: 'said <|audio|>'),
      ]) {
        expect(
          () => session.addQueryChunk(message),
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'message'),
          ),
        );
      }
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

  test('a load with media on a client without the FFI engine is an '
      'UnsupportedError', () async {
    await expectLater(
      loadGenAiModel(
        FakeGenAiClient(),
        '/m',
        contextWindow: 1024,
        providers: const [],
        media: _media(),
      ),
      throwsUnsupportedError,
    );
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
      PreferredBackend? vision,
    }) => RuntimeConfig(
      maxTokens: 1024,
      modelPath: '${tmp.path}/genai_config.json',
      preferredBackend: backend,
      preferredVisionBackend: vision,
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

    test('images and audio on a text folder load it as text, and its '
        'sessions refuse them', () async {
      write(_config('qwen2', vision: false));
      final engine = OnnxEngine(
        clientFactory: () => GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
      );
      final model = await engine.createModel(
        spec(),
        runtime(image: true, audio: true, backend: PreferredBackend.cpu),
      );
      addTearDown(model.close);
      expect(model.activeVisionBackend, isNull);
      expect(model.activeAudioBackend, isNull);
      final session = await model.openSession();
      expect(
        () => session.addQueryChunk(
          Message.withImage(text: 'x', imageBytes: _png(1), isUser: true),
        ),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('vision export'),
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

    test('a Gemma 4 folder whose vision encoder runs on the GPU holds one '
        'image in the context at a time; on the CPU it takes two', () async {
      OnnxEngine.debugPlatform = 'macos';
      final two = Message.withImages(
        text: 'x',
        imageBytes: [_png(1), _png(2)],
        isUser: true,
      );
      for (final (backend, device) in [
        (PreferredBackend.gpu, 'WebGPU'),
        (PreferredBackend.cpu, 'CPU'),
      ]) {
        write(_config('gemma4'));
        File(
          '${tmp.path}/fake_config.json',
        ).writeAsStringSync(jsonEncode({'deviceType': device}));
        final engine = OnnxEngine(
          clientFactory: () =>
              GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
          backendFallback: false,
        );
        final model = await engine.createModel(
          spec(),
          RuntimeConfig(
            maxTokens: 1024,
            modelPath: '${tmp.path}/genai_config.json',
            preferredBackend: backend,
            supportImage: true,
            maxNumImages: 2,
          ),
        );
        try {
          expect(model.activeBackend, backend);
          expect(model.activeVisionBackend, backend);
          final session = await model.openSession();
          if (backend == PreferredBackend.gpu) {
            await expectLater(
              session.addQueryChunk(two),
              throwsA(
                isA<UnsupportedError>().having(
                  (e) => e.message,
                  'message',
                  contains('Reshape_node_1734'),
                ),
              ),
            );
          } else {
            await session.addQueryChunk(two);
          }
        } finally {
          await model.close();
        }
      }
    });

    test('a Gemma 4 folder holds one image only where its vision encoder '
        'ends up on the GPU: not after a fallback to the CPU, not with the '
        'encoder on the CPU', () async {
      OnnxEngine.debugPlatform = 'macos';
      final two = Message.withImages(
        text: 'x',
        imageBytes: [_png(1), _png(2)],
        isUser: true,
      );
      for (final (name, config, fake, decoder) in [
        (
          'fallback',
          _config('gemma4'),
          {'deviceType': 'WebGPU', 'failProbe': true},
          PreferredBackend.cpu,
        ),
        (
          'cpu encoder',
          _config('gemma4', visionOptions: {'provider_options': <Object>[]}),
          {'deviceType': 'WebGPU'},
          PreferredBackend.gpu,
        ),
      ]) {
        write(config);
        File(
          '${tmp.path}/fake_config.json',
        ).writeAsStringSync(jsonEncode(fake));
        final model =
            await OnnxEngine(
              clientFactory: () =>
                  GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
            ).createModel(
              spec(),
              RuntimeConfig(
                maxTokens: 1024,
                modelPath: '${tmp.path}/genai_config.json',
                preferredBackend: PreferredBackend.gpu,
                supportImage: true,
                maxNumImages: 2,
              ),
            );
        try {
          expect(model.activeBackend, decoder, reason: name);
          expect(model.activeVisionBackend, PreferredBackend.cpu, reason: name);
          final session = await model.openSession();
          await session.addQueryChunk(two);
        } finally {
          await model.close();
        }
      }
    });

    test('a preferredVisionBackend the folder cannot honour is refused '
        'before any load', () async {
      write(_config('lfm2_vl', visionOptions: _webGpuOptions()));
      var clients = 0;
      final engine = OnnxEngine(
        clientFactory: () {
          clients++;
          return FakeGenAiClient();
        },
      );
      await expectLater(
        engine.createModel(
          spec(),
          runtime(image: true, vision: PreferredBackend.cpu),
        ),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('preferredVisionBackend'),
          ),
        ),
      );
      expect(clients, 0);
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
