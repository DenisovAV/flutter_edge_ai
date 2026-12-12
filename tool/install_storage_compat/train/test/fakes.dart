// Providers the decision, image generation and tokenizer-less embedding
// installs require before any byte (a registered provider must claim the
// model). No model is ever loaded: their createModel and describe throw.

// The decision and image generation APIs are experimental in 2.9.0.
// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/engine.dart';

import '../../shared/models.dart';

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

/// Claims every embedder; [New.embeddingNoTokenizerFile] needs no tokenizer
/// file, every other non-container file does.
final class FakeEmbeddingBackend extends EmbeddingBackendProvider {
  @override
  String get name => 'HarnessEmbedding';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  bool needsTokenizerFile(EmbeddingModelSpec spec) =>
      spec.files.first.filename != New.embeddingNoTokenizerFile &&
      super.needsTokenizerFile(spec);

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) => throw UnsupportedError('the harness loads no model');
}
