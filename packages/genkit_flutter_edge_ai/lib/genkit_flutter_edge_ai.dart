/// Genkit Dart plugin for flutter_edge_ai: on-device chat, embeddings, image
/// generation, speech-to-text, text-to-speech and decisions as Genkit models
/// and embedders.
///
/// ## Quick Start
///
/// ```dart
/// import 'package:flutter_edge_ai/flutter_edge_ai.dart';
/// import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
/// import 'package:genkit/genkit.dart';
/// import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
///
/// // 1. Register an engine and install a model (the app's job).
/// await FlutterEdgeAi.initialize(inferenceEngines: const [LiteRtLmEngine()]);
/// await FlutterEdgeAi.installModelFromCatalog(LiteRtLmModels.gemma4E2bIt.generic);
///
/// // 2. Create Genkit with the plugin; load-time settings go in the loader.
/// final ai = Genkit(plugins: [
///   flutterEdgeAi(
///     model: () => FlutterEdgeAi.getActiveModel(maxTokens: 4096),
///   ),
/// ]);
///
/// // 3. Generate.
/// final response = await ai.generate(
///   model: flutterEdgeAi.model(),
///   prompt: 'Tell me a joke',
/// );
/// print(response.text);
/// ```
library;

export 'src/decider_route_classifier.dart'
    show DeciderRouteClassifier, deciderRouteClassifier;
export 'src/flutter_edge_ai_options.dart'
    show
        FlutterEdgeAiModelOptions,
        FlutterEdgeAiEmbedderOptions,
        FlutterEdgeAiImageOptions,
        FlutterEdgeAiSttOptions,
        FlutterEdgeAiDecideOptions;
export 'src/flutter_edge_ai_plugin.dart'
    show GenkitFlutterEdgeAiPlugin, FlutterEdgeAiPluginHandle;
export 'src/middleware/context_window.dart'
    show
        ContextWindowMiddleware,
        contextWindowMiddlewareDef,
        kContextWindowMiddlewareName,
        trimContext;
export 'src/role_queue.dart' show ModelLoader;

import 'src/flutter_edge_ai_plugin.dart';

/// Builds the plugin (`flutterEdgeAi(...)`) and names its refs
/// (`flutterEdgeAi.model()`, `.embedder()`, `.imageGenerator()`,
/// `.speechToText()`, `.textToSpeech()`, `.decider(name)`).
const flutterEdgeAi = FlutterEdgeAiPluginHandle();
