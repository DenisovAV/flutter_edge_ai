// GENERATED from model_registry/models/*.yaml by tool/model_registry:
//   cd tool/model_registry && dart run bin/registry.dart generate
// Do not edit: change the registry and generate again. `registry.dart check`
// fails when this file is stale.
// ignore_for_file: camel_case_types, non_constant_identifier_names

part of '../mediapipe_catalog.dart';

/// The embedding models `flutter_edge_ai_mediapipe` runs: Google's MediaPipe Image Embedder models, pinned to Hugging Face commits.
abstract final class MediaPipeEmbedders {
  /// Every model, in one catalog.
  static const catalog = MediaPipeCatalog._('flutter_edge_ai_mediapipe', all);

  /// Every model.
  static const List<MediaPipeEmbedderModel> all = [mobilenetV3Small];

  /// The model with [id], or null.
  static MediaPipeEmbedderModel? byId(String id) {
    for (final m in all) {
      if (m.id == id) return m;
    }
    return null;
  }

  /// MobileNetV3-small (image embedder) (`mobilenet-v3-small`).
  static const mobilenetV3Small = MediaPipeEmbedderMobilenetV3Small._();
}

/// MobileNetV3-small (image embedder) (`mobilenet-v3-small`), apache-2.0.
final class MediaPipeEmbedderMobilenetV3Small extends MediaPipeEmbedderModel {
  const MediaPipeEmbedderMobilenetV3Small._()
    : super._(
        id: 'mobilenet-v3-small',
        displayName: 'MobileNetV3-small (image embedder)',
        family: 'mobilenet',
        license: 'apache-2.0',
        licenseUrl: 'https://www.apache.org/licenses/LICENSE-2.0',
        variants: const [_mobilenetV3Small$generic],
      );

  /// `mobilenet_v3_small.tflite`, 4 MB.
  MediaPipeEmbedderVariant get generic => _mobilenetV3Small$generic;
}

const _mobilenetV3Small$generic = MediaPipeEmbedderVariant._(
  id: 'mobilenet-v3-small/generic',
  modelId: 'mobilenet-v3-small',
  model: ModelArtifact(
    repo: 'litert-community/MediaPipe-ImageEmbedder-MobileNet-V3-Small',
    revision: '45a8f4237a3175e9d580be1e267b10681f323813',
    path: 'mobilenet_v3_small.tflite',
    sha256: 'bbbb4c51a55a53905af1daec995ca1aae355046f8839bb8c9f5ce9271394bc40',
    sizeBytes: 4117670,
    installFilename: 'mobilenet-v3-small__rev-45a8f4237a31.tflite',
  ),
  ragProfileId: 'mobilenet-v3-small-rev-45a8f4237a31-image-l2-v1',
  imageRagProfileId: 'mobilenet-v3-small-rev-45a8f4237a31-image-l2-v1',
  dimension: 1024,
  modalities: {EmbeddingModality.image},
);
