// installEmbedder().install() (R5 §5.2-5.3): every refusal happens before
// anything is downloaded, a .litertlm bundle installs as one file, and an
// embedder no registered backend can run is refused up front (D13) — on web
// that is what keeps a 165-485 MB EmbeddingGemma 2 download from starting.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show MobileModelManager;
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../catalog/catalog_fixtures.dart';

// FileSourceHandler's size floor: 1 MB for model files, 1 KB for .model.
final _modelBytes = Uint8List(1024 * 1024 + 16);
final _tokenizerBytes = Uint8List(2048);

base class _Backend extends EmbeddingBackendProvider {
  const _Backend(
    this.handles, {
    this.needs,
    this.label = 'Test backend',
    this.rank = 0,
  });

  final bool Function(EmbeddingModelSpec spec) handles;

  /// The answer to needsTokenizerFile; null keeps core's default.
  final bool? needs;
  final String label;
  final int rank;

  @override
  String get name => label;

  @override
  int get priority => rank;

  @override
  bool needsTokenizerFile(EmbeddingModelSpec spec) =>
      needs ?? super.needsTokenizerFile(spec);

  @override
  bool canHandle(EmbeddingModelSpec spec) => handles(spec);

  /// Refuses every build. Most tests stop at install; the loader tests rely
  /// on reaching it to show the load got past core's checks.
  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) => Future.error(UnsupportedError('install pre-check tests build nothing'));
}

/// A backend that claims the file but whose needsTokenizerFile throws.
final class _ThrowingAnswer extends _Backend {
  _ThrowingAnswer(super.handles) : super(label: 'Throwing');

  @override
  bool needsTokenizerFile(EmbeddingModelSpec spec) =>
      throw StateError('broken answer');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory documents;
  late Directory support;
  late Directory sources;
  late String bundlePath;
  late String tflitePath;
  late String tokenizerPath;

  setUp(() async {
    documents = await Directory.systemTemp.createTemp('emb_precheck_docs_');
    support = await Directory.systemTemp.createTemp('emb_precheck_sup_');
    sources = await Directory.systemTemp.createTemp('emb_precheck_src_');
    PathProviderPlatform.instance = _FixedPathProvider(
      documents.path,
      support.path,
    );
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    EmbeddingRegistry.instance.reset();
    await ServiceRegistry.initialize();

    bundlePath = path.join(sources.path, 'embedder.litertlm');
    await File(bundlePath).writeAsBytes(_modelBytes);
    tflitePath = path.join(sources.path, 'embedder.tflite');
    await File(tflitePath).writeAsBytes(_modelBytes);
    tokenizerPath = path.join(sources.path, 'sentencepiece.model');
    await File(tokenizerPath).writeAsBytes(_tokenizerBytes);
  });

  tearDown(() async {
    ServiceRegistry.reset();
    EmbeddingRegistry.instance.reset();
    for (final dir in [documents, support, sources]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  Future<bool> installed(String filename) =>
      ServiceRegistry.instance.modelRepository.isInstalled(filename);

  group('refused before anything is downloaded', () {
    test('no model source', () async {
      await expectLater(
        FlutterEdgeAi.installEmbedder()
            .tokenizerFromFile(tokenizerPath)
            .install(),
        throwsStateError,
      );
      expect(await installed('sentencepiece.model'), isFalse);
    });

    test('a .litertlm bundle with a tokenizer', () async {
      await expectLater(
        FlutterEdgeAi.installEmbedder()
            .modelFromFile(bundlePath)
            .tokenizerFromFile(tokenizerPath)
            .install(),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('carries its own tokenizer'),
          ),
        ),
      );
      expect(await installed('embedder.litertlm'), isFalse);
    });

    test('a model that needs a tokenizer, without one', () async {
      await expectLater(
        FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'Both model and tokenizer required. Use modelFromNetwork() and '
                'tokenizerFromNetwork().',
          ),
        ),
      );
      expect(await installed('embedder.tflite'), isFalse);
    });

    test('no registered backend can run it (the install pre-check)', () async {
      EmbeddingRegistry.instance.registerAll([
        _Backend((spec) => !spec.isSelfContained),
      ]);
      await expectLater(
        FlutterEdgeAi.installEmbedder().modelFromFile(bundlePath).install(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains('embedder.litertlm'), contains('Test backend')),
          ),
        ),
      );
      expect(await installed('embedder.litertlm'), isFalse);
      expect(FlutterEdgeAi.hasActiveEmbedder(), isFalse);
    });

    test('a reserved mediapipe- name no backend claims says the name is '
        'reserved (panel F9 on #977)', () async {
      EmbeddingRegistry.instance.registerAll([
        _Backend((spec) => !spec.files.first.filename.startsWith('mediapipe-')),
      ]);
      final reserved = File(
        path.join(
          path.dirname(bundlePath),
          'mediapipe-retrieval__eg2.litertlm',
        ),
      )..writeAsBytesSync(File(bundlePath).readAsBytesSync());
      await expectLater(
        FlutterEdgeAi.installEmbedder().modelFromFile(reserved.path).install(),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('reserved for the MediaPipe connector'),
          ),
        ),
      );
    });
  });

  test(
    'a .litertlm bundle installs alone and becomes the active embedder',
    () async {
      EmbeddingRegistry.instance.registerAll([_Backend((_) => true)]);
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromFile(bundlePath)
          .install();

      expect(installation.spec.isSelfContained, isTrue);
      expect(await installed('embedder.litertlm'), isTrue);
      expect(FlutterEdgeAi.activeEmbedderSpec, installation.spec);

      final prefs = await SharedPreferences.getInstance();
      final record = ActiveEmbeddingIdentityRecord.tryDecode(
        prefs.getString(PreferencesKeys.activeEmbeddingIdentityRecord),
      );
      expect(record?.schemaVersion, 2, reason: 'persisted as identity v2');
    },
  );

  test(
    'a fresh manager restores the self-contained embedder (identity v2)',
    () async {
      EmbeddingRegistry.instance.registerAll([_Backend((_) => true)]);
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromFile(bundlePath)
          .install();

      final fresh = MobileModelManager();
      await fresh.initialize();
      final restored = fresh.activeEmbeddingModel;
      expect(restored, isA<EmbeddingModelSpec>());
      final spec = restored! as EmbeddingModelSpec;
      expect(spec.isSelfContained, isTrue);
      expect(
        spec.files.single.filename,
        installation.spec.files.single.filename,
      );
      expect(spec.modelSource, isA<FileSource>());
    },
  );

  test('GGUF installs and restores without an external tokenizer', () async {
    final ggufPath = path.join(sources.path, 'embedding.GGUF');
    await File(ggufPath).writeAsBytes(_modelBytes);
    EmbeddingRegistry.instance.registerAll([_Backend((_) => true)]);
    final installed = await FlutterEdgeAi.installEmbedder()
        .modelFromFile(ggufPath)
        .install();
    expect(installed.spec.files, hasLength(1));
    final fresh = MobileModelManager();
    await fresh.initialize();
    final restored = fresh.activeEmbeddingModel! as EmbeddingModelSpec;
    expect(restored.isSelfContained, isTrue);
    expect(restored.files.single.filename, 'embedding.GGUF');
    expect(restored.tokenizerSource, isNull);
  });

  test('a v2 record whose bundle is gone restores nothing', () async {
    EmbeddingRegistry.instance.registerAll([_Backend((_) => true)]);
    await FlutterEdgeAi.installEmbedder().modelFromFile(bundlePath).install();
    await File(bundlePath).delete();

    final fresh = MobileModelManager();
    await fresh.initialize();
    expect(fresh.activeEmbeddingModel, isNull);
  });

  group('the backend that loads the model decides about its tokenizer', () {
    // LiteRT's shape: claims a spec with a tokenizer or a .litertlm.
    final liteRtLike = _Backend(
      (spec) =>
          spec.tokenizerSource != null ||
          spec.files.first.filename.endsWith('.litertlm'),
      label: 'LiteRT-like',
    );
    // A connector's shape: claims only its pinned file, with no tokenizer.
    bool pinned(EmbeddingModelSpec spec) =>
        spec.tokenizerSource == null &&
        spec.files.first.filename == 'embedder.tflite';

    test('a backend that reads the file without one: installed alone, as '
        'identity v3, and restored', () async {
      EmbeddingRegistry.instance.registerAll([
        liteRtLike,
        _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
      ]);
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromFile(tflitePath)
          .install();
      expect(installation.spec.isSelfContained, isTrue);
      expect(installation.spec.files.single.filename, 'embedder.tflite');
      expect(
        EmbeddingRegistry.instance.findFor(installation.spec)?.name,
        'Pinned',
        reason: 'the loader selects the backend that decided',
      );

      final prefs = await SharedPreferences.getInstance();
      final record = ActiveEmbeddingIdentityRecord.tryDecode(
        prefs.getString(PreferencesKeys.activeEmbeddingIdentityRecord),
      );
      expect(record?.schemaVersion, 3);

      final fresh = MobileModelManager();
      await fresh.initialize();
      final restored = fresh.activeEmbeddingModel! as EmbeddingModelSpec;
      expect(restored.isSelfContained, isTrue);
      expect(restored.files.single.filename, 'embedder.tflite');
      expect(restored.modelSource, isA<FileSource>());
      expect(
        EmbeddingRegistry.instance.findFor(restored)?.name,
        'Pinned',
        reason: 'after a restart the loader selects the same backend',
      );
    });

    test(
      'a backend whose answer throws is named, nothing downloaded',
      () async {
        EmbeddingRegistry.instance.registerAll([_ThrowingAnswer(pinned)]);
        await expectLater(
          FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('Throwing failed to say whether embedder.tflite'),
                contains('broken answer'),
              ),
            ),
          ),
        );
        expect(await installed('embedder.tflite'), isFalse);
      },
    );

    test('a forgotten tokenizer names the backend that needs it', () async {
      EmbeddingRegistry.instance.registerAll([liteRtLike]);
      await expectLater(
        FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains(
                'embedder.tflite is taken by LiteRT-like only with a '
                'tokenizer file',
              ),
              contains('tokenizerFromNetwork() or tokenizerFromFile()'),
              contains('none of the registered backends reads it without one'),
              contains('Nothing was downloaded'),
            ),
          ),
        ),
      );
      expect(await installed('embedder.tflite'), isFalse);
    });

    test(
      'a backend that claims it without one but needs one is named',
      () async {
        EmbeddingRegistry.instance.registerAll([
          _Backend(pinned, needs: true, label: 'Confused'),
        ]);
        await expectLater(
          FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('Confused'),
                contains(
                  'embedder.tflite needs a tokenizer file: Confused '
                  'loads it with one',
                ),
                contains('the two disagree'),
                endsWith('Nothing was downloaded.'),
              ),
            ),
          ),
        );
        expect(await installed('embedder.tflite'), isFalse);
      },
    );

    test('the default answer is core\'s rule', () async {
      // A backend that claims the file without a tokenizer but keeps the
      // default needsTokenizerFile: a .tflite is not a container.
      EmbeddingRegistry.instance.registerAll([_Backend(pinned)]);
      await expectLater(
        FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('Test backend'),
          ),
        ),
      );
    });

    test('no backend loads it at all', () async {
      EmbeddingRegistry.instance.registerAll([_Backend((_) => false)]);
      await expectLater(
        FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              startsWith(
                'No registered embedding backend loads embedder.tflite',
              ),
              contains('Registered: Test backend'),
              isNot(contains('tokenizer')),
            ),
          ),
        ),
      );
    });

    test(
      'the selection is the loader\'s: priority decides between two',
      () async {
        // Both claim the tokenizer-less spec; the higher priority answers.
        EmbeddingRegistry.instance.registerAll([
          _Backend(pinned, needs: true, label: 'Low', rank: 0),
          _Backend(pinned, needs: false, label: 'High', rank: 20),
        ]);
        final installation = await FlutterEdgeAi.installEmbedder()
            .modelFromFile(tflitePath)
            .install();
        expect(installation.spec.isSelfContained, isTrue);

        EmbeddingRegistry.instance.reset();
        EmbeddingRegistry.instance.registerAll([
          _Backend(pinned, needs: false, label: 'Low', rank: 0),
          _Backend(pinned, needs: true, label: 'High', rank: 20),
        ]);
        await expectLater(
          FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('High'),
            ),
          ),
        );
      },
    );

    test('a tokenizer for such a file is not refused by the backend: the '
        'spec is a pair, as today', () async {
      EmbeddingRegistry.instance.registerAll([
        liteRtLike,
        _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
      ]);
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromFile(tflitePath)
          .tokenizerFromFile(tokenizerPath)
          .install();
      expect(installation.spec.files, hasLength(2));
    });

    test('a catalog variant without a tokenizer is checked by its catalog\'s '
        'backend: with none registered, refused naming the catalog (panel F6 '
        'on #977)', () async {
      EmbeddingRegistry.instance.registerAll([liteRtLike]);
      final variant = TestEmbedder(
        model: artifact('mobilenet_v3_small.tflite'),
      );
      await expectLater(
        FlutterEdgeAi.installEmbedder().fromCatalog(variant).install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains(variant.catalogName),
          ),
        ),
      );
    });

    test('a canHandle that throws is named, at install and at load', () async {
      // Written for the old invariant: a non-container always has a
      // tokenizer source.
      final oldInvariant = _Backend(
        (spec) => spec.tokenizerSource!.toString().isNotEmpty,
        label: 'OldInvariant',
      );
      EmbeddingRegistry.instance.registerAll([oldInvariant]);
      await expectLater(
        FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('OldInvariant failed in canHandle for embedder.tflite'),
          ),
        ),
      );
      expect(await installed('embedder.tflite'), isFalse);

      EmbeddingRegistry.instance.reset();
      EmbeddingRegistry.instance.registerAll([
        _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
      ]);
      await FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install();
      EmbeddingRegistry.instance.reset();
      EmbeddingRegistry.instance.registerAll([oldInvariant]);
      await expectLater(
        FlutterEdgeAi.getActiveEmbedder(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('OldInvariant failed in canHandle'),
          ),
        ),
      );
    });

    test(
      'restore needs no backend: an empty registry before initialize',
      () async {
        EmbeddingRegistry.instance.registerAll([
          _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
        ]);
        await FlutterEdgeAi.installEmbedder()
            .modelFromFile(tflitePath)
            .install();
        EmbeddingRegistry.instance.reset();
        final fresh = MobileModelManager();
        await fresh.initialize();
        final restored = fresh.activeEmbeddingModel! as EmbeddingModelSpec;
        expect(restored.isSelfContained, isTrue);
        expect(restored.files.single.filename, 'embedder.tflite');
      },
    );

    test('a v3 record whose file is gone restores nothing, and does not '
        'throw', () async {
      EmbeddingRegistry.instance.registerAll([
        _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
      ]);
      await FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install();
      await File(tflitePath).delete();
      final fresh = MobileModelManager();
      await fresh.initialize();
      expect(fresh.activeEmbeddingModel, isNull);
    });

    test('the loader asks the backend it selects again', () async {
      EmbeddingRegistry.instance.registerAll([
        _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
      ]);
      await FlutterEdgeAi.installEmbedder().modelFromFile(tflitePath).install();

      // A later run registers a backend that takes the file at a higher
      // priority but needs a tokenizer for it.
      EmbeddingRegistry.instance.reset();
      EmbeddingRegistry.instance.registerAll([
        _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
        _Backend(pinned, needs: true, label: 'Later', rank: 30),
      ]);
      await expectLater(
        FlutterEdgeAi.getActiveEmbedder(),
        throwsA(
          isA<EmbeddingLoadException>()
              .having((e) => e.engine, 'engine', 'Later')
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('installed without a tokenizer file'),
                  contains(
                    'Later, the registered backend that would load it, '
                    'needs one',
                  ),
                ),
              ),
        ),
      );

      // A backend whose answer throws is named too, its error kept.
      EmbeddingRegistry.instance.reset();
      EmbeddingRegistry.instance.registerAll([_ThrowingAnswer(pinned)]);
      await expectLater(
        FlutterEdgeAi.getActiveEmbedder(),
        throwsA(
          isA<EmbeddingLoadException>()
              .having((e) => e.engine, 'engine', 'Throwing')
              .having((e) => e.cause, 'cause', isA<StateError>())
              .having(
                (e) => e.message,
                'message',
                contains('Throwing failed to say whether embedder.tflite'),
              ),
        ),
      );

      // The backend it was installed for gets past the check, to its own
      // describe(), which these fakes refuse.
      EmbeddingRegistry.instance.reset();
      EmbeddingRegistry.instance.registerAll([
        _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
      ]);
      Object? error;
      try {
        await FlutterEdgeAi.getActiveEmbedder();
      } catch (e) {
        error = e;
      }
      expect('$error', contains('install pre-check tests build nothing'));
    });

    test(
      'the loader says what is missing when no backend claims it later',
      () async {
        EmbeddingRegistry.instance.registerAll([
          _Backend(pinned, needs: false, label: 'Pinned', rank: 20),
        ]);
        await FlutterEdgeAi.installEmbedder()
            .modelFromFile(tflitePath)
            .install();

        EmbeddingRegistry.instance.reset();
        EmbeddingRegistry.instance.registerAll([liteRtLike]);
        await expectLater(
          FlutterEdgeAi.getActiveEmbedder(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('No registered embedding backend can run'),
                contains('installed without a tokenizer file'),
              ),
            ),
          ),
        );

        EmbeddingRegistry.instance.reset();
        await expectLater(
          FlutterEdgeAi.getActiveEmbedder(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                startsWith('No embedding backend registered.'),
                contains('installed without a tokenizer file'),
                isNot(contains('LiteRtEmbeddingBackend')),
              ),
            ),
          ),
        );
      },
    );
  });

  test('with no backend registered the install goes ahead', () async {
    final installation = await FlutterEdgeAi.installEmbedder()
        .modelFromFile(tflitePath)
        .tokenizerFromFile(tokenizerPath)
        .install();
    expect(installation.spec.files, hasLength(2));
    expect(await installed('embedder.tflite'), isTrue);
  });
}

final class _FixedPathProvider extends PathProviderPlatform {
  _FixedPathProvider(this._documents, this._support);

  final String _documents;
  final String _support;

  @override
  Future<String?> getApplicationDocumentsPath() async => _documents;

  @override
  Future<String?> getApplicationSupportPath() async => _support;

  @override
  Future<String?> getTemporaryPath() async => _support;
}
