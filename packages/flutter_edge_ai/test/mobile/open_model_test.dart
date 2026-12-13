// FlutterEdgeAi.openModel: caller-owned models next to the cached active one.
//
// End-to-end against the real facade and both native shells; only the engine
// is faked (the fixture pattern of concurrent_get_active_model_test.dart).
//
// Run: flutter test test/mobile/open_model_test.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/src/model_management/lease_of_spec.dart'
    show debugLeaseCloseLimit;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/inference_engine_provider.dart';
import 'package:flutter_edge_ai/src/registry/multi_model_engine.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';

import '../catalog/catalog_fixtures.dart';

import 'package:flutter_edge_ai/src/model_management/model_leases.dart';

final _fakeBundleBytes = Uint8List(1024 * 1024 + 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory fakeDocuments;
  late Directory fakeAppSupport;

  setUp(() async {
    fakeDocuments = await Directory.systemTemp.createTemp('fg_open_docs_');
    fakeAppSupport = await Directory.systemTemp.createTemp('fg_open_support_');
    PathProviderPlatform.instance = _FixedPathProviderPlatform(
      documentsPath: fakeDocuments.path,
      appSupportPath: fakeAppSupport.path,
    );
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    EngineRegistry.instance.reset();
  });

  tearDown(() async {
    ModelLeases.reset();
    // The shells are singletons whose cache outlives a test; closing the
    // cached model clears it (see concurrent_get_active_model_test.dart).
    await FlutterEdgeAiPlugin.instance.initializedModel?.close();
    ServiceRegistry.reset();
    EngineRegistry.instance.reset();
    for (final dir in [fakeDocuments, fakeAppSupport]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  for (final (label, shell) in <(String, FlutterEdgeAiPlugin Function())>[
    ('mobile', FlutterEdgeAiMobile.new),
    ('desktop', () => FlutterEdgeAiDesktop.instance),
  ]) {
    /// Installs `model.bin` as the active model with [engine] registered, and
    /// returns its spec.
    Future<InferenceModelSpec> useShell(InferenceEngineProvider engine) async {
      final previous = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = shell();
      addTearDown(() => FlutterEdgeAiPlugin.instance = previous);
      await ServiceRegistry.initialize(
        downloadService: _FixtureDownloadService(_fakeBundleBytes),
      );
      EngineRegistry.instance.registerAll([engine]);
      // As FlutterEdgeAi.initialize does at startup: the manager restores the
      // persisted active model first, not in the middle of a test.
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromNetwork('https://example.com/model.bin').install();
      return installation.spec;
    }

    test('$label: an opened model holds its files: their uninstall is '
        'refused until it closes', () async {
      final engine = _MultiEngine();
      final spec = await useShell(engine);
      final opened = await FlutterEdgeAi.openModel(spec, maxTokens: 1024);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model.bin'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('FlutterEdgeAi.openModel'),
          ),
        ),
      );
      expect((opened as _FakeInferenceModel).isClosed, isFalse);
      expect(File(engine.configs.single.modelPath).existsSync(), isTrue);

      await opened.close();
      await FlutterEdgeAi.uninstallModel('model.bin');
      expect(File(engine.configs.single.modelPath).existsSync(), isFalse);
    });

    test('$label: an opened model whose engine close fails releases its '
        'lease: the close throws, and the files can be uninstalled', () async {
      final engine = _MultiEngine()..failClose = true;
      final spec = await useShell(engine);
      final opened = await FlutterEdgeAi.openModel(spec, maxTokens: 1024);

      await expectLater(
        opened.close(),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'close failed'),
        ),
      );
      expect(opened.isClosed, isTrue);

      await FlutterEdgeAi.uninstallModel('model.bin');
      expect(File(engine.configs.single.modelPath).existsSync(), isFalse);
    });

    test('$label: an opened model\'s installation is not uninstalled by '
        'its id, nor replaced by another install of its name', () async {
      final engine = _MultiEngine();
      final spec = await useShell(engine);
      final opened = await FlutterEdgeAi.openModel(spec, maxTokens: 1024);
      final [listed] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.inference,
      );

      final activeBefore =
          FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel;
      expect(activeBefore, isNotNull);
      await expectLater(
        FlutterEdgeAi.uninstallModel(listed.installationId),
        throwsStateError,
      );
      // Refused before anything was cleared.
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
        activeBefore,
      );
      // Another install of its name would replace it: refused while held.
      await expectLater(
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromNetwork('https://example.com/other/model.bin')
            .install(),
        throwsStateError,
      );
      expect(File(engine.configs.single.modelPath).existsSync(), isTrue);

      await opened.close();
    });

    test('$label: an opened fromFile model\'s record is not written over '
        'by another install of its name', () async {
      final engine = _MultiEngine();
      await useShell(engine);
      File pick(String dir) => File('${fakeDocuments.path}/$dir/picked.bin')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_fakeBundleBytes);
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromFile(pick('a').path).install();
      final opened = await FlutterEdgeAi.openModel(
        installation.spec,
        maxTokens: 1024,
      );

      await expectLater(
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromFile(pick('b').path)
            .install(),
        throwsStateError,
      );

      await opened.close();
      await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
          .fromFile(pick('b').path)
          .install();
    });

    test('$label: the replace policy\'s cleanup keeps a file an opened model '
        'holds', () async {
      final engine = _MultiEngine();
      await useShell(engine);
      final picked = File('${fakeDocuments.path}/a/picked.bin')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_fakeBundleBytes);
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromFile(picked.path).install();
      final opened = await FlutterEdgeAi.openModel(
        installation.spec,
        maxTokens: 1024,
      );
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
      manager.debugCleanupTasksOfType = (_, _) async {};
      addTearDown(() => manager.debugCleanupTasksOfType = null);

      await manager.ensureModelReadyFromSpec(
        InferenceModelSpec(
          name: 'other',
          modelSource: ModelSource.network('https://example.com/other.bin'),
          modelType: ModelType.gemmaIt,
          replacePolicy: ModelReplacePolicy.replace,
        ),
      );

      expect(await FlutterEdgeAi.isModelInstalled('picked.bin'), isTrue);
      await opened.close();
    });

    test('$label: an opened model\'s installation is not written again '
        'under it', () async {
      final engine = _MultiEngine();
      final spec = await useShell(engine);
      // Only the lease holds it: no active model reads it.
      await FlutterEdgeAi.clearActiveInferenceIdentity();
      final opened = await FlutterEdgeAi.openModel(spec, maxTokens: 1024);

      // Another expected size: the install would fetch the file again.
      await expectLater(
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromNetwork(
              'https://example.com/model.bin',
              expectedSize: _fakeBundleBytes.length + 1,
            )
            .install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('FlutterEdgeAi.openModel'),
          ),
        ),
      );
      expect(
        File(engine.configs.single.modelPath).lengthSync(),
        _fakeBundleBytes.length,
      );
      await opened.close();
    });

    test('$label: a lease taken while a reinstall transfers is held at its '
        'publish', () async {
      final engine = _MultiEngine();
      final spec = await useShell(engine);
      await FlutterEdgeAi.clearActiveInferenceIdentity();
      InferenceModel? opened;
      _FixtureDownloadService.duringNext = () async {
        opened = await FlutterEdgeAi.openModel(spec, maxTokens: 1024);
      };

      await expectLater(
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromNetwork(
              'https://example.com/model.bin',
              expectedSize: _fakeBundleBytes.length + 1,
            )
            .install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('FlutterEdgeAi.openModel'),
          ),
        ),
      );
      expect(opened, isNotNull);
      await opened!.close();
    });

    test('$label: an openModel that fails to build holds nothing', () async {
      final engine = _MultiEngine()..failNext = true;
      final spec = await useShell(engine);
      await expectLater(
        FlutterEdgeAi.openModel(spec, maxTokens: 1024),
        throwsA(anything),
      );
      await FlutterEdgeAi.uninstallModel('model.bin');
    });

    test('$label: a model whose close cannot be watched is closed, its '
        'lease released, and the listener\'s error thrown', () async {
      final engine = _MultiEngine()..refuseListener = true;
      final spec = await useShell(engine);

      await expectLater(
        FlutterEdgeAi.openModel(spec, maxTokens: 1024),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'no listener taken',
          ),
        ),
      );
      expect(engine.built.single.isClosed, isTrue);
      await FlutterEdgeAi.uninstallModel('model.bin');
    });

    test('$label: a failing close of such a model does not replace the '
        'listener\'s error', () async {
      final engine = _MultiEngine()
        ..refuseListener = true
        ..failClose = true;
      final spec = await useShell(engine);

      await expectLater(
        FlutterEdgeAi.openModel(spec, maxTokens: 1024),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'no listener taken',
          ),
        ),
      );
      await FlutterEdgeAi.uninstallModel('model.bin');
    });

    test(
      '$label: a model already closed when it is returned holds nothing',
      () async {
        final engine = _MultiEngine()..closeBeforeReturn = true;
        final spec = await useShell(engine);

        await FlutterEdgeAi.openModel(spec, maxTokens: 1024);

        await FlutterEdgeAi.uninstallModel('model.bin');
      },
    );

    test('$label: a model still closing when it is returned holds its files '
        'until that close has ended', () async {
      final gate = Completer<void>();
      final engine = _MultiEngine()..closingAtReturn = gate;
      final spec = await useShell(engine);

      await FlutterEdgeAi.openModel(spec, maxTokens: 1024);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model.bin'),
        throwsA(isA<StateError>()),
      );
      gate.complete();
      await engine.built.single.close();
      await FlutterEdgeAi.uninstallModel('model.bin');
    });

    test('$label: a close that does not end in time: the listener\'s error is '
        'thrown, the files stay leased until the close ends', () async {
      debugLeaseCloseLimit = const Duration(milliseconds: 50);
      addTearDown(() => debugLeaseCloseLimit = null);
      final gate = Completer<void>();
      final engine = _MultiEngine()
        ..refuseListener = true
        ..closeGate = gate;
      final spec = await useShell(engine);

      await expectLater(
        FlutterEdgeAi.openModel(spec, maxTokens: 1024),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'no listener taken',
          ),
        ),
      );
      await expectLater(
        FlutterEdgeAi.uninstallModel('model.bin'),
        throwsA(isA<StateError>()),
      );
      gate.complete();
      await engine.built.single.close();
      await Future<void>.delayed(Duration.zero);
      await FlutterEdgeAi.uninstallModel('model.bin');
    });

    test('$label: openModel of a catalog install runs on its catalog\'s '
        'engine though another claims it first', () async {
      final other = _CatalogMultiEngine('other_catalog');
      final own = _CatalogMultiEngine('test_catalog');
      await useShell(other);
      EngineRegistry.instance.registerAll([own]);
      final installation = await FlutterEdgeAi.installModelFromCatalog(
        TestLlm(
          'opened',
          file: artifact('opened.litertlm', size: _fakeBundleBytes.length),
        ),
      ).install();

      final model = await FlutterEdgeAi.openModel(
        installation.spec,
        maxTokens: 1024,
      );

      expect((own.built.length, other.built.length), (1, 0));
      await model.close();
    });

    test('$label: two openModel calls build two models, both open', () async {
      final engine = _MultiEngine();
      final spec = await useShell(engine);

      final cpu = await FlutterEdgeAi.openModel(
        spec,
        preferredBackend: PreferredBackend.cpu,
      );
      final gpu = await FlutterEdgeAi.openModel(
        spec,
        preferredBackend: PreferredBackend.gpu,
      );

      expect(engine.built, hasLength(2));
      expect(identical(cpu, gpu), isFalse);
      expect(engine.configs.map((c) => c.preferredBackend), [
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      ]);
      expect(engine.built.every((m) => !m.isClosed), isTrue);
      // Never the cached model.
      expect(FlutterEdgeAiPlugin.instance.initializedModel, isNull);

      await cpu.close();
      expect((gpu as _FakeInferenceModel).isClosed, isFalse);
      await gpu.close();
    });

    test('$label: openModel applies the getActiveModel defaults', () async {
      final engine = _MultiEngine();
      final spec = await useShell(engine);

      final model = await FlutterEdgeAi.openModel(
        spec,
        defaults: const ModelRuntimeDefaults(maxTokens: 4096),
      );

      final config = engine.configs.single;
      expect(config.maxTokens, 4096);
      expect(config.multimodalOrder, MultimodalOrder.imagesAudioText);
      expect(config.modelPath, endsWith('model.bin'));
      await model.close();
    });

    test('$label: a getActiveModel rebuild leaves opened models open, and '
        'closing an opened model leaves the active one cached', () async {
      final engine = _MultiEngine();
      final spec = await useShell(engine);

      final active = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      final opened = await FlutterEdgeAi.openModel(spec, maxTokens: 1024);

      // One parameter changed: the active model is rebuilt.
      final rebuilt = await FlutterEdgeAi.getActiveModel(maxTokens: 2048);
      expect(identical(rebuilt, active), isFalse);
      expect((active as _FakeInferenceModel).isClosed, isTrue);
      expect((opened as _FakeInferenceModel).isClosed, isFalse);

      await opened.close();
      expect(FlutterEdgeAiPlugin.instance.initializedModel, same(rebuilt));
      expect(
        await FlutterEdgeAi.getActiveModel(maxTokens: 2048),
        same(rebuilt),
      );
    });

    test('$label: an engine without MultiModelEngine is refused before it '
        'builds anything', () async {
      final engine = _SingleEngine();
      final spec = await useShell(engine);

      await expectLater(
        FlutterEdgeAi.openModel(spec),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('Single'),
          ),
        ),
      );
      expect(engine.createModelCallCount, 0);

      // The active lane still works for it.
      final active = await FlutterEdgeAi.getActiveModel();
      expect(engine.createModelCallCount, 1);
      await active.close();
    });

    test('$label: install(activate: false) leaves the active model, and '
        'openModel runs the file it installed', () async {
      final engine = _MultiEngine();
      final activeSpec = await useShell(engine);

      final other = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromNetwork('https://example.com/other.bin').install(activate: false);

      expect(other.spec.name, isNot(activeSpec.name));
      expect(FlutterEdgeAi.activeModelSpec?.name, activeSpec.name);

      final model = await FlutterEdgeAi.openModel(other.spec);
      expect(engine.configs.single.modelPath, endsWith('other.bin'));
      await model.close();

      final active = await FlutterEdgeAi.getActiveModel();
      expect(engine.configs.last.modelPath, endsWith('model.bin'));
      await active.close();
    });

    test('$label: a spec that is not installed is refused', () async {
      final engine = _MultiEngine();
      await useShell(engine);
      final missing = InferenceModelSpec(
        name: 'missing',
        modelSource: ModelSource.network('https://example.com/missing.bin'),
        modelType: ModelType.gemmaIt,
      );

      await expectLater(
        FlutterEdgeAi.openModel(missing),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'message',
            contains('missing is not installed'),
          ),
        ),
      );
      expect(engine.built, isEmpty);
    });

    test(
      '$label: openModel does not wait for the active model to close',
      () async {
        final engine = _MultiEngine();
        final spec = await useShell(engine);

        final active = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        final gate = (active as _FakeInferenceModel).closeGate =
            Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        // The rebuild closes the active model and waits for that close.
        final rebuilding = FlutterEdgeAi.getActiveModel(maxTokens: 2048);
        await pumpEventQueue();
        expect(engine.built, hasLength(1));

        // A wait on the close would never end: the gate opens only below.
        final opened = await FlutterEdgeAi.openModel(spec)
            .timeout(const Duration(seconds: 5));
        expect(engine.built, hasLength(2));
        expect(gate.isCompleted, isFalse);

        gate.complete();
        final rebuilt = await rebuilding;
        expect(engine.built, hasLength(3));
        await opened.close();
        await rebuilt.close();
      },
    );

    test('$label: install(activate: false) refuses to replace a file the '
        'active model reads', () async {
      final engine = _MultiEngine();
      final active = await useShell(engine);

      // Same file name, another source: installing it would repoint the
      // active model's record.
      await expectLater(
        FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
            .fromNetwork('https://mirror.example.com/model.bin')
            .install(activate: false),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('the active model model reads'),
          ),
        ),
      );
      expect(FlutterEdgeAi.activeModelSpec?.name, active.name);
      // The same source again is not a replacement.
      final same = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromNetwork('https://example.com/model.bin').install(activate: false);
      final model = await FlutterEdgeAi.openModel(same.spec);
      await model.close();
    });

    test(
      '$label: a spec built by hand under an installed name is refused',
      () async {
        final engine = _MultiEngine();
        await useShell(engine);
        final elsewhere = File('${fakeDocuments.path}/model.bin')
          ..writeAsBytesSync(_fakeBundleBytes);
        final handMade = InferenceModelSpec(
          name: 'model',
          modelSource: ModelSource.file(elsewhere.path),
          modelType: ModelType.gemmaIt,
        );

        await expectLater(
          FlutterEdgeAi.openModel(handMade),
          throwsA(
            isA<Exception>().having(
              (e) => '$e',
              'message',
              contains('not installed from the source its spec names'),
            ),
          ),
        );
        expect(engine.built, isEmpty);
      },
    );

    test('$label: the deprecated createModel is the active lane', () async {
      final engine = _MultiEngine();
      await useShell(engine);

      final viaFacade = await FlutterEdgeAi.getActiveModel();
      // ignore: deprecated_member_use_from_same_package
      final viaPlugin = await FlutterEdgeAiPlugin.instance.createModel(
        modelType: ModelType.general,
      );
      expect(viaPlugin, same(viaFacade));
      expect(engine.built, hasLength(1));
    });
  }
}

/// [_MultiEngine] of the catalog [catalog].
class _CatalogMultiEngine extends _MultiEngine implements ModelCatalogSource {
  _CatalogMultiEngine(this.catalog);

  final String catalog;

  @override
  String get name => 'Engine of $catalog';

  @override
  ModelCatalog get modelCatalog => TestCatalog(catalog, const []);
}

class _MultiEngine implements InferenceEngineProvider, MultiModelEngine {
  final configs = <RuntimeConfig>[];
  final built = <_FakeInferenceModel>[];

  /// The next build throws.
  var failNext = false;

  /// The models built refuse a close listener.
  var refuseListener = false;

  /// The models built fail their close (core runs their listeners anyway).
  var failClose = false;

  /// The models built are closed before they are returned.
  var closeBeforeReturn = false;

  /// The models built have begun a close, held by this gate, when they are
  /// returned.
  Completer<void>? closingAtReturn;

  /// The models built hold their close on this gate.
  Completer<void>? closeGate;

  @override
  String get name => 'Multi';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => true;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    configs.add(config);
    if (failNext) {
      failNext = false;
      throw StateError('build failed');
    }
    final model = _FakeInferenceModel(config)
      ..refuseListener = refuseListener
      ..failClose = failClose
      ..closeGate = closingAtReturn ?? closeGate;
    built.add(model);
    if (closeBeforeReturn) await model.close();
    if (closingAtReturn != null) unawaited(model.close());
    return model;
  }
}

class _SingleEngine implements InferenceEngineProvider {
  int createModelCallCount = 0;

  @override
  String get name => 'Single';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => true;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    createModelCallCount++;
    return _FakeInferenceModel(config);
  }
}

final class _FakeInferenceModel extends InferenceModel {
  _FakeInferenceModel(this.config);
  final RuntimeConfig config;

  bool closeStarted = false;

  /// When set, the teardown waits for it, so a test can hold the model in
  /// the closing state.
  Completer<void>? closeGate;

  Future<void>? _closing;

  var refuseListener = false;
  var failClose = false;

  // A third-party model can still override it, ignoring the analyzer: the
  // lease path must hold for one that refuses its listener.
  @override
  // ignore: invalid_override_of_non_virtual_member
  void addCloseListener(void Function() listener) {
    if (refuseListener) throw StateError('no listener taken');
    super.addCloseListener(listener);
  }

  @override
  Future<void> closeModel() => _closing ??= _close();

  // Fires the listeners after an asynchronous gap, as every real model does.
  Future<void> _close() async {
    closeStarted = true;
    await Future<void>.delayed(Duration.zero);
    await closeGate?.future;
    if (failClose) throw StateError('close failed');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FixedPathProviderPlatform extends PathProviderPlatform {
  _FixedPathProviderPlatform({
    required this.documentsPath,
    required this.appSupportPath,
  });
  final String documentsPath;
  final String appSupportPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;

  @override
  Future<String?> getApplicationSupportPath() async => appSupportPath;

  @override
  Future<String?> getTemporaryPath() async => Directory.systemTemp.path;
}

class _FixtureDownloadService implements DownloadService {
  _FixtureDownloadService(this.bytes);
  final Uint8List bytes;

  /// Runs during the next transfer, before its bytes are written.
  static Future<void> Function()? duringNext;

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    await File(targetPath).writeAsBytes(bytes);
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
    final during = duringNext;
    duringNext = null;
    await during?.call();
    await File(targetPath).writeAsBytes(bytes);
    yield 100;
  }
}
