// The image generation and Decider APIs are experimental in flutter_edge_ai.
// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart' show experimental;
import 'package:schemantic/schemantic.dart' show SchemanticType;

import 'decider_action.dart';
import 'flutter_edge_ai_embedder.dart';
import 'flutter_edge_ai_model.dart';
import 'flutter_edge_ai_options.dart';
import 'media_actions.dart';
import 'middleware/context_window.dart';
import 'role_queue.dart';
import 'runtime_errors.dart';

/// The action names of the plugin's roles, under [GenkitFlutterEdgeAiPlugin.prefix].
abstract final class FlutterEdgeAiRoleNames {
  static const model = 'model';
  static const embedder = 'embedder';
  static const imageGenerator = 'image-generator';
  static const speechToText = 'speech-to-text';
  static const textToSpeech = 'text-to-speech';

  /// A decider's name is `decider/<name>`.
  static const deciderPrefix = 'decider/';
}

Future<gemma.InferenceModel> _activeModel() =>
    gemma.FlutterEdgeAi.getActiveModel();
Future<gemma.EmbeddingModel> _activeEmbedder() =>
    gemma.FlutterEdgeAi.getActiveEmbedder();
Future<gemma.ImageGenerator> _activeImageGenerator() =>
    gemma.FlutterEdgeAi.getActiveImageGenerator();
Future<gemma.SpeechRecognizer> _activeStt() =>
    gemma.FlutterEdgeAi.getActiveStt();
Future<gemma.SpeechSynthesizer> _activeTts() =>
    gemma.FlutterEdgeAi.getActiveTts();

/// The Genkit plugin of flutter_edge_ai: one action per core role, built by
/// `flutterEdgeAi(...)`.
///
/// | Action | Ref | Role |
/// |---|---|---|
/// | `flutter-edge-ai/model` | `flutterEdgeAi.model()` | chat: text, images, audio, tools, JSON, thinking |
/// | `flutter-edge-ai/embedder` | `flutterEdgeAi.embedder()` | embeddings of text, images and audio |
/// | `flutter-edge-ai/image-generator` | `flutterEdgeAi.imageGenerator()` | image generation (experimental) |
/// | `flutter-edge-ai/speech-to-text` | `flutterEdgeAi.speechToText()` | 16 kHz mono PCM16 audio to text |
/// | `flutter-edge-ai/text-to-speech` | `flutterEdgeAi.textToSpeech()` | text to `audio/wav` |
/// | `flutter-edge-ai/decider/<name>` | `flutterEdgeAi.decider(name)` | a Decider's answer as Jev JSON (experimental) |
///
/// Each role runs the model its loader returns, before each request; core's
/// active model by default. Installing and activating models is the app's
/// job (`FlutterEdgeAi.installModel()` and the other installers), and core
/// owns every model's close: the plugin holds nothing to dispose. Any other
/// name under the prefix is NOT_FOUND.
final class GenkitFlutterEdgeAiPlugin extends GenkitPlugin {
  GenkitFlutterEdgeAiPlugin._({
    required this._modelLoader,
    required this._embedderLoader,
    required this._imageGeneratorLoader,
    required this._speechToTextLoader,
    required this._textToSpeechLoader,
    required Map<String, ModelLoader<gemma.Decider>> deciders,
    required this._httpClient,
  }) : _deciders = {
         for (final MapEntry(:key, :value) in deciders.entries)
           key: DeciderSlot(value),
       } {
    for (final name in deciders.keys) {
      if (name.isEmpty || name.contains('/')) {
        throw ArgumentError.value(
          name,
          'deciders',
          'A decider name is not empty and has no "/"',
        );
      }
    }
  }

  /// The prefix of every action name.
  static const prefix = 'flutter-edge-ai';

  /// Returns the chat model.
  final ModelLoader<gemma.InferenceModel> _modelLoader;

  /// Returns the embedder.
  final ModelLoader<gemma.EmbeddingModel> _embedderLoader;

  /// Returns the image generator.
  final ModelLoader<gemma.ImageGenerator> _imageGeneratorLoader;

  /// Returns the speech-to-text model.
  final ModelLoader<gemma.SpeechRecognizer> _speechToTextLoader;

  /// Returns the text-to-speech model.
  final ModelLoader<gemma.SpeechSynthesizer> _textToSpeechLoader;

  /// Downloads `http(s)` media parts; a client per request when null.
  final http.Client? _httpClient;

  final Map<String, DeciderSlot> _deciders;
  final Map<String, Action> _resolved = {};
  final _modelQueue = RoleQueue();
  final _imageQueue = RoleQueue();
  final _sttQueue = RoleQueue();
  final _ttsQueue = RoleQueue();

  @override
  String get name => prefix;

  /// Ships the context-window trimmer so apps can guard the on-device KV
  /// budget with `ai.generate(use: [trimContext(...)])`. See
  /// [ContextWindowMiddleware].
  @override
  List<GenerateMiddlewareDef> middleware() => [contextWindowMiddlewareDef()];

  @override
  Future<List<ActionMetadata>> list() async => [
    _modelMetadata(
      FlutterEdgeAiRoleNames.model,
      kFlutterEdgeAiModelSupports,
      FlutterEdgeAiModelOptions.$schema,
    ),
    embedderMetadata(
      '$prefix/${FlutterEdgeAiRoleNames.embedder}',
      customOptions: FlutterEdgeAiEmbedderOptions.$schema,
    ),
    _modelMetadata(
      FlutterEdgeAiRoleNames.imageGenerator,
      kImageGeneratorSupports,
      FlutterEdgeAiImageOptions.$schema,
      experimental: true,
    ),
    _modelMetadata(
      FlutterEdgeAiRoleNames.speechToText,
      kSpeechToTextSupports,
      FlutterEdgeAiSttOptions.$schema,
    ),
    _modelMetadata(
      FlutterEdgeAiRoleNames.textToSpeech,
      kTextToSpeechSupports,
      null,
    ),
    for (final name in _deciders.keys)
      _modelMetadata(
        '${FlutterEdgeAiRoleNames.deciderPrefix}$name',
        kDeciderSupports,
        FlutterEdgeAiDecideOptions.$schema,
        experimental: true,
      ),
  ];

  static ActionMetadata _modelMetadata(
    String name,
    Map<String, dynamic> supports,
    SchemanticType<dynamic>? options, {
    bool experimental = false,
  }) => modelMetadata(
    '$prefix/$name',
    info: ModelInfo(
      label: name,
      supports: supports,
      stage: experimental ? 'experimental' : null,
    ),
    customOptions: options,
  );

  @override
  Action? resolve(ActionType actionType, String name) {
    final key = '${actionType.value}:$name';
    final cached = _resolved[key];
    if (cached != null) return cached;
    final action = _create(actionType, name);
    if (action != null) _resolved[key] = action;
    return action;
  }

  Action? _create(ActionType actionType, String name) {
    // The registry strips the prefix before calling resolve().
    final fullName = '$prefix/$name';
    if (actionType == ActionType.embedder) {
      return name == FlutterEdgeAiRoleNames.embedder
          ? createFlutterEdgeAiEmbedder(
              name: fullName,
              loader: _embedderLoader,
              httpClient: _httpClient,
            )
          : null;
    }
    if (actionType != ActionType.model) return null;
    switch (name) {
      case FlutterEdgeAiRoleNames.model:
        return createFlutterEdgeAiModel(
          name: fullName,
          loader: _modelLoader,
          queue: _modelQueue,
          httpClient: _httpClient,
        );
      case FlutterEdgeAiRoleNames.imageGenerator:
        return createImageGeneratorModel(
          name: fullName,
          loader: _imageGeneratorLoader,
          queue: _imageQueue,
        );
      case FlutterEdgeAiRoleNames.speechToText:
        return createSpeechToTextModel(
          name: fullName,
          loader: _speechToTextLoader,
          queue: _sttQueue,
          httpClient: _httpClient,
        );
      case FlutterEdgeAiRoleNames.textToSpeech:
        return createTextToSpeechModel(
          name: fullName,
          loader: _textToSpeechLoader,
          queue: _ttsQueue,
        );
    }
    if (name.startsWith(FlutterEdgeAiRoleNames.deciderPrefix)) {
      final slot =
          _deciders[name.substring(
            FlutterEdgeAiRoleNames.deciderPrefix.length,
          )];
      if (slot == null) return null;
      return createDeciderModel(
        name: fullName,
        slot: slot,
        httpClient: _httpClient,
      );
    }
    return null;
  }

  /// Loads the role behind [ref] ahead of its first request, which then
  /// reuses it: genkit_hybrid's `HybridTarget.onDevice(ref, warmUp:
  /// plugin.warmUp)`. An image generator also runs `ImageGenerator.warmUp()`
  /// (compiling what a first generation would). A failed load fails as a
  /// request's would; a ref of no role of this plugin is INVALID_ARGUMENT.
  Future<void> warmUp(ModelRef ref) async {
    final name = ref.name.startsWith('$prefix/')
        ? ref.name.substring(prefix.length + 1)
        : null;
    switch (name) {
      case FlutterEdgeAiRoleNames.model:
        await loadModel(_modelLoader, 'Could not load the on-device model');
      case FlutterEdgeAiRoleNames.imageGenerator:
        final generator = await loadModel(
          _imageGeneratorLoader,
          'Could not load the on-device image generator',
        );
        await withRuntimeErrors(
          'Could not warm the on-device image generator up',
          generator.warmUp,
        );
      case FlutterEdgeAiRoleNames.speechToText:
        await loadModel(
          _speechToTextLoader,
          'Could not load the on-device speech-to-text model',
        );
      case FlutterEdgeAiRoleNames.textToSpeech:
        await loadModel(
          _textToSpeechLoader,
          'Could not load the on-device text-to-speech model',
        );
      case final String role
          when role.startsWith(FlutterEdgeAiRoleNames.deciderPrefix) &&
              _deciders.containsKey(
                role.substring(FlutterEdgeAiRoleNames.deciderPrefix.length),
              ):
        await withRuntimeErrors(
          'Could not load the on-device decider',
          _deciders[role.substring(
                FlutterEdgeAiRoleNames.deciderPrefix.length,
              )]!
              .get,
        );
      default:
        throw GenkitException(
          '"${ref.name}" is no model of the flutter-edge-ai plugin.',
          status: StatusCode.invalidArgument,
        );
    }
  }
}

/// Builds the plugin and names its refs; use the global [flutterEdgeAi].
final class FlutterEdgeAiPluginHandle {
  const FlutterEdgeAiPluginHandle();

  /// The plugin, for `Genkit(plugins: [flutterEdgeAi()])`.
  ///
  /// Each loader returns the model of its role before each request and on a
  /// warm-up; the defaults are core's active models
  /// (`FlutterEdgeAi.getActiveModel()`, …). Pass your own to load with other
  /// settings, which is where load-time settings live:
  /// `model: () => FlutterEdgeAi.getActiveModel(maxTokens: 4096,
  /// supportImage: true)`, `embedder: () =>
  /// FlutterEdgeAi.getActiveEmbedder(supportImage: true)`, `textToSpeech: ()
  /// => FlutterEdgeAi.getActiveTts(language: 'en')`. A loader may also return
  /// a model the app opened and owns; the plugin never closes what a loader
  /// returns.
  ///
  /// A loader must ask for the same arguments as every other `getActive*`
  /// call of the app: core keeps one model per role and rebuilds it when a
  /// call asks for other ones, so a default loader beside the app's own
  /// `getActiveModel(maxTokens: 4096)` closes and rebuilds that model on
  /// every request (the embedder is reused when it covers the request).
  ///
  /// [deciders] names the deciders `flutterEdgeAi.decider(name)` answers
  /// with (experimental). Each loader runs on its first request (or warm-up);
  /// its decider is kept and loaded again once it is closed. A name is not
  /// empty and has no `/`.
  ///
  /// [httpClient] downloads `http(s)` media parts; a client per request when
  /// null.
  GenkitFlutterEdgeAiPlugin call({
    ModelLoader<gemma.InferenceModel> model = _activeModel,
    ModelLoader<gemma.EmbeddingModel> embedder = _activeEmbedder,
    ModelLoader<gemma.ImageGenerator> imageGenerator = _activeImageGenerator,
    ModelLoader<gemma.SpeechRecognizer> speechToText = _activeStt,
    ModelLoader<gemma.SpeechSynthesizer> textToSpeech = _activeTts,
    Map<String, ModelLoader<gemma.Decider>> deciders = const {},
    http.Client? httpClient,
  }) => GenkitFlutterEdgeAiPlugin._(
    modelLoader: model,
    embedderLoader: embedder,
    imageGeneratorLoader: imageGenerator,
    speechToTextLoader: speechToText,
    textToSpeechLoader: textToSpeech,
    deciders: deciders,
    httpClient: httpClient,
  );

  /// `flutter-edge-ai/model`: the chat model. [config] is the ref's default
  /// per-request options.
  ModelRef<FlutterEdgeAiModelOptions> model({
    FlutterEdgeAiModelOptions? config,
  }) => modelRef<FlutterEdgeAiModelOptions>(
    '${GenkitFlutterEdgeAiPlugin.prefix}/${FlutterEdgeAiRoleNames.model}',
    customOptions: FlutterEdgeAiModelOptions.$schema,
    config: config,
  );

  /// `flutter-edge-ai/embedder`: the embedder.
  EmbedderRef<FlutterEdgeAiEmbedderOptions>
  embedder() => embedderRef<FlutterEdgeAiEmbedderOptions>(
    '${GenkitFlutterEdgeAiPlugin.prefix}/${FlutterEdgeAiRoleNames.embedder}',
    customOptions: FlutterEdgeAiEmbedderOptions.$schema,
  );

  /// `flutter-edge-ai/image-generator`: the image generator. Experimental,
  /// as core's image generation is.
  @experimental
  ModelRef<FlutterEdgeAiImageOptions> imageGenerator({
    FlutterEdgeAiImageOptions? config,
  }) => modelRef<FlutterEdgeAiImageOptions>(
    '${GenkitFlutterEdgeAiPlugin.prefix}/'
    '${FlutterEdgeAiRoleNames.imageGenerator}',
    customOptions: FlutterEdgeAiImageOptions.$schema,
    config: config,
  );

  /// `flutter-edge-ai/speech-to-text`: the speech-to-text model.
  ModelRef<FlutterEdgeAiSttOptions> speechToText({
    FlutterEdgeAiSttOptions? config,
  }) => modelRef<FlutterEdgeAiSttOptions>(
    '${GenkitFlutterEdgeAiPlugin.prefix}/'
    '${FlutterEdgeAiRoleNames.speechToText}',
    customOptions: FlutterEdgeAiSttOptions.$schema,
    config: config,
  );

  /// `flutter-edge-ai/text-to-speech`: the text-to-speech model. It takes no
  /// options: its language is the loader's.
  ModelRef<void> textToSpeech() => modelRef<void>(
    '${GenkitFlutterEdgeAiPlugin.prefix}/'
    '${FlutterEdgeAiRoleNames.textToSpeech}',
  );

  /// `flutter-edge-ai/decider/<name>`: the decider registered under [name]
  /// in `flutterEdgeAi(deciders:)` (experimental). [config] is the ref's
  /// default per-request options.
  @experimental
  ModelRef<FlutterEdgeAiDecideOptions> decider(
    String name, {
    FlutterEdgeAiDecideOptions? config,
  }) => modelRef<FlutterEdgeAiDecideOptions>(
    '${GenkitFlutterEdgeAiPlugin.prefix}/'
    '${FlutterEdgeAiRoleNames.deciderPrefix}$name',
    customOptions: FlutterEdgeAiDecideOptions.$schema,
    config: config,
  );
}
