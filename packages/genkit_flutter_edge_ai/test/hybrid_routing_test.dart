// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:genkit_hybrid/genkit_hybrid.dart';

import 'src/fake_runtime.dart';

/// A structured reply that failed on the device must never be retried in
/// the cloud by a status. The control shows the router does move a status
/// the hybrid policy moves on.
void main() {
  const enforcesAll = gemma.StructuredOutputSupport(
    keywords: gemma.ResponseFormat.dialect,
  );

  /// Each failure a structured turn can end in, as the engine produces it.
  final failures = <(String, void Function(FakeInferenceModel))>[
    for (final (tokens, end) in [
      (['{"taskType": '], gemma.TurnEnd.outputLimit),
      (['{"taskType": '], gemma.TurnEnd.contextLimit),
      (['{"taskType": "clustering"}'], gemma.TurnEnd.closed),
      (['{"taskType": '], gemma.TurnEnd.stopped),
      // Not one of the enum's values: the engine did not enforce it.
      (['{"taskType": "bogus"}'], gemma.TurnEnd.endOfSequence),
    ])
      (
        '${end.name}: ${tokens.single}',
        (model) => model
          ..structuredSupport = enforcesAll
          ..newSession = () => FakeStructuredSession(tokens: tokens, end: end),
      ),
    (
      'a structured input too long for the context window',
      (model) => model
        ..structuredSupport = enforcesAll
        ..newSession = () =>
            FakeStructuredSession(end: gemma.TurnEnd.contextLimit)
              ..errorBeforeText = const gemma.ContextLimitException(
                'The input needs 1500 tokens; 900 are left.',
              ),
    ),
    (
      'a prompt-only input too long for the context window',
      (model) => model.chatToReturn = FakeInferenceChat()
        ..generationError = const gemma.ContextLimitException(
          'The input needs 1500 tokens; 900 are left.',
        ),
    ),
    (
      'an engine that claims a keyword outside the dialect',
      (model) => model.structuredSupport = const gemma.StructuredOutputSupport(
        keywords: {'type', 'pattern'},
      ),
    ),
  ];

  late FakeRuntime runtime;
  late int cloudCalls;

  setUp(() {
    runtime = FakeRuntime(
      model: FakeInferenceModel()..chatToReturn = FakeInferenceChat(),
    );
    cloudCalls = 0;
  });

  ModelResponse cloudReply() => ModelResponse(
    finishReason: FinishReason.stop,
    message: Message(
      role: Role.model,
      content: [TextPart(text: '{"taskType": "classification"}')],
    ),
  );

  Future<GenerateResult<FlutterEdgeAiEmbedderOptions>> routed({
    ModelRef? device,
    Map<String, ModelLoader<gemma.Decider>> deciders = const {},
  }) {
    final ai = Genkit(
      isDevEnv: false,
      promptDir: null,
      plugins: [runtime.plugin(deciders: deciders)],
    );
    final router = defineHybridRouter(
      ai,
      name: 'router',
      targets: {
        kOnDevice: HybridTarget.onDevice(device ?? flutterEdgeAi.model()),
        kCloud: HybridTarget.cloud(modelRef('fakecloud/big')),
      },
      cloudPlugins: [_CloudPlugin(() => cloudCalls++, cloudReply)],
      policies: {
        'p': RoutePolicy(
          rules: [
            RouteRule.custom(
              'device first',
              (_) => const RouteDecision.prefer(kOnDevice),
            ),
          ],
          fallback: const [kCloud],
        ),
      },
      defaultPolicy: 'p',
    );
    return router.generate(
      prompt: 'Pick a backend.',
      outputSchema: device == null
          ? FlutterEdgeAiEmbedderOptions.$schema
          : null,
    );
  }

  test('control: an UNAVAILABLE device reaches the cloud', () async {
    // No model installed: a status the hybrid policy moves on.
    runtime.loadError = gemma.NoActiveModelError('No model installed.');

    final result = await routed();
    expect(result.route!.attempts, [kOnDevice, kCloud]);
    expect(cloudCalls, 1);
  });

  test('a model that loads on no backend moves to the cloud', () async {
    // BackendInitException: UNAVAILABLE since 0.13.0 (was INTERNAL).
    runtime.loadError = gemma.BackendInitException(
      attempts: [
        gemma.BackendInitAttemptFailure(
          backend: gemma.PreferredBackend.gpu,
          error: StateError('no GPU'),
          stackTrace: StackTrace.empty,
        ),
      ],
    );
    final result = await routed();
    expect(result.route!.attempts, [kOnDevice, kCloud]);
    expect(cloudCalls, 1);
  });

  // G1: what fails on the device must never carry the prompt to the cloud
  // unless it is a status the router moves on (UNAVAILABLE, UNIMPLEMENTED,
  // RESOURCE_EXHAUSTED, DEADLINE_EXCEEDED): an engine failure (INTERNAL) or a
  // model closed under the turn stays local.
  group('privacy: engine failures stay on the device', () {
    for (final (name, error) in <(String, Object)>[
      ('a model closed mid-turn', StateError('The model was closed.')),
      (
        'an engine failure',
        const gemma.EmbeddingEngineException('engine down', engine: 'fake'),
      ),
      ('a bug', RangeError('index')),
    ]) {
      test('$name in the chat', () async {
        runtime.modelToReturn.chatToReturn = FakeInferenceChat()
          ..generationError = error;
        final result = await routed();
        expect(result.finishReason, FinishReason.failed);
        expect(result.route!.attempts, [kOnDevice]);
        expect(cloudCalls, 0);
      });
    }

    test('an image generator engine failure', () async {
      runtime.imageGenerator = FakeImageGenerator()
        ..failWith = const gemma.ImageGenException('engine down');
      final result = await routed(device: flutterEdgeAi.imageGenerator());
      expect(result.finishReason, FinishReason.failed);
      expect(result.route!.attempts, [kOnDevice]);
      expect(cloudCalls, 0);
    });

    test('a decider engine failure', () async {
      final result = await routed(
        device: flutterEdgeAi.decider('route'),
        deciders: {
          'route': () async =>
              throw const gemma.DeciderEngineException('engine down'),
        },
      );
      expect(result.finishReason, FinishReason.failed);
      expect(result.route!.attempts, [kOnDevice]);
      expect(cloudCalls, 0);
    });
  });

  // m14: no active model of a media role is UNAVAILABLE, which moves on.
  for (final (name, ref, error) in <(String, ModelRef, Object)>[
    (
      'text-to-speech',
      flutterEdgeAi.textToSpeech(),
      gemma.NoActiveModelError('No active TTS model set. Use x.'),
    ),
    (
      'image generator',
      flutterEdgeAi.imageGenerator(),
      gemma.NoActiveModelError('No active image generator set. Use x.'),
    ),
  ]) {
    test('no active $name moves to the cloud', () async {
      runtime.loadError = error;
      final result = await routed(device: ref);
      expect(result.route!.attempts, [kOnDevice, kCloud]);
      expect(cloudCalls, 1);
    });
  }

  for (final (what, arrange) in failures) {
    group(what, () {
      setUp(() => arrange(runtime.modelToReturn));

      test('the router does not move it to the cloud', () async {
        final result = await routed();

        expect(result.finishReason, FinishReason.failed);
        expect(result.route!.attempts, [kOnDevice]);
        expect(cloudCalls, 0);
      });
    });
  }
}

/// Resolves `fakecloud/<any>` to a model that counts its calls.
final class _CloudPlugin extends GenkitPlugin {
  _CloudPlugin(this.onCall, this.reply);

  final void Function() onCall;
  final ModelResponse Function() reply;

  @override
  String get name => 'fakecloud';

  @override
  Future<List<Action>> init() async => const [];

  @override
  Action? resolve(ActionType actionType, String name) {
    if (actionType != ActionType.model) return null;
    return Model(
      name: 'fakecloud/$name',
      fn: (request, context) async {
        onCall();
        return reply();
      },
    );
  }
}
