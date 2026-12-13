import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

import 'src/fake_runtime.dart';

/// Structured output on a model with no native constrained decoding: Genkit
/// asks for constrained output whenever an output schema is given, and the
/// plugin answers by writing the schema into the prompt, as genkit's
/// `simulateConstrainedGeneration()` middleware does. With the middleware the
/// schema is written once, by the middleware.
void main() {
  late FakeInferenceChat fakeChat;
  late FakeInferenceModel fakeModel;
  late Genkit ai;

  setUp(() {
    fakeChat = FakeInferenceChat()
      ..blockingResponse = const gemma.TextResponse(
        '{"taskType": "clustering"}',
      );
    // Room for the schema: the fake counts a character as a token, and a
    // chat over its window trims and opens another session.
    fakeModel = FakeInferenceModel(maxTokensValue: 8192)
      ..chatToReturn = fakeChat;
    ai = Genkit(plugins: [FakeRuntime(model: fakeModel).plugin()]);
  });

  String prompt() => fakeChat.receivedMessages.map((m) => m.text).join('\n');

  test('simulateConstrainedGeneration puts the schema in the prompt', () async {
    final response = await ai.generate(
      model: flutterEdgeAi.model(),
      prompt: 'Pick a backend.',
      outputSchema: FlutterEdgeAiEmbedderOptions.$schema,
      use: [simulateConstrainedGeneration()],
    );

    expect(prompt(), contains('conform to the following schema'));
    expect(prompt(), contains('taskType'));
    expect(response.output?.taskType, 'clustering');
  });

  test('without it the plugin writes the schema into the prompt', () async {
    final response = await ai.generate(
      model: flutterEdgeAi.model(),
      prompt: 'Pick a backend.',
      outputSchema: FlutterEdgeAiEmbedderOptions.$schema,
    );

    // A failed generation leaves the prompt empty.
    expect(response.finishReason, FinishReason.stop);
    expect(prompt(), contains('Pick a backend.'));
    expect(prompt(), contains('conform to the following schema'));
    expect(response.output?.taskType, 'clustering');
  });

  test('with the middleware the schema is written once', () async {
    await ai.generate(
      model: flutterEdgeAi.model(),
      prompt: 'Pick a backend.',
      outputSchema: FlutterEdgeAiEmbedderOptions.$schema,
      use: [simulateConstrainedGeneration()],
    );

    expect(
      'conform to the following schema'.allMatches(prompt()),
      hasLength(1),
    );
  });

  test('constrained: false leaves the prompt alone', () async {
    final response = await ai.generate(
      model: flutterEdgeAi.model(),
      prompt: 'Pick a backend.',
      outputSchema: FlutterEdgeAiEmbedderOptions.$schema,
      outputConstrained: false,
    );

    expect(response.finishReason, FinishReason.stop);
    expect(prompt(), isNot(contains('conform to the following schema')));
  });

  test('an abandoned stream finishes naturally and closes its chat', () async {
    fakeChat
      ..generationGate = Completer<void>()
      ..streamingResponses = const [
        gemma.TextResponse('first'),
        gemma.TextResponse('second'),
      ];

    final stream = ai.generateStream(
      model: flutterEdgeAi.model(),
      prompt: 'Keep going.',
      config: FlutterEdgeAiModelOptions(maxOutputTokens: 2),
    );
    await stream.take(1).drain<void>();

    expect(fakeModel.lastMaxOutputTokens, 2);
    expect(fakeChat.stopGenerationCallCount, 0);
    expect(fakeChat.closeCallCount, 0);

    fakeChat.generationGate!.complete();
    await stream.onResult;

    expect(fakeChat.stopGenerationCallCount, 0);
    expect(fakeChat.closeCallCount, 1);
  });

  test(
    'an explicit cancel stops generation and closes its chat once',
    () async {
      fakeChat
        ..generationGate = Completer<void>()
        ..streamingResponses = const [
          gemma.TextResponse('first'),
          gemma.TextResponse('second'),
        ];
      final cancel = CancellationController();

      final stream = ai.generateStream(
        model: flutterEdgeAi.model(),
        prompt: 'Keep going.',
        cancel: cancel.token,
      );
      await stream.first;
      cancel.cancel();
      final result = await stream.onResult;

      expect(result.finishReason, FinishReason.aborted);
      expect(fakeChat.stopGenerationCallCount, 1);
      expect(fakeChat.closeCallCount, 1);
    },
  );

  test('a model that enforces the schema gets a schemantic type\'s '
      'schema as the chat\'s responseFormat', () async {
    fakeModel
      ..structuredSupport = const gemma.StructuredOutputSupport(
        keywords: gemma.ResponseFormat.dialect,
      )
      ..newSession = () =>
          FakeStructuredSession(tokens: ['{"taskType": "none"}']);

    final response = await ai.generate(
      model: flutterEdgeAi.model(),
      prompt: 'Pick a backend.',
      outputSchema: FlutterEdgeAiEmbedderOptions.$schema,
    );

    expect(response.finishReason, FinishReason.stop);
    expect(response.output?.taskType, 'none');
    expect(fakeModel.promptOpenChatCallCount, 0);
    final schema = fakeModel.sessionRequests.single.responseFormat?.schema;
    expect((schema?['properties'] as Map?)?.keys, containsAll(['taskType']));
  });
}
