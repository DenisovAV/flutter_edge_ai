import 'dart:convert' show jsonDecode;
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart';

import 'runtime/android_gpu_family.dart';
import 'core_types.dart';
import 'gen_ai_client.dart';
import 'runtime/onnx_execution_providers.dart';
import 'onnx_hugging_face_resolver.dart' show OnnxHuggingFaceResolver;
import 'onnx_inference_model.dart';
import 'runtime/onnx_graph_reader.dart' show onnxOneImageVisionEncoder;
import 'runtime/onnx_lora_inputs.dart';
import 'onnx_media.dart';
import 'onnx_runtime_notes.dart';

/// ONNX Runtime GenAI on-device inference engine.
///
/// **macOS/Linux/Windows x64 + arm64/Android arm + iOS arm64 (hardened plan Phase 3,
/// design §11 D2).** [createModel] productionizes the ORT-GenAI FFI path
/// (`GenAiFfiClient` → `OnnxInferenceModel`/`OnnxSession`) — text, plus images
/// and audio for an LFM2-VL or Gemma 4 folder (audio: Gemma 4; `supportImage`,
/// `supportAudio`),
/// independent `openSession` sessions (one generator each, capped by
/// `maxConcurrentSessions`), sampling as the caller sets it, else as the model's
/// `genai_config.json` does. macOS/Linux/Windows x64/Android arm64
/// are device-verified — Android on FTL (Pixel 8 Pro, 2026-08-19: ~10.4
/// tok/s, ~3.74 GB peak RSS, flat-APK co-location with no ORT_LIB_PATH fix
/// needed, via `onnx_inference_smoke_test.dart`), the D2 throughput/RAM
/// go/no-go the gate waited on. iOS arm64 (device + Apple-Silicon simulator,
/// same `Abi.iosArm64`) is wired and verified: the app builds, signs,
/// installs and launches on a real iPhone, and generation runs — the
/// `@executable_path`-anchored dlopen resolves `Oga*` from the genai
/// xcframework (whose own ORT is private), `OgaCreateModel` +
/// streamed generation succeed. Windows ARM64 also passed generation,
/// embeddings, and an example build on a Windows 11 ARM64 runner (Azure
/// Cobalt 100). See `hook/build.dart`'s platform table.
///
/// Mirrors [LiteRtLmEngine] from `flutter_edge_ai_litertlm`: a pure factory
/// that core probes via [canHandle] and calls to build a bare
/// [InferenceModel]; core owns the singleton lifecycle.
class OnnxEngine implements InferenceEngineProvider, HuggingFaceResolverSource {
  /// [clientFactory] is the injection seam for tests — defaults to the real
  /// `dart:ffi` worker-isolate client. Never override it in production code;
  /// it exists so `test/onnx_engine_test.dart` can inject a fake with zero
  /// dlopen (hardened plan Task 6). It is called once per load attempt.
  const OnnxEngine({
    GenAiClient Function()? clientFactory,
    this.backendFallback = true,
  }) : _clientFactory = clientFactory ?? _defaultClientFactory;

  final GenAiClient Function() _clientFactory;

  /// Whether a model that cannot load on a backend is tried on the next, in
  /// LiteRT-LM's order: npu → gpu → cpu, gpu → cpu, cpu alone; with no
  /// `preferredBackend`, the backend the model's `genai_config.json`
  /// declares (its decoder's first execution provider), then gpu, then cpu —
  /// gpu → cpu for a config that declares none, as a CPU export — keeping
  /// only the backends this host runs: unset asked for nothing, so on
  /// Android, Linux, Windows and iOS it is the CPU, with no notice. A config
  /// that declares `cpu` gives cpu, then gpu (unlike LiteRT-LM, whose `cpu`
  /// is the CPU alone; builder configs declare no `cpu`). Each step is said in a
  /// release-visible `[flutter_edge_ai] WARNING` line, and every attempt
  /// sets its own providers: the config's are never one.
  ///
  /// The GPU is ONNX Runtime's WebGPU execution provider, built into the
  /// macOS arm64 and Android arm64 builds this package bundles and used on
  /// macOS only (off on Android until a GPU is measured,
  /// `onnxWebGpuMeasuredAndroid`); the Linux and Windows builds have no GPU
  /// provider, and the iOS build's CoreML and
  /// XNNPACK providers are not used. No build has an NPU provider. The
  /// attempts run through core's `initializeWithBackendFallback`: a
  /// requested backend with no provider here is skipped with its own warning
  /// line and is not one of the attempts, a failed attempt's native model is freed before
  /// the next attempt loads, however long that takes, and a release that
  /// fails ends the fallback. When every backend tried fails, a
  /// [BackendInitException] lists those attempts. What no backend can fix
  /// is refused at load and not retried, as an [Error], not an exception
  /// of the fallback: a `maxTokens` above the config's `context_length` (an
  /// [ArgumentError], before any load) or too small for a one-word turn
  /// (an [ArgumentError] on the client's `contextWindow`, which is
  /// `maxTokens`, at the first attempt), and a model
  /// no turn could run on (no chat template: an [UnsupportedError]).
  ///
  /// With false, a load makes exactly one attempt, on the first backend of
  /// that order (`preferredBackend`; unset, the first this host runs), and
  /// a failure throws a [BackendInitException] whose one attempt names that
  /// backend and carries ORT-GenAI's own reason; a requested backend with no
  /// provider here is refused without loading anything, and so is a loaded
  /// model whose device ORT-GenAI reports as another or cannot name.
  ///
  /// `InferenceModel.activeBackend` names the device ORT-GenAI reports for
  /// the loaded model (`OgaModelGetDeviceType`), in both modes: `gpu` means
  /// the WebGPU provider runs it, though ONNX Runtime may still place
  /// operators WebGPU lacks on the CPU.
  ///
  /// On web the same rule applies to WebGPU (gpu) and WebAssembly (cpu);
  /// an unset backend is gpu there, as no config is read.
  final bool backendFallback;

  static GenAiClient _defaultClientFactory() => GenAiFfiClient();

  @override
  String get name => 'ONNX';

  @override
  int get priority => 0;

  /// The engine's own Hugging Face resolver ([OnnxHuggingFaceResolver]).
  /// Auto-registered by `FlutterEdgeAi.initialize(inferenceEngines: …)` so it
  /// owns the `.onnx` slot: `resolveHuggingFace(fileType: onnx)` and the
  /// one-call `fromHuggingFace(repo)` list the repo's file tree, pick an
  /// execution-provider folder, and install the whole ORT-GenAI directory
  /// (`genai_config.json` + `.onnx`[+`.onnx_data`] + tokenizer). On web the
  /// resolver returns a fileless repo-id model (Transformers.js).
  @override
  HuggingFaceResolver get huggingFaceResolver =>
      const OnnxHuggingFaceResolver();

  /// In lockstep with `hook/build.dart`'s `_archivesFor`: every host whose
  /// archive the hook bundles. The gate exists so that on a host with no
  /// archive `GenAiFfiClient`'s worker-side dlopen
  /// doesn't fail at first use with a confusing native error; instead this
  /// engine declines cleanly (there is no other `.onnx` engine to route to
  /// yet). Widen deliberately only once the hook's archive lands for a given
  /// platform — never let it drift ahead of what `hook/build.dart` actually
  /// ships.
  static bool get _isSupportedHost {
    if (debugForceUnsupportedHost == true) return false;
    final abi = Abi.current();
    // Keep in lockstep with hook/build.dart's `_archivesFor` table.
    // macOS/Linux/Windows x64/Android arm64 are device-verified (Android on
    // FTL Pixel 8 Pro 2026-08-19: ~10.4 tok/s, ~3.74 GB peak RSS, flat-APK
    // co-location with no ORT_LIB_PATH fix needed); Windows arm64 passed
    // generation and embeddings on a Windows 11 ARM64 runner. `dart:ffi`'s `Abi`
    // has no
    // separate simulator ABI: an arm64 iOS Simulator on Apple Silicon
    // reports the SAME `Abi.iosArm64` as a real device (verified — the
    // sim-smoke test asserts this), so this one clause covers device +
    // Apple-Silicon-sim together; `Abi.iosX64` (Intel-Mac simulator) stays
    // ungated, matching `hook/build.dart` shipping no archive for it either.
    return (Platform.isMacOS && abi == Abi.macosArm64) ||
        (Platform.isLinux && abi == Abi.linuxX64) ||
        (Platform.isWindows &&
            (abi == Abi.windowsX64 || abi == Abi.windowsArm64)) ||
        (Platform.isAndroid && abi == Abi.androidArm64) ||
        (Platform.isIOS && abi == Abi.iosArm64);
  }

  /// Test-only override: when `true`, [_isSupportedHost] reports false
  /// regardless of the real host — the cheapest seam to exercise the
  /// unsupported-host branches of [canHandle]/[createModel] on a macOS-arm64
  /// CI/dev host without an actual non-macOS-arm64 machine. Never read or
  /// set outside `test/`. Reset to `null` in `tearDown`.
  @visibleForTesting
  static bool? debugForceUnsupportedHost;

  /// Test-only override of the platform key the backend plan is made for
  /// (`macos`, `android`, `linux`, …), so a test on one host can check
  /// another's plan. Never read or set outside `test/`. Reset to `null` in
  /// `tearDown`.
  @visibleForTesting
  static String? debugPlatform;

  static String get _platform => debugPlatform ?? Platform.operatingSystem;

  /// Cap on concurrent `openSession` sessions when the app sets none: each
  /// open session holds a KV cache of `max_length` x 2 x layers x KV heads x
  /// head size x dtype size (771 MiB at 1024 on Phi-3.5-mini int4), so a phone gets 2 and a desktop none.
  @visibleForTesting
  static int? get defaultMaxConcurrentSessions =>
      (Platform.isAndroid || Platform.isIOS) ? 2 : null;

  @override
  bool canHandle(InferenceModelSpec spec) {
    if (spec.fileType != ModelFileType.onnx) return false;
    if (!_isSupportedHost) {
      edgeAiLog(
        'OnnxEngine declined ${Platform.operatingSystem}/${Abi.current()}: '
        'native ORT archives are macOS-arm64/linux-x64/windows-x64/'
        'windows-arm64/android-arm64/ios-arm64-only in v1 (see hook/build.dart '
        '`_archivesFor`).',
      );
      return false;
    }
    return true;
  }

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    // Belt-and-suspenders: canHandle already gates this in the normal
    // registry-dispatch path, but createModel is reachable directly (manual
    // construction / a registry bypass) — fail loud instead of dlopen-ing a
    // native archive that was never shipped for this host.
    if (!_isSupportedHost) {
      throw StateError(
        'OnnxEngine.createModel called on unsupported host '
        '${Platform.operatingSystem}/${Abi.current()} — ONNX native archives '
        'are macOS-arm64/linux-x64/windows-x64/windows-arm64/android-arm64/'
        'ios-arm64-only '
        'in v1 (see hook/build.dart `_archivesFor`).',
      );
    }

    // The install layer hands inference engines a single resolved FILE path per
    // `InferenceModelSpec` (`RuntimeConfig.modelPath` =
    // `manager.getModelFilePaths(...).values.first`, see
    // `flutter_edge_ai_mobile.dart`'s createModel preamble). ORT-GenAI models are
    // whole DIRECTORIES (`genai_config.json` + `.onnx`[+`.onnx_data`] +
    // tokenizer files). The directory install
    // (`installModel(fileType: onnx).fromHuggingFace(repo)`, wired via
    // `OnnxHuggingFaceResolver` + core's directory-install path) downloads every
    // file into a per-model subdirectory and makes the primary
    // `genai_config.json` the spec's FIRST file — so `modelPath` resolves to
    // `<dir>/genai_config.json` and its PARENT is exactly the model directory
    // ORT-GenAI needs. The precheck below stays as a loud guard for a modelPath
    // whose parent is not a complete ORT-GenAI directory (a directory pointed at
    // directly, or a partial/incomplete install).
    final modelDir = File(config.modelPath).parent.path;
    final configFile = File('$modelDir/genai_config.json');
    if (!configFile.existsSync()) {
      throw StateError(
        'ONNX GenAI model directory "$modelDir" has no genai_config.json — '
        'expected an ORT-GenAI model directory '
        '(genai_config.json + .onnx[+.onnx_data] + tokenizer files). Install '
        'one with installModel(fileType: ModelFileType.onnx).fromHuggingFace('
        'repo), or point modelPath at a pre-populated ORT-GenAI directory.',
      );
    }

    noteOnnxActivationDataType(config.activationDataType);
    final genAiConfig = _readConfig(configFile);
    final configTopK = _configTopK(genAiConfig);
    // ORT-GenAI refuses a max_length above the model's context_length when a
    // generator is created, at every turn on every backend: refused here,
    // before any load, as no backend can fix it.
    if (_configContextLength(genAiConfig) case final contextLength?
        when config.maxTokens > contextLength) {
      throw ArgumentError.value(
        config.maxTokens,
        'maxTokens',
        'is more than this model\'s context_length ($contextLength, '
            'genai_config.json): ORT-GenAI refuses a longer window. Load it '
            'with maxTokens $contextLength or less',
      );
    }
    // A base whose LoRA inputs have no zero default cannot run a turn
    // without an adapter on any backend (#944, decided 2026-12-09): refused
    // here, once, before the backends are tried, as no fallback can fix it.
    final loraWithoutDefault = onnxLoraInputsWithoutDefault(modelDir);
    if (loraWithoutDefault.isNotEmpty) {
      throw UnsupportedError(loraDefaultsRefusal(modelDir, loraWithoutDefault));
    }
    // A medium the folder has no encoder for is left out and the load stays
    // a text load, as LiteRT-LM loads a bundle without that encoder.
    final media = onnxModelMedia(
      genAiConfig,
      supportImage: config.supportImage,
      supportAudio: config.supportAudio,
      maxImages: config.maxNumImages ?? 1,
      oneImage:
          config.supportImage &&
              onnxOneImageVisionEncoder(genAiConfig, modelDir)
          ? OnnxOneImage.fixedBatch
          : null,
    );
    for (final (taken, section, option, requested) in [
      (
        media.image,
        'vision',
        'preferredVisionBackend',
        config.preferredVisionBackend,
      ),
      (
        media.audio,
        'speech',
        'preferredAudioBackend',
        config.preferredAudioBackend,
      ),
    ]) {
      if (!taken || requested == null) continue;
      if (onnxEncoderBackendRefusal(
            genAiConfig,
            section,
            option: option,
            requested: requested.runtime,
            decoder: config.preferredBackend?.runtime,
          )
          case final refusal?) {
        throw UnsupportedError('The ONNX model $modelDir: $refusal');
      }
    }
    final (:client, :activeBackend) = await _load(
      modelDir,
      contextWindow: config.maxTokens,
      requested: config.preferredBackend,
      genAiConfig: genAiConfig,
      media: media,
    );

    // ORT-GenAI 0.20.0 sets the providers of the decoder only: an encoder
    // runs where its own section says, else as the decoder.
    final visionBackend = media.image
        ? onnxSectionBackend(genAiConfig, 'vision', activeBackend?.runtime)
        : null;
    final oneImage =
        media.oneImage ?? onnxGpuOneImage(genAiConfig, visionBackend);
    return createOnnxInferenceModel(
      media: (
        image: media.image,
        audio: media.audio,
        imageMissing: media.imageMissing,
        audioMissing: media.audioMissing,
        maxImages: onnxMaxImages(media.maxImages, oneImage),
        oneImage: oneImage,
        markers: media.markers,
        visionBackend: visionBackend,
        audioBackend: media.audio
            ? onnxSectionBackend(genAiConfig, 'speech', activeBackend?.runtime)
            : null,
      ),
      client: client,
      maxTokens: config.maxTokens,
      modelType: spec.modelType,
      // Read from the model ORT-GenAI created, never echoed from the request:
      // `InferenceModel.activeBackend` promises to reflect any fallback.
      activeBackend: activeBackend,
      fileType: spec.fileType,
      configTopK: configTopK,
      maxConcurrentSessions:
          config.maxConcurrentSessions ?? defaultMaxConcurrentSessions,
      onClose: () {},
    );
  }

  /// Loads [modelDir] on [requested] per [planOnnxLoad]: each attempt on a
  /// fresh client, a failed one shut down before the next starts.
  Future<({GenAiClient client, PreferredBackend? activeBackend})> _load(
    String modelDir, {
    required int contextWindow,
    required PreferredBackend? requested,
    required Object? genAiConfig,
    required OnnxMedia media,
  }) async {
    final plan = planOnnxLoad(
      requested?.runtime,
      platform: _platform,
      fallback: backendFallback,
      androidGpuFamily: _platform == 'android' ? androidGpuFamily() : null,
      declared: requested == null ? onnxDeclaredBackend(genAiConfig) : null,
      cpuOff: onnxCpuOffReason(genAiConfig),
    );
    final first = _clientFactory();
    final providers = {
      for (final attempt in plan.attempts)
        attempt.backend.core: attempt.providers,
    };
    var created = 0;
    final (
      :client,
      :activeBackend,
    ) = await initializeWithBackendFallback<GenAiClient>(
      // A skipped backend goes through core's skip path, as LiteRT-LM's
      // absent accelerators do: no attempt while backends are left, the
      // load's one failed attempt when it is the only one.
      backends: [for (final backend in plan.backends) backend.core],
      logTag: _logTag,
      createClient: () => created++ == 0 ? first : _clientFactory(),
      initializeClient: (client, backend) async {
        final reason = plan.skipped[backend.runtime];
        if (reason != null) throw _BackendNotBuiltIn(reason);
        await loadGenAiModel(
          client,
          modelDir,
          contextWindow: contextWindow,
          providers: providers[backend]!,
          media: media,
        );
      },
      shutdownClient: (client) => client.shutdown(),
      // ORT-GenAI's load failures arrive as StateErrors; any failure of an
      // attempt leaves a worker to release.
      isAttemptFailure: (_) => true,
      // A Dart programming error is no backend's failure: released, then
      // rethrown as it is, not fallen back from.
      isFatal: (error) =>
          error is Error &&
          error is! StateError &&
          error is! _BackendNotBuiltIn,
      skipAttempt: (_, error) => error is _BackendNotBuiltIn,
      // "Requested" only for the backend that was: a later step of the
      // fallback is named as one.
      skipNotice: (backend, error, rest) {
        final reason = (error as _BackendNotBuiltIn).message;
        final next = rest.map((b) => b.name).join(' -> ');
        return backend == requested
            ? '${backend.name} was requested, but $reason — trying $next '
                  'instead. InferenceModel.activeBackend names what actually '
                  'ran.'
            : '${backend.name}, the next backend of the fallback, is not '
                  'available either: $reason — trying $next instead.';
      },
    );
    return _checked(client, activeBackend, modelDir);
  }

  /// [client] with the backend its loaded model runs on ([_checkDevice]); a
  /// check that throws releases it.
  Future<({GenAiClient client, PreferredBackend? activeBackend})> _checked(
    GenAiClient client,
    PreferredBackend backend,
    String modelDir,
  ) async {
    try {
      return (client: client, activeBackend: _checkDevice(client, backend));
    } on Object {
      await _shutdownQuietly(client, modelDir);
      rethrow;
    }
  }

  /// The backend [client]'s loaded model runs on, from its device type. One
  /// that is not [backend], the one the attempt loaded on, is a warning, or,
  /// without fallback, a [BackendInitException].
  PreferredBackend? _checkDevice(GenAiClient client, PreferredBackend backend) {
    final deviceType = client.deviceType;
    final got = onnxBackendOfDeviceType(deviceType)?.core;
    if (got == backend) return got;
    final what = got == null
        ? 'ORT-GenAI reports the device type '
              '${deviceType == null ? "as unknown" : '"$deviceType"'}'
        : 'the model runs on ${got.name} (ORT-GenAI device type '
              '"$deviceType")';
    if (!backendFallback) {
      throw BackendInitException(
        attempts: [
          BackendInitAttemptFailure(
            backend: backend,
            error: StateError('${backend.name} was requested, but $what'),
            stackTrace: StackTrace.current,
          ),
        ],
      );
    }
    _warn('${backend.name} was requested, but $what.');
    return got;
  }

  /// Shuts a failed attempt's client down; a failure to do so is said, never
  /// thrown over the load's own error.
  static Future<void> _shutdownQuietly(
    GenAiClient client,
    String modelDir,
  ) async {
    try {
      await client.shutdown();
    } on Object catch (e) {
      _warn(
        'releasing a failed load of $modelDir failed; its native model may '
        'still be resident: $e',
        namesBackend: false,
      );
    }
  }

  /// The tag of every line this engine prints, its own and core's fallback
  /// lines alike.
  static const _logTag = '[OnnxEngine]';

  /// `print`, the one channel that reaches both a release build and a
  /// `flutter run` terminal, as `flutter_edge_ai_litertlm`'s backend notices.
  static void _warn(String message, {bool namesBackend = true}) {
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: $_logTag $message'
      '${namesBackend ? ' InferenceModel.activeBackend names what actually ran.' : ''}',
    );
  }

  /// `search.top_k` in [config] (the decoded `genai_config.json`), or null
  /// when it sets none. A config that does not parse is left to ORT-GenAI,
  /// which fails the load with its own error.
  static int? _configTopK(Object? config) {
    final search = switch (config) {
      final Map config => config['search'],
      _ => null,
    };
    final topK = search is Map ? search['top_k'] : null;
    return topK is num ? topK.toInt() : null;
  }

  /// `model.context_length` in [config], or null when it sets none.
  static int? _configContextLength(Object? config) {
    final model = switch (config) {
      final Map config => config['model'],
      _ => null,
    };
    final length = model is Map ? model['context_length'] : null;
    return length is num ? length.toInt() : null;
  }

  /// [configFile] decoded, or null when it is not JSON (ORT-GenAI then
  /// refuses it at load, with its own reason).
  static Object? _readConfig(File configFile) {
    try {
      return jsonDecode(configFile.readAsStringSync());
    } on FormatException {
      return null;
    }
  }
}

/// A backend this build has no execution provider for: [initializeClient]'s
/// refusal before any load, which core's fallback loop skips while backends
/// are left. An [UnsupportedError], as the refusal of the request alone is.
final class _BackendNotBuiltIn extends UnsupportedError {
  _BackendNotBuiltIn(super.message);
}
