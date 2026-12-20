// Core's EmbeddingPass for an EmbeddingGemma 2 `.litertlm`, natively: the
// runtime's LiteRtLmEmbedder (lib/src/embedder/litert_lm_embedder.dart) does
// the work; this maps core's request (the task prefix goes in front of the
// text) and core's load info, and turns each runtime exception into the core
// one an app catches, under the engine tag it always carried.

import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../adapter/runtime_log_binding.dart';
import '../adapter/runtime_mapping.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;
import 'package:litertlm_dart/bindings.dart';
import 'embedder_core_errors.dart';
import 'litert_lm_embedding_common.dart';
import 'vision_budget.dart';

export 'embedder_core_errors.dart' show embedderInputOf, embedderModalityOf;

export 'package:litertlm_dart/internal_io.dart'
    show LiteRtLmEmbeddingConfig, checkLiteRtLmEmbeddingSymbols;
export 'litert_lm_embedding_common.dart'
    show
        isMediaPipeConnectorInstall,
        liteRtLmAudioFormats,
        liteRtLmEngineTag,
        liteRtLmImageFormats,
        liteRtLmMaxInputLength;

/// The pass core runs for [config].
EmbeddingPass buildLiteRtLmEmbeddingPass(LiteRtLmEmbeddingConfig config) =>
    LiteRtLmEmbeddingPass(config);

/// The runtime's audio-encoder check (`requireLiteRtLmAudioEncoder`), with
/// core's EmbeddingLoadException: describe() runs it before core closes the
/// embedder it holds.
void requireLiteRtLmAudioEncoderForCore(String modelPath) {
  try {
    requireLiteRtLmAudioEncoder(modelPath);
  } on EmbedderLoadException catch (e, st) {
    Error.throwWithStackTrace(coreEmbedderError(e), st);
  }
}

/// The runtime's container read of the vision and audio towers
/// (`readLiteRtLmMediaTowers`), with core's EmbeddingLoadException.
LiteRtLmMediaTowers readLiteRtLmMediaTowersForCore(String modelPath) {
  try {
    return readLiteRtLmMediaTowers(modelPath);
  } on EmbedderLoadException catch (e, st) {
    Error.throwWithStackTrace(coreEmbedderError(e), st);
  }
}

/// Core's [EmbeddingPass] over litertlm_dart's [lm.EmbeddingEngine], loaded
/// from the config `describe()` placed on the app's isolate.
final class LiteRtLmEmbeddingPass extends EmbeddingPass {
  LiteRtLmEmbeddingPass(
    this._config, {
    @visibleForTesting this._openBindings,
    @visibleForTesting this._allocator = calloc,
    @visibleForTesting this._clock,
  });

  final LiteRtLmEmbeddingConfig _config;
  final LiteRtLmEmbeddingBindings Function()? _openBindings;
  final Allocator _allocator;
  final DateTime Function()? _clock;
  lm.EmbeddingEngine? _engine;
  bool _loading = false;
  bool _closed = false;

  /// The engine-owned cache directory [load] created; null before.
  @visibleForTesting
  String? get cacheDir => _engine?.cacheDir;

  @override
  Future<EmbeddingPassInfo> load() => withCoreEmbedderErrors(() async {
    if (_loading || _closed) {
      throw StateError('LiteRtLmEmbeddingPass.load() runs once, before close');
    }
    _loading = true;
    bindRuntimeLogToCore();
    final engine = await createEmbeddingEngineWith(
      _config,
      openBindings: _openBindings,
      allocator: _allocator,
      clock: _clock,
    );
    if (_closed) {
      // Closed while it loaded: nobody will close this engine but us.
      await engine.close();
      throw StateError('The embedding pass was closed while it loaded.');
    }
    _engine = engine;
    final info = engine.info;
    final images = info.modalities.contains(EmbedderModality.image);
    final audio = info.modalities.contains(EmbedderModality.audio);
    return EmbeddingPassInfo(
      dimension: info.dimension,
      maxInputTokens: info.maxInputTokens,
      modalities: {for (final m in info.modalities) coreModalityOf(m)},
      imageFormats: images ? liteRtLmImageFormats : const {},
      audioFormats: audio ? liteRtLmAudioFormats : const {},
      combinedInputs: true,
      visionTokensPerImage: info.visionTokensPerImage,
      // On the NPU LiteRT-LM prepares the engine's own vision signature only.
      requestVisionTokensPerImage: requestVisionBudgets(
        info.visionTokensPerImage,
        smallestPrepared: _config.npuTarget == null
            ? smallestVisionTokenBudget
            : _config.visionTokensPerImage,
      ),
      activeBackend: info.activeBackend.toCore,
    );
  });

  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) =>
      withCoreEmbedderErrors(() async {
        final engine = _engine;
        if (engine == null || _closed) {
          throw StateError(
            'LiteRtLmEmbeddingPass.embed() needs a loaded engine',
          );
        }
        final vector = await engine.computeEmbedding([
          if (input.text case final text?)
            lm.Content.text('${taskType.prefix}$text'),
          for (final image in input.images) lm.Content.imageBytes(image),
          if (input.audio case final audio?) lm.Content.audioBytes(audio),
        ], options: embeddingOptionsOf(input));
        return List<double>.of(vector);
      });

  @override
  Future<void> close() async {
    _closed = true;
    await _engine?.close();
  }
}
