// The EmbeddingGemma 2 `.litertlm` embedder over LiteRT-LM's EmbeddingEngine
// C API. flutter_edge_ai_litertlm's LiteRtLmEmbeddingPass wraps it as core's
// embedding pass, which core runs inside its embedding worker isolate (R5 §4);
// any other caller runs it on the isolate it creates it on.
//
// The bundle carries its own tokenizer: the embedder hands the engine the
// text as given (the task prefix already in front, `EmbedderInput.text`) and
// the engine tokenizes it, adding BOS and EOS (special tokens pinned on, D26).
//
// What it decides, and why (R5 D21-D26, §4.8, §4.10, measured in
// eg2_design_backup/measurements/REPORT.md):
// - Capabilities come from the bundle, read BEFORE any settings or engine
//   exist: model type, dimension, text signatures and image support from
//   ModelInfo (`vision_signature_selection`), audio support from the
//   container's section table (`litertlm_container.dart`) — never
//   `supports_input_modality`, which claims vision and audio on the text-only
//   270m and audio on the 440m (D23). A declared medium the bundle lacks is
//   refused here, so no engine (and no tower cache) is made for a request
//   that cannot be served. Text; images on a bundle with a vision encoder (the
//   440m and the 740m); audio on a bundle with an audio encoder (the 740m).
// - Media are encoded files, decoded by the engine and reported at load, so
//   core refuses any other container before sending: images through stb
//   (JPEG, PNG, GIF, BMP) at 140 vision tokens per image or the opt-in 70
//   (D25); audio through miniaudio (WAV, MP3, FLAC; mixed down to mono and
//   resampled to 16 kHz by the engine, about 25 tokens per second). Tower
//   backends stay NULL: present towers run on the main backend (D26).
// - One vector may combine parts (`combinedInputs`): the text with its task
//   prefix, then the images in order, then the audio (`embedding_parts.dart`).
// - The input cap is set explicitly, to 1024 tokens unless the caller asks
//   for another length (`EmbeddingEngineConfig.maxInputLength`) (D21): the
//   bundles' metadata says 1024 but no C getter exposes it, and one
//   8192-token input peaked at +10.25 GB. `maxInputTokens` is the smallest
//   text signature at or above the setting — the limit the engine enforces.
// - Per request, Kotlin's and Swift's `EmbeddingOptions` (normalize, special
//   tokens, Matryoshka `outputSize`, the vision budget) get options of their
//   own, deleted with the request; a request without any uses the options
//   made at load.
// - The engine always gets an existing, writable cache directory that this
//   pass owns (D22), under the platform cache directory (never backed up):
//   without one it runs with no weight cache (measured on the 270m: +290 MB)
//   or writes `.xnnpack_cache` files next to the model. Our part of the path
//   is kept short — `flutter_edge_ai/emb/<8-hex hash>-<base36 size>-<base36
//   mtime>` (see `liteRtLmCacheDirName`: Windows MAX_PATH). XNNPack opens
//   each tower's cache file at create and writes its header at once: a file
//   it cannot create (MAX_PATH, a directory this process cannot write to,
//   possibly no free space at all) leaves that tower uncached, while a disk
//   that fills as the cache is built aborts the process inside XNNPack
//   (`weight_cache.cc`, `XNNPACK_ABORT_CHECK`), which nothing here can catch.
//   After create the pass looks for the caches (`_checkWeightCache`): on CPU,
//   and on the NPU only for an audio tower named cpu (a per-SoC 740m; the NPU
//   text and vision towers write none, and the Apple Core AI 740m runs every
//   tower on the NPU, so nothing is checked for it). No real cache file at all is a
//   printed warning, or with `requireWeightCache` an `EmbedderLoadException`
//   (the engine deleted); one expected tower's file missing is a printed
//   warning either way. On the GPU the text tower's caches are ML Drift's
//   `<model>.text_encoder_<mtime>_<size>_mldrift_{weight,program}_cache.bin`,
//   which Windows opens through the UCRT `_open` (the ANSI code page) and
//   `CreateFileW` without long-path support: their paths are checked before
//   create (`_checkGpuCachePaths`: MAX_PATH, a name past 255 — UTF-8 bytes
//   off Windows — and on Windows a cache directory with a character outside
//   ASCII unless the ANSI code page is UTF-8), the files after the probe
//   embedding (`_checkGpuCache`, which does not warn again about a tower's
//   cache already warned about), with the same warning / refusal split.
//   The 440m/740m vision and audio towers beside the GPU text tower run on
//   CPU and are checked as on CPU, except a vision tower on the GPU
//   (`visionBackend: gpu`, macOS), whose own ML Drift caches
//   (`<model>.vision_encoder_…_mldrift_*`) are checked as the text tower's.
//   A cache directory that cannot be listed is a warning, or a refusal under
//   the flag. Caches of earlier copies of
//   the same file name are deleted only once the engine exists — after a
//   successful load, or right before the no-cache refusal, since an older
//   copy's cache may be what left no free space — and not while they were
//   touched in the last 10 minutes.
// - Overflow (§4.8, the P3 gate): options use kTruncate for every request,
//   and the response reports how many tokens the input had and how many the
//   engine kept (`litert_lm_embedding_response_get_input_length` /
//   `…_get_truncated_length`, patch_c_api.sh section 14, native-v0.18.0-e). A
//   truncated response is never returned: it becomes
//   `EmbedderInputTooLongException` with both counts exact, media tokens
//   included. A NULL response is never an overflow any more, so its status is
//   an engine error — on an image, status 3 is a decode failure (stb), and on
//   audio, status 2 is miniaudio refusing the file.
// - Ownership (§4.10): every create has its delete on every path, and the
//   native error (thread-local) is copied in the same synchronous segment as
//   the failing call, before any other native call.
// - NPU (an EmbeddingGemma 2 per-SoC bundle, placed by `describe()`, see
//   litert_lm_npu.dart): the main backend is "npu", the tower backends stay
//   NULL so present towers run on it too (D26), and the vendor's dispatch
//   directory (Qualcomm's prepared libraries, or on Windows the executable's
//   directory with the Intel stack) is handed to every executor (main,
//   vision, audio; upstream ignores a tower the bundle lacks).
//   `engine_create` succeeds even when the
//   NPU graph cannot run (measured: it only logs a failed warm-up), so the load
//   embeds one probe text and refuses unless it gets a finite, non-zero
//   vector of the right size. On Linux every NPU call runs with SIGPROF
//   blocked: the debug VM profiler's signal breaks QNN (see sigprof_mask.dart),
//   and this pass calls the engine on its own thread, synchronously.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart' show sha256;
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../bundle/litertlm_bundle_info.dart' show npuVendorOf;
import '../ffi/intel_weight_banks.dart';
import '../ffi/litert_lm_embedding_bindings.dart';
import '../ffi/litert_lm_library.dart';
import '../ffi/litert_lm_status.dart' show lastErrorFrom, liteRtLmStatusName;
import '../ffi/npu_vendor_host.dart' show npuStagesWeightBanks;
import '../ffi/sigprof_mask.dart';
import '../runtime/npu_stacks.dart' show NpuStack;
import '../runtime/runtime_log.dart';
import '../runtime/types.dart';
import 'embedder_constants.dart';
import 'embedder_types.dart';
import 'embedding_parts.dart';
import 'litertlm_container_io.dart';
import '../bundle/litertlm_npu_target.dart';

/// `kLiteRtLmStatusOk` / `kLiteRtLmStatusUnknown` /
/// `kLiteRtLmStatusInvalidArgument` (`c/error_reporter.h`).
const _statusOk = 0;
const _statusUnknown = 2;
const _statusInvalidArgument = 3;

/// `kLiteRtLmStatusNotFound`: ModelInfo's "the file does not define it".
const _statusNotFound = 5;

/// Throws [EmbedderLoadException] unless the `.litertlm` bundle at
/// [modelPath] has an audio encoder, read from its container header (D23:
/// ModelInfo claims audio on the 270m and the 440m). A header this reader
/// cannot parse is a load failure, never "no audio".
///
/// `LiteRtEmbeddingBackend.describe()` calls it for declared audio, and the
/// pass's `load()` again as a backstop. In describe() is where it matters:
/// core calls describe() before it closes the embedder it holds, so a refusal
/// there leaves that embedder working, while one from `load()` comes after
/// the close.
void requireLiteRtLmAudioEncoder(String modelPath) {
  final file = _fileName(modelPath);
  Never cannotRead(Object e, String reason) =>
      throw liteRtLmUnreadableContainer(file, reason, e);
  final List<String> types;
  try {
    types = readLitertlmModelTypes(modelPath);
  } on FileSystemException catch (e) {
    cannotRead(e, e.osError?.message ?? e.message);
  } on FormatException catch (e) {
    cannotRead(e, e.message);
  }
  if (!litertlmHasAudioEncoder(types)) throw liteRtLmNoAudioEncoder(file);
}

/// The vision and audio towers of an EmbeddingGemma 2 bundle
/// ([readLiteRtLmMediaTowers]): which it carries, and whether its container
/// declares the audio tower to run on the NPU alone (`backend_constraint`
/// naming `npu` and not `cpu`, [litertlmTowerOnNpuOnly]), which then stays
/// unnamed. The vision tower needs no such flag: beside an NPU text tower it
/// is never named, and an NPU-compiled bundle runs its text tower nowhere
/// else.
typedef LiteRtLmMediaTowers = ({bool vision, bool audio, bool audioOnNpuOnly});

/// A bundle read as carrying no media tower (a CPU load reads none).
const LiteRtLmMediaTowers liteRtLmNoMediaTowers = (
  vision: false,
  audio: false,
  audioOnNpuOnly: false,
);

/// The vision and audio towers the `.litertlm` bundle at [modelPath] carries,
/// read from its container header. Called by `LiteRtEmbeddingBackend.describe()`
/// for a GPU or an NPU load: LiteRT-LM compiles every present tower at
/// create, declared or not, on the main backend unless the tower's own is
/// named, so on the GPU the pass names each present tower `cpu` and keeps
/// only the text tower on the GPU, and on the NPU it names a tower `cpu`
/// unless the bundle declares the tower for the NPU alone (the Apple Core AI
/// bundle), which then runs on the NPU with the text tower. Decided from the
/// container's declared `backend_constraint`, never from the file name.
/// A tower the bundle lacks is never named (measured: create fails with code
/// 5; not found in upstream's source). A
/// header this reader cannot parse is a load failure.
LiteRtLmMediaTowers readLiteRtLmMediaTowers(String modelPath) {
  final file = _fileName(modelPath);
  Never cannotRead(Object e, String reason) =>
      throw liteRtLmUnreadableContainer(
        file,
        reason,
        e,
        looking: 'its vision and audio towers',
      );
  final List<({String modelType, List<String>? backendConstraint})> sections;
  try {
    sections = readLitertlmModelSections(modelPath);
  } on FileSystemException catch (e) {
    cannotRead(e, e.osError?.message ?? e.message);
  } on FormatException catch (e) {
    cannotRead(e, e.message);
  }
  final types = [for (final s in sections) s.modelType];
  return (
    vision: litertlmHasVisionTower(types),
    audio: litertlmHasAudioTower(types),
    audioOnNpuOnly: litertlmTowerOnNpuOnly(sections, litertlmAudioTowerType),
  );
}

/// How to create a [LiteRtLmEmbedder]. All of it is sendable to another
/// isolate (flutter_edge_ai_litertlm's describe() hands it to core's worker).
final class LiteRtLmEmbeddingConfig {
  const LiteRtLmEmbeddingConfig({
    required this.modelPath,
    required this.cacheBase,
    this.declaredMedia = const {},
    this.numThreads,
    this.visionTokensPerImage = liteRtLmDefaultVisionTokensPerImage,
    this.minVisionTokensPerImage,
    this.requireWeightCache = false,
    this.npuTarget,
    this.npuDispatchDir,
    this.gpu = false,
    this.visionTowerOnCpu = false,
    this.audioTowerOnCpu = false,
    this.audioTowerOnNpu = false,
    this.maxInputLength,
    this.activationDataType,
  }) : assert(
         (npuTarget == null) == (npuDispatchDir == null),
         'an NPU bundle runs with a dispatch directory, a CPU one without',
       ),
       assert(
         gpu || !visionTowerOnCpu,
         'the vision tower is named cpu only beside a text tower on the GPU',
       ),
       assert(
         gpu || npuTarget != null || !audioTowerOnCpu,
         'the audio tower is named cpu only beside a GPU or an NPU text tower',
       ),
       assert(
         npuTarget != null || !audioTowerOnNpu,
         'the audio tower stays on the NPU only beside an NPU text tower',
       ),
       assert(
         !(audioTowerOnCpu && audioTowerOnNpu),
         'the audio tower runs on the CPU or on the NPU, not both',
       );

  /// The `.litertlm` bundle to load.
  final String modelPath;

  /// The directory the embedder keeps one weight-cache directory per bundle
  /// copy under. Use a cache directory, never backed up (in a Flutter app
  /// flutter_edge_ai_litertlm passes `<applicationCache>/flutter_edge_ai/emb`,
  /// out of iOS iCloud and Android Auto Backup's 25 MB quota); when the OS
  /// purges it, the next engine create rebuilds the weight cache.
  final String cacheBase;

  /// The media the caller declared. The pass refuses, from the bundle and
  /// before creating an engine, images on a bundle without a vision encoder
  /// and audio on a bundle without an audio encoder.
  final Set<EmbedderModality> declaredMedia;

  /// Engine threads; null leaves the engine's default (about 4).
  final int? numThreads;

  /// Vision tokens per image (D25): 140 or 70, checked by `describe()`.
  final int visionTokensPerImage;

  /// Smallest vision signature in tokens per image to prepare; null leaves the
  /// runtime default.
  final int? minVisionTokensPerImage;

  /// Whether a load that leaves [cacheBase]'s directory for this bundle
  /// without a real weight cache file is refused with [EmbedderLoadException]
  /// instead of printing a warning (`requireWeightCache`).
  /// Checked on CPU, on the GPU (ML Drift's weight and program caches of the
  /// text tower, and of the vision tower when it runs there, whose path
  /// lengths are also checked before create), and on the NPU only for an
  /// audio tower named cpu: there the towers on the NPU write no cache. The
  /// Apple Core AI 740m runs every tower on the NPU ([audioTowerOnNpu]), so
  /// nothing is checked for it.
  final bool requireWeightCache;

  /// The SoC a per-SoC bundle is compiled for, when `describe()` placed it on
  /// the NPU; null runs the bundle on CPU.
  final NpuStamp? npuTarget;

  /// Where LiteRT loads the vendor's dispatch from — the Qualcomm dispatch and
  /// QNN libraries, or on Windows the Intel stack where the build put the
  /// native libraries — resolved by `describe()` on the caller's isolate
  /// (Android extracts the Qualcomm libraries through a platform channel,
  /// which this worker has none of). Set with [npuTarget].
  final String? npuDispatchDir;

  /// A generic bundle's text tower on the GPU (LiteRT-LM's GPU executor, which
  /// LiteRT runs on the GPU alone, never falling back to CPU), asked for with
  /// `preferredBackend: gpu` on a `liteRtLmEmbeddingGpuAbis` host. Its vision
  /// and audio towers run on CPU ([visionTowerOnCpu], [audioTowerOnCpu]),
  /// except a vision tower asked for with `visionBackend: gpu` on a
  /// `liteRtLmEmbeddingGpuVisionAbis` host, which runs on the GPU.
  /// Never set with [npuTarget].
  final bool gpu;

  /// With [gpu]: the bundle carries a vision tower (the 440m, the 740m), and
  /// the pass names its backend `cpu`, declared images or not — LiteRT-LM
  /// compiles a present tower at create, on the main backend when its own is
  /// NULL. Set from the container header by `describe()`
  /// ([readLiteRtLmMediaTowers]), because naming a tower the bundle lacks
  /// fails create. False with [gpu], declared images and `visionBackend: gpu`
  /// on a `liteRtLmEmbeddingGpuVisionAbis` host: then it runs on the GPU with
  /// the text tower.
  final bool visionTowerOnCpu;

  /// With [gpu] or on the NPU: the bundle carries an audio tower (the 740m),
  /// named `cpu` like [visionTowerOnCpu], declared audio or not. On the NPU
  /// the per-SoC 740m compiles it for cpu/gpu only, and with its backend NULL
  /// engine create fails ("Audio backend constraint mismatch"). False on the
  /// NPU for a bundle that declares its audio tower for the NPU alone (the
  /// Apple Core AI 740m): naming it `cpu` fails create the same way, so it
  /// runs on the NPU with the text tower ([audioTowerOnNpu]).
  final bool audioTowerOnCpu;

  /// On the NPU: the bundle declares its audio tower for the NPU alone
  /// (`backend_constraint` npu, the Apple Core AI 740m), so the tower stays
  /// NULL and runs there with the text tower, declared audio or not, and
  /// writes no weight cache. Set from the container header by `describe()`
  /// ([readLiteRtLmMediaTowers]).
  final bool audioTowerOnNpu;

  /// The longest input the caller asked the engine to take, in tokens
  /// (`EmbeddingEngineConfig.maxInputLength`, Kotlin's and Swift's); null is
  /// [liteRtLmMaxInputLength], or the bundle's largest text signature when
  /// none reaches it. Set, it must be at most the largest (LiteRT-LM refuses
  /// a longer one); the engine then accepts the smallest signature at or
  /// above it.
  final int? maxInputLength;

  /// The C API's activation type number (0 float32, 1 float16, 2 int16,
  /// 3 int8) set on the engine's executors, Kotlin's
  /// `EmbeddingEngineConfig.activationDataType`; null leaves the engine's
  /// own (the bundle's preferred type).
  final int? activationDataType;

  /// The backend the engine is created on.
  BackendKind get backend => npuTarget != null
      ? BackendKind.npu
      : gpu
      ? BackendKind.gpu
      : BackendKind.cpu;
}

/// Why an NPU embedder without a `minVisionTokensPerImage` takes no vision
/// budget but its own: from LiteRT-LM 1d01bc3e (0.21.0) the EmbeddingEngine
/// then loads one vision signature on the NPU, the engine's, as the web
/// runtime does.
const liteRtLmNpuOneVisionSignature =
    'on the NPU LiteRT-LM loads one vision signature, the engine\'s, unless '
    'minVisionTokensPerImage is set';

/// Why a bundle compiled for [target] fails the NPU probe embed, for the
/// refusal: another SoC's bundle, or a stack that cannot reach this device's
/// NPU — a QNN runtime without this Hexagon version's Skel, or on Windows a PC
/// without an Intel NPU or its driver.
@visibleForTesting
String liteRtLmNpuProbeFailureCauses(NpuStamp target) =>
    switch (npuVendorOf(target)) {
      NpuStack.intel =>
        'on another SoC, or on a PC without an Intel NPU or its driver',
      NpuStack.qualcomm =>
        'on another SoC, or with a QNN runtime that has no Skel for this '
            "device's Hexagon version",
      NpuStack.googleTensor =>
        'on another Tensor generation (G5 and G6 bundles are not '
            'interchangeable), or without a compatible Pixel system runtime',
      NpuStack.mediatek =>
        'on another SoC, or with a NeuroPilot runtime on this device that '
            "does not match the bundle's NeuroPilot SDK version",
      NpuStack.appleCoreAi =>
        'with a Core AI that cannot compile it for this Mac (Apple Core AI '
            'support is experimental)',
      NpuStack.nvidiaTensorRtRtx =>
        'with a TensorRT-RTX runtime or driver that cannot build it for this '
            'GPU',
      // The placement refuses a bundle of a vendor with no dispatch here
      // before any probe embed.
      null => throw StateError('$target: no NPU vendor of this package'),
    };

/// Every C function the pass calls. A `libLiteRtLm` that exports fewer is
/// refused at load by [checkLiteRtLmEmbeddingSymbols], by name, instead of
/// failing on the first lookup somewhere inside the worker.
const liteRtLmEmbeddingSymbols = <String>[
  'litert_lm_clear_last_error',
  'litert_lm_get_last_error_message',
  'litert_lm_loaded_file_create',
  'litert_lm_loaded_file_delete',
  'litert_lm_loaded_file_model_type',
  'litert_lm_loaded_file_embedding_dimension',
  'litert_lm_loaded_file_embedding_signature_selection',
  'litert_lm_loaded_file_vision_signature_selection',
  'litert_lm_embedding_engine_settings_create',
  'litert_lm_embedding_engine_settings_delete',
  'litert_lm_embedding_engine_settings_set_cache_dir',
  'litert_lm_embedding_engine_settings_set_max_input_length',
  'litert_lm_embedding_engine_settings_set_num_threads',
  'litert_lm_embedding_engine_settings_set_vision_tokens_per_image',
  'litert_lm_embedding_engine_settings_set_min_vision_tokens_per_image',
  'litert_lm_embedding_engine_settings_set_litert_dispatch_lib_dir',
  'litert_lm_embedding_engine_settings_set_vision_litert_dispatch_lib_dir',
  'litert_lm_embedding_engine_settings_set_audio_litert_dispatch_lib_dir',
  'litert_lm_embedding_engine_settings_set_activation_data_type',
  'litert_lm_embedding_engine_create',
  'litert_lm_embedding_engine_delete',
  'litert_lm_embedding_engine_compute_embedding',
  'litert_lm_embedding_options_create',
  'litert_lm_embedding_options_delete',
  'litert_lm_embedding_options_set_normalize',
  'litert_lm_embedding_options_set_insert_special_tokens',
  'litert_lm_embedding_options_set_input_overflow_strategy',
  'litert_lm_embedding_options_set_output_size',
  'litert_lm_embedding_options_set_vision_tokens_per_image',
  'litert_lm_input_data_create',
  'litert_lm_input_data_delete',
  'litert_lm_embedding_response_get_size',
  'litert_lm_embedding_response_get_values',
  'litert_lm_embedding_response_get_input_length',
  'litert_lm_embedding_response_get_truncated_length',
  'litert_lm_embedding_response_delete',
];

/// Throws [EmbedderLoadException] naming every symbol of
/// [liteRtLmEmbeddingSymbols] that [provides] reports missing from [library].
void checkLiteRtLmEmbeddingSymbols(
  bool Function(String symbol) provides, {
  required String library,
}) {
  final missing = [
    for (final symbol in liteRtLmEmbeddingSymbols)
      if (!provides(symbol)) symbol,
  ];
  if (missing.isEmpty) return;
  throw EmbedderLoadException(
    '$library does not export the LiteRT-LM EmbeddingEngine C API '
    '(missing: ${missing.join(', ')}). EmbeddingGemma 2 needs the native '
    'libraries of native-v0.19.0-a or newer; a stale local prebuilt under '
    'native/litert_lm/prebuilt/ is the usual cause.',
  );
}

/// Binds [library] after checking it exports everything the pass calls.
LiteRtLmEmbeddingBindings bindLiteRtLmEmbeddings(
  DynamicLibrary library, {
  String label = 'libLiteRtLm',
}) {
  checkLiteRtLmEmbeddingSymbols(library.providesSymbol, library: label);
  return LiteRtLmEmbeddingBindings(library);
}

LiteRtLmEmbeddingBindings _openBindings() =>
    bindLiteRtLmEmbeddings(openLiteRtLmLibrary(LiteRtLmLibrary.own));

/// The `.litertlm` embedder: text, images on a bundle with a vision
/// encoder, audio on a bundle with an audio encoder, and any combination of
/// them in one vector; CPU, or the NPU for a per-SoC bundle.
///
/// Built and run inside one isolate: the native handles it holds cannot cross
/// an isolate boundary — only its [LiteRtLmEmbeddingConfig] does.
final class LiteRtLmEmbedder {
  /// [openBindings], [allocator] and [clock] are for tests (a fake library,
  /// a counting allocator, a fixed now).
  LiteRtLmEmbedder(
    this._config, {
    LiteRtLmEmbeddingBindings Function()? openBindings,
    Allocator allocator = calloc,
    DateTime Function()? clock,
  }) : _open = openBindings ?? _openBindings,
       _alloc = allocator,
       _now = clock ?? DateTime.now;

  final LiteRtLmEmbeddingConfig _config;
  final LiteRtLmEmbeddingBindings Function() _open;

  /// Every pointer the pass allocates, and frees.
  final Allocator _alloc;

  /// What "now" is when judging whether a sibling cache is still in use.
  final DateTime Function() _now;

  LiteRtLmEmbeddingBindings? _bindings;
  Pointer<LiteRtLmEmbeddingEngine> _engine = nullptr;
  Pointer<LiteRtLmEmbeddingOptions> _options = nullptr;

  /// The Intel NPU weight banks this engine's create wrote, held until the
  /// engine is deleted (intel_weight_banks.dart).
  IntelWeightBankClaim? _banks;
  int _dimension = 0;
  int _maxInputTokens = 0;
  bool _images = false;
  bool _audio = false;
  String? _cacheDir;
  bool _loaded = false;
  bool _closed = false;

  String get _file => _fileName(_config.modelPath);

  /// The engine-owned cache directory [load] created; null before.
  String? get cacheDir => _cacheDir;

  Future<EmbedderInfo> load() async {
    if (_loaded || _closed) {
      throw StateError('LiteRtLmEmbedder.load() runs once, before close');
    }
    final LiteRtLmEmbeddingBindings b;
    try {
      b = _open();
    } on EmbedderLoadException {
      rethrow;
    } catch (e) {
      throw EmbedderLoadException(
        'could not open the LiteRT-LM native library: $e',
        cause: e,
      );
    }
    _bindings = b;

    final info = _readModelInfo(b);
    final textSignatures = _checkModelInfo(info);
    final (:setting, :maxInputTokens) = _inputLimit(textSignatures);
    final images = _config.declaredMedia.contains(EmbedderModality.image);
    // Checked by _checkModelInfo against the container: the bundle has an
    // audio encoder whenever audio was declared.
    final audio = _config.declaredMedia.contains(EmbedderModality.audio);
    final (:cacheDir, :modelSize) = _createCacheDir();

    try {
      // Before create: a GPU cache path the accelerator cannot open costs a
      // cold GPU load at every start and is reported only on stderr. Warned
      // about here, it is not warned about again after the probe.
      final gpuPathWarned = _config.gpu
          ? _checkGpuCachePaths(cacheDir, modelSize)
          : const <String, Set<String>>{};
      _engine = _createEngine(
        b,
        maxInputLength: setting,
        cacheDir: cacheDir,
        // Only when images will be embedded: the budget means nothing to a
        // text request, and the bundle's own default is 140 anyway.
        visionTokensPerImage: images ? _config.visionTokensPerImage : null,
        minVisionTokensPerImage: images
            ? _config.minVisionTokensPerImage
            : null,
        audio: audio,
      );
      _options = _createOptions(b);
      if (_config.gpu) _logCacheListing(cacheDir, 'after engine create');
      // An accelerator gets one real embedding before it is trusted: create
      // compiles but never runs the graph.
      if (_onNpu || _config.gpu) {
        _probeAccelerator(b, info.dimension, _config.npuTarget);
      }
      if (_config.gpu) {
        _logCacheListing(cacheDir, 'after the probe embedding');
        _checkGpuCache(
          cacheDir,
          modelSize: modelSize,
          pathWarned: gpuPathWarned,
        );
      }
      // Every tower on CPU writes a weight cache. On the NPU the text and
      // vision towers write none (upstream gives an NPU graph no XNNPack
      // cache), but declared audio runs on CPU (see _createEngine) and writes
      // one, unless the bundle compiles the audio tower for the NPU alone.
      // The GPU's text tower writes ML Drift's caches instead, checked
      // above, and the 440m/740m vision and audio towers beside it run on CPU
      // (named so at create, declared or not) and write XNNPack's, except a
      // vision tower on the GPU (`visionBackend: gpu`), checked above too.
      // Inside the try: a refusal deletes the engine and the options it made.
      final onCpu = _config.backend == BackendKind.cpu;
      final vision = onCpu ? _hasVision(info) : _config.visionTowerOnCpu;
      final audioOnCpu =
          !_config.audioTowerOnNpu && (audio || _config.audioTowerOnCpu);
      if (onCpu ||
          (_onNpu && audioOnCpu) ||
          (_config.gpu && (vision || audioOnCpu))) {
        _checkWeightCache(
          cacheDir,
          modelSize: modelSize,
          text: onCpu,
          vision: vision,
          audio: audioOnCpu,
        );
      }
    } catch (_) {
      _free();
      rethrow;
    }
    // Only now: a load that failed must not have cost another copy its cache
    // (the no-cache refusal, which collects them first, is the exception).
    _deleteStaleSiblings(cacheDir);

    _dimension = info.dimension;
    _maxInputTokens = maxInputTokens;
    _images = images;
    _audio = audio;
    _cacheDir = cacheDir;
    _loaded = true;
    // D23: what the BUNDLE can do — images whenever it has a vision encoder;
    // audio is known only when it was declared (the container is read for it
    // then and only then). Core keeps the model at what was declared.
    final vision = _hasVision(info);
    runtimeLog(
      '[LiteRtLmEmbeddingPass] loaded $_file: dim=${info.dimension}, '
      'maxInputTokens=$maxInputTokens, '
      'backend=${_onNpu ? 'npu (${_config.npuTarget}, dispatch '
                '${_config.npuDispatchDir})' : _config.backend.name}'
      '${_config.visionTowerOnCpu || _config.audioTowerOnCpu ? ' (${[if (_config.visionTowerOnCpu) 'vision', if (_config.audioTowerOnCpu) 'audio'].join(' and ')} on cpu)' : ''}, '
      'vision=${vision ? info.visionSignatures : 'none'}'
      '${images ? ', ${_config.visionTokensPerImage} tokens/image' : ''}, '
      'audio=${audio ? 'yes' : 'not declared'}, '
      'cache=$cacheDir',
    );
    return EmbedderInfo(
      dimension: info.dimension,
      maxInputTokens: maxInputTokens,
      modalities: {
        EmbedderModality.text,
        if (vision) EmbedderModality.image,
        if (audio) EmbedderModality.audio,
      },
      // The budget the engine was created with: only when images were
      // declared (it is not set otherwise, see _createEngine).
      visionTokensPerImage: images ? _config.visionTokensPerImage : null,
      // Required by core on the hosts where this backend honours the GPU,
      // and true everywhere: the engine runs where it was created or fails.
      activeBackend: _config.backend,
    );
  }

  /// [liteRtLmInputLimit] for the bundle's [textSignatures] and the
  /// caller's `maxInputLength`, a length the bundle cannot take refused as a
  /// load failure before any engine exists.
  ({int setting, int maxInputTokens}) _inputLimit(List<int> textSignatures) {
    try {
      return liteRtLmInputLimit(
        textSignatures,
        requested: _config.maxInputLength,
      );
    } on ArgumentError catch (e) {
      if (_config.maxInputLength == null) rethrow;
      throw EmbedderLoadException(
        '$_file cannot take maxInputLength ${_config.maxInputLength}: '
        '${e.message}',
        cause: e,
      );
    }
  }

  /// The vector of [input], computed with [options] (Kotlin's and Swift's
  /// per-request `EmbeddingOptions`; the default is the engine's own: the
  /// whole vector, L2-normalised, special tokens added). Throws
  /// [ArgumentError] for [options] this engine cannot apply
  /// ([checkEmbeddingOptions]; on the NPU a vision budget other than the
  /// engine's own, as on the web, unless `minVisionTokensPerImage` is set:
  /// [liteRtLmNpuOneVisionSignature]).
  Future<List<double>> embed(
    EmbedderInput input, {
    EmbeddingOptions options = const EmbeddingOptions(),
  }) async {
    final b = _bindings;
    if (!_loaded || _closed || b == null) {
      throw const EmbedderEngineException(
        'LiteRtLmEmbedder.embed() needs a loaded, open pass',
      );
    }
    checkEmbeddingOptions(
      options,
      dimension: _dimension,
      engineVisionTokensPerImage: _images ? _config.visionTokensPerImage : null,
      budgets: liteRtLmVisionTokenBudgets,
      onlyEngineBudget: _onNpu && _config.minVisionTokensPerImage == null
          ? liteRtLmNpuOneVisionSignature
          : null,
      minEngineBudget: _config.minVisionTokensPerImage,
    );
    final parts = embeddingParts(input);
    final kinds = {for (final part in parts) part.kind};
    if (parts.isEmpty ||
        (kinds.contains(EmbeddingPartKind.image) && !_images) ||
        (kinds.contains(EmbeddingPartKind.audio) && !_audio)) {
      // Core refuses all of these before sending (only the modalities the
      // model was loaded with, and never an input without a part); reaching
      // here is a host bug.
      throw EmbedderEngineException(
        'litertlm_dart embeds text and the media this model was '
        'loaded with, got $input',
      );
    }
    final images = kinds.contains(EmbeddingPartKind.image);
    final audio = kinds.contains(EmbeddingPartKind.audio);

    // Everything below is synchronous: the native error state is
    // thread-local, and an `await` could resume this isolate on another
    // thread before it is read.
    final handles = <Pointer<LiteRtLmInputData>>[];
    // The engine's defaults use the options made at load; any other request
    // gets its own, deleted with the request.
    final requestOptions = options.isDefault
        ? _options
        : _createOptions(b, options);
    try {
      for (final part in parts) {
        handles.add(_createPart(b, part));
      }
      final partArray = _alloc<Pointer<LiteRtLmInputData>>(handles.length);
      try {
        for (var i = 0; i < handles.length; i++) {
          partArray[i] = handles[i];
        }
        final (:response, :code, :message) = _compute(
          b,
          partArray,
          handles.length,
          options: requestOptions,
        );
        if (response == nullptr) {
          // kTruncate: an overflow returns a (truncated) response, never NULL.
          throw EmbedderEngineException(
            code == _statusInvalidArgument && images
                // stb refusing the bytes (measured: a truncated PNG,
                // "outofdata").
                ? 'LiteRT-LM could not decode an image for $_file (a corrupt '
                      'or truncated file?): $message'
                : code == _statusUnknown && audio
                // miniaudio refusing the bytes (measured: a WAV header with
                // no samples, a RIFF header over garbage).
                ? 'LiteRT-LM could not decode the audio for $_file (a corrupt '
                      'file?): $message'
                : 'compute_embedding failed for $_file: $message',
            nativeCode: code == _statusOk ? null : code,
          );
        }
        try {
          return _vectorOf(b, response, size: options.outputSize ?? _dimension);
        } finally {
          b.litert_lm_embedding_response_delete(response);
        }
      } finally {
        _alloc.free(partArray);
      }
    } finally {
      for (final handle in handles) {
        b.litert_lm_input_data_delete(handle);
      }
      if (requestOptions != _options) {
        b.litert_lm_embedding_options_delete(requestOptions);
      }
    }
  }

  /// One `LiteRtLmInputData` holding [part]'s bytes (the engine copies them).
  Pointer<LiteRtLmInputData> _createPart(
    LiteRtLmEmbeddingBindings b,
    EmbeddingPart part,
  ) {
    final bytes = part.bytes;
    final buffer = _alloc<Uint8>(math.max(bytes.length, 1));
    final Pointer<LiteRtLmInputData> handle;
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      // Copies the bytes (std::string). Fails only for an unknown type.
      handle = _createInputData(
        b,
        switch (part.kind) {
          EmbeddingPartKind.text =>
            LiteRtLmInputDataType.kLiteRtLmInputDataTypeText,
          EmbeddingPartKind.image =>
            LiteRtLmInputDataType.kLiteRtLmInputDataTypeImage,
          EmbeddingPartKind.audio =>
            LiteRtLmInputDataType.kLiteRtLmInputDataTypeAudio,
        },
        buffer,
        bytes.length,
      );
    } finally {
      _alloc.free(buffer);
    }
    if (handle == nullptr) {
      throw EmbedderEngineException(
        'litert_lm_input_data_create failed for a ${part.kind.name} part',
      );
    }
    return handle;
  }

  /// One `LiteRtLmInputData` of [type] over [size] bytes at [data], or NULL
  /// when the create fails.
  Pointer<LiteRtLmInputData> _createInputData(
    LiteRtLmEmbeddingBindings b,
    LiteRtLmInputDataType type,
    Pointer<Uint8> data,
    int size,
  ) {
    final out = _alloc<Pointer<LiteRtLmInputData>>();
    try {
      final code = b.litert_lm_input_data_create(type, data.cast(), size, out);
      return code == _statusOk ? out.value : nullptr;
    } finally {
      _alloc.free(out);
    }
  }

  /// A response getter's int, or -1 when it fails.
  int _responseInt(int Function(Pointer<Int>) get) {
    final out = _alloc<Int>();
    try {
      return get(out) == _statusOk ? out.value : -1;
    } finally {
      _alloc.free(out);
    }
  }

  /// The [response]'s vector as size and values; size -1 and NULL values
  /// when a getter fails.
  ({int size, Pointer<Float> values}) _responseVector(
    LiteRtLmEmbeddingBindings b,
    Pointer<LiteRtLmEmbeddingResponse> response,
  ) {
    final size = _alloc<Size>();
    final values = _alloc<Pointer<Float>>();
    try {
      final ok =
          b.litert_lm_embedding_response_get_size(response, size) ==
              _statusOk &&
          b.litert_lm_embedding_response_get_values(response, values) ==
              _statusOk;
      return ok
          ? (size: size.value, values: values.value)
          : (size: -1, values: nullptr);
    } finally {
      _alloc.free(size);
      _alloc.free(values);
    }
  }

  /// The vector in [response], [size] values long (the dimension, or the
  /// request's `outputSize`), or the overflow it reports.
  List<double> _vectorOf(
    LiteRtLmEmbeddingBindings b,
    Pointer<LiteRtLmEmbeddingResponse> response, {
    required int size,
  }) {
    final inputLength = _responseInt(
      (out) => b.litert_lm_embedding_response_get_input_length(response, out),
    );
    final truncatedLength = _responseInt(
      (out) =>
          b.litert_lm_embedding_response_get_truncated_length(response, out),
    );
    if (inputLength < 0 || truncatedLength < 0) {
      // A failed getter (or a negative count) on a response that exists.
      throw EmbedderEngineException(
        '$_file returned a response without token counts (input length '
        '$inputLength, truncated length $truncatedLength)',
      );
    }
    // A count past the limit with nothing reported truncated would be a
    // runtime that fills the getters differently (a later pin): refused too,
    // against the limit read at load, never returned as a vector.
    if (truncatedLength > 0 || inputLength > _maxInputTokens) {
      // §4.8, the P3 gate: the engine kept the first truncatedLength tokens.
      // A vector of part of the input is not what was asked for.
      final limit = truncatedLength > 0 ? truncatedLength : _maxInputTokens;
      throw EmbedderInputTooLongException(
        'The input is $inputLength tokens long; $_file accepts at most '
        '$limit (task prefix, BOS and EOS included, and media too: about 140 '
        'tokens per image and 25 per second of audio). Nothing was embedded; '
        'split the input and embed the pieces.',
        maxInputTokens: limit,
        actualTokens: inputLength,
      );
    }
    final (size: got, :values) = _responseVector(b, response);
    if (got != size || values == nullptr) {
      throw EmbedderEngineException(
        '$_file returned a vector of $got values for '
        '${size == _dimension ? 'dimension $_dimension' : 'outputSize $size'}',
      );
    }
    // The values belong to the response: copy before deleting it.
    return List<double>.generate(got, (i) => values[i]);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _free();
  }

  /// Deletes the options and the engine, whichever exist. Idempotent.
  void _free() {
    final b = _bindings;
    if (b == null) return;
    final options = _options;
    final engine = _engine;
    _options = nullptr;
    _engine = nullptr;
    if (options != nullptr) b.litert_lm_embedding_options_delete(options);
    if (engine != nullptr) {
      _npuCall(() => b.litert_lm_embedding_engine_delete(engine));
    }
    // After the delete, which removes the banks the dispatch wrote.
    _banks?.release();
    _banks = null;
  }

  bool get _onNpu => _config.npuTarget != null;

  /// The vision tower runs on the GPU beside the GPU text tower: images
  /// declared and the tower left unnamed (`visionBackend: gpu` on a
  /// `liteRtLmEmbeddingGpuVisionAbis` host). It writes ML Drift caches of its
  /// own (`.vision_encoder_…_mldrift_*`, at engine create, macOS 2026-12-15).
  bool get _visionOnGpu =>
      _config.gpu &&
      !_config.visionTowerOnCpu &&
      _config.declaredMedia.contains(EmbedderModality.image);

  /// The towers whose ML Drift caches a GPU load checks.
  List<String> get _gpuTowers => [_textTower, if (_visionOnGpu) _visionTower];

  /// Runs [body] as an NPU call must run on Linux: with SIGPROF blocked on
  /// this thread. A debug or profile VM samples every isolate thread with it,
  /// and Qualcomm's QNN backend does not survive that on Linux (measured on a
  /// QCS8275: engine create fails under the profiler, and works with the
  /// signal blocked). The LLM client blocks it around its engine create; this
  /// pass runs the engine synchronously on its worker's thread, so create,
  /// compute and delete all get it. Android's FastRPC survives the signal.
  T _npuCall<T>(T Function() body) =>
      _onNpu && Platform.isLinux ? withSigprofBlocked(body) : body();

  /// One `compute_embedding` of the [count] [parts], with the error copied in
  /// the same synchronous segment (and the same SIGPROF mask) as the call.
  ({Pointer<LiteRtLmEmbeddingResponse> response, int code, String message})
  _compute(
    LiteRtLmEmbeddingBindings b,
    Pointer<Pointer<LiteRtLmInputData>> parts,
    int count, {
    Pointer<LiteRtLmEmbeddingOptions>? options,
  }) => _npuCall(() {
    // The error state is per thread and survives successful calls: clear it,
    // so a failure with nothing reported is never read as an old message.
    b.litert_lm_clear_last_error();
    final out = _alloc<Pointer<LiteRtLmEmbeddingResponse>>();
    try {
      final code = b.litert_lm_embedding_engine_compute_embedding(
        _engine,
        parts,
        count,
        options ?? _options,
        out,
      );
      final response = code == _statusOk
          ? out.value
          : nullptr.cast<LiteRtLmEmbeddingResponse>();
      if (response != nullptr) {
        return (response: response, code: 0, message: '');
      }
      return (response: response, code: code, message: _lastError(b, code));
    } finally {
      _alloc.free(out);
    }
  });

  /// The text the NPU load check embeds.
  static const _probeText = 'task: search result | query: probe';

  /// Embeds [_probeText] on a just-created NPU engine and throws
  /// [EmbedderLoadException] unless it gets [dimension] finite values that
  /// are not all zero. `engine_create` does not run the graph — it reports a
  /// failed warm-up only in the native log — so without this a bundle the NPU
  /// cannot run (another SoC's, or a stack without this Hexagon version's
  /// Skel) would load and fail on the first request instead. Text only: the
  /// vision tower of a per-SoC bundle is compiled for the same SoC and loaded
  /// by the same dispatch, and probing it would cost an image embedding
  /// (about 0.3 s on an SM8650) at every load.
  /// One embedding of [_probeText] on the NPU [target] or, with no target,
  /// on the GPU; refuses an error, a wrong size, or a non-finite or zero
  /// vector.
  void _probeAccelerator(
    LiteRtLmEmbeddingBindings b,
    int dimension,
    NpuStamp? target,
  ) {
    final bytes = utf8.encode(_probeText);
    final buffer = _alloc<Uint8>(bytes.length);
    final Pointer<LiteRtLmInputData> part;
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      part = _createInputData(
        b,
        LiteRtLmInputDataType.kLiteRtLmInputDataTypeText,
        buffer,
        bytes.length,
      );
    } finally {
      _alloc.free(buffer);
    }
    if (part == nullptr) {
      throw const EmbedderLoadException(
        'litert_lm_input_data_create failed for the accelerator probe',
      );
    }
    final partArray = _alloc<Pointer<LiteRtLmInputData>>();
    try {
      partArray[0] = part;
      final (:response, :code, :message) = _compute(b, partArray, 1);
      if (response == nullptr) {
        throw EmbedderLoadException(
          target == null
              ? 'LiteRT-LM could not run $_file on the GPU: $message. Load it '
                    'on the CPU to embed there (Backend.cpu()).'
              : 'LiteRT-LM could not run $_file on the NPU of this device: '
                    '$message. The bundle is compiled for $target; '
                    '${liteRtLmNpuProbeFailureCauses(target)}, it fails this '
                    'way.',
          nativeCode: code == _statusOk ? null : code,
        );
      }
      try {
        final (:size, :values) = _responseVector(b, response);
        final fault = size != dimension || values == nullptr
            ? '$size values for dimension $dimension'
            : _vectorFault(values, size);
        if (fault != null) {
          throw EmbedderLoadException(
            '$_file on the ${target == null ? 'GPU' : '$target NPU'} '
            'returned $fault for a test input; it is not used.',
          );
        }
      } finally {
        b.litert_lm_embedding_response_delete(response);
      }
    } finally {
      b.litert_lm_input_data_delete(part);
      _alloc.free(partArray);
    }
  }

  /// What is wrong with a vector of [size] [values], or null: a NaN or an
  /// infinity, or all zeros.
  static String? _vectorFault(Pointer<Float> values, int size) {
    var nonZero = false;
    for (var i = 0; i < size; i++) {
      final v = values[i];
      if (!v.isFinite) return 'a non-finite value ($v at $i)';
      if (v != 0) nonZero = true;
    }
    return nonZero ? null : 'an all-zero vector';
  }

  // ── ModelInfo ──────────────────────────────────────────────────────────

  _ModelInfo _readModelInfo(LiteRtLmEmbeddingBindings b) {
    final path = _config.modelPath.toNativeUtf8(allocator: _alloc);
    final out = _alloc<Pointer<LiteRtLmLoadedFile>>();
    final Pointer<LiteRtLmLoadedFile> file;
    final int code;
    try {
      b.litert_lm_clear_last_error();
      code = b.litert_lm_loaded_file_create(path.cast(), out);
      file = code == _statusOk ? out.value : nullptr;
    } finally {
      _alloc.free(path);
      _alloc.free(out);
    }
    if (file == nullptr) {
      final message = _lastError(b, code);
      throw EmbedderLoadException(
        'LiteRT-LM could not read $_file: $message',
        nativeCode: code == _statusOk ? null : code,
      );
    }
    try {
      final rawType = _alloc<UnsignedInt>();
      final dimension = _alloc<Int32>();
      final LiteRtLmModelType type;
      final int dimensionValue;
      try {
        _modelInfoRead(
          b,
          'litert_lm_loaded_file_model_type',
          b.litert_lm_loaded_file_model_type(file, rawType),
          absentAllowed: false,
        );
        try {
          type = LiteRtLmModelType.fromValue(rawType.value);
        } on ArgumentError {
          // A model type newer than these bindings: not one this pass runs.
          return _unknownModelInfo;
        }
        // NOT_FOUND on a bundle that is not an embedder: -1, as before 1.0.
        dimensionValue =
            _modelInfoRead(
              b,
              'litert_lm_loaded_file_embedding_dimension',
              b.litert_lm_loaded_file_embedding_dimension(file, dimension),
            )
            ? dimension.value
            : -1;
      } finally {
        _alloc.free(rawType);
        _alloc.free(dimension);
      }
      return (
        type: type,
        dimension: dimensionValue,
        textSignatures: _signatures(
          b,
          'litert_lm_loaded_file_embedding_signature_selection',
          (lengths, max, count) =>
              b.litert_lm_loaded_file_embedding_signature_selection(
                file,
                lengths,
                max,
                count,
              ),
        ),
        visionSignatures: _signatures(
          b,
          'litert_lm_loaded_file_vision_signature_selection',
          (lengths, max, count) =>
              b.litert_lm_loaded_file_vision_signature_selection(
                file,
                lengths,
                max,
                count,
              ),
        ),
      );
    } finally {
      b.litert_lm_loaded_file_delete(file);
    }
  }

  /// A ModelInfo length list: the count first (a NULL array), then the
  /// values. Null when the file defines none (NOT_FOUND); any other failure
  /// refuses the load ([_modelInfoRead]).
  List<int>? _signatures(
    LiteRtLmEmbeddingBindings b,
    String call,
    int Function(Pointer<Int32> lengths, int max, Pointer<Size> count) read,
  ) {
    final countOut = _alloc<Size>();
    try {
      if (!_modelInfoRead(b, call, read(nullptr, 0, countOut))) return null;
      final count = countOut.value;
      if (count == 0) return const [];
      final lengths = _alloc<Int32>(count);
      try {
        _modelInfoRead(
          b,
          call,
          read(lengths, count, countOut),
          absentAllowed: false,
        );
        final written = math.min(countOut.value, count);
        return [for (var i = 0; i < written; i++) lengths[i]];
      } finally {
        _alloc.free(lengths);
      }
    } finally {
      _alloc.free(countOut);
    }
  }

  /// Whether a ModelInfo read found its value: true for OK, false for
  /// NOT_FOUND (the file does not define it) when [absentAllowed]. Any other
  /// status is a read that failed, never taken for an absent value: an
  /// [EmbedderLoadException] naming [call].
  bool _modelInfoRead(
    LiteRtLmEmbeddingBindings b,
    String call,
    int code, {
    bool absentAllowed = true,
  }) {
    if (code == _statusOk) return true;
    if (code == _statusNotFound && absentAllowed) return false;
    throw EmbedderLoadException(
      'LiteRT-LM could not read $_file ($call failed with '
      '${liteRtLmStatusName(code)}): ${_lastError(b, code)}',
      nativeCode: code,
    );
  }

  /// Refuses what this pass cannot run, from ModelInfo alone; returns the
  /// text signatures.
  List<int> _checkModelInfo(_ModelInfo info) {
    switch (info.type) {
      case LiteRtLmModelType.kLiteRtLmModelTypeEmbedding:
        break;
      case LiteRtLmModelType.kLiteRtLmModelTypeLlm:
        _refuse(
          '$_file is an LLM bundle, not an embedder: load it with Engine for '
          'inference, and an EmbeddingGemma 2 bundle with EmbeddingEngine.',
        );
      case LiteRtLmModelType.kLiteRtLmModelTypeUnknown || null:
        _refuse('$_file is not a LiteRT-LM embedding bundle.');
    }
    if (info.dimension <= 0) {
      _refuse('$_file declares no embedding dimension.');
    }
    final text = info.textSignatures;
    if (text == null || !text.any((length) => length > 0)) {
      _refuse('$_file declares no text signature to embed with.');
    }
    final media = _config.declaredMedia;
    if (media.contains(EmbedderModality.audio)) {
      // describe() already refused a bundle without one; this is the backstop
      // for a pass built by any other route.
      requireLiteRtLmAudioEncoder(_config.modelPath);
    }
    if (media.contains(EmbedderModality.image)) {
      // D23: from the vision signatures, never supports_input_modality.
      if (!_hasVision(info)) {
        _refuse(liteRtLmNoVisionEncoderMessage(_file));
      }
      final budgets = info.visionSignatures!;
      final budget = _config.visionTokensPerImage;
      if (!budgets.contains(budget)) {
        _refuse(
          '$_file has vision signatures for ${budgets.join(' and ')} tokens '
          'per image, not $budget: '
          'visionTokensPerImage must be one of '
          'them.',
        );
      }
    }
    return text;
  }

  /// Whether the bundle has a vision encoder: a non-empty vision signature
  /// list (`[70, 140]` on the 440m and 740m, -1 on the 270m).
  static bool _hasVision(_ModelInfo info) =>
      info.visionSignatures?.any((length) => length > 0) ?? false;

  Never _refuse(String message) => throw EmbedderLoadException(message);

  // ── Cache directory (D22) ──────────────────────────────────────────────

  /// Creates `<cacheBase>/<liteRtLmCacheDirName>/` for this copy of the
  /// bundle and returns its path, with the bundle's size (which the engine's
  /// cache file names repeat). Nothing else is touched until the engine
  /// exists ([_deleteStaleSiblings]).
  ({String cacheDir, int modelSize}) _createCacheDir() {
    try {
      final stat = File(_config.modelPath).statSync();
      if (stat.type == FileSystemEntityType.notFound) {
        throw FileSystemException('model file not found', _config.modelPath);
      }
      final name = liteRtLmCacheDirName(
        _file,
        size: stat.size,
        modified: stat.modified,
      );
      final dir = Directory(
        '${_config.cacheBase}${Platform.pathSeparator}$name',
      )..createSync(recursive: true);
      return (cacheDir: dir.path, modelSize: stat.size);
    } on FileSystemException catch (e) {
      throw EmbedderLoadException(
        'could not create the embedding cache directory for $_file under '
        '${_config.cacheBase}: ${e.osError?.message ?? e.message}',
        cause: e,
      );
    }
  }

  /// Deletes the caches earlier copies of this file name left (a re-download
  /// or a new revision under the same name changes size or mtime). Runs only
  /// after this pass's engine exists — after a successful load, or right
  /// before the no-cache refusal — and spares any sibling touched within
  /// [_siblingGrace] — directory or newest entry — because another process
  /// (an app extension sharing the container, the app mid-replacement) may be
  /// creating its engine from it right now; it is collected by a later load.
  /// Costs disk, never correctness: a sibling that will not go is logged and
  /// the rest are still tried.
  void _deleteStaleSiblings(String cacheDir) {
    final keep = _fileName(cacheDir);
    final ours = RegExp(
      '^${liteRtLmCacheDirPrefix(_file)}-[0-9a-z]+-[0-9a-z]+\$',
    );
    final List<FileSystemEntity> entries;
    try {
      // Sorted, so the order is the same everywhere (listing order is not).
      entries = Directory(_config.cacheBase).listSync()
        ..sort((a, b) => a.path.compareTo(b.path));
    } on FileSystemException catch (e) {
      runtimeLog(
        '[LiteRtLmEmbeddingPass] could not list ${_config.cacheBase}: $e',
      );
      return;
    }
    final now = _now();
    for (final entry in entries) {
      final name = _fileName(entry.path);
      if (entry is! Directory || name == keep || !ours.hasMatch(name)) {
        continue;
      }
      try {
        if (now.difference(_lastTouched(entry)) < _siblingGrace) continue;
        entry.deleteSync(recursive: true);
      } on FileSystemException catch (e) {
        runtimeLog(
          '[LiteRtLmEmbeddingPass] could not delete the stale cache '
          '${entry.path}: $e',
        );
      }
    }
  }

  /// The latest modification of [dir] itself or of anything directly in it.
  static DateTime _lastTouched(Directory dir) {
    var latest = dir.statSync().modified;
    for (final entry in dir.listSync()) {
      final modified = entry.statSync().modified;
      if (modified.isAfter(latest)) latest = modified;
    }
    return latest;
  }

  /// How recently a sibling cache may have been touched and still be spared.
  static const _siblingGrace = Duration(minutes: 10);

  /// The engine writes its weight cache at create: one file per tower that
  /// runs on CPU (the text and vision towers of every bundle that has them,
  /// whatever was declared, and the 740m's audio tower), each opened and given
  /// its header at once. A tower whose file could not be created (a path too
  /// long for the platform, a directory this process cannot write to,
  /// possibly no free space at all) runs without one — slower to load and,
  /// measured on the 270m, about 290 MB larger — and says so only in the
  /// native log, which this pass does not capture. Said here in release
  /// builds too, because that is a cost the app pays silently; with
  /// [LiteRtLmEmbeddingConfig.requireWeightCache], no cache at all is a load
  /// failure instead (the caller deletes the engine). A disk that fills while
  /// the cache is built never gets here: XNNPack aborts the process.
  ///
  /// A real cache is what [liteRtLmWrittenWeightCaches] finds: a 0-byte or
  /// header-only file is what a failed or partial header write left, not a
  /// cache. The refusal looks at the directory as a whole. The towers whose
  /// file is expected ([text], [vision], [audio]) are matched by the tower's
  /// name in the file name (upstream constants) and only warned about: a wrong
  /// guess must never refuse a load that works.
  void _checkWeightCache(
    String cacheDir, {
    required int modelSize,
    required bool text,
    required bool vision,
    required bool audio,
  }) {
    final List<String> written;
    try {
      written = liteRtLmWrittenWeightCaches(Directory(cacheDir).listSync());
    } on FileSystemException catch (e) {
      // The directory existed a moment ago. With the flag, an unchecked cache
      // is not a confirmed one; without it, said, since a directory nobody
      // can list is most likely one the engine could not write to either.
      final what =
          'could not check the weight cache LiteRT-LM was to write to '
          '$cacheDir while loading $_file: ${e.osError?.message ?? e.message}';
      if (_config.requireWeightCache) {
        throw EmbedderLoadException(what, cause: e);
      }
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: $what. '
        '`requireWeightCache: true` makes this a load '
        'failure.',
      );
      return;
    }
    // How long [tower]'s cache file path is (what MAX_PATH applies to), and
    // what likely kept the engine from creating it.
    String pathAndCauses(String tower) {
      final length = liteRtLmCacheFilePathLength(
        cacheDir,
        _file,
        modelSize,
        tower: tower,
      );
      final causes = liteRtLmNoWeightCacheCauses(
        cachePathLength: length,
        windows: Platform.isWindows,
      );
      return 'The cache file path is about $length characters long. $causes';
    }

    String towerName(String tower) => switch (tower) {
      _textTower => 'the text tower',
      _visionTower => 'the vision tower',
      _ => 'the audio tower',
    };
    if (written.isEmpty) {
      // The tower whose file was surely expected: the text tower on CPU, the
      // vision tower beside a GPU text tower, the audio tower on the NPU (or
      // beside a GPU text tower on a bundle without vision).
      final first = text
          ? _textTower
          : vision
          ? _visionTower
          : _audioTower;
      final why = pathAndCauses(first);
      // On the GPU and the NPU the text tower writes no XNNPack cache: the
      // towers it was expected for are named, and the 270m figure (its text
      // tower) does not apply.
      final towers = [if (vision) _visionTower, if (audio) _audioTower];
      final whose = text
          ? ''
          : ' for ${towers.map(towerName).join(' and ')}, which '
                '${towers.length == 1 ? 'runs' : 'run'} on CPU,';
      final cost = text
          ? 'slower to load; about 290 MB more memory for the 270m'
          : 'slower to load, more memory';
      if (_config.requireWeightCache) {
        // Collected first, as after a successful create (the engine exists):
        // an older copy's cache may be what left no free space, and keeping
        // it would refuse every later load too.
        _deleteStaleSiblings(cacheDir);
        throw EmbedderLoadException(
          'LiteRT-LM wrote no weight cache to $cacheDir$whose while loading '
          '$_file, and `requireWeightCache: true` '
          'refuses to run it without one ($cost). $why',
        );
      }
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: LiteRT-LM wrote no weight cache '
        'to $cacheDir$whose while loading $_file, so this embedder runs '
        'without one ($cost). $why '
        '`requireWeightCache: true` makes this a load '
        'failure.',
      );
      return;
    }
    bool has(String tower) => written.any((name) => name.contains(tower));
    final missing = [
      if (text && !has('$_textTower.')) _textTower,
      if (vision && !has('$_visionTower.')) _visionTower,
      if (audio && !has('audio_encoder.')) _audioTower,
    ];
    if (missing.isEmpty) return;
    // The path reported is the last tower's, the longest name of them (text,
    // then vision, then audio).
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: LiteRT-LM wrote no weight cache for '
      '${missing.map(towerName).join(' and ')} of $_file to $cacheDir, so '
      '${missing.length == 1 ? 'it runs' : 'they run'} without one (slower to '
      'load, more memory). ${pathAndCauses(missing.last)}',
    );
  }

  /// What a GPU load without ML Drift's caches costs, from the 270m's
  /// measurements (README): the first load, which builds them, against a
  /// load that finds them.
  static const _coldGpuCost =
      'every GPU load then compiles the programs and uploads the weights '
      'again (measured on the 270m: 5.9-8.2 s for a first load, 1.7-3.6 s for '
      'one that finds the caches)';

  /// Refuses (with [LiteRtLmEmbeddingConfig.requireWeightCache]) or warns
  /// about, before the engine exists, GPU cache files LiteRT's WebGPU
  /// accelerator cannot create in [cacheDir] ([liteRtLmGpuCachePathProblem]).
  /// The directory is not shortened for it: its name is already the short
  /// form, and the rest is the app's cache path and the model's file name.
  /// Returns, per tower on the GPU, the cache kinds (`weight`, `program`) it
  /// warned about, so the check after the probe does not warn again about
  /// those, and still warns about one missing for another reason.
  Map<String, Set<String>> _checkGpuCachePaths(
    String cacheDir,
    int modelSize,
  ) => {
    for (final tower in _gpuTowers)
      tower: _checkGpuTowerCachePaths(cacheDir, modelSize, tower),
  };

  /// [_checkGpuCachePaths] for one tower on the GPU: each tower's file names
  /// have their own length (the vision tower's are two characters longer),
  /// so each is checked, and warned about, on its own.
  Set<String> _checkGpuTowerCachePaths(
    String cacheDir,
    int modelSize,
    String tower,
  ) {
    final check = liteRtLmGpuCachePathCheck(
      cacheDir,
      _file,
      modelSize,
      windows: Platform.isWindows,
      ansiCodePageIsUtf8: _ansiCodePageIsUtf8(),
      tower: tower,
    );
    if (check == null) return const {};
    // The text tower's message stays as it was; another tower is named.
    final of = tower == _textTower ? '' : ' for the vision tower';
    final both = check.kinds.length == 2;
    // A cache directory the engine likely cannot use is not claimed to load
    // cold: what happens then is not measured.
    final cost = check.cacheDirOutsideAnsi
        ? ''
        : both
        ? ' Without them $_coldGpuCost.'
        : check.kinds.contains('program')
        ? ' Without it every GPU load compiles the programs again.'
        : ' Without it every GPU load uploads the weights again.';
    final what =
        'LiteRT-LM cannot write the GPU '
        '${both ? 'caches' : '${check.kinds.single} cache'}$of of $_file under '
        'the cache root ${_config.cacheBase}: ${check.problem}.$cost A shorter '
        'model file name or app cache path, in ASCII, avoids it.';
    if (_config.requireWeightCache) {
      throw EmbedderLoadException(
        '$what `requireWeightCache: true` refuses to '
        'run it.',
      );
    }
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: $what '
      '`requireWeightCache: true` makes this a load '
      'failure.',
    );
    return check.kinds;
  }

  /// Logs [cacheDir]'s files and their sizes (debug, `runtimeLog`): when ML
  /// Drift writes each GPU cache — at create, at the first run, or only at
  /// engine delete — is not documented, and a device run reads it here.
  void _logCacheListing(String cacheDir, String when) {
    try {
      final files = Directory(cacheDir).listSync().whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      runtimeLog(
        '[LiteRtLmEmbeddingPass] $cacheDir $when: '
        '${files.isEmpty ? 'empty' : files.map((f) => '${_fileName(f.path)} ${_sizeOf(f)} B').join(', ')}',
      );
    } on FileSystemException catch (e) {
      runtimeLog('[LiteRtLmEmbeddingPass] could not list $cacheDir $when: $e');
    }
  }

  /// After the probe embedding on the GPU, looks for ML Drift's two caches
  /// of each tower on the GPU ([_gpuTowers], [liteRtLmWrittenGpuCaches]). As on CPU, the refusal under
  /// [LiteRtLmEmbeddingConfig.requireWeightCache] needs no GPU cache at all
  /// and one missing beside the other is a printed warning either way. That
  /// split is the assumption a device run confirms (the listings
  /// [_logCacheListing] prints): the weight cache is written while the engine
  /// is created, and the program cache by then or at the probe, the graph's
  /// first run. A cache written only at engine delete would refuse every GPU
  /// load under the flag on its first start, which the integration tests,
  /// registered with the flag, would show.
  ///
  /// [pathWarned]: per tower, the cache kinds the check before create already
  /// warned about ([_checkGpuCachePaths]); a missing one of those is not
  /// warned about twice, a missing one it did not name for that tower is.
  /// The refusal is not affected: with the flag, that check refused first.
  void _checkGpuCache(
    String cacheDir, {
    required int modelSize,
    required Map<String, Set<String>> pathWarned,
  }) {
    final List<FileSystemEntity> entries;
    try {
      entries = Directory(cacheDir).listSync();
    } on FileSystemException catch (e) {
      final what =
          'could not check the GPU caches LiteRT-LM was to write to $cacheDir '
          'while loading $_file: ${e.osError?.message ?? e.message}';
      if (_config.requireWeightCache) {
        throw EmbedderLoadException(what, cause: e);
      }
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: $what. '
        '`requireWeightCache: true` makes this a load '
        'failure.',
      );
      return;
    }
    for (final tower in _gpuTowers) {
      _checkGpuTowerCache(
        cacheDir,
        entries,
        tower: tower,
        modelSize: modelSize,
        pathWarned: pathWarned[tower] ?? const {},
      );
    }
  }

  /// [_checkGpuCache] for one tower on the GPU: the text tower, and the
  /// vision tower when it runs there ([_visionOnGpu]).
  void _checkGpuTowerCache(
    String cacheDir,
    List<FileSystemEntity> entries, {
    required String tower,
    required int modelSize,
    required Set<String> pathWarned,
  }) {
    final written = liteRtLmWrittenGpuCaches(entries, tower: tower);
    final unwarned = {
      if (!written.weight) 'weight',
      if (!written.program) 'program',
    }.difference(pathWarned);
    if (unwarned.isEmpty) return;
    // The text tower's messages stay as they were; another tower is named.
    final of = tower == _textTower ? '' : ' for the vision tower';
    final names = liteRtLmGpuCacheFileNames(_file, modelSize, tower: tower);
    final path = '$cacheDir${Platform.pathSeparator}${names.program}';
    final why =
        'The program cache file path is about ${path.length} characters long. '
        '${liteRtLmNoWeightCacheCauses(cachePathLength: path.length, windows: Platform.isWindows)}';
    if (unwarned.length == 2) {
      if (_config.requireWeightCache) {
        // As on CPU: an older copy's cache may be what left no free space.
        _deleteStaleSiblings(cacheDir);
        throw EmbedderLoadException(
          'LiteRT-LM wrote no GPU cache (ML Drift weight and program caches)'
          '$of to $cacheDir while loading $_file, and '
          '`requireWeightCache: true` refuses to run it '
          'without them: $_coldGpuCost. $why',
        );
      }
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: LiteRT-LM wrote no GPU cache (ML '
        'Drift weight and program caches)$of to $cacheDir while loading $_file: '
        '$_coldGpuCost. $why `requireWeightCache: true` '
        'makes this a load failure.',
      );
      return;
    }
    final missing = unwarned.single;
    // ignore: avoid_print
    print(
      '[litertlm_dart] WARNING: LiteRT-LM wrote no GPU $missing '
      'cache (ML Drift)$of to $cacheDir while loading $_file, so the next GPU '
      'load ${missing == 'program' ? 'compiles the programs' : 'uploads the weights'} '
      'again. $why',
    );
  }

  // ── Settings, engine, options ──────────────────────────────────────────

  Pointer<LiteRtLmEmbeddingEngine> _createEngine(
    LiteRtLmEmbeddingBindings b, {
    required int maxInputLength,
    required String cacheDir,
    required int? visionTokensPerImage,
    int? minVisionTokensPerImage,
    required bool audio,
  }) {
    final path = _config.modelPath.toNativeUtf8(allocator: _alloc);
    final backend = _config.backend.name.toNativeUtf8(allocator: _alloc);
    // Tower backends NULL (D26): present towers run on the main backend, and
    // naming one the bundle lacks fails create with code 5. describe() names
    // a tower cpu where NULL would fail or is not measured: the per-SoC 740m
    // bundles compile the audio encoder for cpu/gpu only — on the NPU its
    // NULL backend fails create with "Audio backend constraint mismatch.
    // Model requires one of [cpu,gpu] but Audio backend is NPU" (Galaxy S26+,
    // SM8850, 2026-10-13) — while the Apple Core AI 740m declares its audio
    // and vision encoders for the NPU alone, and there a cpu name fails
    // ("Model requires one of [npu] but Audio backend is CPU"), so they stay
    // NULL. With the text tower on the GPU every tower the container has is
    // named cpu (describe() read which), except the vision tower on a host
    // where it ran on the GPU; the bundles' `tf_lite_end_of_vision`/`_audio`
    // sections are themselves constrained to cpu.
    final visionBackend = _config.visionTowerOnCpu
        ? 'cpu'.toNativeUtf8(allocator: _alloc)
        : nullptr;
    final audioBackend =
        !_config.audioTowerOnNpu &&
            ((_onNpu && audio) || _config.audioTowerOnCpu)
        ? 'cpu'.toNativeUtf8(allocator: _alloc)
        : nullptr;
    final settingsOut = _alloc<Pointer<LiteRtLmEmbeddingEngineSettings>>();
    final Pointer<LiteRtLmEmbeddingEngineSettings> settings;
    final int settingsCode;
    try {
      b.litert_lm_clear_last_error();
      settingsCode = b.litert_lm_embedding_engine_settings_create(
        path.cast(),
        backend.cast(),
        visionBackend.cast(),
        audioBackend.cast(),
        settingsOut,
      );
      settings = settingsCode == _statusOk ? settingsOut.value : nullptr;
    } finally {
      _alloc.free(settingsOut);
      _alloc.free(path);
      _alloc.free(backend);
      if (visionBackend != nullptr) _alloc.free(visionBackend);
      if (audioBackend != nullptr) _alloc.free(audioBackend);
    }
    if (settings == nullptr) {
      final code = settingsCode;
      final message = _lastError(b, code);
      throw EmbedderLoadException(
        'LiteRT-LM could not build embedding settings for $_file: $message',
        nativeCode: code == _statusOk ? null : code,
      );
    }
    void setter(String call, int code) => _checkSetter(b, call, code);
    try {
      final dir = cacheDir.toNativeUtf8(allocator: _alloc);
      try {
        setter(
          'litert_lm_embedding_engine_settings_set_cache_dir',
          b.litert_lm_embedding_engine_settings_set_cache_dir(
            settings,
            dir.cast(),
          ),
        );
      } finally {
        _alloc.free(dir);
      }
      setter(
        'litert_lm_embedding_engine_settings_set_max_input_length',
        b.litert_lm_embedding_engine_settings_set_max_input_length(
          settings,
          maxInputLength,
        ),
      );
      // Kotlin's EmbeddingEngineConfig.activationDataType: LiteRT-LM sets it
      // on the main executor's settings (and the vision executor's, when
      // there is one); unset leaves the bundle's preferred type.
      final activation = _config.activationDataType;
      if (activation != null) {
        setter(
          'litert_lm_embedding_engine_settings_set_activation_data_type',
          b.litert_lm_embedding_engine_settings_set_activation_data_type(
            settings,
            LiteRtLmActivationDataType.fromValue(activation),
          ),
        );
      }
      final threads = _config.numThreads;
      if (threads != null) {
        setter(
          'litert_lm_embedding_engine_settings_set_num_threads',
          b.litert_lm_embedding_engine_settings_set_num_threads(
            settings,
            threads,
          ),
        );
      }
      if (visionTokensPerImage != null) {
        // D25: 140 by default, 70 opt-in; checked against the bundle's vision
        // signatures from ModelInfo already.
        setter(
          'litert_lm_embedding_engine_settings_set_vision_tokens_per_image',
          b.litert_lm_embedding_engine_settings_set_vision_tokens_per_image(
            settings,
            visionTokensPerImage,
          ),
        );
      }
      if (minVisionTokensPerImage != null) {
        setter(
          'litert_lm_embedding_engine_settings_set_min_vision_tokens_per_image',
          b.litert_lm_embedding_engine_settings_set_min_vision_tokens_per_image(
            settings,
            minVisionTokensPerImage,
          ),
        );
      }
      final dispatchDir = _config.npuDispatchDir;
      if (_onNpu && dispatchDir != null) {
        // Every executor: the towers run on the main backend, and each has
        // its own settings. Upstream skips a tower the bundle lacks.
        //
        // Intel (Windows): the LLM path also sets `use_hw_masking_for_npu`
        // false there (true for Intel's public Gemma 4 26B for Panther Lake,
        // whose NPU-compiled mask graphs are wrong, `npuHwMasking`), because the kWH mask method failed a CFG
        // check (0xc0000409) on Intel's preview NPUs. LiteRT-LM's embedding
        // engine never reads that flag (only the LLM NPU executor does), and
        // EmbeddingGemma 2 270m `_Intel_PTL` runs without it (Panther Lake,
        // 2026-10-21).
        final dir = dispatchDir.toNativeUtf8(allocator: _alloc);
        try {
          setter(
            'litert_lm_embedding_engine_settings_set_litert_dispatch_lib_dir',
            b.litert_lm_embedding_engine_settings_set_litert_dispatch_lib_dir(
              settings,
              dir.cast(),
            ),
          );
          setter(
            'litert_lm_embedding_engine_settings_set_vision_litert_dispatch_lib_dir',
            b.litert_lm_embedding_engine_settings_set_vision_litert_dispatch_lib_dir(
              settings,
              dir.cast(),
            ),
          );
          setter(
            'litert_lm_embedding_engine_settings_set_audio_litert_dispatch_lib_dir',
            b.litert_lm_embedding_engine_settings_set_audio_litert_dispatch_lib_dir(
              settings,
              dir.cast(),
            ),
          );
        } finally {
          _alloc.free(dir);
        }
      }
      // The Intel dispatch writes the bundle's weights to a bank in the temp
      // directory during the create (74.5 MB for the 270m): the ones new
      // after it are this engine's.
      final vendor = _onNpu ? npuVendorOf(_config.npuTarget!) : null;
      final claimBanks = vendor != null && npuStagesWeightBanks(vendor);
      final banksBefore = claimBanks ? listIntelWeightBanks() : null;
      final (:engine, :code, :message) = _npuCall(() {
        b.litert_lm_clear_last_error();
        final out = _alloc<Pointer<LiteRtLmEmbeddingEngine>>();
        try {
          final code = b.litert_lm_embedding_engine_create(settings, out);
          final engine = code == _statusOk
              ? out.value
              : nullptr.cast<LiteRtLmEmbeddingEngine>();
          if (engine != nullptr) return (engine: engine, code: 0, message: '');
          return (engine: engine, code: code, message: _lastError(b, code));
        } finally {
          _alloc.free(out);
        }
      });
      if (engine == nullptr) {
        throw EmbedderLoadException(
          _onNpu
              ? 'LiteRT-LM could not create the embedding engine for $_file '
                    'on the ${_config.npuTarget} NPU: $message'
              // LiteRT runs the GPU graph with no CPU accelerator: a missing
              // WebGPU adapter or an op it cannot place fails here.
              : _config.gpu
              ? 'LiteRT-LM could not create the embedding engine for $_file '
                    'on the GPU: $message. Load it on the CPU to embed there '
                    '(Backend.cpu()).'
              // Measured: a missing or read-only cache dir is code 3 at create.
              : code == _statusInvalidArgument
              ? 'LiteRT-LM refused the embedding cache directory $cacheDir '
                    '(missing or not writable): $message'
              : 'LiteRT-LM could not create the embedding engine for $_file: '
                    '$message',
          nativeCode: code == _statusOk ? null : code,
        );
      }
      if (claimBanks) {
        _banks = IntelWeightBankClaim.newSince(
          banksBefore,
          listIntelWeightBanks(),
        );
      }
      return engine;
    } finally {
      // The engine copied what it needs.
      b.litert_lm_embedding_engine_settings_delete(settings);
    }
  }

  /// Embedding options with [options] applied: normalised and special tokens
  /// on unless it says otherwise, kTruncate always. Made at load for the
  /// engine's defaults, and per [request] for any other options; a failure
  /// is then an [EmbedderEngineException], at load an
  /// [EmbedderLoadException].
  Pointer<LiteRtLmEmbeddingOptions> _createOptions(
    LiteRtLmEmbeddingBindings b, [
    EmbeddingOptions options = const EmbeddingOptions(),
  ]) {
    final request = !options.isDefault;
    void check(String call, int code) {
      try {
        _checkSetter(b, call, code);
      } on EmbedderLoadException catch (e) {
        if (!request) rethrow;
        throw EmbedderEngineException(e.message, nativeCode: e.nativeCode);
      }
    }

    final out = _alloc<Pointer<LiteRtLmEmbeddingOptions>>();
    final Pointer<LiteRtLmEmbeddingOptions> native;
    try {
      final code = b.litert_lm_embedding_options_create(out);
      native = code == _statusOk ? out.value : nullptr;
    } finally {
      _alloc.free(out);
    }
    if (native == nullptr) {
      // `new` in C++: it fails only on a NULL out-parameter.
      const failed = 'litert_lm_embedding_options_create failed';
      throw request
          ? const EmbedderEngineException(failed)
          : const EmbedderLoadException(failed);
    }
    try {
      check(
        'litert_lm_embedding_options_set_normalize',
        b.litert_lm_embedding_options_set_normalize(
          native,
          options.normalize ?? true,
        ),
      );
      // On by default (D26): BOS 2 / EOS 1, as Sentence Transformers; off
      // changes the vectors.
      check(
        'litert_lm_embedding_options_set_insert_special_tokens',
        b.litert_lm_embedding_options_set_insert_special_tokens(
          native,
          options.insertSpecialTokens ?? true,
        ),
      );
      // kTruncate (§4.8, the P3 gate): an overflowing input comes back as a
      // truncated response whose token counts the pass reports exactly.
      check(
        'litert_lm_embedding_options_set_input_overflow_strategy',
        b.litert_lm_embedding_options_set_input_overflow_strategy(
          native,
          LiteRtLmInputOverflowStrategy.kLiteRtLmInputOverflowStrategyTruncate,
        ),
      );
      // Matryoshka truncation (Kotlin's and Swift's outputSize): LiteRT-LM
      // keeps the first values, then L2-normalises them when normalize is on.
      if (options.outputSize case final size?) {
        check(
          'litert_lm_embedding_options_set_output_size',
          b.litert_lm_embedding_options_set_output_size(native, size),
        );
      }
      if (options.visionTokensPerImage case final budget?) {
        check(
          'litert_lm_embedding_options_set_vision_tokens_per_image',
          b.litert_lm_embedding_options_set_vision_tokens_per_image(
            native,
            budget,
          ),
        );
      }
    } catch (_) {
      b.litert_lm_embedding_options_delete(native);
      rethrow;
    }
    return native;
  }
}

/// The text input setting and the resulting limit for a bundle whose text
/// signatures are [textSignatures] (at least one positive).
///
/// The setting is [requested] (`EmbeddingEngineConfig.maxInputLength`) when
/// the caller set one, else [liteRtLmMaxInputLength] (D21), or the largest
/// signature when none reaches it; the engine then accepts inputs up to the
/// smallest signature at or above the setting — that is `maxInputTokens`.
/// Throws [ArgumentError] for a [requested] length above the largest
/// signature, which LiteRT-LM refuses ("Requested target capacity … exceeds
/// maximum available signature length").
({int setting, int maxInputTokens}) liteRtLmInputLimit(
  List<int> textSignatures, {
  int? requested,
}) {
  final lengths = [
    for (final length in textSignatures)
      if (length > 0) length,
  ]..sort();
  if (lengths.isEmpty) {
    throw ArgumentError.value(textSignatures, 'textSignatures', 'no length');
  }
  if (requested != null && (requested < 1 || requested > lengths.last)) {
    throw ArgumentError.value(
      requested,
      'maxInputLength',
      'must be from 1 to the longest text signature, ${lengths.last} '
          '(signatures: ${lengths.join(', ')})',
    );
  }
  final setting = requested ?? math.min(liteRtLmMaxInputLength, lengths.last);
  return (
    setting: setting,
    maxInputTokens: lengths.firstWhere((length) => length >= setting),
  );
}

/// The cache directory name for one copy of a bundle:
/// `<liteRtLmCacheDirPrefix(file)>-<size>-<mtime ms>`, both numbers in base 36,
/// so a re-downloaded or replaced file never reads the weight cache of another
/// (the engine's own cache file names carry the same pair).
///
/// Short on purpose (R5 D22 spells the file name out): the engine names its
/// cache file `<model file name>_<mtime>_<size>.<graph>.xnnpack_cache` inside
/// this directory, and on Windows the whole path must stay under MAX_PATH or
/// the engine runs without a weight cache. With `<cache>/flutter_edge_ai/emb/`
/// and this 24-character name the example app's path is 232 characters for a
/// 20-character user name; spelling the file name out made it about 284.
String liteRtLmCacheDirName(
  String modelFileName, {
  required int size,
  required DateTime modified,
}) =>
    '${liteRtLmCacheDirPrefix(modelFileName)}-${size.toRadixString(36)}-'
    '${modified.millisecondsSinceEpoch.toRadixString(36)}';

/// The part of [liteRtLmCacheDirName] that names the file: the first 8 hex
/// digits of the SHA-256 of its name. Directories with this prefix and another
/// size or time are stale copies of the same file.
String liteRtLmCacheDirPrefix(String modelFileName) =>
    sha256.convert(utf8.encode(modelFileName)).toString().substring(0, 8);

/// The tower names LiteRT-LM puts in its weight cache file names
/// (`embedding_executor_settings.h`, `vision_executor_settings.h`,
/// `audio_executor_settings.h`). The vision tower's adapter
/// (`.vision_adapter`) is as long as its encoder; the audio tower's is
/// `.static_audio_encoder` or this, the longer.
const _textTower = '.text_encoder';
const _visionTower = '.vision_encoder';
const _audioTower = '.streaming_audio_encoder';

/// `ExecutorSettingsBase::kXnnpackCacheSuffix`.
const _xnnpackCacheSuffix = '.xnnpack_cache';

/// Windows' MAX_PATH: a path of this many characters or more cannot be
/// created there.
const _windowsMaxPath = 260;

/// The smallest file that counts as a weight cache. XNNPack writes a header
/// of about 100 bytes when it opens the file, then the packed weights (71 MB
/// for the 270m's text tower); anything below this is what a failed or
/// partial header write left. The threshold
/// `example/integration_test/embeddinggemma2_test.dart` holds a device run to.
@visibleForTesting
const liteRtLmMinWeightCacheBytes = 1 << 20;

/// The names of the real weight cache files among [entries], a cache
/// directory's listing: `*.xnnpack_cache` files of at least
/// [liteRtLmMinWeightCacheBytes]. Each is stat'ed on its own, so a file that
/// vanished or cannot be stat'ed is skipped instead of ending the scan.
@visibleForTesting
List<String> liteRtLmWrittenWeightCaches(Iterable<FileSystemEntity> entries) =>
    [
      for (final entry in entries)
        if (entry is File &&
            entry.path.endsWith(_xnnpackCacheSuffix) &&
            _sizeOf(entry) >= liteRtLmMinWeightCacheBytes)
          _fileName(entry.path),
    ];

/// [file]'s size, or -1 when it is gone or cannot be stat'ed: `statSync`
/// reports that as `notFound` rather than throwing.
int _sizeOf(File file) {
  final stat = file.statSync();
  return stat.type == FileSystemEntityType.file ? stat.size : -1;
}

/// The length of the path LiteRT-LM gives [tower]'s weight cache in
/// [cacheDir]: `<cacheDir>/<model file name>_<mtime s>_<size><tower>.xnnpack_cache`
/// (`executor_settings_base.cc` `GetWeightCacheFile`, `file_util.cc`
/// `GetFileCacheIdentifier`), with the mtime's seconds taken as 10 digits
/// (every date from 2001 to 2286). The text tower's by default — the vision
/// tower's is 2 characters longer, the audio tower's 8 or 11 — so this is what
/// Windows' MAX_PATH applies to, not the directory's length.
@visibleForTesting
int liteRtLmCacheFilePathLength(
  String cacheDir,
  String modelFileName,
  int modelSize, {
  String tower = _textTower,
}) =>
    cacheDir.length +
    1 +
    modelFileName.length +
    '_0000000000_$modelSize'.length +
    tower.length +
    _xnnpackCacheSuffix.length;

/// The suffixes LiteRT's WebGPU accelerator (ML Drift, a closed library)
/// appends to the cache key LiteRT-LM hands it for a tower on the GPU.
const _gpuWeightCacheSuffix = '_mldrift_weight_cache.bin';
const _gpuProgramCacheSuffix = '_mldrift_program_cache.bin';

/// The longest file name NTFS, ext4 and the other usual file systems accept.
const _maxFileNameLength = 255;

/// The names LiteRT's WebGPU accelerator gives [tower]'s GPU caches (the text
/// tower's by default) in a cache directory: LiteRT-LM sets the serialization
/// directory and the model cache key
/// `<model file name><tower>_<mtime s>_<size>`
/// (`litert_compiled_model_executor_utils.cc`, `file_util.cc`), and ML Drift
/// appends `_mldrift_weight_cache.bin` / `_mldrift_program_cache.bin`. The
/// mtime's seconds are taken as 10 digits, as in
/// [liteRtLmCacheFilePathLength]. The program cache's is the longer, by one.
@visibleForTesting
({String weight, String program}) liteRtLmGpuCacheFileNames(
  String modelFileName,
  int modelSize, {
  String tower = _textTower,
}) {
  final key = '$modelFileName${tower}_0000000000_$modelSize';
  return (
    weight: '$key$_gpuWeightCacheSuffix',
    program: '$key$_gpuProgramCacheSuffix',
  );
}

/// What the path check before create found ([liteRtLmGpuCachePathCheck]):
/// the reasons, the GPU cache kinds (`weight`, `program`) they apply to, and
/// whether the cache directory itself is one the engine likely cannot use.
typedef LiteRtLmGpuCachePathCheck = ({
  String problem,
  Set<String> kinds,
  bool cacheDirOutsideAnsi,
});

/// Why LiteRT's WebGPU accelerator cannot create the GPU caches of
/// [modelFileName] in [cacheDir], decided from the path alone before the
/// engine exists; null when both fit. [liteRtLmGpuCachePathCheck] says which
/// of the two each reason applies to.
@visibleForTesting
String? liteRtLmGpuCachePathProblem(
  String cacheDir,
  String modelFileName,
  int modelSize, {
  required bool windows,
  bool ansiCodePageIsUtf8 = false,
}) => liteRtLmGpuCachePathCheck(
  cacheDir,
  modelFileName,
  modelSize,
  windows: windows,
  ansiCodePageIsUtf8: ansiCodePageIsUtf8,
)?.problem;

/// The check behind [liteRtLmGpuCachePathProblem]. On Windows the
/// accelerator gets the path as UTF-8 and opens each cache through the UCRT
/// `_open`, which reads it in the ANSI code page, then `CreateFileW` without
/// the `\\?\` prefix (read from the disassembly of the shipped
/// `LiteRtWebGpuAccelerator.dll`). So, unless that code page is UTF-8
/// ([ansiCodePageIsUtf8]):
/// - a cache directory with characters outside ASCII cannot be opened at any
///   length. Not measured: from LiteRT-LM's source the engine create then
///   likely fails too, on every backend, because it checks the cache
///   directory through the ANSI code page as well;
/// - a model file name outside ASCII still opens, under the name its UTF-8
///   bytes spell in the code page, so it is no problem by itself, but its
///   lengths are counted in those bytes.
/// A path of 260 or more (MAX_PATH) fails on Windows, and a file name past
/// 255 on every file system: UTF-16 code units on NTFS (UTF-8 bytes when the
/// code page is not UTF-8, as above), UTF-8 bytes on ext4 and APFS. A failed
/// write is said only on stderr and the create still succeeds, so without
/// this the GPU would be cold at every start in silence.
@visibleForTesting
LiteRtLmGpuCachePathCheck? liteRtLmGpuCachePathCheck(
  String cacheDir,
  String modelFileName,
  int modelSize, {
  required bool windows,
  bool ansiCodePageIsUtf8 = false,
  String tower = _textTower,
}) {
  final names = liteRtLmGpuCacheFileNames(
    modelFileName,
    modelSize,
    tower: tower,
  );
  // What Windows counts is UTF-16 units of the path it ends up with: the
  // path as it is when the code page is UTF-8, else one character per UTF-8
  // byte (on a single-byte code page). Elsewhere a name's UTF-8 bytes.
  int lengthOf(String s) =>
      windows && ansiCodePageIsUtf8 ? s.length : utf8.encode(s).length;
  final unit = windows ? 'character' : 'byte';
  final dirOutsideAnsi =
      windows && !ansiCodePageIsUtf8 && liteRtLmPathOutsideAscii(cacheDir);
  final problems = <(Set<String>, String)>[
    if (dirOutsideAnsi)
      (
        {'weight', 'program'},
        'the cache directory has characters outside ASCII, and the '
            'accelerator opens its caches through the UCRT _open, which reads '
            'the UTF-8 path in the ANSI code page, so it cannot open them at '
            'any length (not measured; from LiteRT-LM\'s source the engine '
            'create likely fails too, on every backend)',
      ),
    for (final (kind, name) in [
      ('weight', names.weight),
      ('program', names.program),
    ]) ...[
      if (windows && lengthOf(cacheDir) + 1 + lengthOf(name) >= _windowsMaxPath)
        (
          {kind},
          'its $kind cache file path would be about '
              '${lengthOf(cacheDir) + 1 + lengthOf(name)} ${unit}s long, past '
              "Windows' $_windowsMaxPath-character MAX_PATH",
        ),
      if (lengthOf(name) > _maxFileNameLength)
        (
          {kind},
          'its $kind cache file name would be about ${lengthOf(name)} '
              '${unit}s long, past the $_maxFileNameLength-$unit limit on a '
              'file name',
        ),
    ],
  ];
  if (problems.isEmpty) return null;
  return (
    problem: problems.map((p) => p.$2).join('; '),
    kinds: {for (final p in problems) ...p.$1},
    cacheDirOutsideAnsi: dirOutsideAnsi,
  );
}

/// Whether [path] has a character outside ASCII.
@visibleForTesting
bool liteRtLmPathOutsideAscii(String path) =>
    path.codeUnits.any((unit) => unit > 0x7F);

/// Whether this process's ANSI code page is UTF-8 (65001, set by an app
/// manifest's `activeCodePage` or the system-wide beta option): then the
/// ANSI file APIs read a UTF-8 path as it is. False off Windows. The code
/// page is fixed for the process's lifetime, so it is read once.
bool _ansiCodePageIsUtf8() => _ansiCodePageIsUtf8Once;

final bool _ansiCodePageIsUtf8Once =
    Platform.isWindows &&
    DynamicLibrary.open(
          'kernel32.dll',
        ).lookupFunction<Uint32 Function(), int Function()>('GetACP')() ==
        65001;

/// The names of the real GPU cache files of [tower] among [entries], a cache
/// directory's listing: `*<tower>_*_mldrift_weight_cache.bin` and
/// `*<tower>_*_mldrift_program_cache.bin` of at least
/// [liteRtLmMinWeightCacheBytes] (measured on the 270m: 68 MB and 9 MB; the
/// 740m's vision tower on Metal: 151 MB and 13 MB). Another tower's caches do
/// not count: the text tower's do not stand for a vision tower's.
@visibleForTesting
({bool weight, bool program}) liteRtLmWrittenGpuCaches(
  Iterable<FileSystemEntity> entries, {
  String tower = _textTower,
}) {
  bool has(String suffix) => entries.any(
    (entry) =>
        entry is File &&
        _fileName(entry.path).contains('${tower}_') &&
        entry.path.endsWith(suffix) &&
        _sizeOf(entry) >= liteRtLmMinWeightCacheBytes,
  );
  return (
    weight: has(_gpuWeightCacheSuffix),
    program: has(_gpuProgramCacheSuffix),
  );
}

/// Why the engine wrote no weight cache, for the refusal and the warnings,
/// given the length of the cache file path ([liteRtLmCacheFilePathLength]).
/// On Windows from 260 characters MAX_PATH is the likely cause; otherwise
/// every cause that leaves a tower uncached is listed. A disk that fills while
/// the cache is built is not one of them: XNNPack aborts the process then.
@visibleForTesting
String liteRtLmNoWeightCacheCauses({
  required int cachePathLength,
  required bool windows,
}) => windows && cachePathLength >= _windowsMaxPath
    ? "That is past Windows' 260-character MAX_PATH, the likely cause (a "
          'shorter model file name or app cache path avoids it); the others '
          'are a directory this process cannot write to and no free space at '
          'all.'
    : 'Likely causes: a path too long for the platform (on Windows, MAX_PATH '
          'is 260 characters), a directory this process cannot write to, or no '
          'free space at all.';

typedef _ModelInfo = ({
  LiteRtLmModelType? type,
  int dimension,
  List<int>? textSignatures,
  List<int>? visionSignatures,
});

const _ModelInfo _unknownModelInfo = (
  type: null,
  dimension: -1,
  textSignatures: null,
  visionSignatures: null,
);

/// The calling thread's last LiteRT-LM error for a call that returned
/// [code], copied. Call it right after the failing call, before any other
/// native call or `await`, and clear the state right before that call:
/// success never resets it, so without the clear an earlier failure on this
/// (pooled) thread would read as this one's.
String _lastError(LiteRtLmEmbeddingBindings b, int code) =>
    lastErrorFrom(b.litert_lm_get_last_error_message) ??
    'no error reported (${liteRtLmStatusName(code)})';

/// Throws [EmbedderLoadException] for a setter whose status is not OK: it
/// refuses only an argument, so this is a bug in the pass.
void _checkSetter(LiteRtLmEmbeddingBindings b, String call, int code) {
  if (code == _statusOk) return;
  throw EmbedderLoadException(
    '$call failed with ${liteRtLmStatusName(code)}: ${_lastError(b, code)}',
    nativeCode: code,
  );
}

String _fileName(String path) => path.split(RegExp(r'[/\\]')).last;
