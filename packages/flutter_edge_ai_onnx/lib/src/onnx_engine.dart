import 'dart:convert' show jsonDecode;
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart';

import 'ffi/gen_ai_client.dart';
import 'onnx_execution_providers.dart';
import 'onnx_hugging_face_resolver.dart' show OnnxHuggingFaceResolver;
import 'onnx_inference_model.dart';

/// ONNX Runtime GenAI on-device inference engine.
///
/// **macOS/Linux/Windows x64 + arm64/Android arm + iOS arm64 (hardened plan Phase 3,
/// design §11 D2).** [createModel] productionizes the ORT-GenAI FFI path
/// (`GenAiFfiClient` → `OnnxInferenceModel`/`OnnxSession`) — text-only,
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

  /// Whether a model that cannot load on `preferredBackend` is tried on the
  /// next backend: npu → gpu → cpu, gpu → cpu (the default), each step said
  /// in a release-visible `[flutter_edge_ai] WARNING` line.
  ///
  /// The GPU is ONNX Runtime's WebGPU execution provider, built into the
  /// macOS arm64 and Android arm64 builds this package bundles; the Linux and
  /// Windows builds have no GPU provider, and the iOS build's CoreML and
  /// XNNPACK providers are not used. No build has an NPU provider. A backend
  /// with no provider here is never attempted. The attempts run through
  /// core's `initializeWithBackendFallback`: a failed attempt's native model
  /// is freed before the next attempt loads, however long that takes, and a
  /// release that fails ends the fallback. When every backend fails, a
  /// [BackendInitException] lists them, the ones with no provider here
  /// first.
  ///
  /// With false, a load makes exactly one attempt, on `preferredBackend`, and
  /// a failure throws a [BackendInitException] whose one attempt names
  /// that backend and carries ORT-GenAI's own reason; a backend with no
  /// provider here is refused without loading anything, and so is a loaded
  /// model whose device ORT-GenAI reports as another or cannot name. A model
  /// with no `preferredBackend` loads on the providers its `genai_config.json`
  /// names, in either mode, and a failure keeps its own error.
  ///
  /// `InferenceModel.activeBackend` names the device ORT-GenAI reports for
  /// the loaded model (`OgaModelGetDeviceType`), in both modes: `gpu` means
  /// the WebGPU provider runs it, though ONNX Runtime may still place
  /// operators WebGPU lacks on the CPU.
  ///
  /// On web this is not applied: Transformers.js tries WebGPU, then
  /// WebAssembly, with a warning when it falls back.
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

    final configTopK = _configTopK(configFile);
    final (:client, :activeBackend) = await _load(
      modelDir,
      contextWindow: config.maxTokens,
      requested: config.preferredBackend,
    );

    return OnnxInferenceModel(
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
  }) async {
    final plan = planOnnxLoad(
      requested,
      platform: _platform,
      fallback: backendFallback,
    );
    // A backend this host has no provider for, as an attempt that failed
    // without loading anything: the exception lists the whole order tried.
    final skipped = <BackendInitAttemptFailure>[
      for (final MapEntry(key: backend, value: reason) in plan.skipped.entries)
        BackendInitAttemptFailure(
          backend: backend,
          error: UnsupportedError(reason),
          stackTrace: StackTrace.current,
        ),
    ];
    if (plan.attempts.isEmpty) {
      throw BackendInitException(attempts: skipped);
    }

    final first = _clientFactory();
    if (first is! GenAiProviderClient) {
      return _loadPlainClient(
        first,
        modelDir,
        contextWindow: contextWindow,
        requested: requested,
      );
    }

    // No backend asked for: one load on the config's own providers, whose
    // failure keeps its own error, as before.
    if (requested == null) {
      try {
        await first.loadWithProviders(
          modelDir,
          contextWindow: contextWindow,
          providers: null,
        );
      } on Object {
        await _shutdownQuietly(first, modelDir);
        rethrow;
      }
      return _checked(first, null, modelDir);
    }

    if (plan.skipped.isNotEmpty) {
      _warn(
        '${requested.name} was requested, but '
        '${plan.skipped.entries.map((e) => '${e.key.name}: ${e.value}').join('; ')} '
        '— trying ${plan.attempts.map((a) => a.backend!.name).join(" -> ")} '
        'instead.',
      );
    }

    final providers = {
      for (final attempt in plan.attempts) attempt.backend!: attempt.providers,
    };
    var created = 0;
    final (
      :client,
      :activeBackend,
    ) = await initializeWithBackendFallback<GenAiClient>(
      backends: [for (final attempt in plan.attempts) attempt.backend!],
      logTag: _logTag,
      priorAttempts: skipped,
      createClient: () => created++ == 0 ? first : _clientFactory(),
      initializeClient: (client, backend) async {
        // A factory that turns to a client which cannot select providers
        // fails that attempt; the fallback goes on as for any failure.
        if (client is! GenAiProviderClient) {
          throw _NoProviderSelection(client, first);
        }
        await client.loadWithProviders(
          modelDir,
          contextWindow: contextWindow,
          providers: providers[backend]!,
        );
      },
      shutdownClient: (client) => client.shutdown(),
      // ORT-GenAI's load failures arrive as StateErrors; any failure of an
      // attempt leaves a worker to release.
      isAttemptFailure: (_) => true,
      // A Dart programming error is no backend's failure: released, then
      // rethrown as it is, not fallen back from.
      isFatal: (error) => error is Error && error is! StateError,
    );
    return _checked(client as GenAiProviderClient, activeBackend, modelDir);
  }

  /// [client] with the backend its loaded model runs on ([_checkDevice]); a
  /// check that throws releases it.
  Future<({GenAiClient client, PreferredBackend? activeBackend})> _checked(
    GenAiProviderClient client,
    PreferredBackend? backend,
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
  /// that is not [backend] (when a backend was asked for) is a warning, or,
  /// without fallback, a [BackendInitException].
  PreferredBackend? _checkDevice(
    GenAiProviderClient client,
    PreferredBackend? backend,
  ) {
    final deviceType = client.deviceType;
    final got = onnxBackendOfDeviceType(deviceType);
    if (backend == null || got == backend) return got;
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

  /// An app's own [GenAiClient], which cannot be asked for a provider nor say
  /// which device it got: it loads as it loads, and `activeBackend` is null.
  /// A requested backend is refused without fallback, said with it.
  Future<({GenAiClient client, PreferredBackend? activeBackend})>
  _loadPlainClient(
    GenAiClient client,
    String modelDir, {
    required int contextWindow,
    required PreferredBackend? requested,
  }) async {
    final why =
        'the GenAiClient (${client.runtimeType}) cannot select execution '
        'providers';
    if (requested != null && !backendFallback) {
      await _shutdownQuietly(client, modelDir);
      throw BackendInitException(
        attempts: [
          BackendInitAttemptFailure(
            backend: requested,
            error: UnsupportedError('${requested.name}: $why'),
            stackTrace: StackTrace.current,
          ),
        ],
      );
    }
    try {
      await client.load(modelDir, contextWindow: contextWindow);
    } on Object {
      await _shutdownQuietly(client, modelDir);
      rethrow;
    }
    if (requested != null) {
      _warn(
        '${requested.name} was requested, but $why; the model loaded as that '
        'client loads it, and InferenceModel.activeBackend is null.',
        namesBackend: false,
      );
    }
    return (client: client, activeBackend: null);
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

  /// `print`, the one channel that reaches both a release build and a
  /// `flutter run` terminal, as `flutter_edge_ai_litertlm`'s backend notices.
  /// The tag of every line this engine prints, its own and core's fallback
  /// lines alike.
  static const _logTag = '[OnnxEngine]';

  static void _warn(String message, {bool namesBackend = true}) {
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: $_logTag $message'
      '${namesBackend ? ' InferenceModel.activeBackend names what actually ran.' : ''}',
    );
  }

  /// `search.top_k` in [configFile], or null when it sets none. A config that
  /// does not parse is left to ORT-GenAI, which fails the load with its own
  /// error.
  static int? _configTopK(File configFile) {
    try {
      final config = jsonDecode(configFile.readAsStringSync());
      final search = config is Map ? config['search'] : null;
      final topK = search is Map ? search['top_k'] : null;
      return topK is num ? topK.toInt() : null;
    } on FormatException {
      return null;
    }
  }
}

/// A client from `clientFactory` that cannot select execution providers,
/// after one that could: a failed attempt.
final class _NoProviderSelection implements Exception {
  _NoProviderSelection(this.client, this.first);

  final GenAiClient client;
  final GenAiClient first;

  @override
  String toString() =>
      'OnnxEngine clientFactory returned a ${client.runtimeType}, which '
      'cannot select execution providers, after a ${first.runtimeType}, '
      'which can';
}
