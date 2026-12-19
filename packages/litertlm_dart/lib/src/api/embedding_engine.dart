// LiteRT-LM's Kotlin/Swift `EmbeddingEngine` for EmbeddingGemma 2 `.litertlm`
// bundles: text, images, audio, or all three in one vector, on the CPU, the
// GPU (where measured) or a per-SoC bundle's NPU, over the runtime's
// LiteRtLmEmbedder.

import 'dart:ffi' show Allocator;
import 'dart:typed_data' show Float32List;

import 'package:ffi/ffi.dart' show calloc;

import '../bundle/litertlm_bundle_info.dart' show NpuStamp, npuVendorOf;
import '../bundle/litertlm_npu_target.dart' show readLiteRtLmNpuTarget;
import '../embedder/embedder_constants.dart'
    show liteRtLmDefaultVisionTokensPerImage;
import '../embedder/embedder_types.dart';
import '../embedder/litert_lm_embedder.dart';
import '../ffi/litert_lm_embedding_bindings.dart'
    show LiteRtLmEmbeddingBindings;
import '../ffi/backend_preference.dart' show activationDataTypeWireValue;
import '../ffi/npu_vendor_host.dart';
import '../runtime/native_hosts.dart'
    show
        LiteRtLmEg2Bundle,
        liteRtLmEmbeddingGpuAbis,
        liteRtLmEmbeddingGpuMeasured,
        liteRtLmEmbeddingGpuRefusedAbis,
        liteRtLmEmbeddingGpuVisionAbis;
import '../runtime/npu_stacks.dart' show NpuStack, embeddingGemma2NpuMeasured;
import '../runtime/runtime_log.dart' show runtimeLog;
import '../bundle/litertlm_bundle_info.dart' show LiteRtLmBundleException;
import 'dart:io' show FileSystemException;
import '../runtime/types.dart' show ActivationDataType, BackendKind;
import 'backend.dart';
import 'engine.dart' show currentEngineHost;
import 'embedding_engine_config.dart';
import 'message.dart';

export 'embedding_engine_config.dart';

/// An EmbeddingGemma 2 model, loaded.
final class EmbeddingEngine {
  EmbeddingEngine._(this._embedder, this.info);

  final LiteRtLmEmbedder _embedder;

  /// The dimension, the input limit, the modalities and the backend that
  /// loaded.
  final EmbedderInfo info;

  /// Loads [config.modelPath]. Throws [EmbedderLoadException] for a bundle
  /// that cannot run as asked (never moved to another backend: vectors of an
  /// NPU bundle and of the generic one live in different spaces).
  static Future<EmbeddingEngine> create(EmbeddingEngineConfig config) async =>
      createEmbeddingEngineWith(await embedderConfigFor(config));

  /// The engine's own cache directory, once loaded.
  String? get cacheDir => _embedder.cacheDir;

  bool _closed = false;

  /// The embedding of [contents]: at most one text part (its task prefix
  /// already in front), any image parts and at most one audio part, one
  /// vector for all of them, computed with [options] (Kotlin's
  /// `computeEmbedding(contents, options)`, Swift's
  /// `computeEmbedding(contents:options:)`). Throws
  /// [EmbedderInputTooLongException] for an input over the limit (never
  /// truncated), [ArgumentError] for contents it does not take (none, two
  /// texts, images or audio the engine was not loaded for) or [options] it
  /// cannot apply, and [StateError] after [close].
  Future<Float32List> computeEmbedding(
    List<Content> contents, {
    EmbeddingOptions options = const EmbeddingOptions(),
  }) async {
    if (_closed) throw StateError('The embedding engine is closed.');
    final input = embedderInputOfContents(contents, info.modalities);
    final vector = await _embedder.embed(input, options: options);
    return Float32List.fromList(vector);
  }

  /// Deletes the engine.
  Future<void> close() {
    _closed = true;
    return _embedder.close();
  }
}

/// Where [config] runs, as the embedder's own config: the bundle's NPU
/// stamp, read from its bytes, decides; nothing moves to another backend on
/// its own.
Future<LiteRtLmEmbeddingConfig> embedderConfigFor(
  EmbeddingEngineConfig config,
) async {
  final cacheBase =
      config.cacheDir ??
      (throw ArgumentError.value(
        null,
        'cacheDir',
        'is required natively: the directory the engine keeps its weight '
            'caches in (one that is not backed up)',
      ));
  final backend = config.backend ?? const Backend.cpu();
  if (backend case CpuBackend(
    :final threadCount?,
  ) when threadCount < 1) {
    throw ArgumentError.value(threadCount, 'threadCount', 'must be 1 or more');
  }
  final path = config.modelPath;
  final file = path.split(RegExp(r'[/\\]')).last;
  Never refuse(String message) => throw EmbedderLoadException(message);
  // A file that cannot be read is a load failure, as every refusal here.
  Future<T> read<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on EmbedderLoadException {
      rethrow;
    } on Object catch (e) {
      if (e is! FileSystemException &&
          e is! FormatException &&
          e is! RangeError &&
          e is! LiteRtLmBundleException) {
        rethrow;
      }
      throw EmbedderLoadException(
        '$file is not a readable .litertlm bundle: $e',
        cause: e,
      );
    }
  }

  final target = await read(() => readLiteRtLmNpuTarget(path));
  final abi = currentEngineHost.abi;
  var gpu = false;
  String? dispatchDir;
  NpuStamp? npuTarget;
  switch (backend) {
    case CpuBackend():
      if (target != null) {
        refuse('$file is compiled for the $target NPU and runs only there.');
      }
    case GpuBackend():
      if (target != null) {
        refuse('$file is compiled for the $target NPU and runs only there.');
      }
      if (liteRtLmEmbeddingGpuRefusedAbis.contains(abi)) {
        refuse(
          "EmbeddingGemma 2 on the GPU ends the process on $abi with this "
          "release's native libraries; load $file on the CPU.",
        );
      }
      // Never moved to the CPU: the GPU is honoured where it was measured,
      // for the bundles that ran there, and refused elsewhere.
      if (!liteRtLmEmbeddingGpuAbis.contains(abi)) {
        refuse(
          'EmbeddingGemma 2 runs on the GPU on '
          '${liteRtLmEmbeddingGpuAbis.join(', ')} only, and this is $abi; '
          'load $file on the CPU.',
        );
      }
      final towers = await read(() async => readLiteRtLmMediaTowers(path));
      final bundle = LiteRtLmEg2Bundle.of(
        vision: towers.vision,
        audio: towers.audio,
      );
      final measured = liteRtLmEmbeddingGpuMeasured[abi] ?? const {};
      if (!measured.contains(bundle)) {
        refuse(
          'EmbeddingGemma 2 on the GPU on $abi has run with '
          '${measured.map((b) => b.label).join(' and ')} only; $file is '
          '${bundle.label}, not run on this GPU yet. Load it on the CPU.',
        );
      }
      if (config.visionBackend != null && !towers.vision) {
        refuse('$file has no vision tower: it takes no images.');
      }
      // Integer activations on the GPU: the text tower runs them at float16
      // (the 270m on Metal, native-v0.20.0: every vector of the ten golden
      // texts equal to float16's, max abs diff 0), so the type asked for is
      // refused rather than run as another.
      final asked = config.activationDataType;
      if (asked == ActivationDataType.int16 ||
          asked == ActivationDataType.int8) {
        throw ArgumentError.value(
          asked,
          'activationDataType',
          '${asked!.name} on the GPU: EmbeddingGemma 2 runs it at float16 '
              '(measured on Metal with native-v0.20.0: the same vectors as '
              'float16). Use ActivationDataType.float16 or float32',
        );
      }
      gpu = true;
    case final NpuBackend npu:
      final dir = npu.dispatchDir;
      if (target == null) {
        refuse(
          '$file is the generic EmbeddingGemma 2 bundle: it has no NPU graph '
          "and runs on the CPU only. Load the bundle compiled for this "
          "device's SoC to embed on the NPU.",
        );
      }
      final vendor = npuVendorOf(target);
      if (vendor == null || !NpuStack.forAbi(abi).contains(vendor)) {
        refuse(
          '$file is compiled for the $target NPU, which no dispatch on $abi '
          'runs.',
        );
      }
      // Apple Core AI and NVIDIA TensorRT-RTX have run LLMs only: an
      // EmbeddingGemma 2 bundle there is refused until a run measures it, as
      // an unmeasured GPU host is.
      if (!embeddingGemma2NpuMeasured(vendor)) {
        refuse(
          '$file is compiled for the $target NPU. EmbeddingGemma 2 on the '
          '${vendor.label} NPU has not been run, so it is refused rather than '
          'run unmeasured; load the generic bundle on the CPU or the GPU.',
        );
      }
      npuTarget = target;
      // The stack and the device are checked as for Engine.create, a
      // prepared directory or not; the directory only replaces the one the
      // host would prepare.
      final host = npuHostWithDispatchDir(
        currentEngineHost.npuHost(npuPlatformOf(npu)),
        dir,
      );
      if (await chooseNpuVendor(target: target, host: host) case NpuRefused(
        :final reason,
      )) {
        refuse('$file needs the $target NPU, and $reason.');
      }
      // A caller's directory comes back from the wrapping host, under the
      // same one-vendor guard.
      dispatchDir = await host.prepareDispatchDir(vendor);
  }
  if (config.activationDataType case final type? when !gpu) {
    runtimeLog(
      '[EmbeddingEngine] activationDataType (${type.name}) has no effect: '
      '$file runs on the ${backendKindOf(backend).name.toUpperCase()}, and '
      'only the GPU executor reads it.',
    );
  }
  // The towers run where the bundle puts them: vision on the NPU beside an
  // NPU text tower and on the CPU otherwise, or on the GPU beside a GPU text
  // tower where that ran (liteRtLmEmbeddingGpuVisionAbis); audio on the CPU
  // (LiteRT-LM's generic and per-SoC EG2 audio encoders are compiled for the
  // CPU and the GPU, and its GPU is not measured), or on the NPU beside an
  // NPU text tower when the bundle declares its audio encoder for the NPU
  // alone (the Apple Core AI 740m, whose encoders refuse a CPU backend).
  // Another backend is refused, never moved. The container's declared
  // backend_constraint decides, never the file name.
  final textKind = backendKindOf(backend);
  final onAccelerator = gpu || npuTarget != null;
  final towers = onAccelerator
      ? await read(() async => readLiteRtLmMediaTowers(path))
      : liteRtLmNoMediaTowers;
  final visionOnGpu =
      gpu &&
      liteRtLmEmbeddingGpuVisionAbis.contains(abi) &&
      config.visionBackend is GpuBackend;
  final visionKind = switch (textKind) {
    BackendKind.npu => BackendKind.npu,
    _ when visionOnGpu => BackendKind.gpu,
    _ => BackendKind.cpu,
  };
  if (config.visionBackend case final vision?
      when backendKindOf(vision) != visionKind) {
    final gpuHere = gpu && liteRtLmEmbeddingGpuVisionAbis.contains(abi);
    refuse(
      "$file's vision tower runs on the ${visionKind.name.toUpperCase()} "
      'beside a ${textKind.name.toUpperCase()} text tower, not on the '
      '${backendKindOf(vision).name.toUpperCase()}'
      '${backendKindOf(vision) == BackendKind.gpu && gpu ? ' (the GPU vision tower has run on ${liteRtLmEmbeddingGpuVisionAbis.join(', ')} only, and this is $abi)' : ''}: '
      'pass visionBackend: Backend.${visionKind.name}()'
      '${gpuHere ? ' or Backend.gpu()' : ''}.',
    );
  }
  final audioOnNpu = npuTarget != null && towers.audioOnNpuOnly;
  final audioKind = audioOnNpu ? BackendKind.npu : BackendKind.cpu;
  if (config.audioBackend case final audio?
      when backendKindOf(audio) != audioKind) {
    refuse(
      "$file's audio tower runs on the ${audioKind.name.toUpperCase()} "
      '${audioOnNpu ? 'only (the bundle compiles it for the NPU alone)' : 'only'}, '
      'not on the ${backendKindOf(audio).name.toUpperCase()}: pass '
      'audioBackend: Backend.${audioKind.name}().',
    );
  }
  final declared = {
    if (config.visionBackend != null) EmbedderModality.image,
    if (config.audioBackend != null) EmbedderModality.audio,
  };
  return LiteRtLmEmbeddingConfig(
    modelPath: path,
    cacheBase: cacheBase,
    declaredMedia: declared,
    numThreads: switch (backend) {
      CpuBackend(:final threadCount) => threadCount,
      _ => null,
    },
    visionTokensPerImage:
        config.visionTokensPerImage ?? liteRtLmDefaultVisionTokensPerImage,
    minVisionTokensPerImage: config.minVisionTokensPerImage,
    requireWeightCache: config.requireWeightCache,
    maxInputLength: config.maxInputLength,
    activationDataType: activationDataTypeWireValue(config.activationDataType),
    npuTarget: npuTarget,
    npuDispatchDir: dispatchDir,
    gpu: gpu,
    visionTowerOnCpu: gpu && towers.vision && !visionOnGpu,
    audioTowerOnCpu: onAccelerator && towers.audio && !audioOnNpu,
    audioTowerOnNpu: audioOnNpu && towers.audio,
  );
}

/// An [EmbeddingEngine] over the embedder config [config], already placed:
/// for a caller that decides the placement itself, on another isolate (the
/// Flutter adapter places on the app's isolate, where the platform channel
/// that prepares an Android NPU dispatch directory is, and loads on a worker).
/// [openBindings], [allocator] and [clock] are for tests.
Future<EmbeddingEngine> createEmbeddingEngineWith(
  LiteRtLmEmbeddingConfig config, {
  LiteRtLmEmbeddingBindings Function()? openBindings,
  Allocator allocator = calloc,
  DateTime Function()? clock,
}) async {
  final embedder = LiteRtLmEmbedder(
    config,
    openBindings: openBindings,
    allocator: allocator,
    clock: clock,
  );
  return EmbeddingEngine._(embedder, await embedder.load());
}
