// ignore_for_file: experimental_member_use

import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:genkit_flutter_edge_ai/src/converters/wav.dart';
import 'package:genkit_flutter_edge_ai/src/role_queue.dart' show roleHoldLimit;

import 'dart:convert';
import 'dart:typed_data';

import 'src/fake_runtime.dart';

ModelRequest _text(String text) => ModelRequest(
  messages: [
    Message(
      role: Role.user,
      content: [TextPart(text: text)],
    ),
  ],
);

ModelRequest _audio() => ModelRequest(
  messages: [
    Message(
      role: Role.user,
      content: [
        MediaPart(
          media: Media(
            url:
                'data:audio/wav;base64,'
                '${base64Encode(pcm16ToWav(Uint8List(4), 16000))}',
          ),
        ),
      ],
    ),
  ],
);

Model _model(FakeRuntime runtime, String role) =>
    runtime.plugin().resolve(ActionType.model, role)! as Model;

/// A recognizer whose transcription waits for [gate], counting overlaps.
final class _SlowRecognizer extends gemma.SpeechRecognizer {
  Completer<void> gate = Completer<void>();
  int active = 0;
  int maxActive = 0;
  int calls = 0;

  @override
  String? language;

  @override
  Future<String> transcribe(Uint8List pcm16kMono, {String? language}) async {
    calls++;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (calls == 1) await gate.future;
      return 'text';
    } finally {
      active--;
    }
  }

  @override
  Future<void> closeModel() async {}
}

void main() {
  group('G10: a cancelled TTS stream holds the role until it stopped', () {
    test('the request ends only once the stream cancel landed', () async {
      final synth = FakeSpeechSynthesizer(streams: true, chunks: 3)
        ..afterFirstChunk = Completer<void>()
        ..cancelLanding = Completer<void>();
      final runtime = FakeRuntime(synthesizer: synth);
      final controller = CancellationController();
      final chunks = <ModelResponseChunk>[];
      var ended = false;
      final call = _model(runtime, 'text-to-speech')(
        _text('Hello'),
        onChunk: chunks.add,
        cancel: controller.token,
      ).whenComplete(() => ended = true);
      call.ignore();
      await pumpEventQueue();
      expect(chunks, hasLength(1));
      controller.cancel('stop');
      await pumpEventQueue();
      expect(ended, isFalse, reason: 'the native stream has not stopped yet');
      synth.cancelLanding!.complete();
      await expectLater(call, throwsA(isA<CancelledException>()));
    });
  });

  group('G5: a cancelled blocking call holds the role until it ended', () {
    test(
      'speech-to-text: the next request waits for the dropped one',
      () async {
        final recognizer = _SlowRecognizer();
        final plugin = flutterEdgeAi(speechToText: () async => recognizer);
        final model =
            plugin.resolve(ActionType.model, 'speech-to-text')! as Model;
        final controller = CancellationController();
        final first = model(_audio(), cancel: controller.token);
        await pumpEventQueue();
        controller.cancel('stop');
        await expectLater(first, throwsA(isA<CancelledException>()));
        final second = model(_audio());
        await pumpEventQueue();
        expect(recognizer.calls, 1, reason: 'the first is still transcribing');
        recognizer.gate.complete();
        expect((await second).text, 'text');
        expect(recognizer.maxActive, 1);
      },
    );

    test(
      'text-to-speech: the next request waits for the dropped one',
      () async {
        final synth = FakeSpeechSynthesizer()
          ..synthesizeGate = Completer<void>();
        final runtime = FakeRuntime(synthesizer: synth);
        final model = _model(runtime, 'text-to-speech');
        final controller = CancellationController();
        final first = model(_text('one'), cancel: controller.token);
        await pumpEventQueue();
        controller.cancel('stop');
        await expectLater(first, throwsA(isA<CancelledException>()));
        final second = model(_text('two'));
        await pumpEventQueue();
        expect(synth.maxActiveSyntheses, 1);
        synth.synthesizeGate!.complete();
        await second;
        expect(synth.maxActiveSyntheses, 1);
      },
    );
  });

  group('G2: no retry once output reached the caller', () {
    test('a TTS stream that fails after a chunk does not replay on the '
        "loader's next model", () async {
      final failing = FakeSpeechSynthesizer(streams: true, chunks: 3)
        ..afterFirstChunk = (Completer<void>()..complete())
        ..streamError = StateError('closed');
      final fresh = FakeSpeechSynthesizer(streams: true, chunks: 3);
      final served = [failing, fresh];
      var loads = 0;
      final plugin = flutterEdgeAi(textToSpeech: () async => served[loads++]);
      final model =
          plugin.resolve(ActionType.model, 'text-to-speech')! as Model;
      final chunks = <ModelResponseChunk>[];
      await expectLater(
        model(_text('Hello'), onChunk: chunks.add),
        throwsA(isA<GenkitException>()),
      );
      expect(chunks, hasLength(1));
      expect(loads, 1);
    });

    test(
      'an image generation that fails after progress does not restart',
      () async {
        final failing = FakeImageGenerator()
          ..failWith = StateError('The image generator is closed.');
        final fresh = FakeImageGenerator();
        final served = [failing, fresh];
        var loads = 0;
        final plugin = flutterEdgeAi(
          imageGenerator: () async => served[loads++],
        );
        final model =
            plugin.resolve(ActionType.model, 'image-generator')! as Model;
        final chunks = <ModelResponseChunk>[];
        await expectLater(
          model(_text('a fox'), onChunk: chunks.add),
          throwsA(isA<GenkitException>()),
        );
        expect(loads, 1);
        expect(fresh.requests, isEmpty);
      },
    );
  });

  group('m1: a chunk the caller cannot take fails the request', () {
    test('TTS: the stream stops and the request fails with the delivery '
        'error', () async {
      final synth = FakeSpeechSynthesizer(streams: true, chunks: 3);
      final model = _model(FakeRuntime(synthesizer: synth), 'text-to-speech');
      final delivery = StateError('consumer gone');
      await expectLater(
        model(_text('Hello'), onChunk: (_) => throw delivery),
        throwsA(same(delivery)),
      );
      await pumpEventQueue();
      expect(synth.activeStreams, 0);
    });

    test('image: the generation is cancelled and the request fails with the '
        'delivery error', () async {
      final generator = FakeImageGenerator(progressSteps: 3);
      final model = _model(
        FakeRuntime(imageGenerator: generator),
        'image-generator',
      );
      final delivery = StateError('consumer gone');
      await expectLater(
        model(_text('a fox'), onChunk: (_) => throw delivery),
        throwsA(same(delivery)),
      );
      expect(generator.cancels, 1);
    });
  });

  group('G11: a cancel during PNG encoding drops the result', () {
    test('the request fails as cancelled', () async {
      final controller = CancellationController();
      // A large image: encoding it takes longer than the timer below.
      final generator = FakeImageGenerator(width: 2048, height: 2048)
        ..onResult = () => Timer(Duration.zero, () => controller.cancel());
      final model = _model(
        FakeRuntime(imageGenerator: generator),
        'image-generator',
      );
      await expectLater(
        model(_text('a fox'), cancel: controller.token),
        throwsA(isA<CancelledException>()),
      );
    });
  });

  group('m14', () {
    test('no active speech-to-text model is UNAVAILABLE', () async {
      final runtime = FakeRuntime()
        ..loadError = gemma.NoActiveModelError(
          'No active STT model set. Use x.',
        );
      await expectLater(
        _model(runtime, 'speech-to-text')(_audio()),
        throwsA(
          isA<GenkitException>().having(
            (e) => e.status,
            'status',
            StatusCode.unavailable,
          ),
        ),
      );
    });

    test('a streamed request on a synthesizer that does not stream gets the '
        'WAV as one chunk', () async {
      final model = _model(
        FakeRuntime(synthesizer: FakeSpeechSynthesizer()),
        'text-to-speech',
      );
      final chunks = <ModelResponseChunk>[];
      final response = await model(_text('Hello'), onChunk: chunks.add);
      expect(chunks, hasLength(1));
      expect(chunks.single.content.single.media!.contentType, 'audio/wav');
      expect(response.message!.content.single.media!.contentType, 'audio/wav');
    });

    test('a request TextToImageRequest refuses is INVALID_ARGUMENT', () async {
      final generator = FakeImageGenerator();
      final model = _model(
        FakeRuntime(imageGenerator: generator),
        'image-generator',
      );
      await expectLater(
        model(
          ModelRequest(
            messages: [
              Message(
                role: Role.user,
                content: [TextPart(text: 'fox')],
              ),
            ],
            config: {'guidanceScale': double.infinity},
          ),
        ),
        throwsA(
          isA<GenkitException>().having(
            (e) => e.status,
            'status',
            StatusCode.invalidArgument,
          ),
        ),
      );
      expect(generator.requests, isEmpty);
    });

    test('no active decision model is UNAVAILABLE', () async {
      final plugin = flutterEdgeAi(
        deciders: {
          'route': () async => throw gemma.NoActiveModelError(
            'No active decision model set. Use x.',
          ),
        },
      );
      final model = plugin.resolve(ActionType.model, 'decider/route')! as Model;
      await expectLater(
        model(_text('x')),
        throwsA(
          isA<GenkitException>().having(
            (e) => e.status,
            'status',
            StatusCode.unavailable,
          ),
        ),
      );
    });
  });

  // n2: a native call that never ends must not hold the role for ever.
  group('n2: the role is released after core\'s close limit', () {
    late Duration saved;
    setUp(() {
      saved = roleHoldLimit;
      roleHoldLimit = const Duration(milliseconds: 50);
    });
    tearDown(() => roleHoldLimit = saved);

    test('a dropped synthesis that never returns', () async {
      final synth = FakeSpeechSynthesizer()
        ..synthesizeGate = Completer<void>(); // never completed
      final model = _model(FakeRuntime(synthesizer: synth), 'text-to-speech');
      final controller = CancellationController();
      final first = model(_text('one'), cancel: controller.token);
      await pumpEventQueue();
      controller.cancel('stop');
      await expectLater(first, throwsA(isA<CancelledException>()));
      // The next request waits for the limit, then runs.
      synth.synthesizeGate = null;
      final second = model(_text('two')).timeout(const Duration(seconds: 2));
      expect((await second).message!.content.single.media, isNotNull);
    });

    test('a TTS stream whose cancel never lands', () async {
      final synth = FakeSpeechSynthesizer(streams: true, chunks: 3)
        ..afterFirstChunk = Completer<void>()
        ..cancelLanding = Completer<void>(); // never completed
      final model = _model(FakeRuntime(synthesizer: synth), 'text-to-speech');
      final controller = CancellationController();
      final call = model(
        _text('Hello'),
        onChunk: (_) {},
        cancel: controller.token,
      );
      await pumpEventQueue();
      controller.cancel('stop');
      await expectLater(
        call.timeout(const Duration(seconds: 2)),
        throwsA(isA<CancelledException>()),
      );
    });
  });
}
