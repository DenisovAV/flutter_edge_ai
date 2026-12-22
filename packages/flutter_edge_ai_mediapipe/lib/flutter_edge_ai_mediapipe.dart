/// MediaPipe Tasks connector for flutter_edge_ai: image embeddings through
/// Google's MediaPipe Image Embedder.
///
/// Opt-in. Add to pubspec.yaml and pass the backend to
/// `FlutterEdgeAi.initialize(...)`:
///
/// ```dart
/// import 'package:flutter_edge_ai/flutter_edge_ai.dart';
/// import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';
/// await FlutterEdgeAi.initialize(
///   embeddingBackends: [
///     MediaPipeEmbeddingBackend(usageLogging: GoogleUsageLogging.acknowledged),
///   ],
/// );
/// await FlutterEdgeAi.installEmbedder()
///     .fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)
///     .install();
/// ```
///
/// The `.task` LLM engine (`MediaPipeEngine`) was removed in 2.0.0: run
/// `.litertlm` models with `flutter_edge_ai_litertlm` instead.
library;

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
