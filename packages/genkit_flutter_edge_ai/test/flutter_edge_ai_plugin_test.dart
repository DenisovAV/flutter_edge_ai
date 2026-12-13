import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart' show Genkit;
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

import 'src/fake_runtime.dart';

void main() {
  const roles = [
    'flutter-edge-ai/model',
    'flutter-edge-ai/image-generator',
    'flutter-edge-ai/speech-to-text',
    'flutter-edge-ai/text-to-speech',
  ];

  group('GenkitFlutterEdgeAiPlugin', () {
    test('is named flutter-edge-ai', () {
      expect(flutterEdgeAi().name, 'flutter-edge-ai');
    });

    test('list() names one action per role, plus each decider', () async {
      final plugin = FakeRuntime().plugin(
        deciders: {'route': () async => throw StateError('unused')},
      );
      final metadata = await plugin.list();
      expect(
        [
          for (final m in metadata)
            if (m.actionType == ActionType.model) m.name,
        ],
        [...roles, 'flutter-edge-ai/decider/route'],
      );
      expect(
        [
          for (final m in metadata)
            if (m.actionType == ActionType.embedder) m.name,
        ],
        ['flutter-edge-ai/embedder'],
      );
    });

    test(
      'list() and the resolved actions advertise the same supports',
      () async {
        final plugin = FakeRuntime().plugin(
          deciders: {'route': () async => throw StateError('unused')},
        );
        for (final m in await plugin.list()) {
          if (m.actionType != ActionType.model) continue;
          final listed = (m.metadata['model'] as Map)['supports'];
          final action = plugin.resolve(
            ActionType.model,
            m.name.substring('flutter-edge-ai/'.length),
          )!;
          expect(
            (action.metadata['model'] as Map)['supports'],
            listed,
            reason: m.name,
          );
        }
      },
    );

    test('image generation and deciders are marked experimental', () async {
      final plugin = FakeRuntime().plugin(
        deciders: {'route': () async => throw StateError('unused')},
      );
      final stages = {
        for (final m in await plugin.list())
          m.name: (m.metadata['model'] as Map)['stage'],
      };
      expect(stages['flutter-edge-ai/image-generator'], 'experimental');
      expect(stages['flutter-edge-ai/decider/route'], 'experimental');
      expect(stages['flutter-edge-ai/model'], isNull);
    });

    test('resolve() answers the role names only', () {
      final plugin = FakeRuntime().plugin();
      for (final role in roles) {
        expect(
          plugin.resolve(
            ActionType.model,
            role.substring('flutter-edge-ai/'.length),
          ),
          isA<Model>(),
          reason: role,
        );
      }
      expect(plugin.resolve(ActionType.embedder, 'embedder'), isA<Embedder>());
      // 0.12's labels are no actions any more: NOT_FOUND, not another model.
      expect(plugin.resolve(ActionType.model, 'gemma-4-e2b'), isNull);
      expect(plugin.resolve(ActionType.embedder, 'embedding-gemma'), isNull);
      expect(plugin.resolve(ActionType.model, 'embedder'), isNull);
      expect(plugin.resolve(ActionType.model, 'decider/unknown'), isNull);
      expect(plugin.resolve(ActionType.flow, 'model'), isNull);
    });

    test('resolve() caches each action', () {
      final plugin = FakeRuntime().plugin();
      expect(
        plugin.resolve(ActionType.model, 'model'),
        same(plugin.resolve(ActionType.model, 'model')),
      );
    });

    test('a decider name with a slash or empty is refused', () {
      expect(
        () => flutterEdgeAi(deciders: {'a/b': () async => throw 0}),
        throwsArgumentError,
      );
      expect(
        () => flutterEdgeAi(deciders: {'': () async => throw 0}),
        throwsArgumentError,
      );
    });

    test('an unknown 0.12 name through Genkit is NOT_FOUND', () async {
      final ai = Genkit(plugins: [FakeRuntime().plugin()], isDevEnv: false);
      // Genkit 1.0 reports a model error in the result, not by throwing.
      final result = await ai.generate(
        model: modelRef('flutter-edge-ai/gemma-4-e2b'),
        prompt: 'hi',
      );
      expect(result.finishReason, FinishReason.failed);
      expect(result.finishMessage, contains('not found'));
    });
  });

  group('FlutterEdgeAiPluginHandle refs', () {
    test('name the role actions', () {
      expect(flutterEdgeAi.model().name, 'flutter-edge-ai/model');
      expect(flutterEdgeAi.embedder().name, 'flutter-edge-ai/embedder');
      expect(
        flutterEdgeAi.imageGenerator().name,
        'flutter-edge-ai/image-generator',
      );
      expect(
        flutterEdgeAi.speechToText().name,
        'flutter-edge-ai/speech-to-text',
      );
      expect(
        flutterEdgeAi.textToSpeech().name,
        'flutter-edge-ai/text-to-speech',
      );
      expect(
        flutterEdgeAi.decider('route').name,
        'flutter-edge-ai/decider/route',
      );
    });

    test('carry a default config', () {
      final ref = flutterEdgeAi.model(
        config: FlutterEdgeAiModelOptions(temperature: 0.2),
      );
      expect(ref.config!.temperature, 0.2);
    });
  });

  group('FlutterEdgeAiModelOptions', () {
    test('round-trips its per-request fields', () {
      final json = {
        'maxOutputTokens': 64,
        'temperature': 0.7,
        'topK': 40,
        'topP': 0.9,
        'randomSeed': 7,
        'enableThinking': true,
        'maxFunctionBufferLength': 2048,
      };
      expect(FlutterEdgeAiModelOptions.fromJson(json).toJson(), json);
    });

    test('lists no load-time field', () {
      final properties =
          FlutterEdgeAiModelOptions.$schema.jsonSchema()['properties'] as Map;
      for (final moved in [
        'maxTokens',
        'supportImage',
        'supportAudio',
        'preferredBackend',
        'toolChoice',
        'systemInstruction',
      ]) {
        expect(properties.containsKey(moved), isFalse, reason: moved);
      }
    });
  });
}
