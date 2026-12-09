// Which ONNX Runtime execution providers this package can put an ORT-GenAI
// model on, per host, and what a backend request turns into: the ordered
// attempts of a load and the backends left out, with why. Pure Dart, no
// `dart:io`, so the web-safe Hugging Face resolver reads the same table.

import 'package:flutter_edge_ai/engine.dart' show PreferredBackend;

/// The name ORT-GenAI's `OgaConfigAppendProvider` and ONNX Runtime know the
/// WebGPU execution provider by.
const onnxWebGpuProvider = 'WebGPU';

/// Whether the ONNX Runtime this package bundles for [platform] (a lowercase
/// key: `macos`, `android`, `ios`, `linux`, `windows`, `web`) has a GPU
/// execution provider this package uses: WebGPU, built into the macOS arm64
/// build (Dawn over Metal) and the Android arm64 AAR (Dawn over Vulkan). The
/// Linux and Windows archives are CPU-only builds. iOS's ORT-GenAI
/// xcframework has no WebGPU; its CoreML and XNNPACK providers are not used
/// (CoreML runs none of the contrib operators an ORT-GenAI model is made of,
/// and ORT-GenAI reports no device type for it).
bool onnxGpuProviderOn(String? platform) =>
    platform == 'macos' || platform == 'android';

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
  final name = '${first.keys.first}'.toLowerCase();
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
/// - `gpu`: gpu, cpu. The GPU is WebGPU where it is built in
///   ([onnxGpuProviderOn]), skipped elsewhere.
/// - `cpu`: cpu only, with the providers cleared.
/// - Unset: what the model's config [declared] ([onnxDeclaredBackend]), then
///   gpu, then cpu, keeping only the backends this host runs: nothing was
///   requested, so nothing is skipped with a notice. A config that declares
///   nothing (a CPU export) gets gpu, cpu on macOS and Android, as a generic
///   `.litertlm` does, and cpu elsewhere. Every attempt sets its providers:
///   the config's own are never one.
///
/// Without [fallback] only the first backend of that order is tried; a
/// backend skipped there leaves the plan no attempt.
OnnxLoadPlan planOnnxLoad(
  PreferredBackend? requested, {
  required String platform,
  required bool fallback,
  PreferredBackend? declared,
}) {
  final gpuHere = onnxGpuProviderOn(platform);
  final order = switch (requested) {
    PreferredBackend.npu => [
      PreferredBackend.npu,
      PreferredBackend.gpu,
      PreferredBackend.cpu,
    ],
    PreferredBackend.gpu => [PreferredBackend.gpu, PreferredBackend.cpu],
    PreferredBackend.cpu => [PreferredBackend.cpu],
    // Unset asked for nothing, so nothing is skipped with a notice: a
    // backend this host cannot run (npu anywhere, gpu off macOS and
    // Android) is left out, as LiteRT-LM says "requested, but" only for an
    // explicit request.
    null => [
      for (final backend in {
        ?declared,
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      })
        if (backend == PreferredBackend.cpu ||
            (backend == PreferredBackend.gpu && gpuHere))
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
        skipped[backend] =
            'the ONNX Runtime flutter_edge_ai_onnx bundles on $platform has no '
            'GPU execution provider (WebGPU is built into the macOS arm64 and '
            'Android arm64 builds only)';
      case PreferredBackend.gpu:
        attempts.add(
          const OnnxLoadAttempt(PreferredBackend.gpu, [onnxWebGpuProvider]),
        );
      case PreferredBackend.cpu:
        attempts.add(const OnnxLoadAttempt(PreferredBackend.cpu, []));
    }
  }
  return OnnxLoadPlan(backends, attempts, skipped);
}
