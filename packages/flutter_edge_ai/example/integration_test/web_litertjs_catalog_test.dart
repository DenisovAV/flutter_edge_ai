/// EmbeddingGemma 300M and Gecko on LiteRT.js, installed from the catalog
/// (`installEmbedder().fromCatalog`), so a passing check is registry evidence
/// for the web (registry_evidence_web.dart). web_embeddings_test.dart covers
/// EmbeddingGemma 1 in depth, but installs it from the example's URLs with
/// the tokenizer from an asset, which names no registry build.
///
/// Each model: 768-d unit vectors, and each of three queries ranks its own
/// document first among three. LiteRT.js reports no `activeBackend` (null,
/// "unknown, never CPU"), so the backend recorded is what the page's bundle
/// says ran: `webgpu` with the whole graph on it is `gpu`, `wasm` is `cpu`,
/// and a WebGPU graph that delegates part of itself to WASM records nothing.
///
/// Run from packages/flutter_edge_ai/example (EmbeddingGemma is gated):
///   chromedriver --port=4444 &
///   flutter drive \
///     --driver=test_driver/web_embeddings_driver.dart \
///     --target=integration_test/web_litertjs_catalog_test.dart \
///     -d web-server --browser-name=chrome \
///     --dart-define=HUGGINGFACE_TOKEN=hf_...
///
/// Rule 6b: no setUp/setUpAll; every fallible step is a guarded helper
/// called inside the test body, and the last test checks that every test
/// before it started.
@TestOn('chrome')
library;

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtEmbedders;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'registry_evidence_web.dart';
import 'web_fresh_install.dart';
import 'web_embeddings_support.dart';

/// Every test in this file, in order; the last one checks they all started.
const _tests = ['EmbeddingGemma 300M', 'Gecko'];

const _pairs = [
  (
    'Which planet is known as the Red Planet?',
    'Mars is called the Red Planet because of the iron oxide on its surface.',
  ),
  (
    'How many legs does a spider have?',
    'Spiders are arachnids with eight legs and two body segments.',
  ),
  (
    'What is the boiling point of water at sea level?',
    'At sea level, water boils at 100 degrees Celsius.',
  ),
];

void _start(String name) {
  expect(_tests, contains(name));
  startedTests.add(name);
}

/// The backend the page's LiteRT.js bundle says ran the last embed, or null
/// when it cannot say which one did (part of a WebGPU graph on WASM).
PreferredBackend? _bundleBackend() {
  final reported = bundleAccelerator();
  return switch ((reported['accelerator'], reported['fullyAccelerated'])) {
    ('webgpu', true) => PreferredBackend.gpu,
    ('wasm', _) => PreferredBackend.cpu,
    _ => null,
  };
}

/// Installs [variant] from the catalog, makes it the active embedder, embeds
/// the three pairs and checks each query finds its document; then records.
Future<void> _check(EmbedderVariant variant) async {
  await ensureInitialized(WebStorageMode.cacheApi);
  // Downloaded by this run, or its checks record nothing.
  await clearForFreshWebInstall(variant);
  await FlutterEdgeAi.installEmbedder()
      .fromCatalog(variant, token: hfToken.isEmpty ? null : hfToken)
      .install();
  await confirmFreshWebInstall(variant);
  final model = await FlutterEdgeAi.getActiveEmbedder();
  try {
    expect(model.dimension, 768);
    final queries = <List<double>>[];
    final documents = <List<double>>[];
    for (final (query, document) in _pairs) {
      final q = await model.embed(
        EmbeddingInput.text(query),
        taskType: TaskType.retrievalQuery,
      );
      final d = await model.embed(
        EmbeddingInput.text(document),
        taskType: TaskType.retrievalDocument,
      );
      expectUnitVector(q, 768, what: query);
      expectUnitVector(d, 768, what: document);
      queries.add(q);
      documents.add(d);
    }
    for (var i = 0; i < queries.length; i++) {
      final scores = [for (final d in documents) cosine(queries[i], d)];
      expect(
        scores.indexOf(scores.reduce((a, b) => a > b ? a : b)),
        i,
        reason: '${_pairs[i].$1}: $scores',
      );
    }
    report('${variant.id}_accelerator', bundleAccelerator());
    await recordWebCatalogEvidence(
      variant,
      installed: FlutterEdgeAi.activeEmbedderSpec,
      backend: _bundleBackend(),
      check: 'embeds',
    );
  } finally {
    await model.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  reportTo('web_litertjs_catalog_response');

  testWidgets('EmbeddingGemma 300M seq256 from the catalog: 768-d unit '
      'vectors, each query finds its document', (tester) async {
    _start('EmbeddingGemma 300M');
    await _check(LiteRtEmbedders.embeddinggemma300m.seq256);
  }, timeout: const Timeout(Duration(minutes: 20)));

  testWidgets('Gecko 110M seq64 quant from the catalog: 768-d unit vectors, '
      'each query finds its document', (tester) async {
    _start('Gecko');
    await _check(LiteRtEmbedders.gecko110mEn.seq64Quant);
  }, timeout: const Timeout(Duration(minutes: 20)));

  testWidgets('every test above started (an absent test reads as a pass '
      'under flutter drive)', (tester) async {
    expect(startedTests, _tests.toSet());
  });
}
