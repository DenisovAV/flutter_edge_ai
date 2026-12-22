// What an EmbeddingGemma 2 `EmbeddingEngine` loads and takes, shared by both
// arms.

import 'dart:typed_data' show Uint8List;

import 'package:meta/meta.dart' show immutable;

import '../embedder/embedder_types.dart';
import '../runtime/types.dart' show ActivationDataType;
import 'backend.dart';
import 'message.dart';

/// What an `EmbeddingEngine` loads, and on what: LiteRT-LM's Kotlin and
/// Swift `EmbeddingEngineConfig`.
///
/// Kotlin's `modelFd` (an Android file descriptor in place of [modelPath]) is
/// not here: LiteRT-LM's C API creates embedding settings from a path only,
/// and the bundle's NPU stamp and towers are read from the file by path
/// before the engine exists.
@immutable
final class EmbeddingEngineConfig {
  /// Throws [ArgumentError] for a [maxInputLength] below 1, a negative
  /// [minVisionTokensPerImage], or one that
  /// exceeds [visionTokensPerImage] (defaulting to 140 when unset).
  EmbeddingEngineConfig({
    required this.modelPath,
    this.cacheDir,
    this.backend,
    this.visionBackend,
    this.audioBackend,
    this.visionTokensPerImage,
    this.minVisionTokensPerImage,
    this.requireWeightCache = false,
    this.maxInputLength,
    this.activationDataType,
  }) {
    if (maxInputLength case final length? when length < 1) {
      throw ArgumentError.value(length, 'maxInputLength', 'must be 1 or more');
    }
    if (minVisionTokensPerImage case final minTokens? when minTokens < 0) {
      throw ArgumentError.value(
        minTokens,
        'minVisionTokensPerImage',
        'must be 0 or more',
      );
    }
    final effectiveMax = visionTokensPerImage ?? 140;
    if (minVisionTokensPerImage != null &&
        minVisionTokensPerImage! > effectiveMax) {
      throw ArgumentError(
        'minVisionTokensPerImage ($minVisionTokensPerImage) must be <= '
        'visionTokensPerImage ($effectiveMax).',
      );
    }
  }

  /// The EmbeddingGemma 2 `.litertlm` bundle. On the web: a URL the page can
  /// fetch (`blob:`, `https:`).
  final String modelPath;

  /// Where the engine keeps one weight-cache directory per bundle copy. Use a
  /// directory that is not backed up; a purged cache is rebuilt at the next
  /// load. Natively it is required: `EmbeddingEngine.create` refuses a null
  /// one with an [ArgumentError]. On the web the runtime keeps no weight
  /// cache, and a given one is refused, as `EngineConfig.cacheDir` is.
  final String? cacheDir;

  /// The text tower's backend; null uses the platform default ([Backend.cpu]
  /// natively, [Backend.gpu] on the web).
  final Backend? backend;

  /// Null: images are not taken. Set: they are, and a bundle without a vision
  /// tower is refused. Natively the vision tower runs on the NPU beside an
  /// NPU text tower, on the CPU or (macOS arm64, where it was measured) the
  /// GPU beside a GPU text tower, and on the CPU otherwise; any other backend
  /// is refused. On the web it runs on the text tower's backend, and another
  /// is refused.
  final Backend? visionBackend;

  /// Null: audio is not taken. Set: it is, and a bundle without an audio
  /// tower is refused. Natively the audio tower runs on the CPU, except on a
  /// bundle that compiles it for the NPU alone (the Apple Core AI 740m),
  /// where it runs on the NPU with the text tower; another backend is
  /// refused. On the
  /// web on [Backend.gpu] (measured some 65 times faster than its WebAssembly
  /// CPU path) or [Backend.cpu].
  final Backend? audioBackend;

  /// Vision tokens per image: 140 (null) or 70.
  final int? visionTokensPerImage;

  /// Smallest vision signature to prepare, in tokens per image: a request may
  /// then ask for any budget from it up to [visionTokensPerImage]. 0 prepares
  /// every signature up to [visionTokensPerImage]. Null prepares all of them
  /// on the CPU and the GPU, and only the engine's own on the NPU and on the
  /// web.
  final int? minVisionTokensPerImage;

  /// Refuse a load that leaves no real weight cache behind, instead of
  /// warning. Native only: the web keeps no weight cache, and `true` is
  /// refused there. Checked on the CPU (XNNPack's caches); on the GPU (ML
  /// Drift's caches of the text tower, and of the vision tower when it runs
  /// there, `visionBackend: gpu`; a tower beside them on the CPU as on the
  /// CPU); on the NPU only for an audio tower that runs on the CPU (a
  /// per-SoC 740m). A tower on the NPU writes no cache this can check, so
  /// the Apple Core AI 740m, whose towers all run on the NPU, is loaded
  /// under the flag with nothing checked, as an NPU load without an audio
  /// tower is.
  final bool requireWeightCache;

  /// The longest text input the engine must take, in tokens (Kotlin's and
  /// Swift's `maxInputLength`). Null is 1024 (the largest signature when a
  /// bundle has none that long). The engine prepares the bundle's text
  /// signatures up to the smallest one at or above it, and that signature is
  /// its limit (`info.maxInputTokens`): an input over it is refused with an
  /// [EmbedderInputTooLongException], never truncated. Natively a length
  /// above the bundle's largest signature is refused at load (LiteRT-LM
  /// refuses it). Memory grows with the signature: one 8192-token input
  /// peaked at +10.25 GB.
  final int? maxInputLength;

  /// The activation type of the text tower and, when there is one, the
  /// vision tower (Kotlin's `EmbeddingEngineConfig.activationDataType`;
  /// Swift has none). Null keeps the bundle's preferred type. Only the GPU
  /// reads it: on the CPU and the NPU it has no effect (logged). On the GPU
  /// the 270m measured, over the ten golden texts on Metal (native-v0.20.0),
  /// a minimum cosine to the CPU of 0.99937 at float32 and 0.99696 at
  /// float16, the bundle's own; int16 and int8 ran as float16 (the same
  /// vectors) and are refused there with an [ArgumentError]. Refused on the
  /// web, whose `EmbeddingEngine` takes none.
  final ActivationDataType? activationDataType;
}

/// [contents] as one embedder request: at most one text part, any image
/// parts and at most one audio part. Throws [ArgumentError] for contents an
/// engine of [modalities] does not take ([checkEmbeddingRequest]).
EmbedderInput embedderInputOfContents(
  List<Content> contents,
  Set<EmbedderModality> modalities,
) {
  String? text;
  final images = <Uint8List>[];
  Uint8List? audio;
  for (final part in contents) {
    switch (part) {
      case TextContent(text: final t):
        if (text != null) {
          throw ArgumentError.value(contents, 'contents', 'has two texts');
        }
        text = t;
      case ImageBytesContent(:final bytes):
        images.add(bytes);
      case AudioBytesContent(:final bytes):
        if (audio != null) {
          throw ArgumentError.value(contents, 'contents', 'has two audios');
        }
        audio = bytes;
      case ImageFileContent() ||
          AudioFileContent() ||
          VideoFramesContent() ||
          ToolResponseContent():
        throw ArgumentError.value(
          part,
          'contents',
          'an embedding takes text, image bytes and audio bytes',
        );
    }
  }
  checkEmbeddingRequest(
    contents,
    modalities: modalities,
    hasText: text != null,
    hasImages: images.isNotEmpty,
    hasAudio: audio != null,
  );
  return EmbedderInput(text: text, images: images, audio: audio);
}

/// Refuses, as an [ArgumentError], [contents] with no part, or with images
/// or audio an engine of [modalities] was not loaded for.
void checkEmbeddingRequest(
  List<Content> contents, {
  required Set<EmbedderModality> modalities,
  required bool hasText,
  required bool hasImages,
  required bool hasAudio,
}) {
  if (!hasText && !hasImages && !hasAudio) {
    throw ArgumentError.value(contents, 'contents', 'has nothing to embed');
  }
  if (hasImages && !modalities.contains(EmbedderModality.image)) {
    throw ArgumentError.value(
      contents,
      'contents',
      'has images; load with visionBackend to embed them',
    );
  }
  if (hasAudio && !modalities.contains(EmbedderModality.audio)) {
    throw ArgumentError.value(
      contents,
      'contents',
      'has audio; load with audioBackend to embed it',
    );
  }
}
