import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:llamadart/llamadart.dart' as llama;
import 'package:meta/meta.dart' show experimental;

import 'backend_config.dart';
import 'hexagon_host.dart';
import 'llama_inference_model.dart';
import 'runtime_error.dart';
import 'structured_output_platform.dart';
import 'model_location.dart'
    if (dart.library.js_interop) 'model_location_web.dart';

/// Engine loading seam for deterministic connector contract tests.
typedef _LlamaEngineLoader =
    Future<llama.LlamaEngine> Function(String path, llama.ModelParams params);

/// Resolves the projector paired with the selected model, natively or on Web.
///
/// Core has no GGUF projector install slot. The app must install/cache the
/// projector and return its local path or browser URL through this resolver.
typedef LlamaProjectorResolver =
    Future<String?> Function(
      edge.InferenceModelSpec spec,
      RuntimeConfig config,
    );

/// Returns the app-private directory holding llamadart's extracted Hexagon
/// DSP skeletons (`libggml-htp-v*.so`) and their `hexagon-assets.json`.
///
/// The connector calls it only for a load with [edge.PreferredBackend.npu],
/// at most once per process: llamadart registers one skeleton directory per
/// process and refuses another, so once this callback has returned a
/// directory every later NPU load, whichever provider asks, uses it, even
/// after a load on it failed (llamadart may already have registered it).
/// The callback must therefore return the same directory for the life of the
/// process. Only a failure of the callback itself is not kept: it reaches the
/// caller unchanged and the next NPU load calls it again. A blank directory is
/// refused with an [ArgumentError] the same way. Packaging the
/// skeletons into the APK and extracting them is the app's job; see the
/// package's `doc/platforms.md`.
@experimental
typedef LlamaHexagonAssetsDir = Future<String> Function();

/// The skeleton directory of this process (see [LlamaHexagonAssetsDir]),
/// kept once the callback has returned one.
Future<String>? _hexagonAssetsDir;

Future<String> _hexagonAssetsDirOnce(LlamaHexagonAssetsDir resolve) =>
    _hexagonAssetsDir ??= Future<String>.sync(resolve)
        .then((dir) {
          // A blank directory would otherwise be kept and fail every NPU
          // load of the process in llamadart's validation.
          if (dir.trim().isEmpty) {
            throw ArgumentError.value(
              dir,
              'hexagonAssetsDir',
              'must return the skeleton directory',
            );
          }
          return dir;
        })
        .then(
          (dir) => dir,
          onError: (Object error, StackTrace stack) {
            _hexagonAssetsDir = null;
            Error.throwWithStackTrace(error, stack);
          },
        );

/// The skeleton directory's process memo is cleared for the next test.
@visibleForTesting
void resetHexagonAssetsDirForTest() {
  _hexagonAssetsDir = null;
}

/// Registers GGUF inference with Flutter Edge AI on native and Web runtimes.
///
/// Models are selected by the declared [edge.ModelFileType.gguf] type.
final class LlamaEngineProvider implements InferenceEngineProvider {
  /// Creates a provider, optionally resolving model-specific projectors.
  ///
  /// [hexagonAssetsDir] enables [edge.PreferredBackend.npu] on Android arm64
  /// (llama.cpp on Qualcomm Hexagon HTP0, experimental); without it an NPU
  /// load is refused.
  const LlamaEngineProvider({
    this.projectorResolver,
    @experimental this.hexagonAssetsDir,
  }) : _loader = null,
       _isHexagonHost = null;

  /// Test-only injection; applications use the default constructor.
  // ignore: prefer_initializing_formals — keeps the test callback parameter readable.
  const LlamaEngineProvider._withLoader({
    required Future<llama.LlamaEngine> Function(String, llama.ModelParams)
    loader,
    this.projectorResolver,
    this.hexagonAssetsDir,
    bool Function()? isHexagonHost,
  }) : _loader = loader, // ignore: prefer_initializing_formals
       _isHexagonHost = isHexagonHost; // ignore: prefer_initializing_formals

  /// Optional engine factory for tests.
  final _LlamaEngineLoader? _loader;

  /// Application-owned projector installation and pairing policy.
  final LlamaProjectorResolver? projectorResolver;

  /// Where the app extracted the Hexagon DSP skeletons, for
  /// [edge.PreferredBackend.npu] on Android arm64 (see
  /// [LlamaHexagonAssetsDir]).
  ///
  /// An NPU load has no backend fallback, unlike LiteRT-LM's and ONNX's: it
  /// is refused when llamadart cannot take the HTP0 route, and is never
  /// retried on the CPU or GPU. `activeBackend` npu names that route, not
  /// where each tensor runs: tensors HTP0 cannot take are placed on the CPU,
  /// and llama.cpp only logs a warning. It takes text only (no image or
  /// audio input, no LoRA adapter).
  @experimental
  final LlamaHexagonAssetsDir? hexagonAssetsDir;

  /// Host seam for tests; null asks the platform.
  final bool Function()? _isHexagonHost;

  @override
  String get name => 'llamadart GGUF';
  @override
  int get priority => 0;
  @override
  bool canHandle(edge.InferenceModelSpec spec) {
    return spec.fileType == edge.ModelFileType.gguf;
  }

  @override
  Future<edge.InferenceModel> createModel(
    edge.InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    if (!canHandle(spec)) {
      throw UnsupportedError('Declare the model as ModelFileType.gguf.');
    }
    if (config.maxTokens <= 0) {
      throw ArgumentError('A positive context size is required.');
    }
    if (config.activationDataType != null ||
        config.enableSpeculativeDecoding == true ||
        (config.loraRanks?.isNotEmpty ?? false)) {
      throw UnsupportedError(
        'LiteRT activation/MTP and MediaPipe LoRA-rank controls do not map to this GGUF connector.',
      );
    }
    final npu = config.preferredBackend == edge.PreferredBackend.npu;
    if (npu) {
      if (kIsWeb || !(_isHexagonHost ?? isHexagonHost)()) {
        throw UnsupportedError(
          'The GGUF runtime runs on an NPU only on Android arm64 (Qualcomm '
          'Hexagon); select CPU or GPU here.',
        );
      }
      if (hexagonAssetsDir == null) {
        throw UnsupportedError(
          'A Hexagon NPU load needs the extracted DSP skeletons: pass '
          'hexagonAssetsDir to LlamaEngineProvider (see the package\'s '
          'doc/platforms.md, "Hexagon NPU").',
        );
      }
      if (config.supportImage ||
          config.supportAudio ||
          spec.loraSource != null) {
        throw UnsupportedError(
          'The Hexagon NPU path takes text only: no image or audio input and '
          'no LoRA adapter. Load this model on the CPU or GPU.',
        );
      }
    }
    if ((config.maxConcurrentSessions ?? 1) < 1 ||
        (config.supportImage && (config.maxNumImages ?? 1) < 1)) {
      throw ArgumentError('Session and image limits must be positive.');
    }
    if (config.preferredVisionBackend != null ||
        config.preferredAudioBackend != null) {
      throw UnsupportedError(
        'llamadart does not expose separate vision/audio encoder backend selectors.',
      );
    }
    if ((config.supportImage || config.supportAudio) &&
        projectorResolver == null) {
      throw UnsupportedError(
        'Image/audio input requires a compatible GGUF projector. Configure projectorResolver on LlamaEngineProvider.',
      );
    }
    if (kIsWeb && spec.loraSource != null) {
      throw UnsupportedError(
        'This connector does not wire Web LoRA adapters; use a native runtime or install a model without an adapter.',
      );
    }
    final location = await resolveModelLocation(spec, config);
    if (location.isEmpty) {
      throw ArgumentError(
        'A resolved local path or installed Web model URL is required.',
      );
    }
    final hexagonDir = npu
        ? await _hexagonAssetsDirOnce(hexagonAssetsDir!)
        : null;
    final device = switch (config.preferredBackend) {
      edge.PreferredBackend.cpu => llama.ComputeDevice.cpu,
      edge.PreferredBackend.gpu => llama.ComputeDevice.gpu,
      edge.PreferredBackend.npu => llama.ComputeDevice.npu,
      null => llama.ComputeDevice.auto,
    };
    String? defaultLoraPath;
    if (spec.loraSource != null) {
      final paths =
          config.artifactPaths ??
          await edge.FlutterEdgeAiPlugin.instance.modelManager
              .getModelFilePaths(spec);
      defaultLoraPath = paths?[spec.files[1].prefsKey];
      if (defaultLoraPath == null) {
        throw StateError(
          'Install the LoRA companion before loading this model.',
        );
      }
    }
    final params = llama.ModelParams(
      contextSize: config.maxTokens,
      loras: [
        if (defaultLoraPath != null)
          llama.LoraAdapterConfig.source(
            llama.ModelSource.path(defaultLoraPath),
          ),
      ],
      device: device,
      gpuLayers: device == llama.ComputeDevice.cpu
          ? 0
          : llama.ModelParams.maxGpuLayers,
      hexagonAssetsDir: hexagonDir,
    );
    final llama.LlamaEngine engine;
    try {
      engine = await (_loader ?? _loadGgufEngine)(location, params);
    } catch (error, stack) {
      // The SDK uses the same load exception for corrupt weights and OOM.
      // Preserve it so Genkit can classify a resource failure for fallback.
      final mapped =
          error is llama.LlamaModelException &&
              error is! llama.LlamaModelFormatException
          ? error
          : runtimeError(error);
      Error.throwWithStackTrace(mapped, stack);
    }
    try {
      if (engine.runtime != llama.LlamaRuntime.llamaCpp) {
        throw UnsupportedError('GGUF must resolve to the llama.cpp runtime.');
      }
      if (config.supportImage || config.supportAudio) {
        final projector = await projectorResolver!(spec, config);
        if (projector == null) {
          throw UnsupportedError('No projector is paired with this model.');
        }
        if (projector.trim().isEmpty) {
          throw ArgumentError('Projector location must be nonempty.');
        }
        final uri = Uri.tryParse(projector);
        final windowsPath = RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(projector);
        if (kIsWeb &&
                (uri == null ||
                    !['http', 'https', 'blob'].contains(uri.scheme)) ||
            !kIsWeb && uri != null && uri.hasScheme && !windowsPath) {
          throw ArgumentError(
            kIsWeb
                ? 'Return an HTTP(S) or cached blob projector URL.'
                : 'Return an installed local projector path.',
          );
        }
        final source = llama.ModelSource.path(projector);
        await engine.loadMultimodalProjectorSource(source);
        final capabilities = await engine.capabilities;
        if (config.supportImage && !capabilities.supportsVision ||
            config.supportAudio && !capabilities.supportsAudio) {
          throw UnsupportedError(
            'The loaded projector does not report the requested vision/audio capability.',
          );
        }
      }
      var backendName = await engine.getBackendName();
      // The Web bridge's name lists available devices. In the published SDK,
      // isGpuSupported queries the loaded bridge's isGpuActive flag instead.
      if (kIsWeb && backendName.toLowerCase().contains('webgpu')) {
        backendName = await engine.isGpuSupported() ? 'WebGPU' : 'WASM';
      }
      final contextSize = await engine.getContextSize();
      if (contextSize < config.maxTokens) {
        throw StateError(
          'Requested ${config.maxTokens} context tokens, but the runtime loaded $contextSize. Request a smaller context explicitly.',
        );
      }
      final activeBackend = resolveBackend(
        backendName,
        config.preferredBackend,
        loadReport: npu ? await engine.getLoadReport() : null,
      );
      final (:structuredOutput, :thinkingBudget) = await _generationSupport(
        engine,
        activeBackend,
      );
      return LlamaInferenceModel(
        engine: engine,
        modelType: spec.modelType,
        maxTokens: contextSize,
        activeBackend: activeBackend,
        structuredOutput: structuredOutput,
        supportsThinkingTokenBudget: thinkingBudget,
        supportImage: config.supportImage,
        supportAudio: config.supportAudio,
        maxNumImages: config.maxNumImages,
        maxConcurrentSessions: config.maxConcurrentSessions,
        defaultLoraPath: defaultLoraPath,
      );
    } catch (error, stack) {
      try {
        await engine.dispose();
      } catch (cleanup, cleanupStack) {
        // Printed in release too: a runtime left loaded holds its memory and,
        // on the NPU, its HTP0 session.
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: disposing the GGUF runtime after a '
          'failed load ($error) failed: $cleanup\n$cleanupStack',
        );
      }
      Error.throwWithStackTrace(runtimeError(error), stack);
    }
  }
}

/// What the runtime of [engine] applies beyond plain sampling: a thinking
/// budget, and what a response format may ask of it on [backend] (see
/// [_structuredOutputSupport]). Nothing when its capabilities cannot be read.
Future<({edge.StructuredOutputSupport structuredOutput, bool thinkingBudget})>
_generationSupport(
  llama.LlamaEngine engine,
  edge.PreferredBackend? backend,
) async {
  final llama.LlamaEngineCapabilities capabilities;
  try {
    capabilities = await engine.capabilities;
  } catch (error) {
    // Printed in release too: it is why the model refuses a thinking budget.
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: reading the GGUF runtime capabilities failed '
      '($error): this model refuses thinkingTokenBudget and response formats.',
    );
    return (
      structuredOutput: edge.StructuredOutputSupport.none(
        'Reading the GGUF runtime capabilities failed ($error), so no response '
        'format is enforced on this model.',
      ),
      thinkingBudget: false,
    );
  }
  return (
    structuredOutput: _structuredOutputSupport(capabilities, backend),
    thinkingBudget: capabilities.supportsThinkingBudget,
  );
}

/// What a response format may ask of a runtime with [capabilities] loaded on
/// [backend]: the whole dialect where llamadart applies its grammar constraint
/// and the host and backend have run, nothing elsewhere. The schemas inside
/// the dialect that llamadart's converter refuses are refused per format
/// (`LlamaInferenceModel.engineRefusalFor`).
edge.StructuredOutputSupport _structuredOutputSupport(
  llama.LlamaEngineCapabilities capabilities,
  edge.PreferredBackend? backend,
) {
  if (!capabilities.supportsStructuredOutput || !capabilities.supportsGrammar) {
    return const edge.StructuredOutputSupport.none(
      'This GGUF runtime does not report grammar-constrained decoding.',
    );
  }
  final refusal = structuredOutputHostRefusal(backend);
  if (refusal != null) return edge.StructuredOutputSupport.none(refusal);
  return const edge.StructuredOutputSupport(
    keywords: edge.ResponseFormat.dialect,
  );
}

/// Loads GGUF with an explicit format, including installed extensionless blob URLs.
Future<llama.LlamaEngine> _loadGgufEngine(
  String location,
  llama.ModelParams params,
) => llama.LlamaEngine.load(
  llama.LlamaModel(
    llama.ModelSource.path(location, format: llama.ModelFormat.gguf),
  ),
  params: params,
);

/// Internal injection seam for connector tests; not exported by the package.
@visibleForTesting
LlamaEngineProvider createLlamaProviderForTest({
  required Future<llama.LlamaEngine> Function(String, llama.ModelParams) loader,
  LlamaProjectorResolver? projectorResolver,
  LlamaHexagonAssetsDir? hexagonAssetsDir,
  bool Function()? isHexagonHost,
}) => LlamaEngineProvider._withLoader(
  loader: loader,
  projectorResolver: projectorResolver,
  hexagonAssetsDir: hexagonAssetsDir,
  isHexagonHost: isHexagonHost,
);
