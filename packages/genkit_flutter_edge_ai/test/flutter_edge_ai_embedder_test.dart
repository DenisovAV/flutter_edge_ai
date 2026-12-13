import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/src/flutter_edge_ai_embedder.dart';

import 'src/fake_runtime.dart';

void main() {
  late FakeRuntime runtime;
  late FakeEmbeddingModel fakeEmbedder;

  setUp(() {
    fakeEmbedder = FakeEmbeddingModel();
    runtime = FakeRuntime(embedder: fakeEmbedder);
  });

  Embedder buildEmbedder() {
    return createFlutterEdgeAiEmbedder(
      name: 'flutter-edge-ai/embedder',
      loader: runtime.getActiveEmbedder,
    );
  }

  group('createFlutterEdgeAiEmbedder', () {
    test('generates embedding for single document', () async {
      fakeEmbedder.embeddingsToReturn = [
        [0.1, 0.2, 0.3],
      ];

      final embedder = buildEmbedder();
      final response = await embedder(
        EmbedRequest(
          input: [
            DocumentData(content: [TextPart(text: 'Hello world')]),
          ],
        ),
      );

      expect(response.embeddings, hasLength(1));
      expect(response.embeddings.first.embedding, [0.1, 0.2, 0.3]);
      expect(fakeEmbedder.lastTexts, ['Hello world']);
    });

    test('generates embeddings for batch of documents', () async {
      fakeEmbedder.embeddingsToReturn = [
        [0.1, 0.2],
        [0.4, 0.5],
        [0.7, 0.8],
      ];

      final embedder = buildEmbedder();
      final response = await embedder(
        EmbedRequest(
          input: [
            DocumentData(content: [TextPart(text: 'First')]),
            DocumentData(content: [TextPart(text: 'Second')]),
            DocumentData(content: [TextPart(text: 'Third')]),
          ],
        ),
      );

      expect(response.embeddings, hasLength(3));
      expect(response.embeddings[0].embedding, [0.1, 0.2]);
      expect(response.embeddings[1].embedding, [0.4, 0.5]);
      expect(response.embeddings[2].embedding, [0.7, 0.8]);
      expect(fakeEmbedder.lastTexts, ['First', 'Second', 'Third']);
    });

    test('preserves document metadata in embedding results', () async {
      fakeEmbedder.embeddingsToReturn = [
        [1.0, 2.0],
      ];

      final embedder = buildEmbedder();
      final response = await embedder(
        EmbedRequest(
          input: [
            DocumentData(
              content: [TextPart(text: 'Hello')],
              metadata: {'source': 'test', 'page': 1},
            ),
          ],
        ),
      );

      expect(response.embeddings.first.metadata, {'source': 'test', 'page': 1});
    });

    test('asks flutter_edge_ai for the embedder on every call, which reuses '
        'it', () async {
      fakeEmbedder.embeddingsToReturn = [
        [1.0],
      ];

      final embedder = buildEmbedder();

      await embedder(
        EmbedRequest(
          input: [
            DocumentData(content: [TextPart(text: 'a')]),
          ],
        ),
      );
      await embedder(
        EmbedRequest(
          input: [
            DocumentData(content: [TextPart(text: 'b')]),
          ],
        ),
      );

      // flutter_edge_ai keeps the loaded embedder and builds a new one when
      // the active embedder changes; a handle cached here would miss that.
      expect(runtime.getActiveEmbedderCallCount, 2);
      expect(fakeEmbedder.embedAllCallCount, 2);
    });

    test('vectors are identical to 0.8.0\'s for the same input: the query '
        'task generateEmbeddings defaulted to', () async {
      final model = FakeEmbeddingModel(
        vectorFor: (text, taskType) => [
          text.length.toDouble(),
          taskType.index.toDouble(),
        ],
      );
      runtime = FakeRuntime(embedder: model);
      final texts = ['First text', 'Second'];

      final response = await buildEmbedder()(
        EmbedRequest(
          input: [
            for (final t in texts) DocumentData(content: [TextPart(text: t)]),
          ],
        ),
      );

      // What 0.8.0 called: embedAll over text inputs, as a query.
      expect(model.lastTaskType, gemma.TaskType.retrievalQuery);
      final before = await model.embedAll([
        for (final t in texts) gemma.EmbeddingInput.text(t),
      ], taskType: gemma.TaskType.retrievalQuery);
      expect([for (final e in response.embeddings) e.embedding], before);
    });

    test('a model closed before the request ran is resolved again and the '
        'request retried once', () async {
      final closed = FakeEmbeddingModel()..closed = true;
      final fresh = FakeEmbeddingModel()
        ..embeddingsToReturn = [
          [0.5, 0.5],
        ];
      runtime = FakeRuntime(embedder: fresh)..embedderQueue.add(closed);

      final response = await buildEmbedder()(
        EmbedRequest(
          input: [
            DocumentData(content: [TextPart(text: 'a')]),
          ],
        ),
      );

      expect(response.embeddings.single.embedding, [0.5, 0.5]);
      expect(runtime.getActiveEmbedderCallCount, 2);
    });

    test(
      'retries only once: a second closed model fails the request',
      () async {
        final first = FakeEmbeddingModel()..closed = true;
        final second = FakeEmbeddingModel()..closed = true;
        runtime = FakeRuntime(embedder: second)..embedderQueue.add(first);

        await expectLater(
          buildEmbedder()(
            EmbedRequest(
              input: [
                DocumentData(content: [TextPart(text: 'a')]),
              ],
            ),
          ),
          throwsA(
            isA<GenkitException>()
                .having((e) => e.status, 'status', StatusCode.aborted)
                .having(
                  (e) => e.cause,
                  'cause',
                  isA<gemma.EmbedderClosedException>(),
                ),
          ),
        );
        expect(runtime.getActiveEmbedderCallCount, 2);
      },
    );

    test('any other failure is not retried', () async {
      fakeEmbedder.failWith = const gemma.EmbeddingEngineException(
        'boom',
        engine: 'Fake',
      );

      await expectLater(
        buildEmbedder()(
          EmbedRequest(
            input: [
              DocumentData(content: [TextPart(text: 'a')]),
            ],
          ),
        ),
        throwsA(
          isA<GenkitException>()
              .having((e) => e.status, 'status', StatusCode.internal)
              .having(
                (e) => e.cause,
                'cause',
                isA<gemma.EmbeddingEngineException>(),
              ),
        ),
      );
      expect(runtime.getActiveEmbedderCallCount, 1);
    });

    test('joins multiple text parts in document', () async {
      fakeEmbedder.embeddingsToReturn = [
        [1.0],
      ];

      final embedder = buildEmbedder();
      await embedder(
        EmbedRequest(
          input: [
            DocumentData(
              content: [
                TextPart(text: 'Hello'),
                TextPart(text: 'world'),
              ],
            ),
          ],
        ),
      );

      expect(fakeEmbedder.lastTexts, ['Hello world']);
    });

    test('throws on null request', () async {
      final embedder = buildEmbedder();

      await expectLater(embedder(null), throwsA(isA<GenkitException>()));
    });

    test('the 0.12 option preferredBackend is INVALID_ARGUMENT naming the '
        'loader', () async {
      final embedder = buildEmbedder();

      await expectLater(
        embedder(
          EmbedRequest(
            input: [
              DocumentData(content: [TextPart(text: 'test')]),
            ],
            options: {'preferredBackend': 'gpu'},
          ),
        ),
        throwsA(
          isA<GenkitException>()
              .having((e) => e.status, 'status', StatusCode.invalidArgument)
              .having((e) => e.message, 'message', contains('loader')),
        ),
      );
    });

    test('an option of the wrong type is INVALID_ARGUMENT', () async {
      final embedder = buildEmbedder();

      await expectLater(
        embedder(
          EmbedRequest(
            input: [
              DocumentData(content: [TextPart(text: 'test')]),
            ],
            options: {'taskType': 42},
          ),
        ),
        throwsA(
          isA<GenkitException>().having(
            (e) => e.status,
            'status',
            StatusCode.invalidArgument,
          ),
        ),
      );
    });
  });

  group('media', () {
    MediaPart media(String type, List<int> bytes) => MediaPart(
      media: Media(
        url: 'data:$type;base64,${base64Encode(bytes)}',
        contentType: type,
      ),
    );

    test('a document of text, two images and audio is one combined input and '
        'one vector', () async {
      fakeEmbedder.embeddingsToReturn = [
        [0.5],
      ];
      final response = await buildEmbedder()(
        EmbedRequest(
          input: [
            DocumentData(
              content: [
                TextPart(text: 'a cat'),
                media('image/png', [1, 2]),
                media('image/jpeg', [3]),
                media('audio/wav', [4, 5]),
              ],
            ),
          ],
          options: {'taskType': 'retrievalDocument'},
        ),
      );
      expect(response.embeddings.single.embedding, [0.5]);
      final input = fakeEmbedder.lastInputs.single;
      expect(input.text, 'a cat');
      expect(input.images.map((i) => i.toList()), [
        [1, 2],
        [3],
      ]);
      expect(input.audio, [4, 5]);
      expect(fakeEmbedder.lastTaskType, gemma.TaskType.retrievalDocument);
    });

    test('an image-only document has no text part', () async {
      fakeEmbedder.embeddingsToReturn = [
        [1.0],
      ];
      await buildEmbedder()(
        EmbedRequest(
          input: [
            DocumentData(
              content: [
                media('image/png', [9]),
              ],
            ),
          ],
        ),
      );
      final input = fakeEmbedder.lastInputs.single;
      expect(input.text, isNull);
      expect(input.images, hasLength(1));
    });

    for (final (name, parts) in <(String, List<Part>)>[
      (
        'a second audio clip',
        [
          media('audio/wav', [1]),
          media('audio/wav', [2]),
        ],
      ),
      (
        'a video',
        [
          media('video/mp4', [1]),
        ],
      ),
      ('no text, image or audio', [TextPart(text: '')]),
    ]) {
      test('$name is INVALID_ARGUMENT before the embedder loads', () async {
        await expectLater(
          buildEmbedder()(EmbedRequest(input: [DocumentData(content: parts)])),
          throwsA(
            isA<GenkitException>().having(
              (e) => e.status,
              'status',
              StatusCode.invalidArgument,
            ),
          ),
        );
        expect(runtime.getActiveEmbedderCallCount, 0);
      });
    }

    test(
      'a modality the embedder was not loaded with is FAILED_PRECONDITION',
      () async {
        fakeEmbedder.failWith = const gemma.EmbeddingModalityNotLoadedException(
          'images not loaded',
          modality: gemma.EmbeddingModality.image,
          loaded: {gemma.EmbeddingModality.text},
        );
        await expectLater(
          buildEmbedder()(
            EmbedRequest(
              input: [
                DocumentData(
                  content: [
                    media('image/png', [1]),
                  ],
                ),
              ],
            ),
          ),
          throwsA(
            isA<GenkitException>().having(
              (e) => e.status,
              'status',
              StatusCode.failedPrecondition,
            ),
          ),
        );
      },
    );

    for (final taskType in gemma.TaskType.values) {
      test('taskType ${taskType.name} reaches embedAll', () async {
        fakeEmbedder.embeddingsToReturn = [
          [1.0],
        ];
        await buildEmbedder()(
          EmbedRequest(
            input: [
              DocumentData(content: [TextPart(text: 'x')]),
            ],
            options: {'taskType': taskType.name},
          ),
        );
        expect(fakeEmbedder.lastTaskType, taskType);
      });
    }
  });

  group('cancellation', () {
    test('a cancel mid-call stops embedAll between inputs', () async {
      final controller = CancellationController();
      final embedded = <String>[];
      runtime.embedderToReturn = FakeEmbeddingModel(
        vectorFor: (text, _) {
          embedded.add(text);
          // The cancel lands while the first input is embedded.
          controller.cancel();
          return [1.0];
        },
      );

      await expectLater(
        buildEmbedder()(
          EmbedRequest(
            input: [
              DocumentData(content: [TextPart(text: 'First')]),
              DocumentData(content: [TextPart(text: 'Second')]),
            ],
          ),
          cancel: controller.token,
        ),
        throwsA(isA<CancelledException>()),
      );
      expect(embedded, ['First']);
      expect(runtime.embedderToReturn.lastCancelToken?.isCancelled, isTrue);
    });

    test('a cancel during a closed embedder\'s call loads no other', () async {
      final controller = CancellationController();
      runtime.embedderQueue.add(
        FakeEmbeddingModel()
          ..closed = true
          ..onEmbedAll = controller.cancel,
      );

      await expectLater(
        buildEmbedder()(
          EmbedRequest(
            input: [
              DocumentData(content: [TextPart(text: 'Hi')]),
            ],
          ),
          cancel: controller.token,
        ),
        throwsA(isA<CancelledException>()),
      );
      expect(runtime.getActiveEmbedderCallCount, 1);
    });

    test('a call without a cancel still passes a token', () async {
      fakeEmbedder.embeddingsToReturn = [
        [0.1],
      ];

      await buildEmbedder()(
        EmbedRequest(
          input: [
            DocumentData(content: [TextPart(text: 'Hi')]),
          ],
        ),
      );

      expect(fakeEmbedder.lastCancelToken?.isCancelled, isFalse);
    });

    test('the cancel is detached once the call ends', () async {
      fakeEmbedder.embeddingsToReturn = [
        [0.1],
      ];
      final controller = CancellationController();

      await buildEmbedder()(
        EmbedRequest(
          input: [
            DocumentData(content: [TextPart(text: 'Hi')]),
          ],
        ),
        cancel: controller.token,
      );
      // A token reused for a later call must not reach this one's.
      controller.cancel();

      expect(fakeEmbedder.lastCancelToken?.isCancelled, isFalse);
    });
  });
}
