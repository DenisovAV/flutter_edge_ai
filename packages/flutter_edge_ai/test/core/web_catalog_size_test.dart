@TestOn('browser')
library;

// On the web, in the default storage (WebStorageMode.cacheApi), an install
// whose file is over 2 GiB is refused before it downloads.
//
// Run: flutter test --platform chrome test/core/web_catalog_size_test.dart

import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/registry/stt_registry.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../catalog/catalog_fixtures.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
  });
  tearDown(ServiceRegistry.reset);

  test(
    'an ONNX model on the web, which downloads at load, ends at 100',
    () async {
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
      final progress = <int>[];
      await FlutterEdgeAi.installModel(
            modelType: ModelType.general,
            fileType: ModelFileType.onnx,
          )
          .fromNetwork('https://huggingface.co/onnx-community/tiny')
          .withProgress(progress.add)
          .install();
      expect(progress, [100]);
    },
  );

  test('a catalog LLM over 2 GiB names WebStorageMode.streaming', () async {
    EngineRegistry.instance.registerAll([CatalogEngine()]);
    addTearDown(EngineRegistry.instance.reset);
    final variant = TestLlm(
      'big',
      file: artifact('big.litertlm', size: 3000000000),
    );
    await expectLater(
      FlutterEdgeAi.installModelFromCatalog(variant).install(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('WebStorageMode.streaming'),
        ),
      ),
    );
  });

  test('a catalog embedder over 2 GiB too', () async {
    // Its catalog's provider, which a catalog install needs
    // first: the size is what is refused.
    EmbeddingRegistry.instance.registerAll([CatalogEmbeddingBackend()]);
    addTearDown(EmbeddingRegistry.instance.reset);
    final variant = TestEmbedder(
      model: artifact('big.litertlm', size: 3000000000),
    );
    await expectLater(
      FlutterEdgeAi.installEmbedder().fromCatalog(variant).install(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('WebStorageMode.streaming'),
        ),
      ),
    );
  });

  test('a catalog STT model over 2 GiB too', () async {
    SttRegistry.instance.registerAll([CatalogSttBackend()]);
    addTearDown(SttRegistry.instance.reset);
    await expectLater(
      FlutterEdgeAi.installStt()
          .fromCatalog(TestStt(modelSize: 3000000000))
          .install(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('WebStorageMode.streaming'),
        ),
      ),
    );
  });

  test('a catalog decision model over 2 GiB too', () async {
    DecisionModelRegistry.instance.registerAll([CatalogDecisionProvider()]);
    addTearDown(DecisionModelRegistry.instance.reset);
    await expectLater(
      FlutterEdgeAi.installDecisionModel()
          .fromCatalog(TestDecision(size: 3000000000))
          .install(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('WebStorageMode.streaming'),
        ),
      ),
    );
  });

  test('a catalog image generation model over 2 GiB too', () async {
    ImageGeneratorRegistry.instance.registerAll([
      CatalogImageGeneratorProvider(),
    ]);
    addTearDown(ImageGeneratorRegistry.instance.reset);
    await expectLater(
      FlutterEdgeAi.installImageGenerator()
          .fromCatalog(TestImageGen(size: 3000000000))
          .install(),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('WebStorageMode.streaming'),
        ),
      ),
    );
  });

  // Every role refuses a catalog install without its
  // catalog's provider before the web's size limit.
  for (final (role, install) in <(String, Future<Object> Function())>[
    (
      'LLM',
      () => FlutterEdgeAi.installModelFromCatalog(
        TestLlm('big', file: artifact('big.litertlm', size: 3000000000)),
      ).install(),
    ),
    (
      'embedder',
      () => FlutterEdgeAi.installEmbedder()
          .fromCatalog(
            TestEmbedder(model: artifact('big.litertlm', size: 3000000000)),
          )
          .install(),
    ),
    (
      'STT model',
      () => FlutterEdgeAi.installStt()
          .fromCatalog(TestStt(modelSize: 3000000000))
          .install(),
    ),
    (
      'decision model',
      () => FlutterEdgeAi.installDecisionModel()
          .fromCatalog(TestDecision(size: 3000000000))
          .install(),
    ),
    (
      'image generation model',
      () => FlutterEdgeAi.installImageGenerator()
          .fromCatalog(TestImageGen(size: 3000000000))
          .install(),
    ),
  ]) {
    test('a catalog $role over 2 GiB without its catalog\'s provider is '
        'refused for the provider first', () async {
      await expectLater(
        install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains("installs only with $catalogName's provider"),
          ),
        ),
      );
    });
  }

  test('a size is accepted on the web, and not checked', () {
    FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromNetwork('https://example.com/m.litertlm', expectedSize: 5);
  });
}
