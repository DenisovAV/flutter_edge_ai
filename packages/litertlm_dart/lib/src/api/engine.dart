// LiteRT-LM's Kotlin/Swift `Engine`: one loaded `.litertlm` model on one
// backend. `Engine.create` is one load attempt. Before any native call it
// reads the file and refuses what cannot run (the load plan), chooses the NPU
// vendor from the bundle, and applies the rules a pure Dart caller would
// otherwise trip over: the 1024-token context floor on the CPU and the GPU,
// and float32 activations on the GPU where float16 is known to break.

import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:ffi' show Abi;
import 'dart:io' show File, FileSystemException, Platform;

import 'package:meta/meta.dart' show internal, visibleForTesting;

import '../bundle/litertlm_bundle_activation.dart';
import '../bundle/litertlm_bundle_info.dart';
import '../bundle/litertlm_bundle_reader.dart';
import '../bundle/litertlm_bundle_sampler.dart'
    show LlmModelFamily, readLlmMaxNumTokens, readLlmModelFamily;
import '../bundle/litertlm_load_plan.dart';
import '../ffi/backend_preference.dart'
    show
        activationDataTypeWireValue,
        encoderBackendWireName,
        ffiBackendWireName,
        npuNoVendorReason;
import '../ffi/channel_content_filter.dart';
import '../ffi/conversation_handles.dart';
import '../ffi/litert_lm_client.dart';
import '../ffi/litert_lm_library.dart' show LiteRtLmLibrary;
import '../ffi/npu_vendor_host.dart';
import '../ffi/nvidia_cache_env.dart' as nvidia_cache;
import '../ffi/open_session_backing.dart';
import '../runtime/constrained_decoding_hosts.dart';
import '../ffi/send_options.dart';
import '../ffi/session_ffi.dart' show NativeSessionHandle;
import '../runtime/errors.dart';
import '../runtime/gpu_artisan.dart'
    show gpuArtisanLoraRefusal, gpuArtisanToolChoiceRefusal;
import '../runtime/litert_lm_log_level.dart';
import '../runtime/load_errors.dart'
    show LibraryLoadFailure, LiteRtLmLibraryException;
import '../runtime/npu_stacks.dart';
import '../runtime/runtime_log.dart';
import '../runtime/types.dart';
import 'backend.dart';
import 'config.dart';
import 'conversation.dart';
import 'lora_activation_guard.dart';
import 'message.dart';
import 'session.dart';

export '../runtime/litert_lm_log_level.dart' show liteRtLmNativeLogLevel;

/// The smallest context window a CPU or GPU `.litertlm` engine is created
/// with: the `kv_cache_max_len` the published CPU/GPU bundles bake. Below it
/// the native KV-cache resize underflows and generation fails to allocate
/// tensors (#318: 100, 256 and 512 crash on a Pixel 8a, 1024 works). An NPU
/// bundle has one compiled cache length, which can be lower, so the NPU is
/// left as asked; a generic bundle compiled on the device for an NPU
/// (NVIDIA TensorRT-RTX) bakes the CPU/GPU one and gets the floor.
const minCpuGpuContextTokens = 1024;

/// The context [maxNumTokens] is created with on [backend]: raised to
/// [minCpuGpuContextTokens] on the CPU and the GPU, and on the NPU for a
/// [genericBundle] (one compiled on the device), with a log line saying
/// that the context window is not the reply length.
int contextTokensFor(
  int maxNumTokens,
  BackendKind backend, {
  bool genericBundle = false,
}) {
  if ((backend == BackendKind.npu && !genericBundle) ||
      maxNumTokens >= minCpuGpuContextTokens) {
    return maxNumTokens;
  }
  runtimeLog(
    '[LiteRtLmEngine] maxNumTokens ($maxNumTokens) is below the minimum '
    'context size for .litertlm models on the CPU and the GPU (and a generic '
    'bundle compiled on the device for the NPU); clamping to '
    '$minCpuGpuContextTokens. It is the CONTEXT WINDOW (KV-cache, input + '
    'output), not the reply length: ConversationConfig.maxOutputTokens caps '
    'how many tokens are generated.',
  );
  return minCpuGpuContextTokens;
}

/// The context window LiteRT-LM creates an engine with when it is given none:
/// the bundle's `LlmMetadata.max_num_tokens` ([declared]), else 4096; a
/// declared value above 4096 on a GPU off Apple is 4096 (LiteRT-LM v0.19.1
/// `EngineSettings::MaybeUpdateAndValidate`, the C API passing no prompt hint).
/// A compiled model's executor can still lower it to its KV cache
/// (`ClampMaxNumTokens`), which only the engine reports, after a prefill.
int liteRtLmDefaultContextTokens({
  required int? declared,
  required BackendKind backend,
  required String abi,
}) {
  const fallback = 4096;
  if (declared == null || declared <= 0) return fallback;
  final apple = abi.startsWith('macos') || abi.startsWith('ios');
  return backend == BackendKind.gpu && !apple && declared > fallback
      ? fallback
      : declared;
}

/// The context [Engine.create] decides for [asked] (null: the caller set
/// none): [context] is the window its own rules (the CPU/GPU floor, the
/// Gemma 4 float32 rule) work with, and [sent] the value handed to
/// LiteRT-LM, null when LiteRT-LM is left to choose, as in its Kotlin API.
/// With [asked] null, LiteRT-LM's choice ([liteRtLmDefaultContextTokens]) is
/// sent only when the CPU/GPU floor raises it. When the file's declared
/// context could not be read ([declaredRead] false: a `.task`, a container
/// this package does not parse), LiteRT-LM may still read one below the
/// floor, so the CPU and the GPU are sent the 4096 the rules assume; the NPU,
/// whose bundle has one compiled cache, is left to LiteRT-LM.
({int context, int? sent}) engineContextFor({
  required int? asked,
  required int? declared,
  bool declaredRead = true,
  required BackendKind backend,
  required String abi,
  bool genericBundle = false,
}) {
  if (asked != null) {
    final context = contextTokensFor(
      asked,
      backend,
      genericBundle: genericBundle,
    );
    return (context: context, sent: context);
  }
  final native = liteRtLmDefaultContextTokens(
    declared: declared,
    backend: backend,
    abi: abi,
  );
  final context = contextTokensFor(
    native,
    backend,
    genericBundle: genericBundle,
  );
  final unknown = !declaredRead && backend != BackendKind.npu;
  return (
    context: context,
    sent: context == native && !unknown ? null : context,
  );
}

/// A GPU activation the caller decided by a rule of its own, for
/// [createEngineWithBundle]: the type (null: the engine's default) and why it
/// was chosen. Given, the engine does not apply [gpuActivationFor].
typedef GpuActivationDecision = ({
  ActivationDataType? type,
  GpuActivationReason? reason,
});

/// The activation type a GPU load runs at when the caller set none: float32
/// for Gemma 4 with a context above [gemma4Fp16MaxContextTokens] (its float16
/// rotary positions stop being distinct there, LiteRT-LM #4001), and for a
/// FunctionGemma bundle that declares no `prefer_activation_type` (converted
/// before litetune 0.1.4: at float16 it answers with `<pad>` or nothing).
/// [family] is the bundle's `llm_model_type`; [declaresActivation] whether it
/// declares a type (null: unread). Null leaves the bundle's own.
///
/// Android included since litertlm_dart 0.20.0+4 (native-v0.20.0-a): at 3,459
/// and 4,029 prompt tokens float16 copied 1 and 0 of 8 records right on a
/// Galaxy S25 Ultra, float32 8 and 7.
({ActivationDataType? type, GpuActivationReason? reason}) gpuActivationFor({
  required LlmModelFamily? family,
  required bool? declaresActivation,
  required int maxNumTokens,
}) => switch (family) {
  LlmModelFamily.gemma4 when maxNumTokens > gemma4Fp16MaxContextTokens => (
    type: ActivationDataType.float32,
    reason: GpuActivationReason.gemma4LongContext,
  ),
  LlmModelFamily.functionGemma when declaresActivation == false => (
    type: ActivationDataType.float32,
    reason: GpuActivationReason.functionGemmaWithoutKey,
  ),
  _ => (type: null, reason: null),
};

/// A platform for code that passed no [NpuPlatform]: the manifest is not
/// readable (the stack is then checked by loading it), Android cannot prepare
/// a dispatch directory, and the dispatch is looked for where the build put
/// the native libraries (`nativeLibraryDirOf`: beside an app's executable,
/// among a plain Dart program's code assets).
final class _DartNpuPlatform implements NpuPlatform {
  const _DartNpuPlatform();

  @override
  Future<String> readNativeAssetsManifest() => Future.error(
    UnsupportedError('no NpuPlatform was given to read the build manifest'),
  );

  @override
  Future<String?> prepareAndroidDispatchDir(
    List<String> libFileNames,
    NpuStack vendor,
  ) => throw NpuDispatchUnavailableException(
    'the ${vendor.label} NPU libraries need a dispatch directory on Android, '
    'which plain Dart cannot prepare: pass Backend.npu(dispatchDir:) with a '
    "directory holding that vendor's libraries only, copied out of the APK",
  );

  @override
  String get executableDir => executableDirOf();
}

/// What [Engine.create] reaches outside Dart, behind one object so a VM test
/// can drive a whole load without a native library or a device.
class EngineHost {
  const EngineHost();

  /// `Abi.current()`, as its `toString()`.
  String get abi => '${Abi.current()}';

  /// The NPU answers for [platform].
  LiteRtLmNpuHost npuHost(NpuPlatform? platform) =>
      LiteRtLmPlatformNpuHost(platform ?? const _DartNpuPlatform());

  /// Points NVIDIA TensorRT-RTX's engine caches at [cacheDir] for an NPU
  /// load of [modelPath] on NVIDIA (nvidia_cache_env.dart), through the
  /// process environment; a null [cacheDir] gives LiteRT-LM's own locations
  /// beside the model, not an earlier load's.
  void setNvidiaCacheLocations({
    required String modelPath,
    required String? cacheDir,
  }) => nvidia_cache.setNvidiaCacheLocations(
    modelPath: modelPath,
    cacheDir: cacheDir,
  );

  /// The GPU family of an Android device; null elsewhere.
  AndroidGpuFamily? androidGpuFamily() => Platform.isAndroid
      ? androidGpuFamilyFrom((path) => File(path).existsSync())
      : null;

  /// A client for one load.
  LiteRtLmFfiClient createClient() => LiteRtLmFfiClient();

  /// Creates the engine in [client].
  Future<void> initializeClient(
    LiteRtLmFfiClient client, {
    required String modelPath,
    required String backend,
    required int? maxTokens,
    int? contextWindow,
    required String? cacheDir,
    required bool enableVision,
    required String visionBackend,
    required int maxNumImages,
    required bool enableAudio,
    required String audioBackend,
    required bool? enableSpeculativeDecoding,
    required int? speculativeDecodingMode,
    double? speculativeDecodingLenience,
    List<String>? selectedSignatures,
    int? loraRank,
    int? audioLoraRank,
    required int? numThreads,
    required int? activationDataType,
    required GpuActivationReason? gpuActivationReason,
    required NpuDispatch? npuDispatch,
    required LiteRtLmLogLevel? nativeLogLevel,
    BenchmarkTokens? benchmarkTokens,
    int? maxVisionTokensPerImage,
    LiteRtLmLibrary library = LiteRtLmLibrary.own,
  }) => client.initialize(
    modelPath: modelPath,
    backend: backend,
    maxTokens: maxTokens,
    contextWindow: contextWindow,
    cacheDir: cacheDir,
    enableVision: enableVision,
    visionBackend: visionBackend,
    maxNumImages: maxNumImages,
    enableAudio: enableAudio,
    audioBackend: audioBackend,
    enableSpeculativeDecoding: enableSpeculativeDecoding,
    speculativeDecodingMode: speculativeDecodingMode,
    speculativeDecodingLenience: speculativeDecodingLenience,
    selectedSignatures: selectedSignatures,
    loraRank: loraRank,
    audioLoraRank: audioLoraRank,
    numThreads: numThreads,
    activationDataType: activationDataType,
    gpuActivationReason: gpuActivationReason,
    npuDispatch: npuDispatch,
    nativeLogLevel: nativeLogLevel,
    benchmarkTokens: benchmarkTokens,
    maxVisionTokensPerImage: maxVisionTokensPerImage,
    library: library,
  );

  /// Whether the model at [path] keeps linear attention state; null when the
  /// file cannot be read to tell.
  Future<bool?> linearAttentionState(String path) async {
    Object cause;
    try {
      return await readLiteRtLmHasLinearAttentionState(path);
    } on LiteRtLmBundleException catch (e) {
      cause = e;
    } on FileSystemException catch (e) {
      cause = e;
    }
    // ignore: avoid_print
    print(
      '[litertlm_dart] could not read whether this model keeps linear '
      'attention state ($cause): its conversations are rebuilt from full '
      'messages after a stop or a full context, never rewound, and a '
      'Conversation.clone() replays the messages. A Session.clone() is '
      "LiteRT-LM's native clone, which on a model with linear attention state "
      'shares that state with the source.',
    );
    return null;
  }
}

/// Whether a load of [bundle]'s text model on [backend] is a generic bundle
/// on the NPU that only a vendor compiling on the device may take (NVIDIA
/// TensorRT-RTX, [NpuStack.compilesGenericBundles]): the NPU asked for, the
/// bundle read and compiled for no NPU, not a GPU_ARTISAN build, no encoder
/// compiled for an NPU deciding the vendor ([loadNpuTarget],
/// `liteRtLmLoadNpuTarget`), and such a vendor serving [abi]. The one rule
/// [Engine.create] and the code that lists a load's backends share.
bool liteRtLmGenericBundleOnNpu({
  required BackendKind? backend,
  required BundleInfo? bundle,
  required NpuStamp? loadNpuTarget,
  required String abi,
}) =>
    backend == BackendKind.npu &&
    loadNpuTarget == null &&
    bundle != null &&
    !bundle.isCompiledForNpu &&
    !bundleIsGpuArtisan(bundle) &&
    NpuStack.forAbi(abi).any((v) => v.compilesGenericBundles);

/// The load plan's [OnDeviceNpuCompile] for a generic bundle whose vendor
/// choice (`chooseNpuVendor(genericBundle: true)`) was [npu]: reachable when
/// a vendor was chosen, else why not.
OnDeviceNpuCompile onDeviceNpuCompileOf(NpuChoice? npu) => (
  reachable: npu is NpuChosen,
  reason: switch (npu) {
    NpuRefused(:final reason) => reason,
    _ => '',
  },
);

/// What [host] answers about compiling [bundle] (at [path]) on the NPU of
/// its ABI, for a load whose text model asks for [backend] with the
/// encoders [supportImage] and [supportAudio] on: null where the rule does
/// not apply ([liteRtLmGenericBundleOnNpu]), else the vendor choice for a
/// generic bundle as [onDeviceNpuCompileOf]. The load plan's
/// `onDeviceCompile` (`liteRtLmTextCandidates`, `planLiteRtLmLoad`): without
/// it a generic bundle is never tried on the NPU.
///
/// The checks that need nothing but the bundle's header run first, so on a
/// host where no vendor compiles on the device (Android, Apple, Linux arm64)
/// and for a bundle that is incomplete, compiled for an NPU or a
/// GPU_ARTISAN build this reads nothing more and asks no vendor: the load
/// plan then refuses or falls back with its own message, as before.
Future<OnDeviceNpuCompile?> liteRtLmOnDeviceNpuCompile({
  required String path,
  required BundleInfo? bundle,
  required BackendKind? backend,
  required bool supportImage,
  required bool supportAudio,
  required LiteRtLmNpuHost host,
}) async {
  final abi = host.abi;
  if (bundle == null ||
      !bundle.isComplete ||
      !liteRtLmGenericBundleOnNpu(
        backend: backend,
        bundle: bundle,
        loadNpuTarget: null,
        abi: abi,
      )) {
    return null;
  }
  // An encoder compiled for an NPU decides the vendor instead.
  final encoderTarget = liteRtLmLoadNpuTarget(
    path: path,
    bundle: bundle,
    supportImage: supportImage,
    supportAudio: supportAudio,
    abi: abi,
  );
  if (encoderTarget != null) return null;
  return onDeviceNpuCompileOf(
    await chooseNpuVendor(target: null, host: host, genericBundle: true),
  );
}

EngineHost _host = const EngineHost();

/// The host loads go through: [debugEngineHost]'s value, for this package.
@internal
EngineHost get currentEngineHost => _host;

/// The host every [Engine.create] goes through; a test replaces it.
@visibleForTesting
EngineHost get debugEngineHost => _host;

@visibleForTesting
set debugEngineHost(EngineHost? host) => _host = host ?? const EngineHost();

/// One `.litertlm` model loaded on one backend.
final class Engine {
  Engine._({
    required this._client,
    required this.backend,
    required this.visionBackend,
    required this.audioBackend,
    required this.maxNumTokens,
    required this.activationDataType,
    required this._npuVendor,
    required this.bundleInfo,
    required this._backing,
    required this._linearAttentionState,
    this._toolCallsOf = nativeToolCalls,
    this._constraintRefusal,
    this._modelPath,
    this._visualTokenBudget,
    this._visionBudgets,
    this._toolChoiceRefusal,
    this._sessionRefusal,
    this._speculates = false,
  });

  /// Why a tool choice other than auto is refused on this engine's model
  /// ([liteRtLmToolChoiceRefusal]); null where its family applies one.
  final String? _toolChoiceRefusal;

  /// Why [createSession] is refused on this engine's backend
  /// ([liteRtLmSessionRefusal]); null where it is not.
  final String? _sessionRefusal;

  /// Whether the engine was created speculating (mode on or adaptive): the
  /// drafter is loaded at engine create only, so a conversation or session
  /// asking to speculate on an engine that does not is refused.
  final bool _speculates;

  /// The model file; null for a test engine without one.
  final String? _modelPath;

  /// [EngineConfig.visualTokenBudget]: the most a conversation's budget may
  /// be; null when the engine set none (the bundle's own largest).
  final int? _visualTokenBudget;

  /// Reads the vision budgets the bundle's vision encoder has
  /// ([readLiteRtLmVisionTokenBudgets]) on its first call, memoised; null
  /// when the engine loaded no vision encoder or the file is not read for
  /// them.
  final Future<List<int>?> Function()? _visionBudgets;

  /// How many LoRA inputs the model's `decode` signature has, read from the
  /// file once, on the first conversation with a [LoraConfig].
  Future<int>? _loraInputCount;

  /// The adapters this engine activated, and those it refuses because
  /// LiteRT-LM failed to activate them: using one again would crash the
  /// process.
  final _loraGuard = LoraActivationGuard();

  /// Why a response format is refused on this engine's host and backend
  /// ([liteRtLmConstrainedDecodingRefusal]), or null where it was qualified.
  final String? _constraintRefusal;

  final LiteRtLmFfiClient _client;
  final ToolCallReader _toolCallsOf;
  final OpenSessionBacking _backing;
  final bool? _linearAttentionState;

  /// The text model's backend.
  final Backend backend;

  /// Where the vision and audio encoders run; null when not loaded.
  final Backend? visionBackend;
  final Backend? audioBackend;

  /// The context window the engine was created with, after the CPU/GPU
  /// floor. With no [EngineConfig.maxNumTokens], LiteRT-LM chooses it, and
  /// this is what its rule gives ([liteRtLmDefaultContextTokens]); a compiled
  /// model's executor can still lower it to its KV cache, as an NPU bundle's
  /// does. The window the engine runs with is reported after a prefill, as
  /// [LlmBenchmarkResult.maxNumTokens] for a benchmark.
  final int maxNumTokens;

  /// The activation type sent to the GPU executor; null left the bundle's.
  final ActivationDataType? activationDataType;

  final NpuStack? _npuVendor;

  /// Every turn runs in a fresh native conversation that replays the history
  /// where a conversation answers its second message empty (the MediaTek NPU,
  /// LiteRT-LM #4256; [liteRtLmFreshConversationEachTurn]).
  bool get _freshConversationEachTurn => liteRtLmFreshConversationEachTurn(
    backend: backendKindOf(backend),
    npuVendor: _npuVendor,
  );

  /// What the file says about itself; null for a file the reader does not
  /// understand (a `.task`, a newer container), which loads by the rules that
  /// need no file.
  final BundleInfo? bundleInfo;

  bool _closed = false;
  bool _channelWarned = false;

  /// Loads [config.modelPath] on [config.backend]: one attempt, no fallback.
  /// On the web the same call loads a build the web runtime loads (Gemma 4's
  /// GPU export) over the page's `@litert-lm/core`, on [Backend.gpu] (see
  /// the README, "On the web").
  ///
  /// Throws [LiteRtLmBundleException] when the file is incomplete or cannot
  /// run as asked, [NpuDispatchUnavailableException] when the NPU cannot be
  /// reached (both before any engine exists), and
  /// [LiteRtLmEngineCreateException] when LiteRT-LM refuses the engine, and
  /// [LiteRtLmLibraryException] when libLiteRtLm did not load or is not a
  /// build this release drives. A bad argument is an [ArgumentError].
  /// Creations run one at a time in the process: what one touches is
  /// process-wide (the Qualcomm dispatch's environment, the cache files).
  static Future<Engine> create(EngineConfig config) => _createPublic(config);

  static Future<Engine> _createPublic(
    EngineConfig config, {
    BenchmarkTokens? benchmarkTokens,
    void Function(Duration)? onCreated,
  }) {
    // Read when the caller asks, not when the create's turn comes: a caller
    // that sets the level and then creates gets its own level.
    final nativeLevel = liteRtLmNativeLogLevel;
    return _oneCreateAtATime(() async {
      // Timed from the create's turn: not the wait behind another create.
      final took = Stopwatch()..start();
      final engine = await _create(
        config,
        _host,
        nativeLevel,
        null,
        benchmarkTokens: benchmarkTokens,
      );
      onCreated?.call(took.elapsed);
      return engine;
    }).catchError(
      (Object error, StackTrace stack) => Error.throwWithStackTrace(
        LiteRtLmLibraryException((error as LibraryLoadFailure).loadMessage),
        stack,
      ),
      // What the load path marked: libLiteRtLm or a library it needs did not
      // load or is not a build this release drives. A setter LiteRT-LM
      // refused, an isolate that did not spawn and a bad argument keep their
      // own types.
      test: (error) => error is LibraryLoadFailure,
    );
  }

  static Future<Engine> _create(
    EngineConfig config,
    EngineHost host,
    LiteRtLmLogLevel? nativeLevel,
    EngineBundle? read, {
    ToolCallReader toolCallsOf = nativeToolCalls,
    GpuActivationDecision? gpuActivation,
    BenchmarkTokens? benchmarkTokens,
  }) async {
    final backend = config.backend ?? const Backend.cpu();
    if (backend case CpuBackend(:final threadCount?) when threadCount < 1) {
      throw ArgumentError.value(
        threadCount,
        'threadCount',
        'must be 1 or more',
      );
    }
    if ((config.audioLoraRank ?? 0) > 0 && config.audioBackend == null) {
      // Native refuses it at create, as FailedPrecondition "Audio executor
      // settings not configured": the rank has no audio encoder to go to.
      throw ArgumentError.value(
        config.audioLoraRank,
        'audioLoraRank',
        'needs an audio encoder: set audioBackend, or leave audioLoraRank '
            'unset',
      );
    }
    final kind = backendKindOf(backend);
    final path = config.modelPath;
    final platform =
        npuPlatformOf(backend) ??
        npuPlatformOf(config.visionBackend) ??
        npuPlatformOf(config.audioBackend);
    final npuHost = npuHostWithDispatchDir(
      host.npuHost(platform),
      switch (backend) {
        NpuBackend(:final dispatchDir) => dispatchDir,
        _ => null,
      },
    );
    final abi = host.abi;
    final supportImage = config.visionBackend != null;
    final supportAudio = config.audioBackend != null;
    final bundle = (read ?? await readEngineBundle(path)).info;
    // An encoder asked for where its file wants it is the file's choice: the
    // plan checks a request against the file, and the file's own default
    // passes by definition (its declared constraint, even without a stamp).
    BackendKind? requested(Backend? asked, BundleSection? encoder) =>
        asked == null ||
            (encoder != null &&
                encoderDefaultBackend(encoder) == backendKindOf(asked))
        ? null
        : backendKindOf(asked);
    final visionRequest = requested(
      config.visionBackend,
      bundle?.visionEncoder,
    );
    final audioRequest = requested(config.audioBackend, bundle?.audioEncoder);

    final npuMayRun =
        kind == BackendKind.npu ||
        liteRtLmEncoderOnNpu(
          bundle: bundle,
          supportImage: supportImage,
          supportAudio: supportAudio,
          preferredVisionBackend: visionRequest,
          preferredAudioBackend: audioRequest,
        );
    final loadNpuTarget = npuMayRun
        ? liteRtLmLoadNpuTarget(
            path: path,
            bundle: bundle,
            supportImage: supportImage,
            supportAudio: supportAudio,
            abi: abi,
          )
        : null;
    // A generic bundle (read, compiled for no NPU) on the NPU: only a vendor
    // that compiles it on the device may take it (NVIDIA TensorRT-RTX), and
    // only where one serves this ABI; elsewhere the plan refuses it as before.
    final genericOnNpu = liteRtLmGenericBundleOnNpu(
      backend: kind,
      bundle: bundle,
      loadNpuTarget: loadNpuTarget,
      abi: abi,
    );
    final npu = npuMayRun
        ? await chooseNpuVendor(
            target: loadNpuTarget,
            host: npuHost,
            genericBundle: genericOnNpu,
          )
        : null;
    final plan = planLiteRtLmLoad(
      path: path,
      bundle: bundle,
      preferredBackend: kind,
      backendFallback: false,
      supportImage: supportImage,
      supportAudio: supportAudio,
      preferredVisionBackend: visionRequest,
      preferredAudioBackend: audioRequest,
      npuAvailable: () => npu is NpuChosen,
      npuUnavailableReason: () => switch (npu) {
        NpuRefused(:final reason) => reason,
        _ => npuNoVendorReason(abi),
      },
      abi: abi,
      onDeviceCompile: genericOnNpu ? onDeviceNpuCompileOf(npu) : null,
    );
    final vendor = switch (npu) {
      NpuChosen(:final vendor) => vendor,
      _ => null,
    };
    // A GPU_ARTISAN bundle runs through Google's prebuilt library, the plan
    // having kept it on the GPU (runtime/gpu_artisan.dart).
    final artisan = plan.gpuArtisan;

    // Read whenever the caller set none, also when the bundle reader refused
    // the file: LiteRT-LM reads the metadata of a container it parses
    // whatever this package's reader made of its sections.
    final declared = config.maxNumTokens == null
        ? await _readDeclaredContext(path)
        : (tokens: null, read: true);
    final resolved = engineContextFor(
      asked: config.maxNumTokens,
      declared: declared.tokens,
      declaredRead: declared.read,
      backend: kind,
      abi: abi,
      // A model the vendor compiles on the device (NVIDIA) gets the CPU/GPU
      // floor, an unread file included; one compiled ahead of time does not.
      genericBundle:
          npu is NpuChosen &&
          npu.vendor.compilesGenericBundles &&
          !(bundle?.isCompiledForNpu ?? false),
    );
    final maxTokens = resolved.context;

    // Integer activations on the GPU: LiteRT-LM 0.20.0 creates the engine and
    // decodes nonsense for the float bundles measured (Gemma 4 E2B and
    // FunctionGemma 270M on Metal, native-v0.20.0), with no error to pass on.
    final asked = config.activationDataType;
    if (kind == BackendKind.gpu &&
        (asked == ActivationDataType.int16 ||
            asked == ActivationDataType.int8)) {
      final family = await _readFamily(path);
      if (family == LlmModelFamily.gemma4 ||
          family == LlmModelFamily.functionGemma) {
        throw ArgumentError.value(
          asked,
          'activationDataType',
          '${asked!.name} on the GPU: LiteRT-LM 0.20.0 creates the engine for '
              'this ${family!.name} bundle and then decodes nonsense (measured '
              'on Metal with native-v0.20.0); it is a float model. Use '
              'ActivationDataType.float16 or float32.',
        );
      }
    }

    // Only the GPU executor reads the activation type: the caller's wins, else
    // the engine's rule for a GPU load.
    var activation = config.activationDataType;
    GpuActivationReason? reason;
    // GPU_ARTISAN takes neither rule: the artisan executor honours float32,
    // but at float32 Gemma 4 26B copied the same digits as at its default
    // (8/8 records at 3.9K tokens, 7/8 at 7.7K, macOS Metal, 2026-12-04), only
    // slower. The caller's own type is still sent.
    if (!artisan &&
        activation == null &&
        kind == BackendKind.gpu &&
        gpuActivation != null) {
      // The caller decided by its own rule (the Flutter adapter, by the model
      // type the app declared): the bundle's model type is not consulted.
      activation = gpuActivation.type;
      reason = gpuActivation.reason;
    } else if (!artisan && activation == null && kind == BackendKind.gpu) {
      final family = await _readFamily(path);
      final declares = family == LlmModelFamily.functionGemma
          ? await _readActivationDeclaration(path)
          : null;
      final chosen = gpuActivationFor(
        family: family,
        declaresActivation: declares,
        maxNumTokens: maxTokens,
      );
      activation = chosen.type;
      reason = chosen.reason;
    }
    switch (reason) {
      case GpuActivationReason.functionGemmaWithoutKey:
        runtimeLog(
          '[LiteRtLmEngine] this FunctionGemma bundle declares no '
          'prefer_activation_type, and at the GPU default of float16 such '
          'a bundle answers with <pad> only: a GPU attempt uses float32. '
          'Pass activationDataType: ActivationDataType.float16 to keep the '
          'default.',
        );
      case GpuActivationReason.gemma4LongContext:
        runtimeLog(
          '[LiteRtLmEngine] Gemma 4 with maxTokens $maxTokens, above '
          '$gemma4Fp16MaxContextTokens: at float16 its rotary positions '
          'past ~2,048 tokens stop being distinct and a long prompt '
          'degrades (LiteRT-LM #4001), so a GPU attempt uses float32. Pass '
          'activationDataType: ActivationDataType.float16 to keep the '
          "bundle's float16.",
        );
      case null:
        break;
    }
    if (config.activationDataType != null && kind != BackendKind.gpu) {
      runtimeLog(
        '[LiteRtLmEngine] activationDataType '
        '(${config.activationDataType!.name}) has no effect: the model runs on '
        '${kind.name}, and only the GPU executor reads it.',
      );
    }

    final NpuDispatch? dispatch = kind != BackendKind.npu
        ? null
        : switch (vendor) {
            final vendor? => (
              // A caller's directory is returned by the host it was wrapped
              // in (npuHostWithDispatchDir), under the same vendor guard.
              dir: await npuHost.prepareDispatchDir(vendor),
              useHwMasking: await npuHwMasking(
                vendor,
                bundle,
                path: path,
                broken: brokenNpuMaskAuxInUse,
              ),
              stagesWeightBanks: npuStagesWeightBanks(vendor),
              executorFlags: npuExecutorFlagsFor(vendor),
            ),
            null => throw StateError('an NPU load without an NPU vendor'),
          };
    // NVIDIA's engine caches under cacheDir, not next to the model: set
    // before the create, where LiteRT-LM reads them. Asked without a cacheDir
    // too, so that an earlier load's locations do not stay.
    if (kind == BackendKind.npu && vendor == NpuStack.nvidiaTensorRtRtx) {
      host.setNvidiaCacheLocations(modelPath: path, cacheDir: config.cacheDir);
    }

    final selected = config.selectedSignatures;
    if (selected != null) {
      final keys = await readLiteRtLmMainSignatureKeys(path);
      final unknown = [
        for (final name in selected)
          if (!keys.contains(name)) name,
      ];
      if (unknown.isNotEmpty) {
        throw ArgumentError.value(
          selected,
          'selectedSignatures',
          'names ${unknown.join(', ')}, which the model does not have '
              '(it has ${keys.isEmpty ? 'none' : keys.join(', ')})',
        );
      }
    }
    // Read once per engine with a vision encoder, on the first budget asked
    // for (an engine that never asks never reads; a failed read is kept and
    // thrown to every ask); a file the reader does not know (bundle null) is
    // left to native.
    final visionBudgets = supportImage && bundle != null
        ? memoisedRead(() => readLiteRtLmVisionTokenBudgets(path, bundle))
        : null;
    if (config.visualTokenBudget case final budget?) {
      await checkVisionBudget(
        budget,
        visionLoaded: supportImage,
        budgets: visionBudgets,
        modelPath: path,
      );
    }
    final speculative = config.speculativeDecoding;
    final client = host.createClient();
    try {
      await host.initializeClient(
        client,
        modelPath: path,
        backend: ffiBackendWireName(kind),
        maxTokens: resolved.sent,
        contextWindow: resolved.context,
        cacheDir: config.cacheDir,
        enableVision: supportImage,
        // The plan's choice, else the request (a file that was not read).
        visionBackend: encoderBackendWireName(
          plan.visionBackend ??
              switch (config.visionBackend) {
                final b? => backendKindOf(b),
                null => null,
              },
        ),
        maxNumImages: supportImage ? (config.maxNumImages ?? 1) : 0,
        enableAudio: supportAudio,
        audioBackend: encoderBackendWireName(
          plan.audioBackend ??
              switch (config.audioBackend) {
                final b? => backendKindOf(b),
                null => null,
              },
        ),
        // Off and on without a lenience keep the boolean setter they always
        // used; adaptive, or any lenience, goes through a speculative
        // decoding config.
        enableSpeculativeDecoding: switch (speculative) {
          SpeculativeDecodingConfig(
            mode: SpeculativeDecodingMode.off,
            lenience: null,
          ) =>
            false,
          SpeculativeDecodingConfig(
            mode: SpeculativeDecodingMode.on,
            lenience: null,
          ) =>
            true,
          _ => null,
        },
        // A mode left null is not set: the runtime's (off) stays, as
        // Swift's makeCSpeculativeDecodingConfig leaves it (Engine.swift).
        speculativeDecodingMode:
            speculative != null &&
                (speculative.mode == SpeculativeDecodingMode.adaptive ||
                    speculative.lenience != null)
            ? speculative.mode?.index
            : null,
        speculativeDecodingLenience: speculative?.lenience,
        selectedSignatures: selected,
        loraRank: config.loraRank,
        audioLoraRank: config.audioLoraRank,
        numThreads: switch (backend) {
          CpuBackend(:final threadCount) => threadCount,
          _ => null,
        },
        activationDataType: activationDataTypeWireValue(activation),
        gpuActivationReason: reason,
        npuDispatch: dispatch,
        nativeLogLevel: nativeLevel,
        benchmarkTokens: benchmarkTokens,
        maxVisionTokensPerImage: config.visualTokenBudget,
        library: artisan ? LiteRtLmLibrary.gpuArtisan : LiteRtLmLibrary.own,
      );
    } on LiteRtLmEngineCreateException catch (e, st) {
      await _shutdownAfterFailure(client);
      final target = plan.npuTarget;
      if (kind != BackendKind.npu || target == null) rethrow;
      // The device's SoC is not read before the load, so a bundle for another
      // SoC fails here; other causes fail here too, so it is named as a
      // possible cause.
      Error.throwWithStackTrace(
        LiteRtLmEngineCreateException(
          '${e.message}. The bundle is compiled for the $target NPU; if this '
          'device is not a $target, that is the cause.',
          nativeCode: e.nativeCode,
          nativeMessage: e.nativeMessage,
        ),
        st,
      );
    } catch (_) {
      await _shutdownAfterFailure(client);
      rethrow;
    }

    try {
      final linearAttentionState = await host.linearAttentionState(path);
      // LiteRT-LM #4256: a fresh conversation each turn answers right only
      // while the prompt fits one prefill chunk. A benchmark engine runs no
      // conversation turns.
      if (benchmarkTokens == null &&
          liteRtLmFreshConversationEachTurn(
            backend: kind,
            npuVendor: kind == BackendKind.npu ? vendor : null,
          )) {
        final chunk = await _npuPrefillChunk(path, bundle);
        client.setFreshConversationChunk(
          chunk.size,
          assumedBecause: chunk.assumedBecause,
        );
      }
      final androidGpu = kind == BackendKind.gpu
          ? host.androidGpuFamily()
          : null;
      // Several native conversations on one artisan engine have not been
      // run: its sessions share one by replay, as on the backends where
      // they have not passed either.
      final backing = artisan
          ? OpenSessionBacking.virtual
          : liteRtLmOpenSessionBacking(
              abi: abi,
              backend: kind,
              npuVendor: vendor,
              androidGpu: androidGpu,
            );
      runtimeLog(
        '[LiteRtLmEngine] open sessions: ${backing.name} conversations on '
        '${kind.name} ($abi); linear attention state: '
        '${linearAttentionState ?? 'unread'}',
      );
      return Engine._(
        client: client,
        backend: backend,
        visionBackend: switch (plan.visionBackend) {
          final k? => backendOf(k, platform: platform),
          null => null,
        },
        audioBackend: switch (plan.audioBackend) {
          final k? => backendOf(k, platform: platform),
          null => null,
        },
        maxNumTokens: maxTokens,
        activationDataType: kind == BackendKind.gpu ? activation : null,
        npuVendor: kind == BackendKind.npu ? vendor : null,
        bundleInfo: bundle,
        backing: backing,
        linearAttentionState: linearAttentionState,
        toolCallsOf: toolCallsOf,
        constraintRefusal: liteRtLmConstrainedDecodingRefusal(
          abi: abi,
          backend: kind,
          androidGpu: androidGpu,
          npuVendor: kind == BackendKind.npu ? vendor : null,
        ),
        modelPath: path,
        visualTokenBudget: config.visualTokenBudget,
        visionBudgets: visionBudgets,
        toolChoiceRefusal: artisan
            ? gpuArtisanToolChoiceRefusal
            : await _toolChoiceRefusalFor(path, bundle),
        sessionRefusal: liteRtLmSessionRefusal(
          backend: kind,
          npuVendor: kind == BackendKind.npu ? vendor : null,
          androidGpu: androidGpu,
        ),
        speculates: speculatesWith(speculative),
      );
    } catch (_) {
      // The engine exists: it is deleted before the failure reaches the
      // caller.
      await _shutdownAfterFailure(client);
      rethrow;
    }
  }

  /// The prefill chunk LiteRT-LM's NPU executor runs the bundle at [path]
  /// ([bundle]) with
  /// ([readLiteRtLmNpuPrefillSize]), or [liteRtLmDefaultNpuPrefillChunk] with
  /// the reason when it cannot be read. Never throws: it only sizes a
  /// warning, which must not fail a create.
  static Future<({int size, String? assumedBecause})> _npuPrefillChunk(
    String path,
    BundleInfo? bundle,
  ) async {
    const fallback = liteRtLmDefaultNpuPrefillChunk;
    if (bundle == null) {
      return (size: fallback, assumedBecause: 'the file was not read');
    }
    try {
      final size = await readLiteRtLmNpuPrefillSize(path, bundle);
      return size == null
          ? (
              size: fallback,
              assumedBecause: 'its main model names no prefill_<N> signature',
            )
          : (size: size, assumedBecause: null);
    } on Object catch (e) {
      return (
        size: fallback,
        assumedBecause: 'its signatures could not be read: $e',
      );
    }
  }

  /// The bundle's `LlmMetadata.max_num_tokens`, for an engine created with no
  /// `maxNumTokens`: [tokens] null when it declares none, [read] false when
  /// the file could not be read for it ([engineContextFor] then sends 4096 on
  /// the CPU and the GPU). A `.litertlm` container that could not be read is
  /// said in a warning; another file (a `.task`) is not one to read.
  static Future<({int? tokens, bool read})> _readDeclaredContext(
    String path,
  ) async {
    try {
      return (tokens: await readLlmMaxNumTokens(path), read: true);
    } on Object catch (e) {
      if (e is! FileSystemException &&
          e is! FormatException &&
          e is! RangeError) {
        rethrow;
      }
      if (await _isLitertlmContainer(path)) {
        // ignore: avoid_print
        print(
          '[litertlm_dart] WARNING: could not read the context window this '
          '.litertlm declares ($e), so a CPU or GPU engine is created with '
          '4096; pass maxNumTokens to choose.',
        );
      }
      return (tokens: null, read: false);
    }
  }

  /// Whether [path] starts with the `LITERTLM` magic; false when it cannot be
  /// read.
  static Future<bool> _isLitertlmContainer(String path) async {
    try {
      final file = await File(path).open();
      try {
        return String.fromCharCodes(await file.read(8)) == 'LITERTLM';
      } finally {
        await file.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  /// [liteRtLmToolChoiceRefusal] for the bundle at [path] ([bundle] null
  /// when the file is not one this package reads).
  static Future<String?> _toolChoiceRefusalFor(
    String path,
    BundleInfo? bundle,
  ) async {
    if (bundle == null) {
      return liteRtLmToolChoiceRefusal(
        null,
        readError: 'the file is not a .litertlm this package reads',
      );
    }
    try {
      return liteRtLmToolChoiceRefusal(await readLlmModelFamily(path));
    } on Object catch (e) {
      if (e is! FileSystemException &&
          e is! FormatException &&
          e is! RangeError) {
        rethrow;
      }
      return liteRtLmToolChoiceRefusal(null, readError: '$e');
    }
  }

  static Future<LlmModelFamily?> _readFamily(String path) async {
    try {
      return await readLlmModelFamily(path);
    } on Object catch (e) {
      if (e is! FileSystemException &&
          e is! FormatException &&
          e is! RangeError) {
        rethrow;
      }
      // A release build is where a degraded GPU load gets reported, and
      // runtimeLog is silent there.
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: could not read which model family this '
        ".litertlm names ($e), so a GPU load runs at the bundle's activation "
        'type: Gemma 4 above 2,048 tokens and a FunctionGemma without a '
        'declared type need ActivationDataType.float32; set it if this is '
        'one.',
      );
      return null;
    }
  }

  static Future<bool?> _readActivationDeclaration(String path) async {
    final read = await tryReadBundleActivationDeclaration(path);
    final error = read.error;
    if (error != null) {
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: could not read which activation type this '
        'FunctionGemma .litertlm declares, so a GPU load runs at the engine '
        'default (float16), where a bundle without one can answer with '
        'nothing. Pass activationDataType: ActivationDataType.float32 to be '
        'sure. ${error.split('\n').first}',
      );
    }
    return read.declaresKey;
  }

  static Future<void> _createTail = Future.value();

  static Future<T> _oneCreateAtATime<T>(Future<T> Function() body) {
    final previous = _createTail;
    final done = Completer<void>();
    _createTail = done.future;
    return previous.then((_) => body()).whenComplete(done.complete);
  }

  /// Why a conversation of this engine is rebuilt from its messages instead
  /// of being rewound after a stopped turn or a full context, and why
  /// [scoreTargets] does not rewind between targets; null when both rewind.
  String? get _noRewindReason => backendKindOf(backend) == BackendKind.npu
      ? 'the NPU executor rolls back one token at most'
      : _linearAttentionState == true
      ? 'this model keeps linear attention state, which a rewind cannot '
            'restore'
      : _linearAttentionState == null
      ? 'whether this model keeps linear attention state could not be read '
            'from its file'
      : null;

  /// Whether a clone of a conversation of this engine is a new conversation
  /// that replays the source's messages instead of LiteRT-LM's native clone:
  /// on a model with linear attention state, or one whose state could not be
  /// read, as for [_noRewindReason]. Not for the NPU alone: the NPU keeps the
  /// native clone.
  bool get _cloneByReplay => _linearAttentionState != false;

  /// Why [Session.clone] is refused on this engine; null where it is not.
  /// Refused only on a model read as keeping linear attention state: LiteRT-LM
  /// 0.21.0's `litert_lm_session_clone` gives the clone the source's processed
  /// context, and when the two diverge only the step is moved back, the
  /// recurrent state is not, so whichever runs second continues from the
  /// other's (measured on Qwen3.5 0.8B and LFM2.5 1.2B, macOS CPU). A model
  /// whose state could not be read keeps the native clone;
  /// [EngineHost.linearAttentionState] says so when the model loads.
  String? get _sessionCloneRefusal => _linearAttentionState == true
      ? _sessionCloneRefused(
          'it keeps linear attention state, which LiteRT-LM 0.21.0\'s session '
          'clone shares with the source',
        )
      : null;

  static String _sessionCloneRefused(String why) =>
      'Session.clone() is not supported on this model: $why, so whichever of '
      "the two runs second continues from the other's state. "
      'Conversation.clone() copies a conversation by replaying its messages '
      'on such a model.';

  /// Whether LiteRT-LM may strip a finished reply's thought from the KV
  /// cache, which it does by rewinding over the reply: only where every
  /// conversation is known to rewind (not on the NPU, not on a model with
  /// linear attention state or one whose state could not be read). A
  /// conversation with tools keeps its thoughts regardless
  /// (liteRtLmFiltersChannelContent).
  bool get _filtersChannelContent => liteRtLmFiltersChannelContent(
    npu: backendKindOf(backend) == BackendKind.npu,
    linearAttentionState: _linearAttentionState,
    hasTools: false,
  );

  /// Starts a conversation. On the backends where several live native
  /// conversations were measured to work, it has its own. Elsewhere the
  /// engine's conversations share one native conversation and replay their
  /// messages when they take it over. Either way a stopped, refused or failed
  /// turn is recovered before the next one (see [Conversation]). The engine's
  /// conversations generate one at a time: a message waits while another
  /// conversation of the same engine generates.
  ///
  /// [ConversationConfig.initialMessages] holding an image when the engine
  /// loaded no vision encoder ([visionBackend] null), or audio when it loaded
  /// no audio encoder ([audioBackend] null), are an [UnsupportedError], as
  /// on the web; so is such a message sent later.
  Future<Conversation> createConversation([ConversationConfig? config]) =>
      _createConversation(config, own: _backing == OpenSessionBacking.native);

  Future<Conversation> _createConversation(
    ConversationConfig? config, {
    required bool own,
    SamplerConfig? defaultSamplerConfig,
  }) async {
    if (_closed) throw StateError('The engine is closed.');
    final c = config ?? ConversationConfig();
    _checkSpeculation(c.speculativeDecoding);
    for (final message in c.initialMessages) {
      if (mediaRefusal(
            message.contents,
            visionLoaded: visionBackend != null,
            audioLoaded: audioBackend != null,
          )
          case final refusal?) {
        throw refusal;
      }
    }
    final lora = c.loraConfig;
    if (lora != null) await _checkLora(lora);
    if (c.visualTokenBudget case final budget?) {
      await checkVisionBudget(
        budget,
        visionLoaded: visionBackend != null,
        budgets: _visionBudgets,
        modelPath: _modelPath,
        engineBudget: _visualTokenBudget,
      );
    }
    // An adapter belongs to one native session: a conversation with one never
    // shares a native conversation by replay.
    final ownConversation = own || lora != null;
    final format = c.responseFormat;
    final refusal = _constraintRefusal;
    if (format != null && refusal != null) {
      throw ConstraintUnsupportedException(refusal);
    }
    final constraint = switch (format) {
      JsonResponseFormat(:final schemaJson) => Constraint.jsonSchema(
        schemaJson,
      ),
      RegexResponseFormat(:final pattern) => Constraint.regex(pattern),
      null => null,
    };
    final sampling = samplerFor(
      c.samplerConfig ?? defaultSamplerConfig,
      _client.bundleSampler,
    );
    final explicit = c.samplerConfig != null;
    final tools = toolsJson(c.tools);
    final initial = [for (final m in c.initialMessages) messageJson(m)];
    final extras = ConversationExtras(
      extraContext: c.extraContext,
      speculativeDecoding: c.speculativeDecoding,
      loraPath: lora?.loraPath,
      audioLoraPath: lora?.audioLoraPath,
      chatTemplate: c.chatTemplate,
      streamToolCalls: c.enableToolCallStreaming,
    );
    final filter = liteRtLmFiltersChannelContent(
      npu: backendKindOf(backend) == BackendKind.npu,
      linearAttentionState: _linearAttentionState,
      hasTools: tools != null,
    );
    final ConversationHandle handle;
    switch (ownConversation) {
      case true:
        // A rebuild activates the adapter again when the file changed.
        Future<LiteRtLmConversationHandle> open(String? historyJson) async {
          Future<LiteRtLmConversationHandle> create() => _withLoraRefusal(
            lora,
            () => _client.createConversationHandle(
              systemMessage: c.systemInstruction,
              toolsJson: tools,
              messagesJson: _withInitial(initial, historyJson),
              sampling: sampling,
              samplingExplicit: explicit,
              maxOutputTokens: c.maxOutputTokens,
              multimodalOrder: MediaOrder.imagesAudioText,
              constraint: constraint,
              filterChannelContent: filter,
              extras: extras,
            ),
          );
          if (lora == null) return create();
          return _withLora(lora, create, (handle) => handle.close());
        }

        final first = await open(null);
        if (_closed) {
          first.close();
          throw StateError(
            'The engine was closed while a conversation opened.',
          );
        }
        handle = RecoveringConversationHandle(
          first,
          reopen: open,
          toolCallsOf: _toolCallsOf,
          noRewindReason: _noRewindReason,
          cloneByReplay: _cloneByReplay,
          freshConversationEachTurn: _freshConversationEachTurn,
        );
      case false:
        handle = VirtualConversationHandle(
          client: _client,
          systemMessage: c.systemInstruction,
          toolsJson: tools,
          sampling: sampling,
          samplingExplicit: explicit,
          multimodalOrder: MediaOrder.imagesAudioText,
          filterChannelContent: filter,
          toolCallsOf: _toolCallsOf,
          maxOutputTokens: c.maxOutputTokens,
          constraint: constraint,
          extras: extras,
          initialHistory: initial,
          freshConversationEachTurn: _freshConversationEachTurn,
        );
    }
    return newConversation(
      handle,
      config: c,
      thinkingTokenBudgetCapsNothing: _budgetCapsNothing,
      engineClosed: () => _closed,
      engineCloseListeners: _closeListeners,
      constraintRefusal: _constraintRefusal,
      toolChoiceRefusal: _toolChoiceRefusal,
      visionLoaded: visionBackend != null,
      audioLoaded: audioBackend != null,
    );
  }

  /// Refuses a conversation's or session's [speculative] mode on or adaptive
  /// on an engine created without speculation: LiteRT-LM loads the drafter at
  /// engine create only.
  void _checkSpeculation(SpeculativeDecodingConfig? speculative) {
    final mode = speculative?.mode;
    if (_speculates ||
        (mode != SpeculativeDecodingMode.on &&
            mode != SpeculativeDecodingMode.adaptive)) {
      return;
    }
    throw ArgumentError.value(
      speculative,
      'speculativeDecoding',
      'mode ${mode!.name} needs an engine created speculating: LiteRT-LM '
          'loads the drafter at engine create only. Set '
          'EngineConfig.speculativeDecoding',
    );
  }

  /// A low-level session of this engine, over
  /// `litert_lm_engine_create_session`. See [Session].
  /// [SessionConfig.loraConfig] is checked as a conversation's is, and a
  /// speculative mode on or adaptive needs an engine created speculating. On
  /// the web `@litert-lm/core`'s `Engine.createSession`, without LoRA or
  /// speculative decoding.
  ///
  /// A session is a native context of its own beside the engine's other
  /// sessions and conversations. Several such contexts on one engine were
  /// measured to work on the CPU of macOS arm64, Linux and Windows x86_64,
  /// on Metal, on Adreno and Mali GPUs, and on the Qualcomm and Google Tensor
  /// NPUs (Android) and the Intel NPU (Windows). Two places were measured
  /// broken and refuse it with an [UnsupportedError] naming why: the PowerVR
  /// GPU (two greedy conversations diverged on a Pixel 11) and the MediaTek
  /// NPU (a context answers its second message empty, LiteRT-LM #4256).
  /// Linux Vulkan, Windows D3D12, iOS and the Android CPU are unmeasured for a
  /// session beside a conversation. On an NPU, a [SessionConfig.samplerConfig]
  /// set is said to be ignored, as for a conversation: the NPU decodes
  /// greedily.
  Future<Session> createSession([SessionConfig? config]) async {
    if (_closed) throw StateError('The engine is closed.');
    if (_sessionRefusal case final refusal?) throw UnsupportedError(refusal);
    final c = config ?? SessionConfig();
    _checkSpeculation(c.speculativeDecoding);
    final lora = c.loraConfig;
    if (lora != null) await _checkLora(lora);
    final sampler = samplerFor(c.samplerConfig, _client.bundleSampler);
    Future<int> create() => _withLoraRefusal(
      lora,
      () => _client.createSession((
        sampler: sampler,
        loraPath: lora?.loraPath,
        audioLoraPath: lora?.audioLoraPath,
        speculativeMode: c.speculativeDecoding?.mode?.index,
        speculativeLenience: c.speculativeDecoding?.lenience,
        maxOutputTokens: c.maxOutputTokens,
        applyPromptTemplate: c.applyPromptTemplate,
      )),
    );
    final address = lora == null
        ? await create()
        : await _withLora(lora, create, _client.sessionDelete);
    _client.noteNpuSampling(sampler, explicit: c.samplerConfig != null);
    final handle = NativeSessionHandle(
      _client,
      address,
      vision: visionBackend != null,
      audio: audioBackend != null,
    );
    if (_closed) {
      await handle.close();
      throw StateError('The engine was closed while a session opened.');
    }
    return newSession(
      handle,
      () => _closed,
      cloneRefusal: _sessionCloneRefusal,
    );
  }

  /// Refuses [lora] before any native call: on an NPU (LiteRT-LM's NPU
  /// executor takes no adapter), on GPU_ARTISAN (Google's library does not
  /// carry this package's text LoRA support), an audio adapter on an engine
  /// that loaded no audio encoder, for a file that is not there, and on a
  /// model whose
  /// `decode` signature has no LoRA inputs (LiteRT-LM would take the adapter
  /// and leave it without effect).
  Future<void> _checkLora(LoraConfig lora) async {
    if (backendKindOf(backend) == BackendKind.npu) {
      throw UnsupportedError(
        'LoRA adapters are not supported on the NPU: LiteRT-LM\'s NPU '
        'executor refuses them. Load the model on the CPU or the GPU.',
      );
    }
    if (_client.library == LiteRtLmLibrary.gpuArtisan) {
      throw UnsupportedError(gpuArtisanLoraRefusal);
    }
    if (lora.audioLoraPath != null) {
      final info = bundleInfo;
      final why = audioBackend == null
          ? 'this engine loaded no audio encoder (EngineConfig.audioBackend '
                'is unset)'
          : info != null && !_hasAudioEncoderSection(info)
          ? '$_modelPath has no audio encoder (no tf_lite_audio_encoder '
                'section)'
          : null;
      if (why != null) {
        throw ArgumentError.value(
          lora.audioLoraPath,
          'audioLoraPath',
          'cannot apply: $why. An audio LoRA adapts the audio encoder',
        );
      }
    }
    for (final (name, path) in [
      ('loraPath', lora.loraPath),
      ('audioLoraPath', lora.audioLoraPath),
    ]) {
      if (path != null && !File(path).existsSync()) {
        throw ArgumentError.value(path, name, 'is not a file');
      }
    }
    final model = _modelPath;
    if (lora.loraPath == null || model == null) return;
    final pending = _loraInputCount ??= readLiteRtLmMainLoraInputCount(model);
    final int inputs;
    try {
      inputs = await pending;
    } on Object {
      // A failed read is not the model's answer: the next conversation reads
      // the file again.
      if (identical(_loraInputCount, pending)) _loraInputCount = null;
      rethrow;
    }
    if (inputs == 0) {
      throw ArgumentError.value(
        lora.loraPath,
        'loraPath',
        'cannot apply: $model has no LoRA inputs. Export the model with LoRA '
            'input signatures (LiteRT-LM\'s LoRA Colab, step 3)',
      );
    }
  }

  /// Creates a conversation or session with [lora] through [create],
  /// activating its adapters on this engine first and refusing one LiteRT-LM
  /// failed to activate, or one that changed meanwhile
  /// ([LoraActivationGuard.open]); [discard] deletes what [create] made when
  /// it is refused.
  Future<T> _withLora<T>(
    LoraConfig lora,
    Future<T> Function() create,
    Future<void> Function(T created) discard,
  ) => _loraGuard.open(
    lora,
    ({loraPath, audioLoraPath}) => _withLoraRefusal(
      lora,
      () => _client.activateLora(
        loraPath: loraPath,
        audioLoraPath: audioLoraPath,
        sampling: samplerFor(null, _client.bundleSampler),
      ),
    ),
    create,
    discard,
  );

  /// Runs [open], and turns the refusal of a libLiteRtLm built without text
  /// LoRA (LiteRT-LM's public source: "Lora is not supported.") into an
  /// [UnsupportedError] that says so.
  static Future<T> _withLoraRefusal<T>(
    LoraConfig? lora,
    Future<T> Function() open,
  ) async {
    try {
      return await open();
    } on Object catch (e, stack) {
      if (lora == null || !'$e'.contains('Lora is not supported')) rethrow;
      Error.throwWithStackTrace(
        UnsupportedError(
          'This libLiteRtLm cannot load a text LoRA ("Lora is not '
          'supported."): it is built from LiteRT-LM\'s public source without '
          'the text LoRA backport (litertlm_dart '
          'native/litert_lm/patch_c_api.sh section 33). Native error: $e',
        ),
        stack,
      );
    }
  }

  /// Whether [info] has a `TFLiteModel` section of an audio encoder
  /// (`tf_lite_audio_encoder…`).
  static bool _hasAudioEncoderSection(BundleInfo info) => info.sections.any(
    (section) =>
        section.dataType == 'TFLiteModel' &&
        (section.modelType ?? '').toLowerCase().startsWith(
          'tf_lite_audio_encoder',
        ),
  );

  /// Said once per engine: a thinking budget on a bundle that declares no
  /// output channel caps nothing.
  void _budgetCapsNothing() {
    if (_channelWarned || _client.bundleDeclaresChannel != false) return;
    _channelWarned = true;
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: this model declares no output channel, so '
      'a thinking token budget caps nothing: a turn with thinking on can '
      'still think until maxOutputTokens.',
    );
  }

  static String? _withInitial(
    List<Map<String, Object?>> initial,
    String? historyJson,
  ) {
    if (initial.isEmpty) return historyJson;
    if (historyJson == null) return jsonEncode(initial);
    // The rebuild's history follows the initial messages.
    return '${jsonEncode(initial).substring(0, jsonEncode(initial).length - 1)},'
        '${historyJson.substring(1)}';
  }

  /// The token ids of [text], from the model's own tokenizer.
  Future<List<int>> tokenize(String text) {
    if (_closed) throw StateError('The engine is closed.');
    return _client.tokenIds(text);
  }

  /// The text of [ids].
  Future<String> detokenize(List<int> ids) {
    if (_closed) throw StateError('The engine is closed.');
    return _client.detokenizeIds(ids);
  }

  /// The exact log-probability of each of [targets] as a continuation of
  /// [prompt], scored in one session with a rewind between targets, or, with
  /// [sessionPerTarget], each in a fresh session of its own with the prompt
  /// prefilled in each and no rewind: for a model whose state a rewind does
  /// not restore (the short convolutions of LFM2, the recurrent state of
  /// Qwen 3.5). [cancel] stops it between targets with
  /// [ScoringCancelledException].
  ///
  /// On an engine whose text model runs on the NPU it is an
  /// [UnsupportedError]: the NPU executor rolls back one token, not a
  /// target, and a session per target has not been measured there. Without
  /// [sessionPerTarget] it is an [UnsupportedError] too on a model whose file
  /// declares linear attention state, or could not be read to tell: a rewind
  /// there moves the step back but not that state. Whether a rewind on this
  /// LiteRT-LM
  /// build scores a target as a fresh session would (LiteRT-LM #3561) is for
  /// the caller to check before trusting the scores, once per model: a fixed
  /// pair must score differently, and repeats must be bit-identical.
  Future<ScoringRun> scoreTargets(
    String prompt,
    List<String> targets, {
    CancelSignal? cancel,
    bool sessionPerTarget = false,
  }) {
    if (_closed) throw StateError('The engine is closed.');
    if (backend is NpuBackend) {
      throw UnsupportedError(
        'Option scoring does not run on the NPU: its executor rolls back one '
        'token, not a target, and a session per target has not been measured '
        'there. Load the generic bundle on the CPU or the GPU.',
      );
    }
    if (_noRewindReason case final reason? when !sessionPerTarget) {
      throw UnsupportedError(
        'Option scoring with a rewind between targets does not run here: '
        '$reason. Score each target in a session of its own '
        '(sessionPerTarget: true).',
      );
    }
    return _client.scoreTargets(
      prompt,
      targets,
      cancelSignal: cancel,
      sessionPerTarget: sessionPerTarget,
    );
  }

  /// Closes every conversation and deletes the engine. Waits for a
  /// conversation create still in flight. A reply still streaming ends with
  /// [ConversationClosedException]; a later send on any of its conversations,
  /// and every other call on the engine, is a [StateError].
  Future<void> close() async {
    _closed = true;
    for (final listener in _closeListeners.toList()) {
      listener();
    }
    await _client.shutdown();
  }

  /// What a conversation must hear of [close] beyond [_closed]: a reply whose
  /// tools are running, with no native send to end it.
  final _closeListeners = <void Function()>{};
}

/// What [Engine.create] reads of [path] before any engine exists: its bundle
/// info, or null when the file is not one this package reads; an incomplete
/// file is refused.
Future<EngineBundle> readEngineBundle(String path) async {
  try {
    return EngineBundle._(path, await readBundleInfo(path));
  } on LiteRtLmBundleException catch (e) {
    if (e.problem == LiteRtLmBundleProblem.incomplete) rethrow;
    runtimeLog('[LiteRtLmEngine] $e; loading without reading the file');
  } on FileSystemException catch (e) {
    runtimeLog('[LiteRtLmEngine] $e; loading without reading the file');
  }
  return EngineBundle._(path, null);
}

/// A model file as [readEngineBundle] read it.
final class EngineBundle {
  const EngineBundle._(this.path, this.info);

  final String path;

  /// Null when the file is not one this package reads.
  final BundleInfo? info;
}

/// [Engine.create] in LiteRT-LM's benchmark mode ([benchmarkTokens]): every
/// prefill of the engine is cut or padded to `prefill` tokens and every
/// decode runs `decode` tokens past the end of the turn, so the engine is for
/// one benchmark only. For `benchmark`: [createTime] is the create from its
/// turn among the process's creates, not the wait behind another one.
Future<({Engine engine, Duration createTime})> createBenchmarkEngine(
  EngineConfig config,
  BenchmarkTokens benchmarkTokens,
) async {
  var createTime = Duration.zero;
  final engine = await Engine._createPublic(
    config,
    benchmarkTokens: benchmarkTokens,
    onCreated: (took) => createTime = took,
  );
  return (engine: engine, createTime: createTime);
}

/// [Engine.create] with the file already read: a caller that reads it to plan
/// its attempts does not pay for the read again in each one (an in-app read
/// took ~0.57 s on a Linux VM). [bundle] must be [config.modelPath]'s.
///
/// [toolCallsOf] reads the tool calls of a model reply when a conversation
/// replays its history (shared conversations, a rebuild after a stop): a
/// call the model wrote as text is replayed as that call only if it reads
/// it. The default reads the calls native converted; the Flutter adapter
/// passes core's parser, which also reads text-form calls.
Future<Engine> createEngineWithBundle(
  EngineConfig config,
  EngineBundle bundle, {
  ToolCallReader toolCallsOf = nativeToolCalls,
  LiteRtLmLogLevel? nativeLevel,
  GpuActivationDecision? gpuActivation,
}) {
  if (bundle.path != config.modelPath) {
    throw ArgumentError.value(
      bundle.path,
      'bundle',
      'was read from another file than ${config.modelPath}',
    );
  }
  // The caller's level for this engine, else the one LiteRtLmLog set.
  final level = nativeLevel ?? liteRtLmNativeLogLevel;
  return Engine._oneCreateAtATime(
    () => Engine._create(
      config,
      _host,
      level,
      bundle,
      toolCallsOf: toolCallsOf,
      gpuActivation: gpuActivation,
    ),
  );
}

/// A conversation of [engine] with a native conversation of its own whatever
/// the engine's backing: what `flutter_edge_ai_litertlm`'s singleton
/// `createSession` always had, also where the engine's other conversations
/// share one (one live conversation runs on every backend).
///
/// [defaultSamplerConfig] is as [createConversationWithDefault]'s.
Future<Conversation> createOwnConversation(
  Engine engine, [
  ConversationConfig? config,
  SamplerConfig? defaultSamplerConfig,
]) => engine._createConversation(
  config,
  own: true,
  defaultSamplerConfig: defaultSamplerConfig,
);

/// [Engine.createConversation] with the model's own sampler default when the
/// config sets none: the values flutter_edge_ai_litertlm resolves (the file's
/// sampler, then the family's published defaults, then the fallback), which
/// never count as the caller's choice: the NPU's greedy-decoding warning
/// fires only for a sampler the caller set. Null takes the file's sampler,
/// then 0.8 / 40 / 0.95 / seed 1.
Future<Conversation> createConversationWithDefault(
  Engine engine,
  ConversationConfig config,
  SamplerConfig? defaultSamplerConfig,
) => engine._createConversation(
  config,
  own: engine._backing == OpenSessionBacking.native,
  defaultSamplerConfig: defaultSamplerConfig,
);

/// The NPU vendor [engine] loaded on; null off the NPU.
NpuStack? engineNpuVendor(Engine engine) => engine._npuVendor;

/// Why [engine] refuses a tool choice other than auto; null where its model
/// applies one.
String? engineToolChoiceRefusal(Engine engine) => engine._toolChoiceRefusal;

/// Whether [engine] runs on Google's GPU_ARTISAN library
/// (runtime/gpu_artisan.dart).
bool engineRunsGpuArtisan(Engine engine) =>
    engine._client.library == LiteRtLmLibrary.gpuArtisan;

/// The sampler [engine]'s model file carries.
BundleSampler engineBundleSampler(Engine engine) =>
    engine._client.bundleSampler;

/// [content] rendered as a user message by [engine]'s prompt template, with
/// the turn's generation prompt: what option scoring continues.
Future<String> engineRenderUserMessage(Engine engine, String content) {
  if (engine._closed) throw StateError('The engine is closed.');
  return engine._client.renderUserMessage(content);
}

/// [read], run on the first call of the function returned and memoised: the
/// same future, value or error, for every later call. Nothing runs until
/// then, so an error no one asks for is never left unhandled.
Future<T> Function() memoisedRead<T>(Future<T> Function() read) {
  Future<T>? once;
  return () => once ??= read();
}

/// Checks a visual token budget against the engine it is for: an
/// [ArgumentError] when the engine loads no vision encoder
/// ([visionLoaded]), when the bundle's vision encoder has no budget
/// signatures, or when [budget] is not one of them ([budgets], read from
/// [modelPath]); [engineBudget] is the engine's own, which a conversation's
/// must not exceed (native refuses it at the send otherwise). Null [budgets]
/// with a vision encoder loaded is a file the reader does not know: left to
/// native.
Future<void> checkVisionBudget(
  int budget, {
  required bool visionLoaded,
  required Future<List<int>?> Function()? budgets,
  required String? modelPath,
  int? engineBudget,
}) async {
  if (!visionLoaded) {
    throw ArgumentError.value(
      budget,
      'visualTokenBudget',
      'needs a vision encoder: create the engine with a visionBackend',
    );
  }
  final known = await budgets?.call();
  if (known != null) {
    if (known.isEmpty) {
      throw ArgumentError.value(
        budget,
        'visualTokenBudget',
        'cannot apply: the vision encoder of $modelPath has no budget '
            'signatures (vision_<N>)',
      );
    }
    if (!known.contains(budget)) {
      throw ArgumentError.value(
        budget,
        'visualTokenBudget',
        'is not one of the budgets the vision encoder of $modelPath has '
            '(${known.join(', ')})',
      );
    }
  }
  if (engineBudget != null && budget > engineBudget) {
    throw ArgumentError.value(
      budget,
      'visualTokenBudget',
      "exceeds the engine's EngineConfig.visualTokenBudget ($engineBudget)",
    );
  }
}

/// An engine over [client], for tests that drive conversations with a fake
/// client.
Engine engineForTest(
  LiteRtLmFfiClient client, {
  Backend backend = const Backend.cpu(),
  int maxNumTokens = 4096,
  OpenSessionBacking backing = OpenSessionBacking.virtual,
  bool? linearAttentionState = false,
  NpuStack? npuVendor,
  String? constraintRefusal,
  String? modelPath,
  Backend? audioBackend,
  Backend? visionBackend,
  BundleInfo? bundleInfo,
  int? visualTokenBudget,
  List<int>? visionBudgets,
  String? toolChoiceRefusal,
  String? sessionRefusal,
  bool speculates = false,
}) => Engine._(
  client: client,
  backend: backend,
  visionBackend: visionBackend,
  visualTokenBudget: visualTokenBudget,
  visionBudgets: visionBudgets == null
      ? null
      : () => Future.value(visionBudgets),
  audioBackend: audioBackend,
  maxNumTokens: maxNumTokens,
  activationDataType: null,
  npuVendor: npuVendor,
  bundleInfo: bundleInfo,
  backing: backing,
  linearAttentionState: linearAttentionState,
  constraintRefusal: constraintRefusal,
  modelPath: modelPath,
  toolChoiceRefusal: toolChoiceRefusal,
  sessionRefusal: sessionRefusal,
  speculates: speculates,
);

/// The client under [engine].
LiteRtLmFfiClient engineClient(Engine engine) => engine._client;

/// Whether [engine]'s conversations have a native conversation each, or share
/// one by replaying their messages.
OpenSessionBacking engineConversationBacking(Engine engine) => engine._backing;

/// Why [engine]'s conversations are rebuilt instead of rewound after a stop
/// or a full context; null when they rewind.
String? engineNoRewindReason(Engine engine) => engine._noRewindReason;

/// Whether a clone of [engine]'s conversations replays the source's messages
/// instead of LiteRT-LM's native clone.
bool engineCloneByReplay(Engine engine) => engine._cloneByReplay;

/// Whether LiteRT-LM may strip a finished reply's thought from the KV cache
/// of [engine]'s conversations without tools; one with tools keeps them.
bool engineFiltersChannelContent(Engine engine) =>
    engine._filtersChannelContent;

/// Deletes the engine a failed create made, without letting a failure of the
/// delete replace the create's own error, which is what the caller sees.
Future<void> _shutdownAfterFailure(LiteRtLmFfiClient client) async {
  try {
    await client.shutdown();
  } on Object catch (e) {
    runtimeLog('[LiteRtLmEngine] deleting the failed engine failed too: $e');
  }
}

/// Whether an engine created with [speculative] speculates: mode on or
/// adaptive.
bool speculatesWith(SpeculativeDecodingConfig? speculative) =>
    speculative?.mode == SpeculativeDecodingMode.on ||
    speculative?.mode == SpeculativeDecodingMode.adaptive;

/// Why a tool choice other than auto is refused for a model of [family]
/// (null when the file names none; [readError] when it could not be read);
/// null where LiteRT-LM applies one. Only the Gemma 3 (and 3n), Gemma 4
/// and FunctionGemma data processors build a constraint from a tool choice
/// (`model_data_processor/{gemma3,gemma4,function_gemma}_data_processor.cc`);
/// every other family's drops it and the reply runs as auto.
String? liteRtLmToolChoiceRefusal(LlmModelFamily? family, {String? readError}) {
  const applies =
      'only Gemma 3, Gemma 3n, Gemma 4 and FunctionGemma bundles apply a tool '
      'choice other than auto in LiteRT-LM; every other model family '
      'drops it and answers as with auto';
  if (readError != null) {
    return 'A tool choice other than auto is refused: which model family this '
        'bundle is could not be read ($readError), and $applies.';
  }
  return switch (family) {
    LlmModelFamily.gemma3 ||
    LlmModelFamily.gemma3n ||
    LlmModelFamily.gemma4 ||
    LlmModelFamily.functionGemma => null,
    // Qwen4's data processor (LiteRT-LM 3c272308) parses tool calls with
    // its regex parser and builds no constraint, so it drops the choice too.
    LlmModelFamily.qwen4 =>
      'A tool choice other than auto is refused for Qwen4: its LiteRT-LM data '
          'processor builds no tool-call constraint and answers as with auto.',
    LlmModelFamily.other =>
      'A tool choice other than auto is refused for this model: $applies.',
    null =>
      'A tool choice other than auto is refused: this bundle names no model '
          'family (LiteRT-LM infers one from the tokenizer, which is not read '
          'here), and $applies.',
  };
}
