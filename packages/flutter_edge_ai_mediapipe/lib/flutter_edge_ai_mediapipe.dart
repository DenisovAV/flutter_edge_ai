/// MediaPipe (.task) on-device inference engine for flutter_edge_ai.
///
/// Opt-in. Add to pubspec.yaml and pass an instance to
/// `FlutterEdgeAi.initialize(inferenceEngines: [MediaPipeEngine()])`.
///
/// ```dart
/// import 'package:flutter_edge_ai/flutter_edge_ai.dart';
/// import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';
/// await FlutterEdgeAi.initialize(inferenceEngines: [MediaPipeEngine()]);
/// ```
///
/// Image embeddings through Google's Image Embedder are a second, separate
/// entry: `embeddingBackends: [MediaPipeEmbeddingBackend(usageLogging:
/// GoogleUsageLogging.acknowledged)]`, installed with
/// `installEmbedder().fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)`.
library;

export 'src/mediapipe_engine_web.dart'
    if (dart.library.io) 'src/mediapipe_engine.dart';

// Image embeddings (Google's MediaPipe Image Embedder). Web-safe: the pass
// stages images and resolves model paths through its own conditional import.
export 'src/embedding/google_usage_logging.dart' show GoogleUsageLogging;
export 'src/embedding/mediapipe_embedding_backend.dart'
    show MediaPipeEmbeddingBackend;
// The catalog types, as litertlm exports its own: `MediaPipeEmbedders` and the
// model and variant classes it returns.
export 'src/catalog/mediapipe_catalog.dart'
    show
        MediaPipeCatalog,
        MediaPipeEmbedderModel,
        MediaPipeEmbedderVariant,
        MediaPipeEmbedders,
        MediaPipeEmbedderMobilenetV3Small,
        mediaPipeEmbedderAbis;
