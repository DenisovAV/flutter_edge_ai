// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:genkit_flutter_edge_ai/src/converters/wav.dart';

import 'src/fake_runtime.dart';

Uint8List _bytesOf(String dataUrl) =>
    base64Decode(dataUrl.substring(dataUrl.indexOf(',') + 1));

void main() {
  group('image generator', () {
    late FakeImageGenerator generator;
    late Genkit ai;

    setUp(() {
      generator = FakeImageGenerator();
      ai = Genkit(
        isDevEnv: false,
        promptDir: null,
        plugins: [FakeRuntime(imageGenerator: generator).plugin()],
      );
    });

    test('a prompt becomes one PNG per requested image', () async {
      final result = await ai.generate(
        model: flutterEdgeAi.imageGenerator(),
        prompt: 'a red fox',
        config: FlutterEdgeAiImageOptions(
          count: 2,
          seed: 7,
          steps: 4,
          width: 2,
          height: 2,
          negativePrompt: 'blur',
          guidanceScale: 1.5,
        ),
      );
      expect(result.finishReason, FinishReason.stop);
      final request = generator.requests.single;
      expect(request.prompt, 'a red fox');
      expect(request.count, 2);
      expect(request.seed, 7);
      expect(request.steps, 4);
      expect(request.negativePrompt, 'blur');
      expect(request.guidanceScale, 1.5);
      final media = [
        for (final part in result.message!.content)
          if (part.isMedia) part.media!,
      ];
      expect(media, hasLength(2));
      for (final m in media) {
        expect(m.contentType, 'image/png');
        expect(_bytesOf(m.url).sublist(1, 4), ascii.encode('PNG'));
      }
      expect(result.usage!.outputImages, 2);
      expect(result.usage!.custom!['seeds'], [7, 8]);
    });

    test('streamed, the progress goes out as chunks', () async {
      final chunks = <GenerateResponseChunk>[];
      final stream = ai.generateStream(
        model: flutterEdgeAi.imageGenerator(),
        prompt: 'a fox',
      );
      await for (final chunk in stream) {
        chunks.add(chunk);
      }
      final progress = [
        for (final c in chunks)
          if (c.custom?['progress'] case final Map p) p,
      ];
      expect(progress, hasLength(2));
      expect(progress.last, {'phase': 'sampling', 'step': 2, 'steps': 2});
    });

    test('a Genkit cancel cancels the generation', () async {
      generator.gate = Completer<void>();
      final controller = CancellationController();
      final model =
          FakeRuntime(imageGenerator: generator)
                  .plugin()
                  .resolve(ActionType.model, 'image-generator')!
              as Model;
      final result = model(
        ModelRequest(
          messages: [
            Message(
              role: Role.user,
              content: [TextPart(text: 'a fox')],
            ),
          ],
        ),
        cancel: controller.token,
      );
      await pumpEventQueue();
      controller.cancel('stop');
      await expectLater(result, throwsA(isA<CancelledException>()));
      expect(generator.cancels, 1);
    });

    for (final (name, messages) in <(String, List<Message>)>[
      (
        'media in the prompt',
        [
          Message(
            role: Role.user,
            content: [
              TextPart(text: 'like this'),
              MediaPart(media: Media(url: 'data:image/png;base64,AA==')),
            ],
          ),
        ],
      ),
      (
        'a history',
        [
          Message(
            role: Role.user,
            content: [TextPart(text: 'a')],
          ),
          Message(
            role: Role.model,
            content: [TextPart(text: 'b')],
          ),
          Message(
            role: Role.user,
            content: [TextPart(text: 'c')],
          ),
        ],
      ),
    ]) {
      test('$name is INVALID_ARGUMENT', () async {
        final result = await ai.generate(
          model: flutterEdgeAi.imageGenerator(),
          messages: messages,
        );
        expect(result.finishReason, FinishReason.failed);
        expect(result.error?.status, 'INVALID_ARGUMENT');
        expect(generator.requests, isEmpty);
      });
    }

    test('an engine out of memory is RESOURCE_EXHAUSTED', () async {
      generator.failWith = const gemma.ImageGenMemoryException(
        'needs 4 GB',
        requiredBytes: 4,
        availableBytes: 1,
      );
      final model =
          FakeRuntime(imageGenerator: generator)
                  .plugin()
                  .resolve(ActionType.model, 'image-generator')!
              as Model;
      await expectLater(
        model(
          ModelRequest(
            messages: [
              Message(
                role: Role.user,
                content: [TextPart(text: 'x')],
              ),
            ],
          ),
        ),
        throwsA(
          isA<GenkitException>().having(
            (e) => e.status,
            'status',
            StatusCode.resourceExhausted,
          ),
        ),
      );
    });
  });

  group('speech-to-text', () {
    late FakeSpeechRecognizer recognizer;
    late Genkit ai;

    setUp(() {
      recognizer = FakeSpeechRecognizer(transcript: 'hello there');
      ai = Genkit(
        isDevEnv: false,
        promptDir: null,
        plugins: [FakeRuntime(recognizer: recognizer).plugin()],
      );
    });

    Future<GenerateResult> transcribe(Media media, {String? language}) =>
        ai.generate(
          model: flutterEdgeAi.speechToText(),
          messages: [
            Message(
              role: Role.user,
              content: [MediaPart(media: media)],
            ),
          ],
          config: language == null
              ? null
              : FlutterEdgeAiSttOptions(language: language),
        );

    test('a 16 kHz mono WAV becomes text, its header stripped', () async {
      final pcm = Uint8List.fromList([1, 0, 2, 0]);
      final wav = pcm16ToWav(pcm, 16000);
      final result = await transcribe(
        Media(
          url: 'data:audio/wav;base64,${base64Encode(wav)}',
          contentType: 'audio/wav',
        ),
        language: 'en',
      );
      expect(result.text, 'hello there');
      expect(recognizer.lastPcm, pcm);
      expect(recognizer.lastLanguage, 'en');
      expect(result.usage!.inputAudioFiles, 1);
    });

    test('audio/L16 at 16 kHz is taken as it is', () async {
      final pcm = Uint8List.fromList([5, 0, 6, 0]);
      final result = await transcribe(
        Media(
          url:
              'data:audio/L16;rate=16000;channels=1;base64,'
              '${base64Encode(pcm)}',
        ),
      );
      expect(result.text, 'hello there');
      expect(recognizer.lastPcm, pcm);
    });

    for (final (name, media) in <(String, Media)>[
      (
        'a 44.1 kHz WAV',
        Media(
          url:
              'data:audio/wav;base64,'
              '${base64Encode(pcm16ToWav(Uint8List(4), 44100))}',
        ),
      ),
      (
        'audio/L16 at 24 kHz',
        Media(url: 'data:audio/L16;rate=24000;base64,AAAA'),
      ),
      ('an MP3', Media(url: 'data:audio/mpeg;base64,SUQz')),
    ]) {
      test('$name is INVALID_ARGUMENT naming the format', () async {
        final result = await transcribe(media);
        expect(result.finishReason, FinishReason.failed);
        expect(result.error?.status, 'INVALID_ARGUMENT');
        expect(result.finishMessage, contains('16 kHz'));
        expect(recognizer.lastPcm, isNull);
      });
    }
  });

  group('text-to-speech', () {
    test('text becomes one audio/wav part at the model\'s rate', () async {
      final synthesizer = FakeSpeechSynthesizer(sampleRate: 22050, samples: 4);
      final ai = Genkit(
        isDevEnv: false,
        promptDir: null,
        plugins: [FakeRuntime(synthesizer: synthesizer).plugin()],
      );
      final result = await ai.generate(
        model: flutterEdgeAi.textToSpeech(),
        prompt: 'Hello',
      );
      expect(synthesizer.lastText, 'Hello');
      final media = result.media!;
      expect(media.contentType, 'audio/wav');
      final wav = readWav(_bytesOf(media.url))!;
      expect(wav.sampleRate, 22050);
      expect(wav.channels, 1);
      expect(wav.pcm, hasLength(8));
    });

    test('streamed by a streaming synthesizer, chunks are audio/L16 and the '
        'reply is the whole WAV', () async {
      final synthesizer = FakeSpeechSynthesizer(
        streams: true,
        chunks: 3,
        samples: 2,
      );
      final ai = Genkit(
        isDevEnv: false,
        promptDir: null,
        plugins: [FakeRuntime(synthesizer: synthesizer).plugin()],
      );
      final stream = ai.generateStream(
        model: flutterEdgeAi.textToSpeech(),
        prompt: 'Hello',
      );
      final chunks = [await for (final c in stream) c];
      expect(chunks, hasLength(3));
      expect(
        chunks.first.content.single.media!.contentType,
        'audio/L16;rate=24000;channels=1',
      );
      final result = await stream.onResult;
      expect(readWav(_bytesOf(result.media!.url))!.pcm, hasLength(12));
    });

    test(
      'options are INVALID_ARGUMENT: the language is the loader\'s',
      () async {
        final ai = Genkit(
          isDevEnv: false,
          promptDir: null,
          plugins: [FakeRuntime().plugin()],
        );
        final result = await ai.generate(
          // The ref takes no config; a raw one is how a stale config arrives.
          model: modelRef<Map<String, dynamic>>(
            flutterEdgeAi.textToSpeech().name,
          ),
          prompt: 'Hello',
          config: {'language': 'de'},
        );
        expect(result.finishReason, FinishReason.failed);
        expect(result.error?.status, 'INVALID_ARGUMENT');
        expect(result.finishMessage, contains('getActiveTts(language:)'));
      },
    );
  });
}
