import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:llamadart/llamadart.dart' as llama;

/// The backend name llamadart's load report gives a llama.cpp model on
/// Qualcomm Hexagon.
const hexagonBackendName = 'Hexagon (HTP0)';

/// Reports the backend identity rather than the requested GPU layer budget.
///
/// An [edge.PreferredBackend.npu] request is read from [loadReport] instead of
/// [name]: llama.cpp on Hexagon HTP0 with a non-zero GPU-layer setting, or a
/// refusal. [edge.PreferredBackend.npu] is the HTP0 route llamadart took; it
/// does not measure where each tensor runs (llama.cpp puts what HTP0 cannot
/// take on the CPU and only logs a warning).
edge.PreferredBackend? resolveBackend(
  String name,
  edge.PreferredBackend? requested, {
  llama.LlamaLoadReport? loadReport,
}) {
  if (requested == edge.PreferredBackend.npu) {
    final report = loadReport;
    if (report == null ||
        report.runtime != llama.LlamaRuntime.llamaCpp ||
        report.device != llama.ComputeDevice.npu ||
        report.gpuLayers <= 0 ||
        report.backendName != hexagonBackendName) {
      throw UnsupportedError(
        'The NPU was requested, but the runtime did not report llama.cpp on '
        'Hexagon HTP0 with a non-zero GPU-layer setting '
        '(${report ?? 'no load report'}).',
      );
    }
    return edge.PreferredBackend.npu;
  }
  final value = name.toLowerCase();
  final edge.PreferredBackend? backend;
  if (value.contains(',') &&
      (value.contains('cpu') || value.contains('blas')) &&
      [
        'metal',
        'vulkan',
        'cuda',
        'opencl',
        'hip',
        'webgpu',
      ].any(value.contains)) {
    // A list of available devices does not establish which one ran the model.
    backend = null;
  } else if (value.contains('cpu') ||
      value.contains('wasm') ||
      value.contains('blas')) {
    backend = edge.PreferredBackend.cpu;
  } else if (value.contains('metal') ||
      value.contains('vulkan') ||
      value.contains('cuda') ||
      value.contains('opencl') ||
      value.contains('hip') ||
      value.contains('webgpu') ||
      value.contains('gpu')) {
    backend = edge.PreferredBackend.gpu;
  } else {
    backend = null;
  }
  if (requested == edge.PreferredBackend.gpu &&
      backend == edge.PreferredBackend.cpu) {
    throw UnsupportedError(
      'GPU was requested but the runtime selected CPU. Install a compatible backend/driver or select CPU.',
    );
  }
  return backend;
}
