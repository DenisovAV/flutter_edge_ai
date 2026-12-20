// LiteRT embedding backend — web arm. Core hosts what it describes inline on
// the page. Two passes, chosen by the installed file's name (on the web the
// path core resolves is a URL, not a file name):
// - a `.litertlm` bundle (EmbeddingGemma 2: text, images and audio, alone or
//   combined) → the `@litert-lm/core` EmbeddingEngine pass, which needs
//   the page's module script to hand over the module (`window.litertLm = m;`);
// - a two-file spec (EmbeddingGemma 1 `.tflite` + tokenizer) → the LiteRT.js
//   pass over the bundle in this package's `web/`.
// Unlike the native arm it never asks core's tokenizer registry: tokenization
// happens inside the runtime (the `.litertlm` bundle's own tokenizer, or the
// LiteRT.js bundle's `sentencepiece.js`), not in Dart.

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/engine_web.dart' show resolveWebModelUrl;

import '../catalog/litert_catalog.dart' show LiteRtEmbedders;
import 'litert_lm_embedding_common.dart';
import 'vision_budget.dart';
import 'weight_cache_notice.dart';
import 'web/litert_js_embedding_pass.dart';
import 'package:litertlm_dart/internal_web.dart'
    show
        EmbedderModality,
        LiteRtLmWebEmbedderConfig,
        WindowLiteRtLmWebRuntime,
        requireLiteRtLmWebAudioEncoderFor;

import 'embedder_core_errors.dart';
import 'web/litert_lm_web_embedding_pass.dart';
import 'web/litert_web_embeddings.dart'
    show WindowLiteRtJsBundle, revokeObjectUrl;

/// LiteRT embedding backend, web: EmbeddingGemma 2 `.litertlm` bundles (text,
/// images on a bundle with a vision encoder, audio on a bundle with an audio
/// encoder, and combinations of them in one vector) through
/// `@litert-lm/core`'s EmbeddingEngine on WebGPU — a browser without WebGPU is
/// refused with `EmbeddingLoadException`, as there is no CPU path for these
/// bundles in `@litert-lm/core` — and EmbeddingGemma 1 `.tflite` through
/// LiteRT.js.
final class LiteRtEmbeddingBackend extends EmbeddingBackendProvider
    implements ModelCatalogSource {
  /// The embedding models this backend runs, pinned to Hugging Face
  /// commits: [LiteRtEmbedders.catalog]. `FlutterEdgeAi.catalog` includes it
  /// once the backend is passed to `initialize`.
  @override
  ModelCatalog get modelCatalog => LiteRtEmbedders.catalog;

  /// [visionTokensPerImage] is how many vision tokens an EmbeddingGemma 2
  /// image gets: 140 (the default) or 70; any other value is refused with
  /// `EmbeddingLoadException` when a model loads. The same parameter as the
  /// native arm, so one registration compiles everywhere.
  ///
  /// [requireWeightCache] (flutter_edge_ai_litertlm 1.14.0) is accepted for
  /// the same reason and does not apply: the web keeps no weight cache to
  /// require. The bundle sits in the browser's storage and the engine builds
  /// its weights at every load, so a load is never short of a cache it should
  /// have written. A debug build says so once.
  const LiteRtEmbeddingBackend({
    this._visionTokensPerImage = 140,
    this._requireWeightCache = false,
  });

  final int _visionTokensPerImage;

  /// Kept only to say, once, that it does not apply here.
  final bool _requireWeightCache;

  @override
  String get name => 'LiteRT Embedding';

  @override
  int get priority => 0;

  /// A two-file spec (model + tokenizer), or a `.litertlm` bundle — the same
  /// rule as the native arm.
  @override
  bool canHandle(EmbeddingModelSpec spec) =>
      !isMediaPipeConnectorInstall(spec) &&
      (spec.tokenizerSource != null ||
          isLiteRtLmFilename(spec.files.first.filename));

  /// A `.tflite` embedder (EmbeddingGemma 1, Gecko) needs its tokenizer
  /// file; a `.litertlm` bundle carries its own. Decided by the installed
  /// file name, as core's rule does.
  // EmbeddingBackendProvider.needsTokenizerFile arrives in flutter_edge_ai
  // 2.9.0; core 2.8.0 never calls it.
  @override
  // ignore: override_on_non_overriding_member
  bool needsTokenizerFile(EmbeddingModelSpec spec) =>
      !isLiteRtLmFilename(spec.files.first.filename);

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async {
    final fileName = spec.files.first.filename;
    final bundle = isLiteRtLmFilename(fileName);
    // Wherever it is used: a misconfigured backend fails at its first load,
    // not on the day the first image arrives.
    checkVisionTokensPerImage(
      _visionTokensPerImage,
      engine: bundle ? liteRtLmEngineTag : liteRtJsEngine,
    );
    if (bundle != spec.isSelfContained) {
      throw EmbeddingLoadException(
        'identity corrupt: the active embedder ${spec.name} installs '
        '$fileName, which ${bundle ? 'is' : 'is not'} a .litertlm bundle, '
        'while its spec ${spec.isSelfContained ? 'carries no' : 'names a'} '
        'tokenizer. Install the embedder again.',
        engine: bundle ? liteRtLmEngineTag : liteRtJsEngine,
      );
    }
    if (_requireWeightCache) {
      noticeRequireWeightCacheNotApplied('the web keeps no weight cache');
    }
    if (bundle) {
      return _describeBundle(config, fileName, _visionTokensPerImage);
    }
    if (config.supportImage || config.supportAudio) {
      throw EmbeddingLoadException(
        '${spec.files.first.filename} is a text-only model',
        engine: liteRtJsEngine,
      );
    }
    final tokenizerPath =
        config.tokenizerPath ??
        (throw EmbeddingLoadException(
          'identity corrupt: the active embedder ${spec.name} names a '
          'tokenizer, but core resolved no tokenizer path for it. Install the '
          'embedder again.',
          engine: liteRtJsEngine,
        ));
    return EmbeddingPassDescriptor<LiteRtJsEmbeddingConfig>(
      engineTag: liteRtJsEngine,
      factory: buildLiteRtJsEmbeddingPass,
      config: LiteRtJsEmbeddingConfig(
        modelPath: config.modelPath,
        tokenizerPath: tokenizerPath,
        bundle: const WindowLiteRtJsBundle(),
        // Under WebStorageMode.streaming both paths are `opfs://`; the pass
        // resolves each to a `blob:` URL before the bundle fetches it.
        resolveUrl: resolveWebModelUrl,
        revokeUrl: revokeObjectUrl,
      ),
      // The runtime picks the accelerator itself and the answer does not
      // exist until it has run; the bundle reports it through
      // `window.getLiteRtEmbeddingAccelerator()`. Null = unknown, never CPU.
      activeBackend: null,
    );
  }
}

/// A `.litertlm` embedding bundle (EmbeddingGemma 2) on the web. Declared
/// audio on a bundle without an audio encoder (the 270m, the 440m) is refused
/// here, from the container header — a few KB of the installed file, read
/// through the page's `fetch()` — as natively: core calls describe() before
/// it closes the embedder it holds, so that embedder keeps working. Declared
/// images on a bundle without a vision encoder (the 270m) are refused from
/// the same header when the pass loads, before any engine exists.
Future<EmbeddingPassDescriptor<LiteRtLmWebEmbedderConfig>> _describeBundle(
  RuntimeConfig config,
  String fileName,
  int visionTokensPerImage,
) async {
  // An EmbeddingGemma 2 NPU bundle needs a native dispatch; asked for here it
  // is refused, never run elsewhere.
  if (config.preferredBackend == PreferredBackend.npu) {
    throw EmbeddingLoadException(
      liteRtLmWebNpuRefusal,
      engine: liteRtLmEngineTag,
    );
  }
  final passConfig = LiteRtLmWebEmbedderConfig(
    modelPath: config.modelPath,
    fileName: fileName,
    runtime: const WindowLiteRtLmWebRuntime(),
    // Under WebStorageMode.streaming the path is `opfs://`; the pass
    // resolves it to a `blob:` URL before the engine fetches it.
    resolveUrl: resolveWebModelUrl,
    revokeUrl: revokeObjectUrl,
    declaredMedia: {
      if (config.supportImage) EmbedderModality.image,
      if (config.supportAudio) EmbedderModality.audio,
    },
    visionTokensPerImage: visionTokensPerImage,
    // Natively every smaller signature is prepared; the web runtime prepares
    // only the engine's own unless asked.
    minVisionTokensPerImage: config.supportImage
        ? smallestVisionTokenBudget
        : null,
  );
  if (config.supportAudio) {
    await withCoreEmbedderErrors(
      () => requireLiteRtLmWebAudioEncoderFor(passConfig),
    );
  }
  return EmbeddingPassDescriptor<LiteRtLmWebEmbedderConfig>(
    engineTag: liteRtLmEngineTag,
    factory: buildLiteRtLmWebEmbeddingPass,
    config: passConfig,
    // The pass asks for the GPU (WebGPU) backend by name, for the text tower
    // and the vision and audio towers alike, and refuses a page without
    // WebGPU rather than fall back — so this is known, unlike LiteRT.js,
    // which picks its own accelerator.
    activeBackend: PreferredBackend.gpu,
  );
}
