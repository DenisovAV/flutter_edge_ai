import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:genkit_flutter_edge_ai/src/flutter_edge_ai_embedder.dart';
import 'package:genkit_flutter_edge_ai/src/flutter_edge_ai_model.dart';

import 'src/fake_runtime.dart';

/// The request options of core 2.9.4's sessions reach `openChat` as they
/// are, and the embedder's image budget reaches the inputs with images.
void main() {
  late FakeRuntime runtime;
  late FakeInferenceModel fakeModel;

  setUp(() {
    fakeModel = FakeInferenceModel()..chatToReturn = FakeInferenceChat();
    runtime = FakeRuntime(model: fakeModel);
  });

  Model buildModel() => createFlutterEdgeAiModel(
    name: 'flutter-edge-ai/model',
    loader: runtime.getActiveModel,
  );

  final image = MediaPart(
    media: Media(
      url: 'data:image/png;base64,iVBORw0KGgo=',
      contentType: 'image/png',
    ),
  );

  ModelRequest request(
    FlutterEdgeAiModelOptions config, {
    bool withImage = false,
  }) => ModelRequest(
    messages: [
      Message(
        role: Role.user,
        content: [
          TextPart(text: 'Hello'),
          if (withImage) image,
        ],
      ),
    ],
    config: config.toJson(),
  );

  Matcher status(StatusCode code) =>
      throwsA(isA<GenkitException>().having((e) => e.status, 'status', code));

  group('model options', () {
    test(
      'thinkingTokenBudget and repetitionPenalty reach the session',
      () async {
        await buildModel()(
          request(
            FlutterEdgeAiModelOptions(
              enableThinking: true,
              thinkingTokenBudget: 256,
              repetitionPenalty: 1.1,
            ),
          ),
        );
        final session = fakeModel.lastSessionRequest!;
        expect(session.thinkingTokenBudget, 256);
        expect(session.repetitionPenalty, 1.1);
      },
    );

    test('thinkingTokenBudget without enableThinking is INVALID_ARGUMENT '
        'before the model loads', () async {
      await expectLater(
        buildModel()(
          request(FlutterEdgeAiModelOptions(thinkingTokenBudget: 256)),
        ),
        status(StatusCode.invalidArgument),
      );
      expect(runtime.getActiveModelCallCount, 0);
    });

    test('visualTokenBudget reaches the session when the request has an '
        'image', () async {
      await buildModel()(
        request(
          FlutterEdgeAiModelOptions(visualTokenBudget: 70),
          withImage: true,
        ),
      );
      expect(fakeModel.lastSessionRequest!.visualTokenBudget, 70);
    });

    test(
      'visualTokenBudget is not sent for a request without images',
      () async {
        await buildModel()(
          request(FlutterEdgeAiModelOptions(visualTokenBudget: 70)),
        );
        expect(fakeModel.lastSessionRequest!.visualTokenBudget, isNull);
      },
    );

    test('a structured request passes repetitionPenalty and '
        'visualTokenBudget too', () async {
      fakeModel
        ..structuredSupport = const gemma.StructuredOutputSupport(
          keywords: gemma.ResponseFormat.dialect,
        )
        ..newSession = () => FakeStructuredSession(tokens: ['{}']);
      final base = request(
        FlutterEdgeAiModelOptions(
          repetitionPenalty: 1.2,
          visualTokenBudget: 140,
        ),
        withImage: true,
      );
      await buildModel()(
        ModelRequest(
          messages: base.messages,
          config: base.config,
          output: OutputConfig(
            format: 'json',
            schema: {'type': 'object'},
            constrained: true,
          ),
        ),
      );
      final session = fakeModel.sessionRequests.single;
      expect(session.responseFormat, isNotNull);
      expect(session.repetitionPenalty, 1.2);
      expect(session.visualTokenBudget, 140);
    });

    for (final (name, options, refuse)
        in <(String, FlutterEdgeAiModelOptions, void Function())>[
          (
            'thinkingTokenBudget',
            FlutterEdgeAiModelOptions(
              enableThinking: true,
              thinkingTokenBudget: 64,
            ),
            () => fakeModel.takesThinkingTokenBudget = false,
          ),
          (
            'repetitionPenalty',
            FlutterEdgeAiModelOptions(repetitionPenalty: 1.1),
            () => fakeModel.takesRepetitionPenalty = false,
          ),
        ]) {
      test('$name on an engine without it is UNIMPLEMENTED', () async {
        refuse();
        await expectLater(
          buildModel()(request(options)),
          status(StatusCode.unimplemented),
        );
      });
    }

    test(
      'visualTokenBudget on an engine without budgets is UNIMPLEMENTED',
      () async {
        fakeModel.takesVisualTokenBudget = false;
        await expectLater(
          buildModel()(
            request(
              FlutterEdgeAiModelOptions(visualTokenBudget: 70),
              withImage: true,
            ),
          ),
          status(StatusCode.unimplemented),
        );
      },
    );

    for (final penalty in [double.infinity, double.nan]) {
      test('a repetitionPenalty of $penalty is INVALID_ARGUMENT before the '
          'model loads', () async {
        await expectLater(
          buildModel()(
            ModelRequest(
              messages: request(FlutterEdgeAiModelOptions()).messages,
              config: {'repetitionPenalty': penalty},
            ),
          ),
          status(StatusCode.invalidArgument),
        );
        expect(runtime.getActiveModelCallCount, 0);
      });
    }

    test(
      'visualTokenBudget does not hide that the model takes no images',
      () async {
        fakeModel
          ..loadedWithImage = false
          ..takesVisualTokenBudget = false;
        await expectLater(
          buildModel()(
            request(
              FlutterEdgeAiModelOptions(visualTokenBudget: 70),
              withImage: true,
            ),
          ),
          status(StatusCode.failedPrecondition),
        );
      },
    );
  });

  group('embedder visionTokensPerImage', () {
    test('is set on the documents with an image only', () async {
      final embedder = FakeEmbeddingModel()
        ..embeddingsToReturn = [
          [0.1],
          [0.2],
          [0.3],
        ];
      final action = createFlutterEdgeAiEmbedder(
        name: 'flutter-edge-ai/embedder',
        loader: () async => embedder,
      );
      await action(
        EmbedRequest(
          input: [
            DocumentData(
              content: [
                TextPart(text: 'a cat'),
                MediaPart(
                  media: Media(
                    url: 'data:image/png;base64,${base64Encode([1, 2])}',
                    contentType: 'image/png',
                  ),
                ),
              ],
            ),
            DocumentData(content: [TextPart(text: 'a dog')]),
            DocumentData(
              content: [
                MediaPart(
                  media: Media(
                    url: 'data:audio/wav;base64,${base64Encode([3, 4])}',
                    contentType: 'audio/wav',
                  ),
                ),
              ],
            ),
          ],
          options: FlutterEdgeAiEmbedderOptions(visionTokensPerImage: 70)
              .toJson(),
        ),
      );
      expect(embedder.lastInputs.map((i) => i.visionTokensPerImage), [
        70,
        null,
        null,
      ]);
    });
  });
}
