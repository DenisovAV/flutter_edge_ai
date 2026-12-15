// Real-browser run of the web GGUF embedding profile (EmbeddingGemma 2 Q8_0 on
// llamadart's bridge). Web has no `flutter test -d` for integration_test, so
// this suite is the one that runs under `flutter drive` (AGENTS.md Rule 6).
//
// Rule 6b: nothing here can throw outside a test body. Each test records that
// it started, and the last test refuses a run in which one did not, so a
// suite that silently skipped its work cannot read as green.
//
//   flutter drive -d chrome --driver=test_driver/integration_test.dart \
//     --target=integration_test/embedding_web_test.dart \
//     --web-header=Cross-Origin-Opener-Policy=same-origin \
//     --web-header=Cross-Origin-Embedder-Policy=require-corp \
//     --dart-define=GGUF_EMBEDDING_MODEL_URL=http://127.0.0.1:8099/embedding.gguf
//
// Under `--wasm` leave both `--web-header` flags out: Flutter's server already
// sends COOP same-origin and COEP credentialless, and a second COEP value makes
// the header `credentialless, require-corp`, which Chrome reads as no COEP for
// the bridge's workers (`coep-frame-resource-needs-coep-header`), so the model
// load ends in "Bridge core init timeout (90000ms)".
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _modelUrl = String.fromEnvironment('GGUF_EMBEDDING_MODEL_URL');
// `isolation` runs the page-without-cross-origin-isolation refusal instead.
const _expect = String.fromEnvironment(
  'GGUF_EMBEDDING_WEB_EXPECT',
  defaultValue: 'run',
);
// Mutation check for Rule 6b: an impossible floor must turn the run red.
const _mutate = bool.fromEnvironment('GGUF_EMBEDDING_WEB_MUTATE');

final double _goldenFloor = _mutate ? 1.01 : 0.995;
bool get _crossOriginIsolated =>
    (globalContext.getProperty<JSBoolean?>(
      'crossOriginIsolated'.toJS,
    ))?.toDart ??
    false;

final _started = <String>[];
final _report = <String, Object?>{};
Future<void>? _initialized;

Future<void> _ensure() => _initialized ??= () async {
  expect(
    _modelUrl,
    isNotEmpty,
    reason: 'Pass --dart-define=GGUF_EMBEDDING_MODEL_URL=<fixture url>.',
  );
  await edge.FlutterEdgeAi.initialize(
    embeddingBackends: const [LlamaEmbeddingBackend(backendFallback: false)],
    webStorageMode: edge.WebStorageMode.none,
  );
  await edge.FlutterEdgeAi.installEmbedder()
      .modelFromNetwork(_modelUrl, filename: 'embeddinggemma-2-Q8_0.gguf')
      .install();
}();

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  if (_expect == 'isolation') {
    testWidgets('a page without cross-origin isolation is refused by name', (
      tester,
    ) async {
      _started.add('isolation');
      // Plain strings: a minified release build prints no matcher detail.
      expect('isolated=$_crossOriginIsolated', 'isolated=false');
      await _ensure();
      var outcome = 'loaded';
      try {
        await edge.FlutterEdgeAi.getActiveEmbedder(
          preferredBackend: edge.PreferredBackend.cpu,
        );
      } on edge.EmbeddingLoadException catch (e) {
        outcome = 'refused: $e';
      } catch (e) {
        outcome = 'other ${e.runtimeType}: $e';
      }
      expect(outcome, startsWith('refused: '));
      // The example's index.html guard names the headers as 'COOP
      // same-origin and COEP require-corp'; a page without that guard gets
      // llamadart's '"Cross-Origin-Opener-Policy: same-origin"'. Both name them.
      expect(outcome, contains('same-origin'));
      expect(outcome, contains('require-corp'));
      final error = outcome;
      binding.reportData = {'refusal': error};
    }, timeout: const Timeout(Duration(minutes: 5)));
    return;
  }

  for (final backend in [
    edge.PreferredBackend.cpu,
    edge.PreferredBackend.gpu,
  ]) {
    testWidgets('EmbeddingGemma 2 GGUF on the web, ${backend.name}', (
      tester,
    ) async {
      _started.add(backend.name);
      expect(_crossOriginIsolated, isTrue);
      await _ensure();
      final loadWatch = Stopwatch()..start();
      final model = await edge.FlutterEdgeAi.getActiveEmbedder(
        preferredBackend: backend,
      );
      loadWatch.stop();
      addTearDown(model.close);
      expect(model.dimension, 768);
      expect(model.maxInputTokens, 1024);
      expect(model.modalities, {edge.EmbeddingModality.text});
      expect(model.activeBackend, backend);
      final run = <String, Object?>{'loadMs': loadWatch.elapsedMilliseconds};

      final golden =
          jsonDecode(
                await rootBundle.loadString(
                  'assets/goldens/eg2_text_golden.json',
                ),
              )
              as Map<String, dynamic>;
      final items = (golden['items'] as List).cast<Map<String, dynamic>>();
      expect(items, hasLength(10));
      final vectors = <String, List<double>>{};
      final cosines = <String, double>{};
      final embedMs = <int>[];
      for (final item in items) {
        final task = item['role'] == 'query'
            ? edge.TaskType.retrievalQuery
            : edge.TaskType.retrievalDocument;
        final watch = Stopwatch()..start();
        final actual = await model.embed(
          edge.EmbeddingInput.text(item['text'] as String),
          taskType: task,
        );
        embedMs.add(watch.elapsedMilliseconds);
        expect(actual, hasLength(768));
        expect(actual.every((v) => v.isFinite), isTrue);
        final expected = (item['vector_st_fp32'] as List)
            .cast<num>()
            .map((v) => v.toDouble())
            .toList();
        vectors['${item['id']}'] = actual;
        cosines['${item['id']}'] = _cosine(actual, expected);
      }
      run['goldenCosines'] = cosines;
      run['vectors'] = vectors;
      run['embedMs'] = embedMs;
      for (final MapEntry(:key, :value) in cosines.entries) {
        expect(
          value,
          greaterThanOrEqualTo(_goldenFloor),
          reason: '$key drifted from Sentence Transformers fp32',
        );
      }

      final query = await model.embed(
        edge.EmbeddingInput.text('How can I brew a cup of coffee?'),
        taskType: edge.TaskType.retrievalQuery,
      );
      final docs = await model.embedAll([
        edge.EmbeddingInput.text(
          'Brew coffee by pouring hot water over ground coffee beans in a filter.',
        ),
        edge.EmbeddingInput.text(
          'Neptune takes about 165 years to complete its orbit around the Sun.',
        ),
      ], taskType: edge.TaskType.retrievalDocument);
      expect(_cosine(query, docs[0]), greaterThan(_cosine(query, docs[1])));

      // Overflow: structured, exact, never truncated. The longest 'coffee '
      // run that fits is found by search; one more repeat must report exactly
      // maxInputTokens + 1 (each repeat is one token).
      Future<edge.EmbeddingInputTooLongException?> overflowAt(int n) async {
        try {
          await model.embed(
            edge.EmbeddingInput.text('coffee ' * n),
            taskType: edge.TaskType.retrievalDocument,
          );
          return null;
        } on edge.EmbeddingInputTooLongException catch (e) {
          return e;
        }
      }

      var lo = 1, hi = 2200;
      final far = await overflowAt(hi);
      expect(far, isNotNull);
      expect(far!.maxInputTokens, 1024);
      expect(far.actualTokens, greaterThan(1024));
      while (hi - lo > 1) {
        final mid = (lo + hi) ~/ 2;
        if (await overflowAt(mid) == null) {
          lo = mid;
        } else {
          hi = mid;
        }
      }
      final edgeOver = await overflowAt(hi);
      expect(edgeOver, isNotNull);
      expect(edgeOver!.maxInputTokens, 1024);
      expect(edgeOver.actualTokens, 1025, reason: 'N+1 at the boundary');
      run['fitsRepeats'] = lo;
      run['overflowAtBoundary'] = [
        edgeOver.maxInputTokens,
        edgeOver.actualTokens,
      ];
      run['overflowFar'] = [far.maxInputTokens, far.actualTokens];

      await expectLater(
        edge.FlutterEdgeAi.getActiveEmbedder(
          supportImage: true,
          preferredBackend: backend,
        ),
        throwsA(isA<edge.EmbeddingLoadException>()),
      );
      expect(
        await edge.FlutterEdgeAi.getActiveEmbedder(preferredBackend: backend),
        same(model),
      );
      _report[backend.name] = run;
    }, timeout: const Timeout(Duration(minutes: 15)));
  }

  testWidgets('every test of this suite started and reported', (_) async {
    expect(_started, ['cpu', 'gpu'], reason: 'a test did not start');
    expect(_report.keys, containsAll(['cpu', 'gpu']));
    final cpu =
        (_report['cpu']! as Map)['vectors'] as Map<String, List<double>>;
    final gpu =
        (_report['gpu']! as Map)['vectors'] as Map<String, List<double>>;
    _report['cpuVsGpuCosine'] = {
      for (final id in cpu.keys) id: _cosine(cpu[id]!, gpu[id]!),
    };
    for (final c in (_report['cpuVsGpuCosine']! as Map).values) {
      expect(c as double, greaterThan(0.999));
    }
    binding.reportData = Map<String, dynamic>.from(_report);
  });
}

double _cosine(List<double> a, List<double> b) {
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  return dot / math.sqrt(na * nb);
}
