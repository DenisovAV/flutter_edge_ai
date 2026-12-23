// The benchmark of benchmark.dart on the engines of this example: LiteRT-LM,
// ONNX and the OS built-in models. llama.cpp runs from
// packages/flutter_edge_ai_llama/example, integration_test/benchmark_test.dart.
//
//   flutter test integration_test/benchmark_comparison_test.dart -d <device> \
//     --dart-define=BENCHMARK_MODEL=/path/to/model.litertlm
//
// benchmark.dart lists the other defines. Without BENCHMARK_MODEL it compares
// two models on Android, which must be there:
//   adb push gemma-4-E2B-it.litertlm /data/local/tmp/flutter_gemma_test/
//   adb push gemma-3n-E2B-it-int4.litertlm /data/local/tmp/flutter_gemma_test/

import 'dart:io';

import 'package:flutter_edge_ai_example/gemma_bootstrap.dart';
import 'package:flutter_test/flutter_test.dart';

import 'benchmark.dart';
import 'inference_test_helpers.dart';

const _deviceDir = '/data/local/tmp/flutter_gemma_test';

const _androidModels = [
  BenchmarkModel(
    name: 'Gemma 4 E2B',
    path: '$_deviceDir/gemma-4-E2B-it.litertlm',
  ),
  BenchmarkModel(
    name: 'Gemma 3 Nano E2B',
    path: '$_deviceDir/gemma-3n-E2B-it-int4.litertlm',
  ),
];

void main() {
  initIntegrationTest();

  testWidgets(
    'Benchmark',
    (tester) => runBenchmark(
      engines: kExampleInferenceEngines,
      defaultModels: Platform.isAndroid ? _androidModels : const [],
    ),
    timeout: const Timeout(Duration(minutes: 60)),
  );
}
