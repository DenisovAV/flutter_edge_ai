// FlutterEdgeAi.catalog and the fromCatalog installs against core's real install
// path, with a download service that writes fixed bytes instead of fetching.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show
        FileExpectation,
        checkCatalogVariant,
        checkInstalledFiles,
        refuseTooLargeForWebCache,
        webCacheLimitBytes;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/registry/tts_registry.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'catalog_fixtures.dart';

/// What every download writes; clears the handlers' minimum-size checks.
final _bytes = Uint8List(1024 * 1024 + 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory documents;
  late Directory support;
  late _Downloads downloads;

  setUp(() async {
    documents = await Directory.systemTemp.createTemp('catalog_docs_');
    support = await Directory.systemTemp.createTemp('catalog_support_');
    PathProviderPlatform.instance = _Paths(documents.path, support.path);
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await FlutterEdgeAi.dispose();
    downloads = _Downloads();
  });

  tearDown(() async {
    await FlutterEdgeAi.dispose();
    for (final dir in [documents, support]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  // The fixtures' catalog providers, after any a test passes: a catalog
  // install is refused before any byte without its catalog's provider.
  Future<void> initialize({List<TtsBackendProvider> tts = const []}) async {
    await ServiceRegistry.initialize(downloadService: downloads);
    await FlutterEdgeAi.initialize(
      inferenceEngines: [CatalogEngine()],
      embeddingBackends: [CatalogEmbeddingBackend()],
      sttBackends: [CatalogSttBackend()],
      ttsBackends: [...tts, CatalogTtsBackend()],
    );
    await clearActiveModels();
  }

  group('FlutterEdgeAi.catalog', () {
    test('throws before initialize', () {
      expect(() => FlutterEdgeAi.catalog, throwsStateError);
    });

    test('lists the catalogs of registered providers only', () async {
      final model = TestModel('tiny-llm', [TestLlm('generic')]);
      await initialize(
        tts: [
          _TtsWithCatalog(TestCatalog(catalogName, [model])),
          _TtsWithoutCatalog(),
        ],
      );
      expect(FlutterEdgeAi.catalog.models, [same(model)]);
      await FlutterEdgeAi.dispose();
      expect(() => FlutterEdgeAi.catalog, throwsStateError);
    });

    test('initialize refuses a catalog whose variant names another '
        'catalog, naming both, and registers nothing', () async {
      final model = TestModel('tiny-llm', [TestLlm('generic')]);
      final provider = _TtsWithCatalog(TestCatalog('mine', [model]));
      await expectLater(
        initialize(tts: [provider]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('the catalog "mine"'),
              contains('names the catalog "$catalogName"'),
            ),
          ),
        ),
      );
      expect(TtsRegistry.instance.registered, isNot(contains(provider)));
    });

    test('initialize checks a decision provider\'s catalog as every role\'s: '
        'a variant naming another catalog, or a model id of two kinds, is '
        'refused, registering nothing', () async {
      await ServiceRegistry.initialize(downloadService: downloads);
      final naming = _DecisionWithCatalog(
        TestCatalog('mine', [
          TestModel('tiny-decision', [TestDecision()]),
        ]),
      );
      await expectLater(
        FlutterEdgeAi.initialize(decisionModels: [naming]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('names the catalog "$catalogName"'),
          ),
        ),
      );
      expect(DecisionModelRegistry.instance.registered, isEmpty);

      final mixed = _DecisionWithCatalog(
        TestCatalog(catalogName, [
          TestModel('tiny-llm', [TestLlm('generic'), _DecisionIn('tiny-llm')]),
        ]),
      );
      await expectLater(
        FlutterEdgeAi.initialize(decisionModels: [mixed]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('mixes variants of'),
          ),
        ),
      );
      expect(DecisionModelRegistry.instance.registered, isEmpty);
    });

    test('initialize checks an image generator provider\'s catalog as every '
        'role\'s: a variant naming another catalog, or a model id of two '
        'kinds, is refused, registering nothing', () async {
      await ServiceRegistry.initialize(downloadService: downloads);
      final naming = _ImageGenWithCatalog(
        TestCatalog('mine', [
          TestModel('tiny-image', [TestImageGen()]),
        ]),
      );
      await expectLater(
        FlutterEdgeAi.initialize(imageGenerators: [naming]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('names the catalog "$catalogName"'),
          ),
        ),
      );
      expect(ImageGeneratorRegistry.instance.registered, isEmpty);

      final mixed = _ImageGenWithCatalog(
        TestCatalog(catalogName, [
          TestModel('tiny-llm', [TestLlm('generic'), _ImageGenIn('tiny-llm')]),
        ]),
      );
      await expectLater(
        FlutterEdgeAi.initialize(imageGenerators: [mixed]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('mixes variants of'),
          ),
        ),
      );
      expect(ImageGeneratorRegistry.instance.registered, isEmpty);
    });

    test('an app catalog that reuses a registered catalog\'s variant '
        'objects is accepted', () async {
      final shared = TestLlm('generic');
      await initialize(
        tts: [
          _TtsWithCatalog(
            TestCatalog(catalogName, [
              TestModel('tiny-llm', [shared]),
            ]),
          ),
          _TtsWithCatalog(
            TestCatalog('app', [
              TestModel('tiny-llm', [shared]),
            ]),
          ),
        ],
      );
      expect(FlutterEdgeAi.catalog.models.single.variants, [same(shared)]);
    });

    test('is built once per initialize, again after the next', () async {
      final model = TestModel('tiny-llm', [TestLlm('generic')]);
      await initialize(
        tts: [
          _TtsWithCatalog(TestCatalog(catalogName, [model])),
        ],
      );
      final first = FlutterEdgeAi.catalog;
      expect(FlutterEdgeAi.catalog, same(first));
      await FlutterEdgeAi.dispose();
      ServiceRegistry.reset();
      await initialize(
        tts: [
          _TtsWithCatalog(TestCatalog(catalogName, [model])),
        ],
      );
      expect(FlutterEdgeAi.catalog, isNot(same(first)));
    });
  });

  group('installModelFromCatalog', () {
    test(
      'progress holds at 99 until the model is checked and active',
      () async {
        await initialize();
        final progress = <int>[];
        await FlutterEdgeAi.installModelFromCatalog(
          TestLlm('progress'),
        ).withProgress(progress.add).install();
        expect(progress, [50, 99, 100]);
      },
    );

    test('installs with the variant\'s model and file type', () async {
      await initialize();
      final variant = TestLlm(
        'generic',
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      );
      final installation = await FlutterEdgeAi.installModelFromCatalog(
        variant,
      ).install();
      final spec = installation.spec;
      expect(spec.modelType, ModelType.gemma4);
      expect(spec.fileType, ModelFileType.litertlm);
      expect(spec.files.single.filename, 'generic.litertlm');
      expect(downloads.urls, [variant.file!.url]);
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel?.name,
        spec.name,
      );
    });

    test('never asks a Hugging Face resolver: the variant names its file and '
        'the install has no runtime defaults', () async {
      await ServiceRegistry.initialize(downloadService: downloads);
      final resolver = _Resolver();
      await FlutterEdgeAi.initialize(
        huggingFaceResolvers: [resolver],
        inferenceEngines: [CatalogEngine()],
      );
      await clearActiveModels();
      final variant = TestLlm('no-resolver', fileType: ModelFileType.litertlm);
      final installation = await FlutterEdgeAi.installModelFromCatalog(
        variant,
      ).install();
      expect(resolver.calls, 0);
      expect(installation.runtime, isNull);
      expect(downloads.urls, [variant.file!.url]);
    });

    test('with activate false it is installed, not active', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      final activeBefore = manager.activeInferenceModel?.name;
      final installation = await FlutterEdgeAi.installModelFromCatalog(
        TestLlm('inactive'),
      ).install(activate: false);
      expect(installation.spec, isA<InferenceModelSpec>());
      expect(installation.spec.name, 'inactive');
      expect(manager.activeInferenceModel?.name, activeBefore);
    });

    test('a file of another size than the catalog\'s fails loudly', () async {
      await initialize();
      final variant = TestLlm(
        'generic',
        file: artifact('generic.litertlm', size: 123),
      );
      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(variant).install(),
        throwsA(
          isA<ModelValidationException>().having(
            (e) => e.message,
            'message',
            allOf(contains('${_bytes.length} bytes'), contains('123 expected')),
          ),
        ),
      );
    });

    test('the wrong size never becomes the active model', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await FlutterEdgeAi.installModelFromCatalog(TestLlm('good')).install();
      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(
          TestLlm('bad', file: artifact('bad.litertlm', size: 123)),
        ).install(),
        throwsA(isA<ModelValidationException>()),
      );
      expect(manager.activeInferenceModel?.name, 'good');
    });

    test('a variant that runs on no backend here is refused before any '
        'download', () async {
      await initialize();
      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(
          TestLlm('npu-elsewhere', backendsHere: const {}),
        ).install(),
        throwsUnsupportedError,
      );
      expect(downloads.urls, isEmpty);
    });

    test(
      'a cancel after the last download stops it before activation',
      () async {
        await initialize();
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await FlutterEdgeAi.installModelFromCatalog(
          TestLlm('before'),
        ).install();
        final cancel = CancelToken();
        downloads.onDownloaded = cancel.cancel;
        await expectLater(
          FlutterEdgeAi.installModelFromCatalog(
            TestLlm('cancelled'),
          ).withCancelToken(cancel).install(),
          throwsA(isA<DownloadCancelledException>()),
        );
        expect(manager.activeInferenceModel?.name, 'before');
      },
    );

    // Q3 (Sasha, 2026-12-08): another revision of the active model's slot is
    // installed in its own directory, made active, and the old installation
    // goes after it; one that fails its check leaves the old one active.
    ModelArtifact otherRevision({required int size}) => ModelArtifact(
      repo: 'litert-community/tiny',
      revision: 'f' * 40,
      path: 'shared.litertlm',
      sha256: sha64,
      sizeBytes: size,
      installFilename: 'shared.litertlm',
    );

    test(
      'another revision over the active model replaces it, new first',
      () async {
        await initialize();
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await FlutterEdgeAi.installModelFromCatalog(
          TestLlm('shared'),
        ).install();
        final v2 = ServiceRegistry.instance.v2Storage!;
        final oldId = await v2.installationOf(manager.activeInferenceModel!);

        await FlutterEdgeAi.installModelFromCatalog(
          TestLlm('shared', file: otherRevision(size: _bytes.length)),
        ).install();

        final newId = await v2.installationOf(manager.activeInferenceModel!);
        expect(newId, isNot(oldId));
        expect(await v2.filesOfInstallation(oldId!), isNull);
      },
    );

    test('another revision of the wrong size fails its check, and the active '
        'model stays', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await FlutterEdgeAi.installModelFromCatalog(TestLlm('shared')).install();
      final before = manager.activeInferenceModel;
      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(
          TestLlm('shared', file: otherRevision(size: 123)),
        ).install(),
        throwsA(isA<ModelValidationException>()),
      );
      expect(manager.activeInferenceModel, before);
      final path = await FlutterEdgeAi.getModelPath('shared.litertlm');
      expect(await File(path).length(), _bytes.length);
    });

    test('it installs under the catalog\'s name, not the URL\'s', () async {
      await initialize();
      final variant = TestLlm(
        'generic',
        file: artifact('model.litertlm', installFilename: 'tiny-llm.litertlm'),
      );
      final installation = await FlutterEdgeAi.installModelFromCatalog(
        variant,
      ).install();
      expect(installation.spec.files.single.filename, 'tiny-llm.litertlm');
      expect(await FlutterEdgeAi.isModelInstalled('tiny-llm.litertlm'), isTrue);
      expect(await FlutterEdgeAi.isModelInstalled('model.litertlm'), isFalse);
      expect(
        await FlutterEdgeAi.getModelPath('tiny-llm.litertlm'),
        endsWith('tiny-llm.litertlm'),
      );
      await FlutterEdgeAi.uninstallModel('tiny-llm.litertlm');
      expect(
        await FlutterEdgeAi.isModelInstalled('tiny-llm.litertlm'),
        isFalse,
      );
    });

    test('a variant with no file is refused, unless it is built in', () async {
      expect(
        () => FlutterEdgeAi.installModelFromCatalog(
          TestLlm('nofile', noFile: true),
        ).install(),
        throwsUnsupportedError,
      );
      await initialize();
      final progress = <int>[];
      final installation = await FlutterEdgeAi.installModelFromCatalog(
        TestLlm('os', noFile: true, fileType: ModelFileType.builtIn),
      ).withProgress(progress.add).install();
      // Nothing downloads, and the install still ends at 100.
      expect(progress, [100]);
      expect(installation.spec.fileType, ModelFileType.builtIn);
      expect(installation.spec.name, 'tiny-llm');
      expect(downloads.urls, isEmpty);
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel?.name,
        'tiny-llm',
      );
    });

    test('a built-in variant that lists a file is refused before any '
        'download', () async {
      await initialize();
      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(
          TestLlm('os', fileType: ModelFileType.builtIn),
        ).install(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('nothing would install'),
          ),
        ),
      );
      expect(downloads.urls, isEmpty);
    });
  });

  group('installEmbedder().fromCatalog', () {
    TestEmbedder embedder() => TestEmbedder(
      model: artifact(
        'emb_256.tflite',
        installFilename: 'emb_256__rev-0123456789ab.tflite',
      ),
      tokenizer: artifact(
        'sentencepiece.model',
        installFilename: 'tiny-seq256__sentencepiece__rev-0123456789ab.model',
      ),
    );

    test('installs model and tokenizer under the catalog\'s names', () async {
      await initialize();
      final progress = <int>[];
      final installation = await FlutterEdgeAi.installEmbedder()
          .fromCatalog(embedder())
          .withProgress(progress.add)
          .install();
      expect(installation.spec.files.map((f) => f.filename), [
        'emb_256__rev-0123456789ab.tflite',
        'tiny-seq256__sentencepiece__rev-0123456789ab.model',
      ]);
      expect(progress.last, 100);
    });

    test('a catalog embedder without a tokenizer is checked by its '
        'catalog\'s backend, not the first registered', () async {
      await ServiceRegistry.initialize(downloadService: downloads);
      await FlutterEdgeAi.initialize(
        embeddingBackends: [
          _Embedder('other', needsTokenizer: true),
          _Embedder('own', needsTokenizer: false, catalog: catalogName),
        ],
      );
      await clearActiveModels();

      final installation = await FlutterEdgeAi.installEmbedder()
          .fromCatalog(TestEmbedder(model: artifact('emb_256.tflite')))
          .install();

      expect(installation.spec.tokenizerSource, isNull);
    });

    test('the wrong size never becomes the active embedder', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      final activeBefore = manager.activeEmbeddingModel?.name;
      await expectLater(
        FlutterEdgeAi.installEmbedder()
            .fromCatalog(
              TestEmbedder(
                model: artifact('bad_256.tflite', size: 123),
                tokenizer: artifact('sentencepiece.model'),
              ),
            )
            .install(),
        throwsA(isA<ModelValidationException>()),
      );
      expect(manager.activeEmbeddingModel?.name, activeBefore);
      expect(activeBefore, isNot('bad_256'));
    });
  });

  group('installStt().fromCatalog', () {
    test('an install name that is not the URL\'s file name is refused before '
        'any download', () async {
      await initialize();
      await expectLater(
        FlutterEdgeAi.installStt()
            .fromCatalog(TestStt(modelInstallFilename: 'other.tflite'))
            .install(),
        throwsArgumentError,
      );
      expect(downloads.urls, isEmpty);
    });

    test('the wrong size never becomes the active STT model', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      final activeBefore = manager.activeSttModel?.name;
      await expectLater(
        FlutterEdgeAi.installStt()
            .fromCatalog(TestStt(modelSize: 123))
            .install(),
        throwsA(isA<ModelValidationException>()),
      );
      expect(manager.activeSttModel?.name, activeBefore);
    });
  });

  test(
    'an install stopped before its check is checked by the next one',
    () async {
      await initialize();
      final cancel = CancelToken();
      downloads.onDownloaded = cancel.cancel;
      InferenceInstallationBuilder wrongSize() => FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromNetwork('https://example.com/x/m.litertlm', expectedSize: 123);
      await expectLater(
        wrongSize().withCancelToken(cancel).install(),
        throwsA(isA<DownloadCancelledException>()),
      );
      downloads.onDownloaded = null;
      // The stopped install's file is still there: the next one checks it
      // without downloading it again.
      final downloaded = downloads.urls.length;
      await expectLater(
        wrongSize().install(),
        throwsA(isA<ModelValidationException>()),
      );
      expect(downloads.urls, hasLength(downloaded));
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
        isNull,
      );
    },
  );

  group('checkInstalledFiles', () {
    late InferenceModelSpec spec;
    late List<String> forgotten;

    Future<void> check(
      Map<String, FileExpectation> expected, {
      Map<String, String>? paths,
      bool usePaths = true,
      Map<String, ModelSpec> keep = const {},
    }) async {
      final fs = ServiceRegistry.instance.fileSystemService;
      await checkInstalledFiles(
        spec,
        expected,
        paths: usePaths
            ? paths ??
                  await FlutterEdgeAiPlugin.instance.modelManager
                      .getModelFilePaths(spec)
            : null,
        fileSystem: fs,
        keep: keep,
        forget: (file, _) async => forgotten.add(file.filename),
      );
    }

    setUp(() async {
      forgotten = [];
    });

    Future<void> install() async {
      await initialize();
      spec = (await FlutterEdgeAi.installModelFromCatalog(
        TestLlm('pathless'),
      ).install(activate: false)).spec;
    }

    test('a file core has no path for is a validation error, and is '
        'forgotten', () async {
      await install();
      final expected = {'pathless.litertlm': const FileExpectation(size: 1)};
      await expectLater(
        check(expected, paths: const {}),
        throwsA(
          isA<ModelValidationException>().having(
            (e) => e.message,
            'message',
            contains('no file'),
          ),
        ),
      );
      await expectLater(
        check(expected, usePaths: false),
        throwsA(isA<ModelValidationException>()),
      );
      expect(forgotten, ['pathless.litertlm', 'pathless.litertlm']);
    });

    test('a file the app owns is forgotten by its record alone; core\'s '
        'copy goes with it', () async {
      await initialize();
      final paths = <String?>[];
      for (final source in [
        ModelSource.file('${documents.path}/picked/own.litertlm'),
        ModelSource.bundled('own.litertlm'),
        ModelSource.network('https://h/own.litertlm'),
      ]) {
        final own = InferenceModelSpec(
          name: 'own',
          modelSource: source,
          modelType: ModelType.general,
          fileType: ModelFileType.litertlm,
        );
        await expectLater(
          checkInstalledFiles(
            own,
            {'own.litertlm': const FileExpectation(size: 1)},
            paths: {own.files.single.prefsKey: '${documents.path}/x'},
            fileSystem: ServiceRegistry.instance.fileSystemService,
            forget: (_, path) async => paths.add(path),
          ),
          throwsA(
            isA<ModelValidationException>().having(
              (e) => e.message,
              'message',
              source is NetworkSource
                  ? contains('The file and its record were deleted')
                  : contains("the app's own file was left as it is"),
            ),
          ),
        );
      }
      expect(paths, [null, null, '${documents.path}/x']);
    });

    test('a missing file an active model names keeps its record', () async {
      await install();
      await expectLater(
        check(
          {'pathless.litertlm': const FileExpectation(size: 1)},
          paths: const {},
          keep: {'pathless.litertlm': spec},
        ),
        throwsA(
          isA<ModelValidationException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('so it was kept'),
              contains("(FlutterEdgeAi.uninstallModel('pathless.litertlm'))"),
            ),
          ),
        ),
      );
      expect(forgotten, isEmpty);
    });

    test('a delete that fails is the cause, not the error', () async {
      await install();
      final fs = ServiceRegistry.instance.fileSystemService;
      await expectLater(
        checkInstalledFiles(
          spec,
          {'pathless.litertlm': const FileExpectation(size: 1)},
          paths: await FlutterEdgeAiPlugin.instance.modelManager
              .getModelFilePaths(spec),
          fileSystem: fs,
          forget: (_, _) async =>
              throw const FileSystemException('in use', 'x'),
        ),
        throwsA(
          isA<ModelValidationException>()
              .having((e) => e.cause, 'cause', isA<FileSystemException>())
              .having(
                (e) => e.message,
                'message',
                contains(
                  "run FlutterEdgeAi.uninstallModel('pathless.litertlm') before ",
                ),
              ),
        ),
      );
    });

    test('an expectation for a file the spec does not have throws', () async {
      await install();
      await expectLater(
        check({'other.litertlm': const FileExpectation(size: 1)}),
        throwsStateError,
      );
    });
  });

  group('a builder re-pointed after fromCatalog', () {
    final notRefusedForTheVariant = isNot(
      predicate((e) => '$e'.contains('does not run here')),
    );
    final nowhere = <PreferredBackend>{};

    test(
      'inference: fromNetwork drops the variant, its name and size',
      () async {
        await initialize();
        final installation = await FlutterEdgeAi.installModelFromCatalog(
          TestLlm(
            'cat',
            backendsHere: nowhere,
            file: artifact(
              'm.litertlm',
              size: 5,
              installFilename: 'cat.litertlm',
            ),
          ),
        ).fromNetwork('https://example.com/other.litertlm').install();
        expect(installation.spec.files.single.filename, 'other.litertlm');
      },
    );

    test('inference: a deferred fromHuggingFace drops the variant', () async {
      await initialize();
      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(
          TestLlm('cat', backendsHere: nowhere),
        ).fromHuggingFace('org/x').install(),
        throwsA(notRefusedForTheVariant),
      );
    });

    test('embedder: modelFromNetwork drops the variant', () async {
      await initialize();
      await FlutterEdgeAi.installEmbedder()
          .fromCatalog(
            TestEmbedder(
              model: artifact('e.litertlm', size: 5),
              backendsHere: nowhere,
            ),
          )
          .modelFromNetwork('https://example.com/e2.litertlm')
          .install();
    });

    test('STT: fromCatalog with a tokenizer it refuses leaves the builder '
        'as it was', () async {
      await initialize();
      final builder = FlutterEdgeAi.installStt()
          .modelFromNetwork('https://example.com/mine_stt.tflite')
          .tokenizerFromNetwork('https://example.com/mine.json')
          .ofType(SttModelType.moonshine);
      expect(
        () => builder.fromCatalog(TestStt(tokenizerSize: -1)),
        throwsArgumentError,
      );
      await builder.install();
      final active =
          FlutterEdgeAiPlugin.instance.modelManager.activeSttModel!
              as SttModelSpec;
      expect(
        active.modelSource,
        ModelSource.network('https://example.com/mine_stt.tflite'),
      );
      expect(active.sttModelType, SttModelType.moonshine);
    });

    test('STT: modelFromNetwork, or another type, drops the variant', () async {
      await initialize();
      await FlutterEdgeAi.installStt()
          .fromCatalog(TestStt(backendsHere: nowhere))
          .modelFromNetwork('https://example.com/tiny_stt.tflite')
          .install();
      // Another type drops the variant; over the active model of its slot
      // the install replaces it (Q3, new first).
      await FlutterEdgeAi.installStt()
          .fromCatalog(TestStt(backendsHere: nowhere))
          .ofType(SttModelType.whisper)
          .install();
      final active = FlutterEdgeAiPlugin.instance.modelManager.activeSttModel;
      expect(
        active is SttModelSpec && active.sttModelType == SttModelType.whisper,
        isTrue,
      );
    });
  });

  group('the web\'s default storage', () {
    final huge = {'big.litertlm': const FileExpectation(size: 3000000000)};
    test('refuses a file over 2 GiB unless the app streams', () {
      expect(
        () => refuseTooLargeForWebCache(huge, web: true, streaming: false),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('WebStorageMode.streaming'),
          ),
        ),
      );
      refuseTooLargeForWebCache(huge, web: true, streaming: true);
      refuseTooLargeForWebCache(huge, web: false, streaming: false);
      refuseTooLargeForWebCache(
        {'small.litertlm': const FileExpectation(size: webCacheLimitBytes)},
        web: true,
        streaming: false,
      );
    });
  });

  group('a catalog install without its catalog\'s provider (design '
      '13.3)', () {
    /// A provider of another catalog that claims every model of [role].
    final others = <String, Future<void> Function()>{
      'inference': () => FlutterEdgeAi.initialize(
        inferenceEngines: [_Declining(claims: true)],
      ),
      'embedder': () => FlutterEdgeAi.initialize(
        embeddingBackends: [_DecliningEmbedder(claims: true)],
      ),
      'stt': () =>
          FlutterEdgeAi.initialize(sttBackends: [_DecliningStt(claims: true)]),
      'tts': () =>
          FlutterEdgeAi.initialize(ttsBackends: [_DecliningTts(claims: true)]),
    };
    Future<Object> install(String role) => switch (role) {
      'inference' => FlutterEdgeAi.installModelFromCatalog(
        TestLlm('pinned'),
      ).install(),
      'embedder' =>
        FlutterEdgeAi.installEmbedder()
            .fromCatalog(
              TestEmbedder(
                model: artifact('tiny_emb.tflite'),
                tokenizer: artifact('tiny_tok.model'),
              ),
            )
            .install(),
      'stt' => FlutterEdgeAi.installStt().fromCatalog(TestStt()).install(),
      _ => FlutterEdgeAi.installTts().fromCatalog(TestTts()).install(),
    };

    for (final role in others.keys) {
      test('$role: refused before any byte, naming the catalog and saying '
          'its provider is not registered', () async {
        await ServiceRegistry.initialize(downloadService: downloads);
        await others[role]!();
        await clearActiveModels();

        await expectLater(
          install(role),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains("installs only with $catalogName's provider"),
                contains('is not registered'),
                contains('Nothing was downloaded'),
              ),
            ),
          ),
        );
        expect(downloads.urls, isEmpty);
        expect(await FlutterEdgeAi.listInstallations(), isEmpty);
      });
    }

    test('its catalog\'s provider decides by canHandle: one that declines '
        'refuses it, saying so', () async {
      await ServiceRegistry.initialize(downloadService: downloads);
      await FlutterEdgeAi.initialize(
        inferenceEngines: [_Declining(claims: false, catalog: catalogName)],
      );
      await clearActiveModels();

      await expectLater(
        install('inference'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('is registered but declines this model'),
          ),
        ),
      );
      expect(downloads.urls, isEmpty);
    });

    test('an embedder whose catalog\'s provider declines it, with no other '
        'that claims it, is refused as a catalog install', () async {
      await ServiceRegistry.initialize(downloadService: downloads);
      await FlutterEdgeAi.initialize(
        embeddingBackends: [
          _DecliningEmbedder(claims: false, catalog: catalogName),
        ],
      );
      await clearActiveModels();

      await expectLater(
        install('embedder'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains("installs only with $catalogName's provider"),
              contains('is registered but declines this model'),
            ),
          ),
        ),
      );
      expect(downloads.urls, isEmpty);
    });

    test('a built-in catalog variant is refused the same way', () async {
      await ServiceRegistry.initialize(downloadService: downloads);
      await others['inference']!();
      await clearActiveModels();

      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(
          TestLlm(
            'os',
            modelId: 'nano',
            fileType: ModelFileType.builtIn,
            noFile: true,
          ),
        ).install(activate: false),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains("installs only with $catalogName's provider"),
          ),
        ),
      );
      expect(await FlutterEdgeAi.listInstallations(), isEmpty);
    });
  });

  group('checkCatalogVariant', () {
    test('refuses a variant listing one name twice, case aside, whatever its '
        'kind', () {
      expect(
        () => checkCatalogVariant(
          TestStt(modelInstallFilename: 'TINY_STT_TOKENIZER.json'),
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('twice'),
          ),
        ),
      );
    });

    for (final (what, file) in [
      ('a branch', artifact('a.litertlm', revision: 'main')),
      ('a short sha256', artifact('b.litertlm', sha: 'aa')),
      ('no size', artifact('c.litertlm', size: 0)),
      (
        'a name with a colon',
        artifact('d.litertlm', installFilename: 'd:x.litertlm'),
      ),
    ]) {
      test('refuses $what before a download', () async {
        await initialize();
        await expectLater(
          FlutterEdgeAi.installModelFromCatalog(
            TestLlm('x', file: file),
          ).install(),
          throwsArgumentError,
        );
        expect(downloads.urls, isEmpty);
      });
    }
  });

  group('installTts().fromCatalog', () {
    // Q3 (2026-12-06): between install storage v2 installations of one
    // slot, the new one is installed first and made active, and the old one
    // goes after. The active voice it replaces does not refuse it.
    Future<String?> installationOf(ModelSpec spec) =>
        ServiceRegistry.instance.v2Storage!.installationOf(spec);
    List<String> activeVoiceFiles() => [
      for (final f
          in FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel!.files)
        f.prefsKey,
    ];

    for (final (what, old, next) in [
      (
        'another revision of the bundle',
        TestTts(),
        TestTts(revision: 'f' * 40),
      ),
      (
        'the same bundle grown by a file (same URLs)',
        TestTts(type: TtsModelType.inflect),
        TestTts(type: TtsModelType.inflect, extra: ['static.tflite']),
      ),
    ]) {
      test('$what over the active voice is a new installation, made active; '
          'the old one goes after it', () async {
        await initialize();
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await FlutterEdgeAi.installTts().fromCatalog(old).install();
        final before = manager.activeTtsModel!;
        final oldId = await installationOf(before);
        expect(oldId, isNotNull);

        await FlutterEdgeAi.installTts().fromCatalog(next).install();

        expect(activeVoiceFiles(), [
          for (final f in next.files) f.installFilename,
        ]);
        final newId = await installationOf(manager.activeTtsModel!);
        expect(newId, isNot(oldId));
        expect(
          await ServiceRegistry.instance.v2Storage!.filesOfInstallation(oldId!),
          isNull,
          reason: 'the replaced installation goes once the new one is active',
        );
      });
    }

    test('a replacement of the wrong size over the active voice fails its '
        'check, and the old voice stays active', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await FlutterEdgeAi.installTts().fromCatalog(TestTts()).install();
      final before = manager.activeTtsModel!;
      await expectLater(
        FlutterEdgeAi.installTts()
            .fromCatalog(TestTts(size: 123, revision: 'f' * 40))
            .install(),
        throwsA(isA<ModelValidationException>()),
      );
      expect(manager.activeTtsModel, before);
      expect(
        await ServiceRegistry.instance.v2Storage!.filesOfInstallation(
          (await installationOf(before))!,
        ),
        isNotNull,
      );
    });

    test('the install fetches each file from the URL the variant lists, '
        'whatever its base URL says', () async {
      await initialize();
      final variant = TestTts(baseUrl: 'https://example.com/elsewhere/');
      await FlutterEdgeAi.installTts().fromCatalog(variant).install();
      expect(downloads.urls, [for (final f in variant.files) f.url]);
    });

    test('the wrong size never becomes the active voice', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await expectLater(
        FlutterEdgeAi.installTts()
            .fromCatalog(TestTts(size: 123, type: TtsModelType.inflect))
            .install(),
        throwsA(isA<ModelValidationException>()),
      );
      final active = manager.activeTtsModel;
      expect(
        active is TtsModelSpec && active.ttsModelType == TtsModelType.inflect,
        isFalse,
      );
    });

    // Design B (2026-12-06): the registry owns a catalog bundle's file list;
    // TtsModelType.manifest describes only the other install sources.
    test('a variant installs exactly its own files, the type\'s manifest and '
        'more, and they are the active voice', () async {
      await initialize();
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      final variant = TestTts(
        type: TtsModelType.inflect,
        extra: ['extra_static.tflite'],
      );
      await FlutterEdgeAi.installTts().fromCatalog(variant).install();
      expect(
        downloads.urls,
        unorderedEquals([for (final f in variant.files) f.url]),
      );
      final active = manager.activeTtsModel! as TtsModelSpec;
      expect(active.ttsModelType, TtsModelType.inflect);
      expect(
        [for (final f in active.files) f.prefsKey],
        [for (final f in variant.files) f.installFilename],
      );
    });

    test('a variant listing no file, not every file of its type\'s manifest, '
        'a file twice, or a file under another name than its URL\'s, is '
        'refused with ArgumentError before any download', () async {
      await initialize();
      final renamed = TestTts();
      final first = renamed.files.first;
      renamed.files[0] = artifact(
        TtsModelType.matcha.manifest.first,
        size: first.sizeBytes,
        installFilename: 'renamed.tflite',
      );
      for (final (what, variant, message) in [
        ('a file twice', TestTts(repeatFirst: true), 'more than once'),
        (
          'two names that differ only by case',
          TestTts(extra: ['Config.json']),
          'more than once',
        ),
        ('a renamed file', renamed, "another name than its URL's file name"),
        (
          'a file of the type\'s manifest left out',
          TestTts(type: TtsModelType.inflect, dropLast: true),
          'does not list g2p_meta.json, which every inflect bundle holds',
        ),
        ('no file', TestTts()..files.clear(), 'lists no file'),
      ]) {
        await expectLater(
          FlutterEdgeAi.installTts().fromCatalog(variant).install(),
          throwsA(
            isA<ArgumentError>().having(
              (e) => '${e.message}',
              'message',
              contains(message),
            ),
          ),
          reason: what,
        );
      }
      expect(downloads.urls, isEmpty);
    });

    test('a catalog bundle installed as another type is refused before any '
        'download', () async {
      await initialize();
      await expectLater(
        FlutterEdgeAi.installTts()
            .fromCatalog(TestTts())
            .ofType(TtsModelType.qwen3)
            .install(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('is a matcha bundle; it cannot be installed as qwen3'),
          ),
        ),
      );
      expect(downloads.urls, isEmpty);
    });

    test('progress is weighted by bytes, not by finished files', () async {
      await initialize();
      final variant = TestTts();
      final progress = <int>[];
      await FlutterEdgeAi.installTts()
          .fromCatalog(variant)
          .withProgress(progress.add)
          .install();
      final n = variant.files.length;
      // Each download reports 50 and then 100: halfway through the first of
      // n equal files is 100 / (2 n) percent of the bytes, where counting
      // finished files would first say 100 / n.
      expect(progress.first, (100 / (2 * n)).round());
      expect(progress, contains((100 * 3 / (2 * n)).floor()));
      expect(progress.last, 100);
      expect(progress, orderedEquals([...progress]..sort()));
      expect(downloads.urls, hasLength(n));
    });

    test('an already installed bundle still ends at 100', () async {
      await initialize();
      await FlutterEdgeAi.installTts().fromCatalog(TestTts()).install();
      final progress = <int>[];
      await FlutterEdgeAi.installTts()
          .fromCatalog(TestTts())
          .withProgress(progress.add)
          .install();
      expect(progress.last, 100);
    });
  });
}

class _Resolver implements HuggingFaceResolver {
  int calls = 0;
  @override
  String get name => 'catalog-test';
  @override
  int get priority => 0;
  @override
  ModelManagementType get type => ModelManagementType.inference;
  @override
  bool canResolve(String repo, {ModelFileType? fileType}) => true;
  @override
  Future<ResolvedHfModel> resolve(
    String repo, {
    String? token,
    String? platform,
    PreferredBackend? preferredBackend,
  }) async {
    calls++;
    throw StateError('a catalog install asked a Hugging Face resolver');
  }
}

final class _Downloads implements DownloadService {
  final urls = <String>[];

  /// Runs after each file is written.
  void Function()? onDownloaded;

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    urls.add(url);
    await File(targetPath).writeAsBytes(_bytes);
    onDownloaded?.call();
  }

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    urls.add(url);
    yield 50;
    await File(targetPath).writeAsBytes(_bytes);
    onDownloaded?.call();
    yield 100;
  }
}

final class _Paths extends PathProviderPlatform {
  _Paths(this.documents, this.support);

  final String documents;
  final String support;

  @override
  Future<String?> getApplicationDocumentsPath() async => documents;

  @override
  Future<String?> getApplicationSupportPath() async => support;

  @override
  Future<String?> getTemporaryPath() async => Directory.systemTemp.path;
}

class _TtsWithoutCatalog implements TtsBackendProvider {
  @override
  String get name => 'tts without a catalog';

  @override
  int get priority => 0;

  @override
  bool canHandle(TtsModelSpec spec) => false;

  @override
  Future<SpeechSynthesizer> createModel(
    TtsModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError();
}

class _TtsWithCatalog extends _TtsWithoutCatalog implements ModelCatalogSource {
  _TtsWithCatalog(this.modelCatalog);

  @override
  final ModelCatalog modelCatalog;
}

/// Claims every embedder; [needsTokenizer] says whether it needs a tokenizer
/// file; with [catalog] it ships that catalog.
final class _Embedder extends EmbeddingBackendProvider
    implements ModelCatalogSource {
  _Embedder(this.name, {required this.needsTokenizer, this.catalog});

  @override
  final String name;
  final bool needsTokenizer;
  final String? catalog;

  @override
  ModelCatalog get modelCatalog => TestCatalog(catalog ?? 'none', const []);

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  bool needsTokenizerFile(EmbeddingModelSpec spec) => needsTokenizer;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError('builds nothing');
}

/// A provider of [catalog] for each role that claims every model when
/// [claims], none otherwise. It builds nothing.
final class _Declining implements InferenceEngineProvider, ModelCatalogSource {
  _Declining({required this.claims, this.catalog = 'other_catalog'});

  final bool claims;
  final String catalog;

  @override
  ModelCatalog get modelCatalog => TestCatalog(catalog, const []);

  @override
  String get name => 'OtherEngine';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => claims;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError();
}

final class _DecliningEmbedder extends EmbeddingBackendProvider
    implements ModelCatalogSource {
  _DecliningEmbedder({required this.claims, this.catalog = 'other_catalog'});

  final bool claims;
  final String catalog;

  @override
  ModelCatalog get modelCatalog => TestCatalog(catalog, const []);

  @override
  String get name => 'OtherEmbedder';

  @override
  bool canHandle(EmbeddingModelSpec spec) => claims;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError();
}

final class _DecliningStt implements SttBackendProvider, ModelCatalogSource {
  _DecliningStt({required this.claims});

  final bool claims;

  @override
  ModelCatalog get modelCatalog => TestCatalog('other_catalog', const []);

  @override
  String get name => 'OtherStt';

  @override
  int get priority => 0;

  @override
  bool canHandle(SttModelSpec spec) => claims;

  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError();
}

final class _DecliningTts implements TtsBackendProvider, ModelCatalogSource {
  _DecliningTts({required this.claims});

  final bool claims;

  @override
  ModelCatalog get modelCatalog => TestCatalog('other_catalog', const []);

  @override
  String get name => 'OtherTts';

  @override
  int get priority => 0;

  @override
  bool canHandle(TtsModelSpec spec) => claims;

  @override
  Future<SpeechSynthesizer> createModel(
    TtsModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError();
}

/// A decision model provider shipping [modelCatalog].
final class _DecisionWithCatalog extends DecisionModelProvider
    implements ModelCatalogSource {
  _DecisionWithCatalog(this.modelCatalog);

  @override
  final ModelCatalog modelCatalog;

  @override
  String get name => 'DecisionWithCatalog';

  @override
  bool canHandle(DecisionModelSpec spec) => true;

  @override
  DecisionModelDescription describe(DecisionModelSpec spec) =>
      throw UnimplementedError('never asked');

  @override
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnimplementedError('never asked');
}

/// A decision variant of the model [modelId], in the fixtures' catalog.
final class _DecisionIn extends DecisionVariant {
  _DecisionIn(this.modelId);

  @override
  final String modelId;

  @override
  String get id => '$modelId/decision';

  @override
  String get catalogName => 'test_catalog';

  @override
  ModelArtifact get model => artifact('d.task');

  @override
  Set<PreferredBackend> get backendsHere => const {PreferredBackend.cpu};
}

/// An image generator provider shipping [modelCatalog].
final class _ImageGenWithCatalog extends ImageGeneratorProvider
    implements ModelCatalogSource {
  _ImageGenWithCatalog(this.modelCatalog);

  @override
  final ModelCatalog modelCatalog;

  @override
  String get name => 'ImageGenWithCatalog';

  @override
  bool canHandle(ImageGenModelSpec spec) => true;

  @override
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnimplementedError('never asked');
}

/// An image generation variant of the model [modelId], in the fixtures'
/// catalog.
final class _ImageGenIn extends ImageGenVariant {
  _ImageGenIn(this.modelId);

  @override
  final String modelId;

  @override
  String get id => '$modelId/image';

  @override
  String get catalogName => 'test_catalog';

  @override
  List<ModelArtifact> get files => [artifact('i.gguf')];

  @override
  Set<PreferredBackend> get backendsHere => const {PreferredBackend.cpu};
}
