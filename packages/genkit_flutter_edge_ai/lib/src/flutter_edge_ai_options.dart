import 'package:schemantic/schemantic.dart';

part 'flutter_edge_ai_options.g.dart';

/// The per-request options of `flutterEdgeAi.model()`: what `openChat` takes
/// for one turn.
///
/// How the model is loaded (context window, backends, image and audio
/// encoders, speculative decoding) is not here: it is the app's loader,
/// `flutterEdgeAi(model: () => FlutterEdgeAi.getActiveModel(...))`, so no
/// request rebuilds the model. The tool choice is Genkit's own `toolChoice`,
/// the system instruction Genkit's `system:` or a system message.
@Schema(description: 'Per-request options of the flutter_edge_ai model')
abstract class $FlutterEdgeAiModelOptions {
  /// Cap on the tokens generated for one reply, passed to
  /// `openChat(maxOutputTokens:)`; at most the loaded model's context window.
  /// `.litertlm` models honour it; MediaPipe ignores it.
  @IntegerField(minimum: 1)
  int? get maxOutputTokens;

  /// Sampling temperature. Higher values increase randomness. Unset, the
  /// model's own sampler or its family's default applies.
  @DoubleField(minimum: 0)
  double? get temperature;

  /// Top-K sampling parameter; 1 is greedy decoding. Unset, the model's own
  /// sampler or its family's default applies.
  @IntegerField(minimum: 1)
  int? get topK;

  /// Top-P (nucleus) sampling parameter. Unset, the model's own sampler or
  /// its family's default applies.
  @DoubleField(exclusiveMinimum: 0, maximum: 1)
  double? get topP;

  /// Random seed for sampling. Unset, 1; ONNX leaves it to the model config.
  int? get randomSeed;

  /// Whether to show the model's reasoning (Gemma 4, Qwen3, DeepSeek, any
  /// bundle with a thought channel). Off, it is requested off where the model
  /// can switch it off, and hidden either way.
  bool? get enableThinking;

  /// Maximum buffer size (in tokens) for accumulating streamed function-call
  /// arguments before parsing. When null, flutter_edge_ai uses its default.
  @IntegerField(minimum: 1)
  int? get maxFunctionBufferLength;

  /// Cap on the tokens the model may spend thinking in one reply, passed to
  /// `openChat(thinkingTokenBudget:)`; needs `enableThinking: true`. Unset,
  /// the engine's default. Works on `.litertlm` (native and web) and llama;
  /// a model or engine without it is UNIMPLEMENTED.
  @IntegerField(minimum: 1)
  int? get thinkingTokenBudget;

  /// Penalty on tokens already in the context, passed to
  /// `openChat(repetitionPenalty:)`: finite and above 0, 1.0 is none. Unset,
  /// the engine's default. Works on native `.litertlm` (1.0 or more), native
  /// ONNX and llama; a model or engine without it is UNIMPLEMENTED.
  @DoubleField(exclusiveMinimum: 0)
  double? get repetitionPenalty;

  /// Vision tokens per image, passed to `openChat(visualTokenBudget:)` only
  /// when the request carries an image; the model decides which values it
  /// takes (Gemma 4 E2B: 70, 140, 280). Works on native `.litertlm` Gemma 4;
  /// a model or engine without budgets is UNIMPLEMENTED.
  @IntegerField(minimum: 1)
  int? get visualTokenBudget;
}

/// The per-request options of `flutterEdgeAi.embedder()`.
///
/// The backend and the image and audio encoders are the app's loader:
/// `flutterEdgeAi(embedder: () => FlutterEdgeAi.getActiveEmbedder(...))`.
@Schema(description: 'Per-request options of the flutter_edge_ai embedder')
abstract class $FlutterEdgeAiEmbedderOptions {
  /// What the documents are embedded for, one of flutter_edge_ai's
  /// `TaskType` names. Defaults to `retrievalQuery`; index documents with
  /// `retrievalDocument`: EmbeddingGemma prefixes the two differently.
  @StringField(
    enumValues: [
      'retrievalQuery',
      'retrievalDocument',
      'none',
      'questionAnswering',
      'factChecking',
      'codeRetrieval',
      'classification',
      'clustering',
      'sentenceSimilarity',
    ],
  )
  String? get taskType;

  /// Vision tokens per image for this request, set on the documents that
  /// carry an image (`EmbeddingInput(visionTokensPerImage:)`); unset, the
  /// embedder's. An embedder without per-request budgets is UNIMPLEMENTED;
  /// EmbeddingGemma 2 takes values up to the budget it was loaded with.
  /// Vectors made under different budgets differ: store and compare only
  /// vectors of one budget.
  @IntegerField(minimum: 1)
  int? get visionTokensPerImage;
}

/// The per-request options of `flutterEdgeAi.imageGenerator()`.
/// Experimental, as core's image generation is: it may change in a minor
/// release. Unset values are the loaded generator's defaults, then the
/// engine's own.
@Schema(
  description: 'Per-request options of the flutter_edge_ai image generator',
)
abstract class $FlutterEdgeAiImageOptions {
  /// What the image should not show.
  String? get negativePrompt;

  /// Width in pixels.
  @IntegerField(minimum: 1)
  int? get width;

  /// Height in pixels.
  @IntegerField(minimum: 1)
  int? get height;

  /// Denoising steps.
  @IntegerField(minimum: 1)
  int? get steps;

  /// Classifier-free guidance scale.
  @DoubleField(minimum: 0)
  double? get guidanceScale;

  /// The first image's seed; image i uses `seed + i`. Unset, the engine
  /// chooses, and the reply's `custom.seeds` says which.
  int? get seed;

  /// How many images; one when unset.
  @IntegerField(minimum: 1)
  int? get count;
}

/// The per-request options of `flutterEdgeAi.speechToText()`.
@Schema(
  description:
      'Per-request options of the flutter_edge_ai speech-to-text model',
)
abstract class $FlutterEdgeAiSttOptions {
  /// The spoken language (e.g. `en`), passed to `transcribe(language:)`.
  /// Unset, the model's own setting applies.
  String? get language;
}

/// The per-request options of `flutterEdgeAi.decider(name)`. Experimental,
/// as core's Decider is: it may change in a minor release.
@Schema(description: 'Per-request options of a flutter_edge_ai decider')
abstract class $FlutterEdgeAiDecideOptions {
  /// The option ids to choose among; every option when unset.
  List<String>? get among;

  /// `choose(topK:)`: how many ranked options the decider computes; core's
  /// default (5) when unset. The Jev JSON reply carries the choice (and,
  /// when calibrated, every candidate's probability), not the ranking.
  @IntegerField(minimum: 1)
  int? get topK;
}
