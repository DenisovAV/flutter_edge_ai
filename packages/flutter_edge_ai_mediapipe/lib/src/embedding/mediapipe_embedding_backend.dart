// MediaPipe embedding backend: Google's Image Embedder (MobileNetV3-small)
// behind core's embedding SPI. It only DESCRIBES what to run; core builds the
// pass, hosts it on the calling isolate, checks every request and closes it.

import 'package:flutter_edge_ai/engine.dart';

import '../catalog/mediapipe_catalog.dart'
    show
        MediaPipeEmbedders,
        mediaPipeCatalogHost,
        mediaPipeEmbedderRunsHere,
        mediaPipeMacOsMajor,
        mediaPipeMinMacOsMajor;
import 'google_usage_logging.dart';
import 'mediapipe_embedding_pass.dart';

/// Image embeddings through Google's MediaPipe Image Embedder.
///
/// Claims only the connector catalog's install names
/// ([MediaPipeEmbedders]); an app's own `.tflite` is never claimed, because
/// the connector needs the model's declared modality. Runs on the CPU:
/// `preferredBackend: gpu` and `npu` are refused with
/// `EmbeddingLoadException`, never run on the CPU instead.
///
/// Google's task code may send usage logs once a task exists and the
/// connector has no switch to turn that off, so the constructor asks for
/// [GoogleUsageLogging.acknowledged].
final class MediaPipeEmbeddingBackend extends EmbeddingBackendProvider
    implements ModelCatalogSource {
  /// [usageLogging] is the app's acknowledgement that Google's code may send
  /// usage logs (see [GoogleUsageLogging]).
  const MediaPipeEmbeddingBackend({required GoogleUsageLogging usageLogging});

  /// The embedding models this backend runs: [MediaPipeEmbedders.catalog].
  @override
  ModelCatalog get modelCatalog => MediaPipeEmbedders.catalog;

  @override
  String get name => mediaPipeEngineTag;

  @override
  int get priority => 10;

  /// Only the catalog's install names.
  @override
  bool canHandle(EmbeddingModelSpec spec) =>
      _installNames.contains(spec.files.first.filename);

  /// An image-only model needs no tokenizer.
  @override
  bool needsTokenizerFile(EmbeddingModelSpec spec) => false;

  /// CPU, plus `gpu` and `npu`: a set cannot express a refusal, but one that
  /// holds `gpu` sends an explicit `gpu` request to [describe], which refuses
  /// it by name. Without it core would run the CPU with a debug-only notice.
  @override
  Set<PreferredBackend> honouredBackends(EmbeddingModelSpec spec) => const {
    PreferredBackend.cpu,
    PreferredBackend.gpu,
    PreferredBackend.npu,
  };

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async {
    final file = spec.files.first.filename;
    if (!mediaPipeEmbedderRunsHere) {
      throw EmbeddingLoadException(
        '$file has not run on ${mediaPipeCatalogHost ?? 'this host'} with the '
        'MediaPipe connector: it runs on Android arm64, iOS arm64, macOS on '
        'Apple silicon and the web, not on the Android x86_64 emulator, '
        'Intel macOS, Linux or Windows',
        engine: mediaPipeEngineTag,
      );
    }
    final macOs = mediaPipeMacOsMajor;
    if (macOs != null && macOs < mediaPipeMinMacOsMajor) {
      throw EmbeddingLoadException(
        '$file needs macOS $mediaPipeMinMacOsMajor.0 or newer with the '
        'MediaPipe connector (Google\'s vision library is built for macOS '
        '$mediaPipeMinMacOsMajor.0); this Mac runs macOS $macOs',
        engine: mediaPipeEngineTag,
      );
    }
    switch (config.preferredBackend) {
      case PreferredBackend.gpu:
        throw EmbeddingLoadException(
          '$file runs on the CPU with the MediaPipe connector: '
          'PreferredBackend.gpu is refused, not run on the CPU instead '
          '(Google\'s GPU path is not measured against the CPU on any '
          'platform yet)',
          engine: mediaPipeEngineTag,
        );
      case PreferredBackend.npu:
        throw EmbeddingLoadException(
          '$file has no NPU build: PreferredBackend.npu is refused',
          engine: mediaPipeEngineTag,
        );
      case PreferredBackend.cpu || null:
    }
    if (!config.supportImage) {
      throw EmbeddingLoadException(
        '$file is an image embedder: load it with '
        'getActiveEmbedder(supportImage: true)',
        engine: mediaPipeEngineTag,
      );
    }
    if (config.supportAudio) {
      throw EmbeddingLoadException(
        '$file is an image embedder and embeds no audio',
        engine: mediaPipeEngineTag,
      );
    }
    return EmbeddingPassDescriptor<MediaPipeEmbeddingConfig>(
      engineTag: mediaPipeEngineTag,
      factory: buildMediaPipeEmbeddingPass,
      config: MediaPipeEmbeddingConfig(modelPath: config.modelPath),
      activeBackend: PreferredBackend.cpu,
      host: EmbeddingPassHost.callingIsolate,
    );
  }
}

final Set<String> _installNames = {
  for (final model in MediaPipeEmbedders.all)
    for (final variant in model.variants) variant.model.installFilename,
};
