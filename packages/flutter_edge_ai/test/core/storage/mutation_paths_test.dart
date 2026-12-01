// The mutation-path matrix of install storage v2's first PR (design 18.2:
// "manifest bookkeeping in every mutation path"). Each path runs through the
// public API with InstallStorageTestMode.strict on, so a path whose
// bookkeeping leaves anything for reconciliation to repair fails right
// there; each test then checks the manifests it expects.
//
// | path                                          | test                     |
// |-----------------------------------------------|--------------------------|
// | installModel().fromNetwork().install()        | inference install        |
// | ... withLoraFromNetwork                       | inference install + LoRA |
// | a second inference install (activation)       | switch                   |
// | uninstallModel(file) of the active model      | uninstallModel           |
// | uninstallModel(LoRA file): reference dropped  | uninstallModel LoRA      |
// | clearActiveInferenceIdentity                  | clear                    |
// | installStt().ofType().install()               | stt install              |
// | uninstallStt()                                | stt uninstall            |
// | a record of a later release (#910)            | foreign record           |
// | a record a handler writes outside a spec      | handler record           |
// | uninstallEmbedder keeping a file inference    | shared file,             |
// |   reads (#908 G3)                             |   self-contained         |
// | uninstallModel whose manifest write fails     | item 26                  |
//
// Run: flutter test test/core/storage/mutation_paths_test.dart

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/bookkept_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show MobileModelManager;
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/failing_install_state_store.dart';

final _bytes = Uint8List(1024 * 1024 + 1);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('fea_v2_paths_');
    final documents = Directory('${root.path}/documents')..createSync();
    final support = Directory('${root.path}/support')..createSync();
    PathProviderPlatform.instance = _Paths(documents.path, support.path);
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(downloadService: _Downloads());
    InstallStorageTestMode.strict = true;
    // The plugin's model manager outlives the registry: start each test with
    // no active model.
    await FlutterEdgeAiPlugin.instance.modelManager
        .clearActiveInferenceIdentity();
    await FlutterEdgeAiPlugin.instance.modelManager.clearActiveSttIdentity();
    // As initialize does for the registry an app starts with.
    await (FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager)
        .ensureInstallStorageStarted();
  });

  tearDown(() async {
    InstallStorageTestMode.strict = false;
    ServiceRegistry.reset();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<List<InstallationManifest>> manifests() async => [
    for (final stored
        in await ServiceRegistry.instance.installStorage.manifests.readAll())
      if (stored case OwnManifest(:final manifest)) manifest,
  ];

  Future<void> expectClean() async =>
      expect(await ServiceRegistry.instance.installStorage.check(), isEmpty);

  test(
    'inference install: one exact manifest, installed, adopted form',
    () async {
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
      ).fromNetwork('https://h/a.task').install();
      final all = await manifests();
      expect(all, hasLength(1));
      final m = all.single;
      expect(m.state, InstallationState.installed);
      expect(m.role, 'inference');
      expect(m.files.single.artifact, 'legacy:a.task');
      expect(m.files.single.record!['id'], 'a.task');
      expect(m.identity!['activeInferenceFilename'] ?? m.identity, isNotNull);
      await expectClean();
    },
  );

  test('inference install + LoRA, switch, uninstall of the LoRA file, '
      'uninstall of the active model', () async {
    await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
        .fromNetwork('https://h/a.task')
        .withLoraFromNetwork('https://h/lora.bin')
        .install();
    var a = (await manifests()).single;
    expect(a.files.map((f) => f.role), ['model', 'lora']);

    await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
    ).fromNetwork('https://h/b.task').install();
    expect(await manifests(), hasLength(2));
    await expectClean();

    await FlutterEdgeAi.uninstallModel('a__lora.bin');
    a = (await manifests()).singleWhere(
      (m) =>
          m.displayName != 'b.task' && m.files.any((f) => f.path == 'a.task'),
    );
    expect(a.files.map((f) => f.path), ['a.task']);
    expect(a.state, InstallationState.installed);
    await expectClean();

    await FlutterEdgeAi.uninstallModel('b.task');
    expect((await manifests()).map((m) => m.files.first.path), ['a.task']);
    await expectClean();

    await FlutterEdgeAi.clearActiveInferenceIdentity();
    expect(await manifests(), hasLength(1));
    await FlutterEdgeAi.uninstallModel('a.task');
    expect(await manifests(), isEmpty);
    await expectClean();
  });

  test('stt install and uninstall', () async {
    await FlutterEdgeAi.installStt()
        .ofType(SttModelType.whisper)
        .modelFromNetwork('https://h/w.tflite')
        .tokenizerFromNetwork('https://h/w.json')
        .install();
    final m = (await manifests()).single;
    expect(m.role, 'stt');
    expect(m.files.map((f) => f.role), ['model', 'tokenizer']);
    await expectClean();
    await FlutterEdgeAi.uninstallStt();
    expect(await manifests(), isEmpty);
    await expectClean();
  });

  test('a record a source handler writes outside any spec install is '
      'adopted at once', () async {
    await ServiceRegistry.instance.networkHandler.install(
      NetworkSource('https://h/loose.task'),
    );
    final m = (await manifests()).single;
    expect(m.state, InstallationState.legacy);
    expect(m.files.single.path, 'loose.task');
    await expectClean();
  });

  test('uninstallEmbedder keeps the file the active LLM reads, and the '
      "embedder's manifest goes", () async {
    await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
    ).fromNetwork('https://h/shared.tflite').install();
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    await manager.ensureModelReadyFromSpec(
      EmbeddingModelSpec(
        name: 'e',
        modelSource: NetworkSource('https://h/shared.tflite'),
        tokenizerSource: NetworkSource('https://h/tok.model'),
      ),
    );
    expect((await manifests()).map((m) => m.role).toList()..sort(), [
      'embedding',
      'inference',
    ]);
    await FlutterEdgeAi.uninstallEmbedder();
    final left = await manifests();
    expect(left.map((m) => m.role), ['inference']);
    expect(left.single.files.single.path, 'shared.tflite');
    await expectClean();
  });

  test(
    'uninstallEmbedder of a self-contained embedder sharing the LLM\'s '
    'file: the check at the end of deleteModel expects no manifest for it',
    () async {
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.litertlm,
      ).fromNetwork('https://h/shared.litertlm').install();
      await FlutterEdgeAiPlugin.instance.modelManager.ensureModelReadyFromSpec(
        EmbeddingModelSpec(
          name: 'e',
          modelSource: NetworkSource('https://h/shared.litertlm'),
        ),
      );
      await FlutterEdgeAi.uninstallEmbedder();
      final left = await manifests();
      expect(left.map((m) => m.role), ['inference']);
      await expectClean();
    },
  );

  test(
    'every manager operation runs the strict check: clearActive* too',
    () async {
      await (ServiceRegistry.instance.modelRepository
              as BookkeptModelRepository)
          .inner
          .saveModel(
            repo.ModelInfo(
              id: 'sneaky.task',
              source: NetworkSource('https://h/sneaky.task'),
              installedAt: DateTime(2026),
              sizeBytes: 1,
              type: repo.ModelType.inference,
              hasLoraWeights: false,
            ),
          );
      for (final clear in [
        FlutterEdgeAi.clearActiveInferenceIdentity,
        FlutterEdgeAi.clearActiveEmbeddingIdentity,
        FlutterEdgeAi.clearActiveSttIdentity,
        FlutterEdgeAi.clearActiveTtsIdentity,
      ]) {
        await expectLater(clear(), throwsStateError);
      }
    },
  );

  test('item 26: an uninstall whose manifest write fails throws '
      'ModelStorageException, keeps the record, and can be retried', () async {
    final failing = FailingInstallStateStore(
      SharedPreferencesInstallStateStore(),
    );
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(
      downloadService: _Downloads(),
      installStateStore: failing,
    );
    await (FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager)
        .ensureInstallStorageStarted();
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://h/a.task').install();
    await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
    ).fromNetwork('https://h/b.task').install();
    failing.failAtWrite = failing.writes + 1;
    await expectLater(
      FlutterEdgeAi.uninstallModel('a.task'),
      throwsA(
        isA<ModelStorageException>().having(
          (e) => e.toString(),
          'message',
          contains('a.task'),
        ),
      ),
    );
    final repository = ServiceRegistry.instance.modelRepository;
    expect(await repository.isInstalled('a.task'), isTrue);
    expect(
      (await manifests()).where((m) => m.files.any((f) => f.path == 'a.task')),
      isNotEmpty,
    );
    failing.failAtWrite = null;
    await FlutterEdgeAi.uninstallModel('a.task');
    expect(await repository.isInstalled('a.task'), isFalse);
    expect(
      (await manifests()).where((m) => m.files.any((f) => f.path == 'a.task')),
      isEmpty,
    );
    await expectClean();
  });

  for (final failAt in [1, 2]) {
    test('item 32: an uninstall stopped at its manifest write $failAt: '
        'ModelStorageException, the active model kept, and nothing left for '
        'reconciliation', () async {
      final failing = FailingInstallStateStore(
        SharedPreferencesInstallStateStore(),
      );
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(
        downloadService: _Downloads(),
        installStateStore: failing,
      );
      await (FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager)
          .ensureInstallStorageStarted();
      await FlutterEdgeAi.installStt()
          .ofType(SttModelType.whisper)
          .modelFromNetwork('https://h/w.tflite')
          .tokenizerFromNetwork('https://h/w.json')
          .install();
      failing.failAtWrite = failing.writes + failAt;
      await expectLater(
        FlutterEdgeAi.uninstallStt(),
        throwsA(isA<ModelStorageException>()),
      );
      failing.failAtWrite = null;
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeSttModel,
        isNotNull,
      );
      await expectClean();
      // And the retry completes.
      await FlutterEdgeAi.uninstallStt();
      expect(await manifests(), isEmpty);
      await expectClean();
    });
  }

  // Its two writes: the tokenizer's detach, then the exact manifest's
  // deletion.
  for (final failAt in [1, 2]) {
    test('item 32: uninstallEmbedder keeping the LLM\'s file, stopped at its '
        'manifest write $failAt: ModelStorageException, nothing left for '
        'reconciliation, and the retry completes', () async {
      final failing = FailingInstallStateStore(
        SharedPreferencesInstallStateStore(),
      );
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(
        downloadService: _Downloads(),
        installStateStore: failing,
      );
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await (manager as MobileModelManager).ensureInstallStorageStarted();
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
      ).fromNetwork('https://h/shared.tflite').install();
      await manager.ensureModelReadyFromSpec(
        EmbeddingModelSpec(
          name: 'e',
          modelSource: NetworkSource('https://h/shared.tflite'),
          tokenizerSource: NetworkSource('https://h/tok.model'),
        ),
      );
      final before = failing.writes;
      failing.failAtWrite = before + failAt;
      await expectLater(
        FlutterEdgeAi.uninstallEmbedder(),
        throwsA(isA<ModelStorageException>()),
      );
      failing.failAtWrite = null;
      await expectClean();
      await FlutterEdgeAi.uninstallEmbedder();
      final left = await manifests();
      expect(left.map((m) => m.role), ['inference']);
      expect(left.single.files.single.path, 'shared.tflite');
      await expectClean();
    });
  }

  test('item 32: a record deletion that fails after its manifest let it go: '
      'the failed uninstall adopts the record, nothing left for '
      'reconciliation', () async {
    final records = _FailingDeletes(SharedPreferencesModelRepository());
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(
      downloadService: _Downloads(),
      modelRepository: records,
      installStateStore: SharedPreferencesInstallStateStore(),
    );
    await (FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager)
        .ensureInstallStorageStarted();
    await FlutterEdgeAi.installStt()
        .ofType(SttModelType.whisper)
        .modelFromNetwork('https://h/w.tflite')
        .tokenizerFromNetwork('https://h/w.json')
        .install();
    final tokenizer = FlutterEdgeAiPlugin
        .instance
        .modelManager
        .activeSttModel!
        .files
        .last
        .filename;
    // The last file: its detach leaves the manifest no file, so it goes.
    records.failing.add(tokenizer);
    await expectLater(
      FlutterEdgeAi.uninstallStt(),
      throwsA(isA<ModelStorageException>()),
    );
    expect(await records.isInstalled(tokenizer), isTrue);
    expect(
      (await manifests()).where((m) => m.files.any((f) => f.path == tokenizer)),
      isNotEmpty,
    );
    await expectClean();
  });

  test('a record of a later release is no manifest of this one', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'model_future.bin',
      '{"id":"future.bin","type":"ModelType.imageGen","installedAt":"2027-01-01T00:00:00.000","sizeBytes":1,"hasLoraWeights":false,"source":{"type":"network","url":"https://h/f"}}',
    );
    await prefs.setString('model_index', '["future.bin"]');
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork('https://h/a.task').install();
    expect((await manifests()).single.files.single.path, 'a.task');
    expect(prefs.getString('model_future.bin'), contains('imageGen'));
    await expectClean();
  });
}

final class _Downloads implements DownloadService {
  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    await File(targetPath).writeAsBytes(_bytes);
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
    await download(url, targetPath);
    yield 100;
  }
}

final class _Paths extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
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

/// Records whose deletion fails for the ids in [failing], as a write the
/// platform refuses would.
final class _FailingDeletes implements repo.ModelRepository {
  _FailingDeletes(this.inner);
  final repo.ModelRepository inner;
  final Set<String> failing = {};

  @override
  Future<void> deleteModel(String id) async {
    if (failing.contains(id)) throw StateError('delete of $id refused');
    await inner.deleteModel(id);
  }

  @override
  Future<void> saveModel(repo.ModelInfo info) => inner.saveModel(info);
  @override
  Future<repo.ModelInfo?> loadModel(String id) => inner.loadModel(id);
  @override
  Future<List<repo.ModelInfo>> listInstalled() => inner.listInstalled();
  @override
  Future<bool> isInstalled(String id) => inner.isInstalled(id);
  @override
  Future<List<String>> listUnknownRecordFileNames() =>
      inner.listUnknownRecordFileNames();
  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() =>
      inner.listUnknownRecordOwnedFileNames();
  @override
  Future<bool> isUnknownRecord(String id) => inner.isUnknownRecord(id);
}
