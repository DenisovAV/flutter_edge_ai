// Providers the decision and image generation installs require before any
// byte (a registered provider must claim the model). No model is ever
// loaded: their createModel throws.

// The decision and image generation APIs are experimental in 2.9.0.
// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/engine.dart';

final class FakeDecisionProvider extends DecisionModelProvider {
  @override
  String get name => 'HarnessDecision';

  @override
  bool canHandle(DecisionModelSpec spec) => true;

  @override
  DecisionModelDescription describe(DecisionModelSpec spec) =>
      DecisionModelDescription(
        questionTypes: {DeciderQuestionType.choice},
        maxInputTokens: 256,
        backends: {PreferredBackend.cpu},
      );

  @override
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnsupportedError('the harness loads no model');
}

final class FakeImageGeneratorProvider extends ImageGeneratorProvider {
  @override
  String get name => 'HarnessImageGenerator';

  @override
  bool canHandle(ImageGenModelSpec spec) => true;

  @override
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnsupportedError('the harness loads no model');
}
