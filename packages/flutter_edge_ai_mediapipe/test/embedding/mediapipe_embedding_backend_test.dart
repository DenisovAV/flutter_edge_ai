// `MediaPipeEmbeddingBackend`: what it claims, what describe() refuses and
// what it hands core. describe() is pure: nothing here opens Google's runtime.

import 'package:flutter_edge_ai/engine.dart';
// ignore: implementation_imports — builds the tokenizer-less spec only core builds
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show embeddingSpecWithoutTokenizerFile;
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';
import 'package:flutter_edge_ai_mediapipe/src/catalog/mediapipe_catalog.dart'
    show debugMediaPipeCatalogHost, debugMediaPipeMacOsMajor;
import 'package:flutter_edge_ai_mediapipe/src/embedding/mediapipe_embedding_pass.dart';
import 'package:flutter_test/flutter_test.dart';

const _name = 'mobilenet-v3-small__rev-45a8f4237a31.tflite';

EmbeddingModelSpec _spec(String file, {bool withTokenizer = false}) =>
    withTokenizer
    ? EmbeddingModelSpec(
        name: 'mobilenet',
        modelSource: ModelSource.file('/models/$file'),
        tokenizerSource: ModelSource.file('/models/tokenizer.model'),
      )
    : file.endsWith('.litertlm')
    ? EmbeddingModelSpec(
        name: 'mobilenet',
        modelSource: ModelSource.file('/models/$file'),
      )
    : embeddingSpecWithoutTokenizerFile(
        name: 'mobilenet',
        modelSource: ModelSource.file('/models/$file'),
      );

RuntimeConfig _config({
  PreferredBackend? preferredBackend,
  bool supportImage = true,
  bool supportAudio = false,
}) => RuntimeConfig(
  maxTokens: 0,
  modelPath: '/models/$_name',
  supportImage: supportImage,
  supportAudio: supportAudio,
  preferredBackend: preferredBackend,
);

void main() {
  const backend = MediaPipeEmbeddingBackend(
    usageLogging: GoogleUsageLogging.acknowledged,
  );

  test('identity', () {
    expect(backend.name, 'MediaPipe');
    expect(backend.priority, 10);
    expect(GoogleUsageLogging.acknowledged.name, 'acknowledged');
    expect(
      GoogleUsageLogging.acknowledged.toString(),
      'GoogleUsageLogging.acknowledged',
    );
  });

  group('canHandle claims only the catalog install names', () {
    test('the catalog variant', () {
      expect(backend.canHandle(_spec(_name)), isTrue);
    });

    test('every installable name of MediaPipeEmbedders', () {
      for (final model in MediaPipeEmbedders.all) {
        for (final variant in model.variants) {
          expect(
            backend.canHandle(_spec(variant.model.installFilename)),
            isTrue,
            reason: variant.id,
          );
        }
      }
    });

    test('an app\'s own MediaPipe .tflite is not claimed', () {
      expect(backend.canHandle(_spec('my_embedder.tflite')), isFalse);
      expect(backend.canHandle(_spec('mobilenet_v3_small.tflite')), isFalse);
    });

    test('a tokenizer-carrying spec and other engines\' files are not', () {
      expect(
        backend.canHandle(_spec('gemma.tflite', withTokenizer: true)),
        isFalse,
      );
      expect(backend.canHandle(_spec('eg2.litertlm')), isFalse);
      expect(backend.canHandle(_spec('minilm.onnx')), isFalse);
    });
  });

  test('an image-only model needs no tokenizer file', () {
    expect(backend.needsTokenizerFile(_spec(_name)), isFalse);
  });

  test('gpu and npu reach describe() so that it can refuse them', () {
    expect(
      backend.honouredBackends(_spec(_name)),
      containsAll([
        PreferredBackend.cpu,
        PreferredBackend.gpu,
        PreferredBackend.npu,
      ]),
    );
  });

  group('describe', () {
    // describe() checks the host; the unit tests run on every CI host, so
    // they pin one the embedder has run on.
    // The macOS version is pinned too, to one the dylib loads on.
    setUp(() {
      debugMediaPipeCatalogHost = () => 'macos_arm64';
      debugMediaPipeMacOsMajor = () => 15;
    });
    tearDown(() {
      debugMediaPipeCatalogHost = null;
      debugMediaPipeMacOsMajor = null;
    });

    test('a macOS older than 15 is refused, naming 15.0', () async {
      for (final major in [12, 13, 14]) {
        debugMediaPipeMacOsMajor = () => major;
        await expectLater(
          backend.describe(_spec(_name), _config()),
          throwsA(
            isA<EmbeddingLoadException>()
                .having((e) => e.engine, 'engine', 'MediaPipe')
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains(_name),
                    contains('macOS 15.0'),
                    contains('macOS $major'),
                  ),
                ),
          ),
        );
      }
    });

    test('macOS 15 and newer, and a host that is not macOS, load', () async {
      for (final major in [15, 26, null]) {
        debugMediaPipeMacOsMajor = () => major;
        final d = await backend.describe(_spec(_name), _config());
        expect(d.activeBackend, PreferredBackend.cpu, reason: '$major');
      }
    });

    test('a host the embedder has not run on is refused by name', () async {
      for (final host in [
        'android_x64',
        'macos_x64',
        'linux_x64',
        'linux_arm64',
        'windows_x64',
      ]) {
        debugMediaPipeCatalogHost = () => host;
        await expectLater(
          backend.describe(_spec(_name), _config()),
          throwsA(
            isA<EmbeddingLoadException>().having(
              (e) => e.message,
              'message',
              allOf(contains(_name), contains(host)),
            ),
          ),
        );
      }
    });

    test('the web and the hosts it has run on are accepted', () async {
      for (final host in [null, 'android_arm64', 'ios_arm64', 'macos_arm64']) {
        debugMediaPipeCatalogHost = () => host;
        final d = await backend.describe(_spec(_name), _config());
        expect(d.activeBackend, PreferredBackend.cpu, reason: '$host');
      }
    });

    test(
      'an unset or cpu request runs on the calling isolate on the cpu',
      () async {
        for (final requested in [null, PreferredBackend.cpu]) {
          final d = await backend.describe(
            _spec(_name),
            _config(preferredBackend: requested),
          );
          expect(d.engineTag, 'MediaPipe');
          expect(d.activeBackend, PreferredBackend.cpu);
          expect(d.host, EmbeddingPassHost.callingIsolate);
          expect(
            (d.config as MediaPipeEmbeddingConfig).modelPath,
            '/models/$_name',
          );
          expect(d.build(), isA<MediaPipeEmbeddingPass>());
        }
      },
    );

    test('an explicit gpu is refused by name, not run on the cpu', () {
      expect(
        backend.describe(
          _spec(_name),
          _config(preferredBackend: PreferredBackend.gpu),
        ),
        throwsA(
          isA<EmbeddingLoadException>()
              .having((e) => e.engine, 'engine', 'MediaPipe')
              .having(
                (e) => e.message,
                'message',
                allOf(contains(_name), contains('PreferredBackend.gpu')),
              ),
        ),
      );
    });

    test('npu is refused', () {
      expect(
        backend.describe(
          _spec(_name),
          _config(preferredBackend: PreferredBackend.npu),
        ),
        throwsA(isA<EmbeddingLoadException>()),
      );
    });

    test('a load without supportImage is refused by name', () {
      expect(
        backend.describe(_spec(_name), _config(supportImage: false)),
        throwsA(
          isA<EmbeddingLoadException>()
              .having((e) => e.engine, 'engine', 'MediaPipe')
              .having(
                (e) => e.message,
                'message',
                allOf(contains(_name), contains('supportImage: true')),
              ),
        ),
      );
    });

    test('audio on an image embedder is refused', () {
      expect(
        backend.describe(_spec(_name), _config(supportAudio: true)),
        throwsA(isA<EmbeddingLoadException>()),
      );
    });
  });

  test('the catalog is the connector\'s, and core merges it by name', () {
    expect(backend.modelCatalog.name, 'flutter_edge_ai_mediapipe');
    expect(identical(backend.modelCatalog, MediaPipeEmbedders.catalog), isTrue);
  });
}
