// The benchmark of packages/flutter_edge_ai/example/integration_test/
// benchmark.dart, which lists its defines, on llama.cpp:
//
//   flutter test integration_test/benchmark_test.dart -d <device> \
//     --dart-define=BENCHMARK_MODEL=/path/to/model.gguf \
//     --dart-define=BENCHMARK_FILE_TYPE=gguf \
//     --dart-define=BENCHMARK_MODEL_TYPE=qwen3

import 'package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../../../flutter_edge_ai/example/integration_test/benchmark.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Benchmark',
    (tester) => runBenchmark(engines: const [LlamaEngineProvider()]),
    timeout: const Timeout(Duration(minutes: 60)),
  );
}
