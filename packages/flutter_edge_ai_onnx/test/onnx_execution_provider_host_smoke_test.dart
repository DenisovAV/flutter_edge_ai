// Host smoke — REAL ORT-GenAI through `OnnxEngine` on the execution
// providers of the bundled runtime (#945): a WebGPU export on the GPU, a model
// whose WebGPU load fails falling back to the CPU with a warning, the same
// with `backendFallback: false` refused, and the CPU on request.
//
// Skips unless the libraries and models are given (multi-GB, not checked
// in); WebGPU needs the macOS arm64 or Android arm64 runtime and a GPU the
// process can reach (on macOS: not inside a sandbox that hides Metal):
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=/dir/with/both/dylibs
//   ONNX_EP_GPU_MODEL_DIR=/dir/of/a/model/that/runs/on/WebGPU
//   ONNX_EP_GPU_FAILING_MODEL_DIR=/dir/of/a/model/WebGPU/refuses
//   ONNX_EP_CPU_EXPORT_MODEL_DIR=/dir/of/a/cpu/export/that/runs/on/WebGPU
//   ONNX_EP_GPU_EXPORT_CPU_FAILS_DIR=/dir/of/a/webgpu/export/the/CPU/cannot/run
// then `flutter test test/onnx_execution_provider_host_smoke_test.dart`.
// Measured with Qwen2.5-0.5B-Instruct int4 (`-e webgpu`) and
// gemma-3-270m-it int4 (`-e cpu`: GroupQueryAttention with a sliding window,
// which the WebGPU kernel refuses); the CPU export, Qwen2.5-0.5B-Instruct int4
// (`-e cpu`), which declares no provider. Unset follows LiteRT-LM's order:
// what the config declares, then gpu, then cpu.
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_test/flutter_test.dart';

bool _isModel(String? dir) =>
    dir != null && File('$dir/genai_config.json').existsSync();

Future<InferenceModel> _create(
  OnnxEngine engine,
  String dir,
  PreferredBackend? backend,
) async {
  final sw = Stopwatch()..start();
  final model = await _createModel(engine, dir, backend);
  // ignore: avoid_print
  print(
    '[ep smoke] load ${dir.split('/').last} '
    '${backend?.name ?? 'unset'} -> ${model.activeBackend?.name}: '
    '${sw.elapsedMilliseconds} ms (a GPU load includes the probe)',
  );
  return model;
}

Future<InferenceModel> _createModel(
  OnnxEngine engine,
  String dir,
  PreferredBackend? backend,
) => engine.createModel(
  InferenceModelSpec(
    name: 'ep-smoke',
    modelSource: FileSource('$dir/genai_config.json'),
    modelType: ModelType.general,
    fileType: ModelFileType.onnx,
  ),
  RuntimeConfig(
    maxTokens: 1024,
    modelPath: '$dir/genai_config.json',
    preferredBackend: backend,
  ),
);

Future<String> _answer(InferenceModel model) async {
  final session = await model.openSession(
    maxOutputTokens: 48,
    temperature: 0,
    topK: 1,
  );
  try {
    await session.addQueryChunk(
      const Message(text: 'What is the capital of France?', isUser: true),
    );
    final sw = Stopwatch()..start();
    final text = await session.getResponse();
    final stats = session.getSessionMetrics();
    // ignore: avoid_print
    print(
      '[ep smoke] ${model.activeBackend?.name}: ${sw.elapsedMilliseconds} ms, '
      '${stats.outputTokens} tokens, ${stats.tokensPerSecond} tok/s: '
      '${text.trim()}',
    );
    return text;
  } finally {
    await session.close();
  }
}

Future<({List<String> printed, T value})> _capturing<T>(
  Future<T> Function() body,
) async {
  final printed = <String>[];
  final value = await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        printed.add(line);
        parent.print(zone, line);
      },
    ),
  );
  return (printed: printed, value: value);
}

void main() {
  final libs = Platform.environment[genAiLibsDirEnvVar];
  final haveLibs = libs != null && libs.isNotEmpty;
  final gpuModel = Platform.environment['ONNX_EP_GPU_MODEL_DIR'];
  final failingModel = Platform.environment['ONNX_EP_GPU_FAILING_MODEL_DIR'];
  final cpuExport = Platform.environment['ONNX_EP_CPU_EXPORT_MODEL_DIR'];
  final gpuExportCpuFails =
      Platform.environment['ONNX_EP_GPU_EXPORT_CPU_FAILS_DIR'];
  final noGpuExportCpuFails = !haveLibs || !_isModel(gpuExportCpuFails)
      ? 'set $genAiLibsDirEnvVar and ONNX_EP_GPU_EXPORT_CPU_FAILS_DIR'
      : null;

  test('cpu: a WebGPU export the CPU cannot run fails at load (the CPU load '
      'of a GPU export is probed), not at its first turn', () async {
    final run = await _capturing(() async {
      try {
        final model = await _create(
          const OnnxEngine(backendFallback: false),
          gpuExportCpuFails!,
          PreferredBackend.cpu,
        );
        await model.close();
        return 'loaded';
      } on BackendInitException catch (e) {
        return '$e';
      }
    });
    // ignore: avoid_print
    print('[ep smoke] cpu on a WebGPU export: ${run.value}');
    expect(run.value, contains('probe'));
  }, skip: noGpuExportCpuFails);
  final noGpuModel = !haveLibs || !_isModel(gpuModel)
      ? 'set $genAiLibsDirEnvVar and ONNX_EP_GPU_MODEL_DIR'
      : null;
  final noFailingModel = !haveLibs || !_isModel(failingModel)
      ? 'set $genAiLibsDirEnvVar and ONNX_EP_GPU_FAILING_MODEL_DIR'
      : null;
  final noCpuExport = !haveLibs || !_isModel(cpuExport)
      ? 'set $genAiLibsDirEnvVar and ONNX_EP_CPU_EXPORT_MODEL_DIR'
      : null;

  Iterable<String> warnings(List<String> printed) =>
      printed.where((l) => l.contains('[flutter_edge_ai] WARNING'));

  test('unset: a WebGPU export (declares webgpu) runs on WebGPU', () async {
    final run = await _capturing(
      () => _create(const OnnxEngine(), gpuModel!, null),
    );
    final model = run.value;
    try {
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(warnings(run.printed), isEmpty);
      expect(await _answer(model), contains('Paris'));
    } finally {
      await model.close();
    }
  }, skip: noGpuModel);

  test('unset: a CPU export (declares nothing) is tried on WebGPU first and '
      'runs there', () async {
    final run = await _capturing(
      () => _create(const OnnxEngine(), cpuExport!, null),
    );
    final model = run.value;
    try {
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(warnings(run.printed), isEmpty);
      expect(await _answer(model), contains('Paris'));
    } finally {
      await model.close();
    }
  }, skip: noCpuExport);

  test('unset: a CPU export WebGPU refuses falls back to the CPU with one '
      'warning', () async {
    final run = await _capturing(
      () => _create(const OnnxEngine(), failingModel!, null),
    );
    final model = run.value;
    try {
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(warnings(run.printed), hasLength(1));
      expect(
        warnings(run.printed).single,
        contains('[OnnxEngine] gpu backend failed'),
      );
      expect(await _answer(model), contains('Paris'));
    } finally {
      await model.close();
    }
  }, skip: noFailingModel);

  test('gpu: a WebGPU-capable model runs on WebGPU and reports gpu', () async {
    final run = await _capturing(
      () => _create(const OnnxEngine(), gpuModel!, PreferredBackend.gpu),
    );
    final model = run.value;
    try {
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(run.printed.where((l) => l.contains('WARNING')), isEmpty);
      expect(await _answer(model), contains('Paris'));
    } finally {
      await model.close();
    }
  }, skip: noGpuModel);

  test('cpu: the same model on the CPU reports cpu', () async {
    final model = await _create(
      const OnnxEngine(),
      gpuModel!,
      PreferredBackend.cpu,
    );
    try {
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(await _answer(model), contains('Paris'));
    } finally {
      await model.close();
    }
  }, skip: noGpuModel);

  test('gpu: a model WebGPU refuses falls back to the CPU with a '
      'warning', () async {
    final run = await _capturing(
      () => _create(const OnnxEngine(), failingModel!, PreferredBackend.gpu),
    );
    final model = run.value;
    try {
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(
        run.printed.where(
          (l) => l.contains(
            '[flutter_edge_ai] WARNING: [OnnxEngine] gpu backend failed',
          ),
        ),
        hasLength(1),
      );
      expect(await _answer(model), contains('Paris'));
    } finally {
      await model.close();
    }
  }, skip: noFailingModel);

  test('gpu with backendFallback: false: BackendInitException with '
      'ORT-GenAI\'s reason', () async {
    await expectLater(
      _create(
        const OnnxEngine(backendFallback: false),
        failingModel!,
        PreferredBackend.gpu,
      ),
      throwsA(
        isA<BackendInitException>()
            .having(
              (e) => e.attempts.single.backend,
              'backend',
              PreferredBackend.gpu,
            )
            .having(
              (e) => '${e.attempts.single.error}',
              'error',
              contains('OgaCreateModelFromConfig'),
            ),
      ),
    );
  }, skip: noFailingModel);
}
