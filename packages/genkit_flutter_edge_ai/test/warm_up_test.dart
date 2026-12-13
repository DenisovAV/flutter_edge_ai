// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart' hide Message, ModelResponse;
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

import 'src/fake_runtime.dart';

void main() {
  group('plugin.warmUp', () {
    test('loads the model through its loader', () async {
      final runtime = FakeRuntime();
      await runtime.plugin().warmUp(flutterEdgeAi.model());
      expect(runtime.getActiveModelCallCount, 1);
    });

    test('a warmed model is what the first request runs', () async {
      final runtime = FakeRuntime();
      final plugin = runtime.plugin();
      await plugin.warmUp(flutterEdgeAi.model());
      final ai = Genkit(isDevEnv: false, promptDir: null, plugins: [plugin]);
      addTearDown(ai.shutdown);
      final result = await ai.generate(
        model: flutterEdgeAi.model(),
        prompt: 'hi',
      );
      expect(result.finishReason, FinishReason.stop);
      expect(runtime.modelToReturn.promptOpenChatCallCount, 1);
    });

    test('loads the image generator and warms it up', () async {
      final generator = FakeImageGenerator();
      final runtime = FakeRuntime(imageGenerator: generator);
      await runtime.plugin().warmUp(flutterEdgeAi.imageGenerator());
      expect(generator.warmUps, 1);
    });

    test('loads the speech models', () async {
      final runtime = FakeRuntime();
      final plugin = runtime.plugin();
      await plugin.warmUp(flutterEdgeAi.speechToText());
      await plugin.warmUp(flutterEdgeAi.textToSpeech());
      expect(runtime.loadCallCount, 2);
    });

    test('loads a decider once and keeps it', () async {
      var loads = 0;
      final plugin = FakeRuntime().plugin(
        deciders: {
          'route': () async {
            loads++;
            throw StateError('no decider');
          },
        },
      );
      await expectLater(
        plugin.warmUp(flutterEdgeAi.decider('route')),
        throwsA(isA<GenkitException>()),
      );
      expect(loads, 1);
    });

    test('a warmed decider is the one the first request uses', () async {
      var loads = 0;
      final decider = _Decider();
      final plugin = FakeRuntime().plugin(
        deciders: {
          'route': () async {
            loads++;
            return decider;
          },
        },
      );
      await plugin.warmUp(flutterEdgeAi.decider('route'));
      final ai = Genkit(isDevEnv: false, promptDir: null, plugins: [plugin]);
      addTearDown(ai.shutdown);
      final result = await ai.generate(
        model: flutterEdgeAi.decider('route'),
        prompt: 'x',
      );
      expect(result.finishReason, FinishReason.stop);
      expect(loads, 1);
      expect(decider.calls, 1);
    });

    test('a ref of no role is INVALID_ARGUMENT', () {
      expect(
        FakeRuntime().plugin().warmUp(modelRef('googleai/gemini-2.5-flash')),
        throwsA(
          isA<GenkitException>().having(
            (e) => e.status,
            'status',
            StatusCode.invalidArgument,
          ),
        ),
      );
    });

    test('no active model fails the warm-up as UNAVAILABLE', () {
      final runtime = FakeRuntime()
        ..loadError = gemma.NoActiveModelError('No active inference model.');
      expect(
        runtime.plugin().warmUp(flutterEdgeAi.model()),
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
}

final class _Decider extends gemma.Decider {
  int calls = 0;

  @override
  gemma.DeciderCapabilities get capabilities => const gemma.DeciderCapabilities(
    modalities: {gemma.EmbeddingModality.text},
    calibratedProbabilities: false,
    supportsContext: false,
    supportsAmong: false,
    storable: false,
  );

  @override
  List<gemma.DeciderOption> get options => [
    gemma.DeciderOption('a', description: 'a'),
  ];

  @override
  bool get isClosed => false;

  @override
  Future<gemma.DeciderAnswer> decide(gemma.DeciderRequest request) async {
    calls++;
    return gemma.DeciderAnswer(
      choice: 'a',
      ranked: const [gemma.RankedOption(id: 'a', score: 1)],
      scoreKind: gemma.ScoreKind.cosine,
      margin: 1,
      provenance: const gemma.DeciderProvenance(
        method: gemma.DeciderMethod.centroid,
        calibration: 'crossFit',
        encodeTime: Duration.zero,
        scoreTime: Duration.zero,
      ),
    );
  }

  @override
  Future<void> close() async {}
}
