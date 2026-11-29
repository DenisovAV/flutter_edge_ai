// On the web, installing a model file that is not a container without a
// tokenizer asks the backend that loads it, as natively: the refusal is a
// StateError naming that backend, raised before anything is downloaded (no
// web-only source type gets in the way).
@TestOn('browser')
library;

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Backend extends EmbeddingBackendProvider {
  const _Backend(this.handles, {this.label = 'Test backend'});

  final bool Function(EmbeddingModelSpec spec) handles;
  final String label;

  @override
  String get name => label;

  @override
  bool canHandle(EmbeddingModelSpec spec) => handles(spec);

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) => Future.error(UnsupportedError('these tests build nothing'));
}

void main() {
  tearDown(EmbeddingRegistry.instance.reset);

  test('a forgotten tokenizer names the backend that needs it', () async {
    EmbeddingRegistry.instance.registerAll([
      _Backend((spec) => spec.tokenizerSource != null, label: 'LiteRT-like'),
    ]);
    await expectLater(
      FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/embedder.tflite')
          .install(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains(
              'embedder.tflite is taken by LiteRT-like only with a tokenizer '
              'file',
            ),
            // A file path is no source on the web.
            contains('Add it with tokenizerFromNetwork().'),
            isNot(contains('tokenizerFromFile')),
          ),
        ),
      ),
    );
  });

  test('no backend loads it at all', () async {
    EmbeddingRegistry.instance.registerAll([_Backend((_) => false)]);
    await expectLater(
      FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/embedder.tflite')
          .install(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          startsWith('No registered embedding backend loads embedder.tflite'),
        ),
      ),
    );
  });
}
