// Which ONNX Runtime execution providers this package can put an ORT-GenAI
// model on, per host, and what a backend request turns into: the ordered
// attempts of a load and the backends left out, with why. Pure Dart, no
// `dart:io`, so the web-safe Hugging Face resolver reads the same table.

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart' show PreferredBackend;

/// The name ORT-GenAI's `OgaConfigAppendProvider` and ONNX Runtime know the
/// WebGPU execution provider by.
const onnxWebGpuProvider = 'WebGPU';

/// The Android GPU families (`adreno`, `mali`: what a process can tell from
/// `/dev/kgsl-3d0` and `/dev/mali0`) whose WebGPU path has been measured
/// stable and at least as fast as the CPU, as `liteRtLmEmbeddingGpuMeasured`
/// does for LiteRT-LM. Empty: on DDP 2026-12-09, with ONNX Runtime 1.32.0 and
/// Qwen2.5-0.5B-Instruct int4, a Galaxy S24 (Adreno 750, driver 0744.18,
/// Android 14) loaded the model on WebGPU, then crashed (SIGSEGV in the
/// driver's shader compiler, `libllvm-qgl.so`, on a Dawn pipeline-compile
/// thread, which no Dart code can catch) at the first 36-token prefill, on
/// ONNX Runtime's Qualcomm-only shaders; a Pixel 8a (Mali-G715) ran it but
/// decoded at 23-26 tok/s against 74-98 on its CPU. The WebGPU path stays
/// built in for a family measured later.
const Set<String> onnxWebGpuMeasuredAndroid = <String>{};

/// Overrides [onnxWebGpuMeasuredAndroid] in tests. Never set outside `test/`.
@visibleForTesting
Set<String>? debugOnnxWebGpuMeasuredAndroid;

/// Why this package does not put a model on WebGPU on [platform] — on
/// Android, for a GPU of [androidGpuFamily] not in [measuredAndroid] — or
/// null when it does (macOS arm64, a measured Android family).
String? onnxWebGpuOffReason(
  String? platform, {
  String? androidGpuFamily,
  Set<String>? measuredAndroid,
}) {
  if (platform == 'macos') return null;
  if (platform == 'android') {
    final measured =
        measuredAndroid ??
        debugOnnxWebGpuMeasuredAndroid ??
        onnxWebGpuMeasuredAndroid;
    if (androidGpuFamily != null && measured.contains(androidGpuFamily)) {
      return null;
    }
    return 'WebGPU on Android is not enabled: no Android GPU has been '
        'measured stable and faster than the CPU with it (a Galaxy S24, '
        'Adreno 750, crashed in its driver compiling ONNX Runtime\'s WebGPU '
        'shaders; a Pixel 8a, Mali-G715, ran 3.5x slower than its CPU)';
  }
  return 'the ONNX Runtime flutter_edge_ai_onnx bundles on '
      '${platform ?? "this platform"} has no GPU execution provider (WebGPU '
      'is built into the macOS arm64 and Android arm64 builds only, and is '
      'off on Android until a GPU is measured)';
}

/// The backend an ORT-GenAI model runs on, from its device type
/// (`OgaModelGetDeviceType`, ORT-GenAI 0.20's `to_string(DeviceType)`):
/// `CPU` → cpu, `WebGPU`/`DirectML`/`CUDA`/`NvTensorRtRtx`/`AMDGPU` → gpu,
/// `RyzenAI` → npu. Null for anything else: `OpenVINO` (its device — CPU, GPU
/// or NPU — is a provider option), `QnnWithSharedMemory` (QNN's HTP or its
/// GPU), an unknown name, or none. `CPU` also covers providers ORT-GenAI gives
/// no device type (VitisAI, QNN without its shared-memory allocator); this
/// package appends none of those.
PreferredBackend? onnxBackendOfDeviceType(String? deviceType) =>
    switch (deviceType) {
      'CPU' => PreferredBackend.cpu,
      'WebGPU' ||
      'DirectML' ||
      'CUDA' ||
      'NvTensorRtRtx' ||
      'AMDGPU' => PreferredBackend.gpu,
      'RyzenAI' => PreferredBackend.npu,
      _ => null,
    };

/// The backend a model's `genai_config.json` ([config], decoded) declares:
/// its decoder's first `provider_options` entry — `webgpu`, `cuda`, `dml`,
/// `rocm`, `migraphx`, `NvTensorRtRtx` → gpu; `qnn`, `VitisAI`, `RyzenAI` →
/// npu; `cpu` → cpu. Null when it declares none (a CPU export) or one whose
/// device is a provider option (`OpenVINO`) or that this table does not
/// know. Provider names are matched without case.
PreferredBackend? onnxDeclaredBackend(Object? config) {
  Object? at(Object? map, String key) => map is Map ? map[key] : null;
  final providers = at(
    at(at(at(config, 'model'), 'decoder'), 'session_options'),
    'provider_options',
  );
  if (providers is! List || providers.isEmpty) return null;
  final first = providers.first;
  if (first is! Map || first.isEmpty) return null;
  return _backendOfProvider('${first.keys.first}');
}

/// The backend of the `provider_options` entry named [provider], matched
/// without case; null for one whose device is a provider option or that this
/// table does not know.
PreferredBackend? _backendOfProvider(String provider) {
  final name = provider.toLowerCase();
  return switch (name) {
    'webgpu' ||
    'cuda' ||
    'dml' ||
    'rocm' ||
    'migraphx' ||
    'nvtensorrtrtx' => PreferredBackend.gpu,
    'qnn' || 'vitisai' || 'ryzenai' => PreferredBackend.npu,
    'cpu' => PreferredBackend.cpu,
    _ => null,
  };
}

/// The encoder sections of a `genai_config.json` that load a session of
/// their own beside the decoder, with what each is called in a refusal.
const _encoderSections = {
  'encoder': 'audio encoder',
  'vision': 'vision encoder',
  'speech': 'audio encoder',
  'embedding': 'embedding model',
};

/// Whether [config]'s decoder is a pipeline (`model.decoder.pipeline`):
/// ORT-GenAI 0.20.0 then builds another model, whose encoders are not the
/// sections read here. Such a folder takes no images or audio, and its
/// sections place nothing (see [onnxSectionBackend]).
bool onnxPipelinedDecoder(Object? config) => switch (config) {
  {'model': {'decoder': {'pipeline': final List stages}}} => stages.isNotEmpty,
  _ => false,
};

/// Where ORT-GenAI 0.20.0 places [config]'s `model.<section>` session: the
/// `session_options` it gets ([options]; an empty map is the default, the
/// CPU), or the decoder's ([decoders]). Null when the model loads no such
/// session.
({Map<Object?, Object?> options, bool decoders})? _placement(
  Object? config,
  String section,
) {
  const cpu = <Object?, Object?>{};
  final model = config is Map ? config['model'] : null;
  final entry = model is Map ? model[section] : null;
  if (entry is! Map || onnxPipelinedDecoder(config)) return null;
  Map<Object?, Object?>? own(Object? options) =>
      options is Map ? options.cast<Object?, Object?>() : null;
  return switch (own(entry['session_options'])) {
    final options? => (options: options, decoders: false),
    null => (options: cpu, decoders: true),
  };
}

/// The first provider [options] (`session_options`) name, or null for none
/// (the CPU).
String? _firstProvider(Map<Object?, Object?> options) {
  final providers = options['provider_options'];
  if (providers is! List || providers.isEmpty) return null;
  final first = providers.first;
  if (first is! Map || first.isEmpty) return null;
  return '${first.keys.first}';
}

/// The backend [config]'s (decoded `genai_config.json`) `model.<section>`
/// session runs on when the decoder runs on [decoder]. ORT-GenAI 0.20.0's
/// `OgaConfigClearProviders` and `OgaConfigAppendProvider` change the
/// decoder's providers only (upstream PR #2874 is open): a section with its
/// own `session_options` keeps the provider they declare (none = the CPU),
/// one without takes the decoder's (`multi_modal.cpp`). Null when the
/// model loads no such session, or the section names a provider this table
/// does not know.
PreferredBackend? onnxSectionBackend(
  Object? config,
  String section,
  PreferredBackend? decoder,
) => switch (_placement(config, section)) {
  null => null,
  (decoders: true, options: _) => decoder,
  (decoders: false, :final options) => switch (_firstProvider(options)) {
    null => PreferredBackend.cpu,
    final provider => _backendOfProvider(provider),
  },
};

/// Why [option] ([requested]: `preferredVisionBackend` or
/// `preferredAudioBackend`) cannot be honoured for [config]'s
/// `model.<section>` encoder on a load whose decoder is asked for
/// [decoder] (null: unset), or null when it runs there: ORT-GenAI 0.20.0
/// sets the providers of the decoder only, so an encoder runs where its own
/// `session_options` say, or where the decoder runs (see
/// [onnxSectionBackend]).
String? onnxEncoderBackendRefusal(
  Object? config,
  String section, {
  required String option,
  required PreferredBackend requested,
  required PreferredBackend? decoder,
}) {
  final placement = _placement(config, section);
  if (placement == null) return null;
  final String runs;
  if (placement.decoders) {
    if (decoder == requested) return null;
    runs =
        'has no session options of its own, so it runs where the decoder '
        'runs (preferredBackend: ${decoder?.name ?? 'unset'})';
  } else {
    final provider = _firstProvider(placement.options);
    final declared = provider == null
        ? PreferredBackend.cpu
        : _backendOfProvider(provider);
    if (declared == requested) return null;
    runs =
        'declares ${provider == null ? 'no execution provider (the CPU)' : 'the $provider execution provider'}';
  }
  return '$option: ${requested.name} cannot be honoured: the model\'s '
      '${_encoderSections[section]} (genai_config.json model.$section) $runs, '
      "and ORT-GenAI 0.20.0 sets only the decoder's execution providers. "
      'Leave $option unset';
}

/// Why a CPU attempt cannot load [config]'s model as a CPU model, or null
/// when it can: an encoder session (vision, speech, embedding) declares a
/// provider other than the CPU in its own `session_options`, which
/// ORT-GenAI keeps whatever the decoder's providers are set to (see
/// [onnxSectionBackend]), so the model would run partly on it while it
/// reports the CPU. A provider this package does not map (CoreML, OpenVINO,
/// XNNPACK) is refused too: whether it runs on the CPU is not known here.
/// litetune's `webgpu-*` folders declare WebGPU in every section.
String? onnxCpuOffReason(Object? config) {
  for (final MapEntry(key: section, value: what) in _encoderSections.entries) {
    final placement = _placement(config, section);
    if (placement == null || placement.decoders) continue;
    final provider = _firstProvider(placement.options);
    if (provider == null) continue;
    final backend = _backendOfProvider(provider);
    if (backend == PreferredBackend.cpu) continue;
    final which = backend == null
        ? 'the $provider execution provider, which this package does not '
              'place on a backend'
        : 'its own ${backend.name} execution provider ($provider)';
    return 'the model\'s $what (genai_config.json model.$section) declares '
        '$which; ORT-GenAI 0.20.0 keeps it whatever the decoder runs on, so '
        'the model would not run on the CPU alone; load the CPU export of '
        'this model for the CPU';
  }
  return null;
}

/// One model load: on [backend], with [providers] as the model's execution
/// providers — an empty list clears them (ONNX Runtime's CPU provider), else
/// exactly these. The config's own providers are never an attempt.
final class OnnxLoadAttempt {
  const OnnxLoadAttempt(this.backend, this.providers);

  final PreferredBackend backend;
  final List<String> providers;

  @override
  String toString() => '${backend.name}: $providers';
}

/// The attempts a load makes, in order, and the requested backends this host
/// cannot run at all ([skipped]: backend → why), which are never attempted.
final class OnnxLoadPlan {
  OnnxLoadPlan(this.backends, this.attempts, this.skipped)
    : assert(backends.isNotEmpty, 'a plan names a backend');

  /// Every backend of the load, in order: those [attempts] load on and those
  /// [skipped].
  final List<PreferredBackend> backends;
  final List<OnnxLoadAttempt> attempts;
  final Map<PreferredBackend, String> skipped;
}

/// The load plan for [requested] on [platform], in LiteRT-LM's order
/// (`ffiBackendFallbackOrder` and its load plan):
///
/// - `npu`: npu, gpu, cpu. No build of this package has an NPU provider, so
///   npu is always skipped.
/// - `gpu`: gpu, cpu. The GPU is WebGPU where it runs
///   ([onnxWebGpuOffReason]: macOS arm64, and an Android GPU family in
///   [measuredAndroid] — none yet), skipped elsewhere with that reason.
/// - `cpu`: cpu only, with the providers cleared.
/// - Unset: what the model's config [declared] ([onnxDeclaredBackend]), then
///   gpu, then cpu, keeping only the backends this host runs: nothing was
///   requested, so nothing is skipped with a notice. A config that declares
///   nothing (a CPU export) gets gpu, cpu where WebGPU runs, as a generic
///   `.litertlm` does, and cpu elsewhere. Every attempt sets its providers:
///   the config's own are never one.
///
/// Without [fallback] only the first backend of that order is tried; a
/// backend skipped there leaves the plan no attempt.
///
/// [cpuOff] ([onnxCpuOffReason]) skips the CPU with that reason, for an
/// explicit request and an unset one alike: a model whose encoders keep an
/// accelerator would report the CPU while it runs on that accelerator.
///
/// [gpuOff] skips the GPU for this model with that reason, where the host
/// runs it: an explicit request is skipped with the reason, an unset one
/// leaves the GPU out (the speech-to-text backend: a Whisper encoder that
/// keeps the CPU).
OnnxLoadPlan planOnnxLoad(
  PreferredBackend? requested, {
  required String platform,
  required bool fallback,
  PreferredBackend? declared,
  String? androidGpuFamily,
  Set<String>? measuredAndroid,
  String? cpuOff,
  String? gpuOff,
}) {
  final hostGpuOff = onnxWebGpuOffReason(
    platform,
    androidGpuFamily: androidGpuFamily,
    measuredAndroid: measuredAndroid,
  );
  final gpuHere = hostGpuOff == null;
  final order = switch (requested) {
    PreferredBackend.npu => [
      PreferredBackend.npu,
      PreferredBackend.gpu,
      PreferredBackend.cpu,
    ],
    PreferredBackend.gpu => [PreferredBackend.gpu, PreferredBackend.cpu],
    PreferredBackend.cpu => [PreferredBackend.cpu],
    // Unset asked for nothing, so nothing is skipped with a notice: a
    // backend this host cannot run (npu anywhere, gpu where WebGPU does
    // not run) is left out, as LiteRT-LM says "requested, but" only for an
    // explicit request.
    null => [
      for (final backend in {
        ?declared,
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      })
        if (backend == PreferredBackend.cpu ||
            (backend == PreferredBackend.gpu && gpuHere && gpuOff == null))
          backend,
    ],
  };
  final attempts = <OnnxLoadAttempt>[];
  final skipped = <PreferredBackend, String>{};
  final backends = fallback ? order : order.take(1).toList();
  for (final backend in backends) {
    switch (backend) {
      case PreferredBackend.npu:
        skipped[backend] =
            'flutter_edge_ai_onnx bundles no NPU execution provider on '
            '$platform';
      case PreferredBackend.gpu when !gpuHere:
        skipped[backend] = hostGpuOff;
      case PreferredBackend.gpu when gpuOff != null:
        skipped[backend] = gpuOff;
      case PreferredBackend.gpu:
        attempts.add(
          const OnnxLoadAttempt(PreferredBackend.gpu, [onnxWebGpuProvider]),
        );
      case PreferredBackend.cpu when cpuOff != null:
        skipped[backend] = cpuOff;
      case PreferredBackend.cpu:
        attempts.add(const OnnxLoadAttempt(PreferredBackend.cpu, []));
    }
  }
  return OnnxLoadPlan(backends, attempts, skipped);
}
