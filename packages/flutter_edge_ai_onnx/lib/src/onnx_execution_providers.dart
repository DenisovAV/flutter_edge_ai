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
/// execution provider built in: WebGPU, in the macOS arm64 build (over Metal)
/// and in the Android arm64 AAR (over Vulkan). The Linux and Windows archives
/// are CPU-only builds, and iOS's ORT-GenAI xcframework has no WebGPU.
bool onnxGpuProviderOn(String? platform) =>
    platform == 'macos' || platform == 'android';

/// The backend an ORT-GenAI model runs on, from its device type
/// (`OgaModelGetDeviceType`): `CPU` → cpu, `WebGPU`/`DML`/`CUDA`/
/// `NvTensorRtRtx` → gpu, `QNN`/`RyzenAI`/`VitisAI` → npu. Null for anything
/// else: `OpenVINO` (its device — CPU, GPU or NPU — is a provider option,
/// not the device type), an unknown name, or none.
PreferredBackend? onnxBackendOfDeviceType(String? deviceType) =>
    switch (deviceType) {
      'CPU' => PreferredBackend.cpu,
      'WebGPU' || 'DML' || 'CUDA' || 'NvTensorRtRtx' => PreferredBackend.gpu,
      'QNN' || 'RyzenAI' || 'VitisAI' => PreferredBackend.npu,
      _ => null,
    };

/// One model load: on [backend], with [providers] as the model's execution
/// providers — null keeps the ones its `genai_config.json` names, an empty
/// list clears them (ONNX Runtime's CPU provider), else exactly these.
final class OnnxLoadAttempt {
  const OnnxLoadAttempt(this.backend, this.providers);

  /// Null when the caller asked for no backend: the model's config decides.
  final PreferredBackend? backend;
  final List<String>? providers;

  @override
  String toString() => '${backend?.name ?? "config"}: $providers';
}

/// The attempts a load makes, in order, and the requested backends this host
/// cannot run at all ([skipped]: backend → why), which are never attempted.
final class OnnxLoadPlan {
  const OnnxLoadPlan(this.attempts, this.skipped);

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
    return const OnnxLoadPlan([OnnxLoadAttempt(null, null)], {});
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
