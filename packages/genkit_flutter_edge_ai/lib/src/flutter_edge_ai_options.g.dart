// GENERATED CODE - DO NOT MODIFY BY HAND

// ignore_for_file: prefer_const_constructors

part of 'flutter_edge_ai_options.dart';

// **************************************************************************
// SchemaGenerator
// **************************************************************************

/// The per-request options of `flutterEdgeAi.model()`: what `openChat` takes
/// for one turn.
///
/// How the model is loaded (context window, backends, image and audio
/// encoders, speculative decoding) is not here: it is the app's loader,
/// `flutterEdgeAi(model: () => FlutterEdgeAi.getActiveModel(...))`, so no
/// request rebuilds the model. The tool choice is Genkit's own `toolChoice`,
/// the system instruction Genkit's `system:` or a system message.
base class FlutterEdgeAiModelOptions {
  /// Creates a [FlutterEdgeAiModelOptions] from a JSON map.
  factory FlutterEdgeAiModelOptions.fromJson(Map<String, dynamic> json) =>
      $schema.parse(json);

  FlutterEdgeAiModelOptions._(this._json);

  FlutterEdgeAiModelOptions({
    int? maxOutputTokens,
    double? temperature,
    int? topK,
    double? topP,
    int? randomSeed,
    bool? enableThinking,
    int? maxFunctionBufferLength,
    int? thinkingTokenBudget,
    double? repetitionPenalty,
    int? visualTokenBudget,
  }) {
    _json = {
      'maxOutputTokens': ?maxOutputTokens,
      'temperature': ?temperature,
      'topK': ?topK,
      'topP': ?topP,
      'randomSeed': ?randomSeed,
      'enableThinking': ?enableThinking,
      'maxFunctionBufferLength': ?maxFunctionBufferLength,
      'thinkingTokenBudget': ?thinkingTokenBudget,
      'repetitionPenalty': ?repetitionPenalty,
      'visualTokenBudget': ?visualTokenBudget,
    };
  }

  late final Map<String, dynamic> _json;

  /// The JSON schema and type descriptor for [FlutterEdgeAiModelOptions].
  static const SchemanticType<FlutterEdgeAiModelOptions> $schema =
      _FlutterEdgeAiModelOptionsTypeFactory();

  /// Cap on the tokens generated for one reply, passed to
  /// `openChat(maxOutputTokens:)`; at most the loaded model's context window.
  /// `.litertlm` models honour it; MediaPipe ignores it.
  int? get maxOutputTokens {
    return (_json['maxOutputTokens'] as num?)?.toInt();
  }

  /// Cap on the tokens generated for one reply, passed to
  /// `openChat(maxOutputTokens:)`; at most the loaded model's context window.
  /// `.litertlm` models honour it; MediaPipe ignores it.
  set maxOutputTokens(int? value) {
    if (value == null) {
      _json.remove('maxOutputTokens');
    } else {
      _json['maxOutputTokens'] = value;
    }
  }

  /// Sampling temperature. Higher values increase randomness. Unset, the
  /// model's own sampler or its family's default applies.
  double? get temperature {
    return (_json['temperature'] as num?)?.toDouble();
  }

  /// Sampling temperature. Higher values increase randomness. Unset, the
  /// model's own sampler or its family's default applies.
  set temperature(double? value) {
    if (value == null) {
      _json.remove('temperature');
    } else {
      _json['temperature'] = value;
    }
  }

  /// Top-K sampling parameter; 1 is greedy decoding. Unset, the model's own
  /// sampler or its family's default applies.
  int? get topK {
    return (_json['topK'] as num?)?.toInt();
  }

  /// Top-K sampling parameter; 1 is greedy decoding. Unset, the model's own
  /// sampler or its family's default applies.
  set topK(int? value) {
    if (value == null) {
      _json.remove('topK');
    } else {
      _json['topK'] = value;
    }
  }

  /// Top-P (nucleus) sampling parameter. Unset, the model's own sampler or
  /// its family's default applies.
  double? get topP {
    return (_json['topP'] as num?)?.toDouble();
  }

  /// Top-P (nucleus) sampling parameter. Unset, the model's own sampler or
  /// its family's default applies.
  set topP(double? value) {
    if (value == null) {
      _json.remove('topP');
    } else {
      _json['topP'] = value;
    }
  }

  /// Random seed for sampling. Unset, 1; ONNX leaves it to the model config.
  int? get randomSeed {
    return (_json['randomSeed'] as num?)?.toInt();
  }

  /// Random seed for sampling. Unset, 1; ONNX leaves it to the model config.
  set randomSeed(int? value) {
    if (value == null) {
      _json.remove('randomSeed');
    } else {
      _json['randomSeed'] = value;
    }
  }

  /// Whether to show the model's reasoning (Gemma 4, Qwen3, DeepSeek, any
  /// bundle with a thought channel). Off, it is requested off where the model
  /// can switch it off, and hidden either way.
  bool? get enableThinking {
    return _json['enableThinking'] as bool?;
  }

  /// Whether to show the model's reasoning (Gemma 4, Qwen3, DeepSeek, any
  /// bundle with a thought channel). Off, it is requested off where the model
  /// can switch it off, and hidden either way.
  set enableThinking(bool? value) {
    if (value == null) {
      _json.remove('enableThinking');
    } else {
      _json['enableThinking'] = value;
    }
  }

  /// Maximum buffer size (in tokens) for accumulating streamed function-call
  /// arguments before parsing. When null, flutter_edge_ai uses its default.
  int? get maxFunctionBufferLength {
    return (_json['maxFunctionBufferLength'] as num?)?.toInt();
  }

  /// Maximum buffer size (in tokens) for accumulating streamed function-call
  /// arguments before parsing. When null, flutter_edge_ai uses its default.
  set maxFunctionBufferLength(int? value) {
    if (value == null) {
      _json.remove('maxFunctionBufferLength');
    } else {
      _json['maxFunctionBufferLength'] = value;
    }
  }

  /// Cap on the tokens the model may spend thinking in one reply, passed to
  /// `openChat(thinkingTokenBudget:)`; needs `enableThinking: true`. Unset,
  /// the engine's default. Works on `.litertlm` (native and web) and llama;
  /// a model or engine without it is UNIMPLEMENTED.
  int? get thinkingTokenBudget {
    return (_json['thinkingTokenBudget'] as num?)?.toInt();
  }

  /// Cap on the tokens the model may spend thinking in one reply, passed to
  /// `openChat(thinkingTokenBudget:)`; needs `enableThinking: true`. Unset,
  /// the engine's default. Works on `.litertlm` (native and web) and llama;
  /// a model or engine without it is UNIMPLEMENTED.
  set thinkingTokenBudget(int? value) {
    if (value == null) {
      _json.remove('thinkingTokenBudget');
    } else {
      _json['thinkingTokenBudget'] = value;
    }
  }

  /// Penalty on tokens already in the context, passed to
  /// `openChat(repetitionPenalty:)`: finite and above 0, 1.0 is none. Unset,
  /// the engine's default. Works on native `.litertlm` (1.0 or more), native
  /// ONNX and llama; a model or engine without it is UNIMPLEMENTED.
  double? get repetitionPenalty {
    return (_json['repetitionPenalty'] as num?)?.toDouble();
  }

  /// Penalty on tokens already in the context, passed to
  /// `openChat(repetitionPenalty:)`: finite and above 0, 1.0 is none. Unset,
  /// the engine's default. Works on native `.litertlm` (1.0 or more), native
  /// ONNX and llama; a model or engine without it is UNIMPLEMENTED.
  set repetitionPenalty(double? value) {
    if (value == null) {
      _json.remove('repetitionPenalty');
    } else {
      _json['repetitionPenalty'] = value;
    }
  }

  /// Vision tokens per image, passed to `openChat(visualTokenBudget:)` only
  /// when the request carries an image; the model decides which values it
  /// takes (Gemma 4 E2B: 70, 140, 280). Works on native `.litertlm` Gemma 4;
  /// a model or engine without budgets is UNIMPLEMENTED.
  int? get visualTokenBudget {
    return (_json['visualTokenBudget'] as num?)?.toInt();
  }

  /// Vision tokens per image, passed to `openChat(visualTokenBudget:)` only
  /// when the request carries an image; the model decides which values it
  /// takes (Gemma 4 E2B: 70, 140, 280). Works on native `.litertlm` Gemma 4;
  /// a model or engine without budgets is UNIMPLEMENTED.
  set visualTokenBudget(int? value) {
    if (value == null) {
      _json.remove('visualTokenBudget');
    } else {
      _json['visualTokenBudget'] = value;
    }
  }

  @override
  String toString() {
    return _json.toString();
  }

  /// Serializes this [FlutterEdgeAiModelOptions] to a JSON map.
  Map<String, dynamic> toJson() {
    return _json;
  }
}

base class _FlutterEdgeAiModelOptionsTypeFactory
    extends SchemanticType<FlutterEdgeAiModelOptions> {
  const _FlutterEdgeAiModelOptionsTypeFactory();

  @override
  FlutterEdgeAiModelOptions parse(Object? json) {
    return FlutterEdgeAiModelOptions._(json as Map<String, dynamic>);
  }

  @override
  JsonSchemaMetadata get schemaMetadata => JsonSchemaMetadata(
    name: 'FlutterEdgeAiModelOptions',
    definition: <String, Object?>{
      'type': 'object',
      'description': 'Per-request options of the flutter_edge_ai model',
      'properties': <String, Object?>{
        'maxOutputTokens': <String, Object?>{'type': 'integer', 'minimum': 1},
        'temperature': <String, Object?>{'type': 'number', 'minimum': 0},
        'topK': <String, Object?>{'type': 'integer', 'minimum': 1},
        'topP': <String, Object?>{
          'type': 'number',
          'maximum': 1,
          'exclusiveMinimum': 0,
        },
        'randomSeed': <String, Object?>{'type': 'integer'},
        'enableThinking': <String, Object?>{'type': 'boolean'},
        'maxFunctionBufferLength': <String, Object?>{
          'type': 'integer',
          'minimum': 1,
        },
        'thinkingTokenBudget': <String, Object?>{
          'type': 'integer',
          'minimum': 1,
        },
        'repetitionPenalty': <String, Object?>{
          'type': 'number',
          'exclusiveMinimum': 0,
        },
        'visualTokenBudget': <String, Object?>{'type': 'integer', 'minimum': 1},
      },
    },
    dependencies: [],
  );
}

/// The per-request options of `flutterEdgeAi.embedder()`.
///
/// The backend and the image and audio encoders are the app's loader:
/// `flutterEdgeAi(embedder: () => FlutterEdgeAi.getActiveEmbedder(...))`.
base class FlutterEdgeAiEmbedderOptions {
  /// Creates a [FlutterEdgeAiEmbedderOptions] from a JSON map.
  factory FlutterEdgeAiEmbedderOptions.fromJson(Map<String, dynamic> json) =>
      $schema.parse(json);

  FlutterEdgeAiEmbedderOptions._(this._json);

  FlutterEdgeAiEmbedderOptions({String? taskType, int? visionTokensPerImage}) {
    _json = {
      'taskType': ?taskType,
      'visionTokensPerImage': ?visionTokensPerImage,
    };
  }

  late final Map<String, dynamic> _json;

  /// The JSON schema and type descriptor for [FlutterEdgeAiEmbedderOptions].
  static const SchemanticType<FlutterEdgeAiEmbedderOptions> $schema =
      _FlutterEdgeAiEmbedderOptionsTypeFactory();

  /// What the documents are embedded for, one of flutter_edge_ai's
  /// `TaskType` names. Defaults to `retrievalQuery`; index documents with
  /// `retrievalDocument`: EmbeddingGemma prefixes the two differently.
  String? get taskType {
    return _json['taskType'] as String?;
  }

  /// What the documents are embedded for, one of flutter_edge_ai's
  /// `TaskType` names. Defaults to `retrievalQuery`; index documents with
  /// `retrievalDocument`: EmbeddingGemma prefixes the two differently.
  set taskType(String? value) {
    if (value == null) {
      _json.remove('taskType');
    } else {
      _json['taskType'] = value;
    }
  }

  /// Vision tokens per image for this request, set on the documents that
  /// carry an image (`EmbeddingInput(visionTokensPerImage:)`); unset, the
  /// embedder's. An embedder without per-request budgets is UNIMPLEMENTED;
  /// EmbeddingGemma 2 takes values up to the budget it was loaded with.
  /// Vectors made under different budgets differ: store and compare only
  /// vectors of one budget.
  int? get visionTokensPerImage {
    return (_json['visionTokensPerImage'] as num?)?.toInt();
  }

  /// Vision tokens per image for this request, set on the documents that
  /// carry an image (`EmbeddingInput(visionTokensPerImage:)`); unset, the
  /// embedder's. An embedder without per-request budgets is UNIMPLEMENTED;
  /// EmbeddingGemma 2 takes values up to the budget it was loaded with.
  /// Vectors made under different budgets differ: store and compare only
  /// vectors of one budget.
  set visionTokensPerImage(int? value) {
    if (value == null) {
      _json.remove('visionTokensPerImage');
    } else {
      _json['visionTokensPerImage'] = value;
    }
  }

  @override
  String toString() {
    return _json.toString();
  }

  /// Serializes this [FlutterEdgeAiEmbedderOptions] to a JSON map.
  Map<String, dynamic> toJson() {
    return _json;
  }
}

base class _FlutterEdgeAiEmbedderOptionsTypeFactory
    extends SchemanticType<FlutterEdgeAiEmbedderOptions> {
  const _FlutterEdgeAiEmbedderOptionsTypeFactory();

  @override
  FlutterEdgeAiEmbedderOptions parse(Object? json) {
    return FlutterEdgeAiEmbedderOptions._(json as Map<String, dynamic>);
  }

  @override
  JsonSchemaMetadata get schemaMetadata => JsonSchemaMetadata(
    name: 'FlutterEdgeAiEmbedderOptions',
    definition: <String, Object?>{
      'type': 'object',
      'description': 'Per-request options of the flutter_edge_ai embedder',
      'properties': <String, Object?>{
        'taskType': <String, Object?>{
          'type': 'string',
          'enum': [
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
        },
        'visionTokensPerImage': <String, Object?>{
          'type': 'integer',
          'minimum': 1,
        },
      },
    },
    dependencies: [],
  );
}

/// The per-request options of `flutterEdgeAi.imageGenerator()`.
/// Experimental, as core's image generation is: it may change in a minor
/// release. Unset values are the loaded generator's defaults, then the
/// engine's own.
base class FlutterEdgeAiImageOptions {
  /// Creates a [FlutterEdgeAiImageOptions] from a JSON map.
  factory FlutterEdgeAiImageOptions.fromJson(Map<String, dynamic> json) =>
      $schema.parse(json);

  FlutterEdgeAiImageOptions._(this._json);

  FlutterEdgeAiImageOptions({
    String? negativePrompt,
    int? width,
    int? height,
    int? steps,
    double? guidanceScale,
    int? seed,
    int? count,
  }) {
    _json = {
      'negativePrompt': ?negativePrompt,
      'width': ?width,
      'height': ?height,
      'steps': ?steps,
      'guidanceScale': ?guidanceScale,
      'seed': ?seed,
      'count': ?count,
    };
  }

  late final Map<String, dynamic> _json;

  /// The JSON schema and type descriptor for [FlutterEdgeAiImageOptions].
  static const SchemanticType<FlutterEdgeAiImageOptions> $schema =
      _FlutterEdgeAiImageOptionsTypeFactory();

  /// What the image should not show.
  String? get negativePrompt {
    return _json['negativePrompt'] as String?;
  }

  /// What the image should not show.
  set negativePrompt(String? value) {
    if (value == null) {
      _json.remove('negativePrompt');
    } else {
      _json['negativePrompt'] = value;
    }
  }

  /// Width in pixels.
  int? get width {
    return (_json['width'] as num?)?.toInt();
  }

  /// Width in pixels.
  set width(int? value) {
    if (value == null) {
      _json.remove('width');
    } else {
      _json['width'] = value;
    }
  }

  /// Height in pixels.
  int? get height {
    return (_json['height'] as num?)?.toInt();
  }

  /// Height in pixels.
  set height(int? value) {
    if (value == null) {
      _json.remove('height');
    } else {
      _json['height'] = value;
    }
  }

  /// Denoising steps.
  int? get steps {
    return (_json['steps'] as num?)?.toInt();
  }

  /// Denoising steps.
  set steps(int? value) {
    if (value == null) {
      _json.remove('steps');
    } else {
      _json['steps'] = value;
    }
  }

  /// Classifier-free guidance scale.
  double? get guidanceScale {
    return (_json['guidanceScale'] as num?)?.toDouble();
  }

  /// Classifier-free guidance scale.
  set guidanceScale(double? value) {
    if (value == null) {
      _json.remove('guidanceScale');
    } else {
      _json['guidanceScale'] = value;
    }
  }

  /// The first image's seed; image i uses `seed + i`. Unset, the engine
  /// chooses, and the reply's `custom.seeds` says which.
  int? get seed {
    return (_json['seed'] as num?)?.toInt();
  }

  /// The first image's seed; image i uses `seed + i`. Unset, the engine
  /// chooses, and the reply's `custom.seeds` says which.
  set seed(int? value) {
    if (value == null) {
      _json.remove('seed');
    } else {
      _json['seed'] = value;
    }
  }

  /// How many images; one when unset.
  int? get count {
    return (_json['count'] as num?)?.toInt();
  }

  /// How many images; one when unset.
  set count(int? value) {
    if (value == null) {
      _json.remove('count');
    } else {
      _json['count'] = value;
    }
  }

  @override
  String toString() {
    return _json.toString();
  }

  /// Serializes this [FlutterEdgeAiImageOptions] to a JSON map.
  Map<String, dynamic> toJson() {
    return _json;
  }
}

base class _FlutterEdgeAiImageOptionsTypeFactory
    extends SchemanticType<FlutterEdgeAiImageOptions> {
  const _FlutterEdgeAiImageOptionsTypeFactory();

  @override
  FlutterEdgeAiImageOptions parse(Object? json) {
    return FlutterEdgeAiImageOptions._(json as Map<String, dynamic>);
  }

  @override
  JsonSchemaMetadata get schemaMetadata => JsonSchemaMetadata(
    name: 'FlutterEdgeAiImageOptions',
    definition: <String, Object?>{
      'type': 'object',
      'description':
          'Per-request options of the flutter_edge_ai image generator',
      'properties': <String, Object?>{
        'negativePrompt': <String, Object?>{'type': 'string'},
        'width': <String, Object?>{'type': 'integer', 'minimum': 1},
        'height': <String, Object?>{'type': 'integer', 'minimum': 1},
        'steps': <String, Object?>{'type': 'integer', 'minimum': 1},
        'guidanceScale': <String, Object?>{'type': 'number', 'minimum': 0},
        'seed': <String, Object?>{'type': 'integer'},
        'count': <String, Object?>{'type': 'integer', 'minimum': 1},
      },
    },
    dependencies: [],
  );
}

/// The per-request options of `flutterEdgeAi.speechToText()`.
base class FlutterEdgeAiSttOptions {
  /// Creates a [FlutterEdgeAiSttOptions] from a JSON map.
  factory FlutterEdgeAiSttOptions.fromJson(Map<String, dynamic> json) =>
      $schema.parse(json);

  FlutterEdgeAiSttOptions._(this._json);

  FlutterEdgeAiSttOptions({String? language}) {
    _json = {'language': ?language};
  }

  late final Map<String, dynamic> _json;

  /// The JSON schema and type descriptor for [FlutterEdgeAiSttOptions].
  static const SchemanticType<FlutterEdgeAiSttOptions> $schema =
      _FlutterEdgeAiSttOptionsTypeFactory();

  /// The spoken language (e.g. `en`), passed to `transcribe(language:)`.
  /// Unset, the model's own setting applies.
  String? get language {
    return _json['language'] as String?;
  }

  /// The spoken language (e.g. `en`), passed to `transcribe(language:)`.
  /// Unset, the model's own setting applies.
  set language(String? value) {
    if (value == null) {
      _json.remove('language');
    } else {
      _json['language'] = value;
    }
  }

  @override
  String toString() {
    return _json.toString();
  }

  /// Serializes this [FlutterEdgeAiSttOptions] to a JSON map.
  Map<String, dynamic> toJson() {
    return _json;
  }
}

base class _FlutterEdgeAiSttOptionsTypeFactory
    extends SchemanticType<FlutterEdgeAiSttOptions> {
  const _FlutterEdgeAiSttOptionsTypeFactory();

  @override
  FlutterEdgeAiSttOptions parse(Object? json) {
    return FlutterEdgeAiSttOptions._(json as Map<String, dynamic>);
  }

  @override
  JsonSchemaMetadata get schemaMetadata => JsonSchemaMetadata(
    name: 'FlutterEdgeAiSttOptions',
    definition: <String, Object?>{
      'type': 'object',
      'description':
          'Per-request options of the flutter_edge_ai speech-to-text model',
      'properties': <String, Object?>{
        'language': <String, Object?>{'type': 'string'},
      },
    },
    dependencies: [],
  );
}

/// The per-request options of `flutterEdgeAi.decider(name)`. Experimental,
/// as core's Decider is: it may change in a minor release.
base class FlutterEdgeAiDecideOptions {
  /// Creates a [FlutterEdgeAiDecideOptions] from a JSON map.
  factory FlutterEdgeAiDecideOptions.fromJson(Map<String, dynamic> json) =>
      $schema.parse(json);

  FlutterEdgeAiDecideOptions._(this._json);

  FlutterEdgeAiDecideOptions({List<String>? among, int? topK}) {
    _json = {'among': ?among, 'topK': ?topK};
  }

  late final Map<String, dynamic> _json;

  /// The JSON schema and type descriptor for [FlutterEdgeAiDecideOptions].
  static const SchemanticType<FlutterEdgeAiDecideOptions> $schema =
      _FlutterEdgeAiDecideOptionsTypeFactory();

  /// The option ids to choose among; every option when unset.
  List<String>? get among {
    return (_json['among'] as List?)?.cast<String>();
  }

  /// The option ids to choose among; every option when unset.
  set among(List<String>? value) {
    if (value == null) {
      _json.remove('among');
    } else {
      _json['among'] = value;
    }
  }

  /// `choose(topK:)`: how many ranked options the decider computes; core's
  /// default (5) when unset. The Jev JSON reply carries the choice (and,
  /// when calibrated, every candidate's probability), not the ranking.
  int? get topK {
    return (_json['topK'] as num?)?.toInt();
  }

  /// `choose(topK:)`: how many ranked options the decider computes; core's
  /// default (5) when unset. The Jev JSON reply carries the choice (and,
  /// when calibrated, every candidate's probability), not the ranking.
  set topK(int? value) {
    if (value == null) {
      _json.remove('topK');
    } else {
      _json['topK'] = value;
    }
  }

  @override
  String toString() {
    return _json.toString();
  }

  /// Serializes this [FlutterEdgeAiDecideOptions] to a JSON map.
  Map<String, dynamic> toJson() {
    return _json;
  }
}

base class _FlutterEdgeAiDecideOptionsTypeFactory
    extends SchemanticType<FlutterEdgeAiDecideOptions> {
  const _FlutterEdgeAiDecideOptionsTypeFactory();

  @override
  FlutterEdgeAiDecideOptions parse(Object? json) {
    return FlutterEdgeAiDecideOptions._(json as Map<String, dynamic>);
  }

  @override
  JsonSchemaMetadata get schemaMetadata => JsonSchemaMetadata(
    name: 'FlutterEdgeAiDecideOptions',
    definition: <String, Object?>{
      'type': 'object',
      'description': 'Per-request options of a flutter_edge_ai decider',
      'properties': <String, Object?>{
        'among': <String, Object?>{
          'type': 'array',
          'items': <String, Object?>{'type': 'string'},
        },
        'topK': <String, Object?>{'type': 'integer', 'minimum': 1},
      },
    },
    dependencies: [],
  );
}
