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

/// One model load: on [backend], with [providers] as the model's execution
/// providers — null keeps the ones its `genai_config.json` names, an empty
/// list clears them (ONNX Runtime's CPU provider), else exactly these.
final class OnnxLoadAttempt {
  const OnnxLoadAttempt(this.backend, this.providers)
    : assert(
        (backend == null) == (providers == null),
        'only an attempt with no backend keeps the config\'s providers',
      );

  /// Null when the caller asked for no backend: the model's config decides.
  final PreferredBackend? backend;
  final List<String>? providers;

  @override
  String toString() =>
      backend == null ? 'config providers' : '${backend!.name}: $providers';
}

/// The attempts a load makes, in order, and the requested backends this host
/// cannot run at all ([skipped]: backend → why), which are never attempted.
final class OnnxLoadPlan {
  OnnxLoadPlan(this.attempts, this.skipped)
    : assert(
        attempts.isNotEmpty || skipped.isNotEmpty,
        'a plan with no attempt says why',
      );

  final List<OnnxLoadAttempt> attempts;
  final Map<PreferredBackend, String> skipped;
}

/// The load plan for [requested] on [platform].
///
/// - Unset: one attempt with the providers the model's `genai_config.json`
///   names, as before.
/// - `cpu`: one attempt with the providers cleared.
/// - `gpu`: WebGPU where it is built in ([onnxGpuProviderOn]); with
///   [fallback], then the CPU.
/// - `npu`: no build of this package has an NPU provider, so it is always
///   skipped; with [fallback], then `gpu`'s attempts.
///
/// Without [fallback] a plan has at most one attempt; a request it skipped
/// leaves it none.
OnnxLoadPlan planOnnxLoad(
  PreferredBackend? requested, {
  required String platform,
  required bool fallback,
}) {
  if (requested == null) {
    return OnnxLoadPlan(const [OnnxLoadAttempt(null, null)], const {});
  }
  final gpuHere = onnxGpuProviderOn(platform);
  final order = switch (requested) {
    PreferredBackend.npu => [
      PreferredBackend.npu,
      PreferredBackend.gpu,
      PreferredBackend.cpu,
    ],
    PreferredBackend.gpu => [PreferredBackend.gpu, PreferredBackend.cpu],
    PreferredBackend.cpu => [PreferredBackend.cpu],
  };
  final attempts = <OnnxLoadAttempt>[];
  final skipped = <PreferredBackend, String>{};
  for (final backend in fallback ? order : order.take(1)) {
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
  return OnnxLoadPlan(attempts, skipped);
}
