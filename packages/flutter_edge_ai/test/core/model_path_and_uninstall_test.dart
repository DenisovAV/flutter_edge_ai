// Where FlutterEdgeAi.getModelPath says a file is, and what uninstallModel
// does to the active inference model.
//
// getModelPath answers from the file's own repository record, the way the
// engines read the file in this run: a file the app installed with
// `fromFile` where it is now — on iOS in the app's current data container,
// which an update or a restore from a backup can move —, a resource of the
// iOS bundle in place, otherwise core's copy. A name with no record (an
// install older than per-file records) resolves as it always did: what the
// app registered, else core's directory. Web is not covered: it returns the
// name unchanged, and these tests run on the VM.
//
// uninstallModel clears the active inference identity, in memory and
// persisted, when the file it removes is one of the active model's — after
// the file is gone and before its record is, so a step that fails leaves an
// uninstall that can be retried. A file the active embedder reads is refused
// before the inference model is closed, and again after the close, for an
// embedder made active while it ran.
//
// Run: flutter test test/core/model_path_and_uninstall_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/registry/stt_registry.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/model_activation.dart'
    show activateInstalledModel;
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/utils/local_file_io.dart'
    show debugAppContainerCanMove, debugBundledResourcesAreCopies;
import 'package:flutter_edge_ai/src/api/installations.dart'
    show currentInstallationId, installationIdOfInstalled;
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show FlutterEdgeAiMobile, MobileModelManager, ModelFileSystemManager;

import '../support/installed_records.dart';
import '../support/v2_invariants.dart';

/// Over the 1 MB floor install validation applies to model files.
final _modelBytes = Uint8List(1024 * 1024 + 1);

/// Two iOS app data containers: the one a file was recorded in, and the one
/// the app runs in now.
const _earlierContainer = 'AAAAAAAA-1111-2222-3333-444444444444';
const _currentContainer = 'BBBBBBBB-5555-6666-7777-888888888888';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory user;
  late _Downloads downloads;

  Future<void> useServices({FileSystemService? fileSystem}) async {
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(
      downloadService: downloads,
      fileSystemService: fileSystem,
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('fe_model_path_');
    // Documents inside an app data container shaped as iOS names it, so a
    // test can move the container; to the desktop host it is a directory.
    final documents = Directory(
      '${root.path}/Containers/Data/Application/$_currentContainer/Documents',
    )..createSync(recursive: true);
    final support = Directory('${root.path}/support')..createSync();
    user = Directory('${root.path}/user')..createSync();
    PathProviderPlatform.instance = _FixedPathProviderPlatform(
      documentsPath: documents.path,
      appSupportPath: support.path,
    );
    downloads = _Downloads();
    await useServices();
    // The plugin's model manager lives as long as the process: no test
    // starts with the previous test's active model.
    await FlutterEdgeAiPlugin.instance.modelManager
        .clearActiveInferenceIdentity();
  });

  tearDown(() async {
    debugAppContainerCanMove = null;
    debugBundledResourcesAreCopies = null;
    ServiceRegistry.reset();
    if (await root.exists()) await root.delete(recursive: true);
  });

  repo.ModelRepository records() => ServiceRegistry.instance.modelRepository;

  /// New services whose installs take the 2.8 path, for a test of what that
  /// path still does: copies in core's 2.8 directory, which fromFile,
  /// bundled and adopted installs share and later releases' records name.
  Future<void> useServicesOn28() async {
    ServiceRegistry.debugInstallStorageV2 = false;
    addTearDown(() => ServiceRegistry.debugInstallStorageV2 = true);
    await useServices();
  }

  File userFile(String relative) => File('${user.path}/$relative')
    ..createSync(recursive: true)
    ..writeAsBytesSync(_modelBytes);

  /// Where core reads [name]'s file: its record's location (under the
  /// install storage v2 root for a download), else core's 2.8 directory.
  Future<String> coreReadPath(String name) =>
      ModelFileSystemManager.getModelFilePath(name);

  Future<void> saveRecord(String id, ModelSource source) => records().saveModel(
    repo.ModelInfo(
      id: id,
      source: source,
      installedAt: DateTime(2026),
      sizeBytes: _modelBytes.length,
      type: repo.ModelType.inference,
      hasLoraWeights: false,
    ),
  );

  /// What a `fromFile` install registers for [name].
  Future<void> registerAppFile(String name, String filePath) async {
    final registry = ServiceRegistry.instance.protectedFilesRegistry;
    await registry.protect(name);
    await registry.registerExternalPath(name, filePath);
  }

  Future<InferenceInstallation> fromFile(String filePath, {String? lora}) {
    var builder = FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.task,
    ).fromFile(filePath);
    if (lora != null) builder = builder.withLoraFromFile(lora);
    return builder.install();
  }

  /// Core's copy of [name], downloaded; the model is active.
  Future<File> downloaded(String name) async {
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.task,
    ).fromNetwork('https://a.example/m/$name').install();
    return File(await coreReadPath(name));
  }

  Future<Map<String, String>?> persistedIdentity() async =>
      ActiveIdentityStore.read(
        await SharedPreferences.getInstance(),
        ActiveIdentityKind.inference,
      );

  group('getModelPath', () {
    test('a fromFile model recorded in an earlier iOS container is where it '
        'is in the current one', () async {
      debugAppContainerCanMove = true;
      final containers = '${root.path}/Containers/Data/Application';
      final recorded = '$containers/$_earlierContainer/Documents/picked.task';
      final now = File('$containers/$_currentContainer/Documents/picked.task')
        ..writeAsBytesSync(_modelBytes);
      // What the install left before the container moved: the record and the
      // registration both name the earlier container.
      await saveRecord('picked.task', FileSource(recorded));
      await registerAppFile('picked.task', recorded);

      expect(await FlutterEdgeAi.getModelPath('picked.task'), now.path);
    });

    test('a custom model\'s fromFile record from an earlier iOS container is '
        'where its file is now', () async {
      debugAppContainerCanMove = true;
      final containers = '${root.path}/Containers/Data/Application';
      final recorded = '$containers/$_earlierContainer/Documents/labels.txt';
      final now = File('$containers/$_currentContainer/Documents/labels.txt')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_modelBytes);
      await records().saveModel(
        repo.ModelInfo(
          id: 'custom.det/labels.txt',
          source: FileSource(recorded),
          installedAt: DateTime(2026),
          sizeBytes: _modelBytes.length,
          type: repo.ModelType.custom,
          hasLoraWeights: false,
        ),
      );
      await registerAppFile('custom.det/labels.txt', recorded);

      final installation = await FlutterEdgeAi.customInstallation('det');

      expect(installation.paths, {'labels.txt': now.path});
    });

    test('install(activate: false) of the active fromFile model after its '
        'container moved is the same file, not a replacement', () async {
      debugAppContainerCanMove = true;
      final containers = '${root.path}/Containers/Data/Application';
      final recorded = '$containers/$_earlierContainer/Documents/picked.task';
      final now = File('$containers/$_currentContainer/Documents/picked.task')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_modelBytes);
      await saveRecord('picked.task', FileSource(recorded));
      await registerAppFile('picked.task', recorded);
      await activateInstalledModel(
        FlutterEdgeAiPlugin.instance.modelManager,
        InferenceModelSpec(
          name: 'picked',
          modelSource: FileSource(recorded),
          modelType: ModelType.gemmaIt,
        ),
      );
      addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);

      final result = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromFile(now.path).install(activate: false);

      expect(await FlutterEdgeAi.getModelPath('picked.task'), now.path);
      // The record keeps the path it was installed from: so does its id,
      // and the result names it.
      final [listed] = await FlutterEdgeAi.listInstallations();
      expect(result.installationId, listed.installationId);
    });

    test('the installation id a load gets after the container moved is the '
        'listing\'s, not one computed from the restored path', () async {
      debugAppContainerCanMove = true;
      final containers = '${root.path}/Containers/Data/Application';
      final recorded = '$containers/$_earlierContainer/Documents/picked.task';
      final now = File('$containers/$_currentContainer/Documents/picked.task')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_modelBytes);
      await saveRecord('picked.task', FileSource(recorded));
      await registerAppFile('picked.task', recorded);
      // What a restart restores: the file where it is now.
      final restored = InferenceModelSpec(
        name: 'picked',
        modelSource: FileSource(now.path),
        modelType: ModelType.gemmaIt,
      );

      final [listed] = await FlutterEdgeAi.listInstallations();
      expect(await currentInstallationId(restored), listed.installationId);
      expect(
        installationIdOfInstalled(restored),
        isNot(listed.installationId),
        reason: 'computed from the restored path, it would differ',
      );
    });

    test('an install over a file a foreign record recorded in an earlier '
        'container is refused', () async {
      // #910: the foreign path names the earlier container; rebased,
      // it is this file in storage.
      debugAppContainerCanMove = true;
      final containers = '${root.path}/Containers/Data/Application';
      final current = '$containers/$_currentContainer';
      PathProviderPlatform.instance = _FixedPathProviderPlatform(
        documentsPath: '$current/Documents',
        appSupportPath: '$current/Library/Application Support',
      );
      await useServices();
      final storage = await ServiceRegistry.instance.fileSystemService
          .getModelStorageDirectory();
      expect(path.isWithin(current, storage), isTrue, reason: 'the premise');
      final recorded = path.join(
        storage.replaceFirst(_currentContainer, _earlierContainer),
        'target.task',
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'model_reader.bin',
        jsonEncode({
          'id': 'reader.bin',
          'source': {'type': 'file', 'path': recorded},
          'installedAt': '2026-12-01T10:00:00.000',
          'sizeBytes': 1,
          'type': 'ModelType.hologram',
          'hasLoraWeights': false,
        }),
      );
      await prefs.setString('model_index', jsonEncode(['reader.bin']));

      // Install storage v2 writes under its own root: the file the foreign
      // record names is not touched, and the install goes ahead.
      final foreign = File(path.join(storage, 'target.task'))
        ..createSync(recursive: true)
        ..writeAsStringSync('later release');
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromNetwork('https://a.example/m/target.task').install();
      expect(foreign.readAsStringSync(), 'later release');
      expect(await coreReadPath('target.task'), isNot(foreign.path));

      // The 2.8 path writes its copy there: refused.
      await useServicesOn28();
      await expectLater(
        FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.task,
        ).fromNetwork('https://a.example/m/target.task').install(),
        throwsA(isA<ModelStorageException>()),
      );
    });

    test('a fromFile model is the app\'s file, where it lies', () async {
      final picked = userFile('picked/model.task');
      await fromFile(picked.path);

      expect(await FlutterEdgeAi.getModelPath('model.task'), picked.path);
    });

    test('a download is core\'s copy, although an older release left the '
        'name registered as the app\'s file', () async {
      final copy = await downloaded('model.task');
      // Releases up to 2.2.0 kept a fromFile registration after the name was
      // uninstalled or downloaded over.
      await registerAppFile('model.task', '${user.path}/model.task');

      expect(await FlutterEdgeAi.getModelPath('model.task'), copy.path);
      expect(copy.existsSync(), isTrue);
    });

    test('a resource of the iOS bundle is read in place', () async {
      // The host reads bundled resources in place, as iOS does.
      final bundle = Directory('${root.path}/Runner.app')..createSync();
      await useServices(fileSystem: _BundleFiles(bundle));
      final resource = File('${bundle.path}/gemma.task')
        ..writeAsBytesSync(_modelBytes);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').install();

      expect(await FlutterEdgeAi.getModelPath('gemma.task'), resource.path);
    });

    test('a bundle resource recorded under a namespaced name is found by its '
        'resource name', () async {
      final bundle = Directory('${root.path}/Runner.app')..createSync();
      await useServices(fileSystem: _BundleFiles(bundle));
      final resource = File('${bundle.path}/tokenizer.model')
        ..writeAsBytesSync(_modelBytes);
      await saveRecord(
        'gemma__tokenizer.model',
        BundledSource('tokenizer.model'),
      );

      expect(
        await FlutterEdgeAi.getModelPath('gemma__tokenizer.model'),
        resource.path,
      );
    });

    test('a resource the iOS bundle no longer holds throws, as loading it '
        'does', () async {
      final bundle = Directory('${root.path}/Runner.app')..createSync();
      await useServices(fileSystem: _BundleFiles(bundle));
      await saveRecord('gone.task', BundledSource('gone.task'));

      await expectLater(
        FlutterEdgeAi.getModelPath('gone.task'),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'message',
            contains('gone.task'),
          ),
        ),
      );
    });

    test('a name with no record is the file the app registered', () async {
      // An install from before every file had a record.
      await registerAppFile('legacy.task', '${user.path}/legacy.task');

      expect(
        await FlutterEdgeAi.getModelPath('legacy.task'),
        '${user.path}/legacy.task',
      );
    });

    test('a name with no record and no registration is in core\'s '
        'directory', () async {
      expect(
        await FlutterEdgeAi.getModelPath('nothing.task'),
        await coreReadPath('nothing.task'),
      );
    });
  });

  // What a start finds: the active model is rebuilt from its files' records,
  // and must name the files the engine opens when the model is activated —
  // the same places getModelPath reports.
  group('a start restores the active model', () {
    Future<MobileModelManager> restart() async {
      final restarted = MobileModelManager();
      await restarted.ensureInitialized();
      return restarted;
    }

    test('from the file its identity picked in an earlier iOS container, '
        'where it is in the current one, whatever the record of the name '
        'says now', () async {
      debugAppContainerCanMove = true;
      final containers = '${root.path}/Containers/Data/Application';
      final picked = '$containers/$_earlierContainer/Documents/m/picked.task';
      final now = File('$containers/$_currentContainer/Documents/m/picked.task')
        ..createSync(recursive: true)
        ..writeAsBytesSync(_modelBytes);
      // Another role's pick of the name: the record names it.
      final other = userFile('other/picked.task');
      await saveRecord('picked.task', FileSource(other.path));
      await registerAppFile('picked.task', other.path);
      await ActiveIdentityStore.write(
        await SharedPreferences.getInstance(),
        ActiveIdentityKind.inference,
        {
          PreferencesKeys.activeInferenceModelType: ModelType.gemmaIt.name,
          PreferencesKeys.activeInferenceFileType: ModelFileType.task.name,
          PreferencesKeys.activeInferenceFilename: 'picked.task',
          PreferencesKeys.activeInferenceSource: FileSource(picked).encode(),
        },
      );

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(now.path),
      );
    });

    Future<void> writeIdentity({
      required String filename,
      required ModelSource source,
      ModelSource? lora,
      String? loraFilename,
    }) async => ActiveIdentityStore.write(
      await SharedPreferences.getInstance(),
      ActiveIdentityKind.inference,
      {
        PreferencesKeys.activeInferenceModelType: ModelType.gemmaIt.name,
        PreferencesKeys.activeInferenceFileType: ModelFileType.task.name,
        PreferencesKeys.activeInferenceFilename: filename,
        PreferencesKeys.activeInferenceSource: source.encode(),
        if (loraFilename != null)
          PreferencesKeys.activeInferenceLoraFilename: loraFilename,
        if (lora != null)
          PreferencesKeys.activeInferenceLoraSource: lora.encode(),
      },
    );

    test('from the iOS bundle installed now, when the identity holds the '
        'path an earlier bundle served', () async {
      // An app that passed getModelPath back to fromFile over a bundled
      // record; an update then installs the app in a new bundle directory.
      final earlier = Directory('${root.path}/Bundle/AAAA/Runner.app')
        ..createSync(recursive: true);
      await useServices(fileSystem: _BundleFiles(earlier));
      final old = File('${earlier.path}/gemma.task')
        ..writeAsBytesSync(_modelBytes);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').install();
      await writeIdentity(filename: 'gemma.task', source: FileSource(old.path));
      final now = Directory('${root.path}/Bundle/BBBB/Runner.app')
        ..createSync(recursive: true);
      earlier.renameSync('${root.path}/Bundle/gone');
      final resource = File('${now.path}/gemma.task')
        ..writeAsBytesSync(_modelBytes);
      await useServices(fileSystem: _BundleFiles(now));

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(resource.path),
      );
    });

    test('with a bundled LoRA whose copy the identity holds, copied anew from '
        'the APK installed now on Android', () async {
      debugBundledResourcesAreCopies = true;
      final apk = Directory('${root.path}/apk')..createSync();
      File('${apk.path}/gemma.task').writeAsBytesSync(_modelBytes);
      File('${apk.path}/adapter.bin').writeAsBytesSync(_modelBytes);
      await useServices(fileSystem: _ApkAssets(apk));
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').withLoraFromBundled('adapter.bin').install();
      final loraName = installation.spec.files
          .singleWhere(
            (file) => file.prefsKey == PreferencesKeys.installedLoraFileName,
          )
          .filename;
      final fs = ServiceRegistry.instance.fileSystemService;
      final loraCopy = await fs.getWriteTargetPath('adapter.bin');
      // A re-activated restored spec: core's copy as the LoRA's source.
      await writeIdentity(
        filename: 'gemma.task',
        source: FileSource(await fs.getWriteTargetPath('gemma.task')),
        loraFilename: loraName,
        lora: FileSource(loraCopy),
      );
      File('${apk.path}/adapter.bin')
          .writeAsBytesSync(Uint8List(_modelBytes.length)..[0] = 7);

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.loraSource,
        FileSource(loraCopy),
      );
      expect(File(loraCopy).readAsBytesSync().first, 7, reason: 'copied anew');
    });

    test(
      'from core\'s copy its record names in an earlier iOS container, '
      'with no notice that the identity\'s pick of it is set aside',
      () async {
        // The app's own file at core's copy of the name (an app keeping a model
        // in its Documents), recorded before iOS moved the container.
        debugAppContainerCanMove = true;
        final containers = '${root.path}/Containers/Data/Application';
        final support = Directory(
          '$containers/$_currentContainer/Library/Application Support',
        )..createSync(recursive: true);
        PathProviderPlatform.instance = _FixedPathProviderPlatform(
          documentsPath: '$containers/$_currentContainer/Documents',
          appSupportPath: support.path,
        );
        await useServices();
        final copy =
            File(
                await ServiceRegistry.instance.fileSystemService
                    .getWriteTargetPath('gemma.task'),
              )
              ..createSync(recursive: true)
              ..writeAsBytesSync(_modelBytes);
        final earlier = copy.path.replaceFirst(
          _currentContainer,
          _earlierContainer,
        );
        expect(earlier, isNot(copy.path));
        await saveRecord('gemma.task', FileSource(earlier));
        await registerAppFile('gemma.task', earlier);
        await writeIdentity(
          filename: 'gemma.task',
          source: FileSource(copy.path),
        );
        final said = <String>[];
        final sink = debugPrint;
        debugPrint = (message, {wrapWidth}) => said.add(message ?? '');
        final MobileModelManager restarted;
        try {
          restarted = await restart();
        } finally {
          debugPrint = sink;
        }

        expect(
          (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
          FileSource(copy.path),
        );
        // The capture sees core's log: without this the absence above would
        // also hold with logging off.
        expect(said, contains(contains('restored active inference model')));
        expect(said, isNot(contains(contains('may be, core'))));
      },
    );

    test('from a resource of the iOS bundle, read in place', () async {
      final bundle = Directory('${root.path}/Runner.app')..createSync();
      await useServices(fileSystem: _BundleFiles(bundle));
      final resource = File('${bundle.path}/gemma.task')
        ..writeAsBytesSync(_modelBytes);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').install();

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(resource.path),
      );
      expect(await FlutterEdgeAi.getModelPath('gemma.task'), resource.path);
    });

    test('from the iOS bundle, not a file of that name in core\'s '
        'directory', () async {
      final bundle = Directory('${root.path}/Runner.app')..createSync();
      await useServices(fileSystem: _BundleFiles(bundle));
      final resource = File('${bundle.path}/gemma.task')
        ..writeAsBytesSync(_modelBytes);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').install();
      // Core never writes a bundled resource there on iOS; this is someone
      // else's file.
      File(await coreReadPath('gemma.task')).writeAsBytesSync(_modelBytes);

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(resource.path),
      );
    });

    test('with a bundled LoRA, from core\'s copy of it under its resource '
        'name on Android', () async {
      debugBundledResourcesAreCopies = true;
      final apk = Directory('${root.path}/apk')..createSync();
      File('${apk.path}/gemma.task').writeAsBytesSync(_modelBytes);
      File('${apk.path}/adapter.bin').writeAsBytesSync(_modelBytes);
      await useServices(fileSystem: _ApkAssets(apk));
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').withLoraFromBundled('adapter.bin').install();
      final loraName = installation.spec.files
          .singleWhere(
            (file) => file.prefsKey == PreferencesKeys.installedLoraFileName,
          )
          .filename;
      final fs = ServiceRegistry.instance.fileSystemService;
      final loraCopy = await fs.getWriteTargetPath('adapter.bin');
      expect(loraName, isNot('adapter.bin'), reason: 'a namespaced record');
      // An app update that ships another adapter under the same name.
      File('${apk.path}/adapter.bin')
          .writeAsBytesSync(Uint8List(_modelBytes.length)..[0] = 7);

      final restarted = await restart();

      final active = restarted.activeInferenceModel as InferenceModelSpec?;
      expect(
        active?.modelSource,
        FileSource(await fs.getWriteTargetPath('gemma.task')),
      );
      expect(active?.loraSource, FileSource(loraCopy));
      expect(
        File(loraCopy).readAsBytesSync().first,
        7,
        reason:
            'the copy is renewed from the APK installed now, as when the '
            'model is activated',
      );
      expect(await FlutterEdgeAi.getModelPath(loraName), loraCopy);
    });
  });

  // What an uninstall deletes is core's copy, found as getModelPath finds the
  // file: a resource the iOS bundle serves in place is not core's, and
  // Android's copy of a bundled resource is under its resource name.
  group('uninstalling a bundled file', () {
    // B125 with Android's one copy of a bundled resource: two records share
    // it, an uninstall of one deletes the copy and keeps the other record.
    test('an activation of a model whose shared Android copy an uninstall '
        'deleted is refused', () async {
      debugBundledResourcesAreCopies = true;
      final apk = Directory('${root.path}/apk')..createSync();
      File('${apk.path}/gemma.task').writeAsBytesSync(_modelBytes);
      await useServices(fileSystem: _ApkAssets(apk));
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').install();
      await saveRecord('alias.task', BundledSource('gemma.task'));
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await manager.clearActiveInferenceIdentity();
      await FlutterEdgeAi.uninstallModel('alias.task');
      final copy = await ServiceRegistry.instance.fileSystemService
          .getWriteTargetPath('gemma.task');
      expect(File(copy).existsSync(), isFalse);
      expect(await records().isInstalled('gemma.task'), isTrue);

      await expectLater(
        activateInstalledModel(manager, installation.spec),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('gemma.task'),
          ),
        ),
      );
      expect(manager.activeInferenceModel, isNull);
    });

    test('on iOS deletes nothing in core\'s directory', () async {
      final bundle = Directory('${root.path}/Runner.app')..createSync();
      await useServices(fileSystem: _BundleFiles(bundle));
      final resource = File('${bundle.path}/gemma.task')
        ..writeAsBytesSync(_modelBytes);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').install();
      final notCores = File(await coreReadPath('gemma.task'))
        ..writeAsBytesSync(_modelBytes);

      await FlutterEdgeAi.uninstallModel('gemma.task');

      expect(notCores.existsSync(), isTrue);
      expect(resource.existsSync(), isTrue);
      expect(await records().isInstalled('gemma.task'), isFalse);
    });

    Future<({InferenceInstallation installation, String loraName})>
    androidWithLora() async {
      debugBundledResourcesAreCopies = true;
      final apk = Directory('${root.path}/apk')..createSync();
      File('${apk.path}/gemma.task').writeAsBytesSync(_modelBytes);
      File('${apk.path}/adapter.bin').writeAsBytesSync(_modelBytes);
      await useServices(fileSystem: _ApkAssets(apk));
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').withLoraFromBundled('adapter.bin').install();
      final loraName = installation.spec.files
          .singleWhere(
            (file) => file.prefsKey == PreferencesKeys.installedLoraFileName,
          )
          .filename;
      return (installation: installation, loraName: loraName);
    }

    test('on Android deletes core\'s copy under its resource name', () async {
      final (:installation, :loraName) = await androidWithLora();
      final fs = ServiceRegistry.instance.fileSystemService;
      final loraCopy = File(await fs.getWriteTargetPath('adapter.bin'));
      expect(loraCopy.existsSync(), isTrue);

      await FlutterEdgeAi.uninstallModel(loraName);

      expect(loraCopy.existsSync(), isFalse);
      expect(await records().isInstalled(loraName), isFalse);
    });

    test('through the model manager, on Android, deletes every copy', () async {
      final (:installation, :loraName) = await androidWithLora();
      final fs = ServiceRegistry.instance.fileSystemService;
      final copies = [
        File(await fs.getWriteTargetPath('gemma.task')),
        File(await fs.getWriteTargetPath('adapter.bin')),
      ];
      expect(copies.map((f) => f.existsSync()), everyElement(isTrue));

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(
        installation.spec,
      );

      expect(copies.map((f) => f.existsSync()), everyElement(isFalse));
      expect(await records().isInstalled(loraName), isFalse);
    });
  });

  group('uninstallModel and the active model', () {
    test('removing the active fromFile model clears the active identity, in '
        'memory and persisted', () async {
      final picked = userFile('active.task');
      await fromFile(picked.path);
      expect(FlutterEdgeAi.activeModelSpec, isNotNull);

      await FlutterEdgeAi.uninstallModel('active.task');

      expect(FlutterEdgeAi.hasActiveModel(), isFalse);
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      await expectLater(
        FlutterEdgeAi.getActiveModel(),
        throwsA(isA<NoActiveModelError>()),
      );
      expect(await persistedIdentity(), isNull);
      expect(picked.existsSync(), isTrue, reason: 'the app\'s own file');
    });

    for (final (name, shell) in [
      ('mobile', FlutterEdgeAiMobile.new),
      ('desktop', () => FlutterEdgeAiDesktop.instance),
    ]) {
      test('the model getActiveModel built from the file is closed before the '
          'file goes, and not handed out again ($name)', () async {
        final plugin = FlutterEdgeAiPlugin.instance;
        FlutterEdgeAiPlugin.instance = shell();
        addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
        final copy = await downloaded('model.task');
        bool? fileAtClose;
        EngineRegistry.instance
          ..reset()
          ..registerAll([
            _Engine(onClose: () => fileAtClose = copy.existsSync()),
          ]);
        addTearDown(EngineRegistry.instance.reset);
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        addTearDown(built.close);

        await FlutterEdgeAi.uninstallModel('model.task');

        expect(built.isClosed, isTrue);
        expect(fileAtClose, isTrue, reason: 'closed while the file still was');
        expect(copy.existsSync(), isFalse);
        expect(FlutterEdgeAiPlugin.instance.initializedModel, isNull);
        await expectLater(
          FlutterEdgeAi.getActiveModel(maxTokens: 1024),
          throwsA(isA<NoActiveModelError>()),
        );
      });
    }

    test('a file another role already reads is refused before the inference '
        'model built from it is closed', () async {
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
      await manager.ensureInitialized();
      addTearDown(manager.clearActiveEmbeddingIdentity);
      final copy = await downloaded('model.task');
      EngineRegistry.instance
        ..reset()
        ..registerAll([_Engine()]);
      addTearDown(EngineRegistry.instance.reset);
      final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      addTearDown(built.close);
      final embedder = EmbeddingModelSpec(
        name: 'emb',
        modelSource: NetworkSource('https://a.example/m/model.task'),
        tokenizerSource: NetworkSource('https://a.example/m/tok.json'),
      );
      // Activation is refused for a file with no record.
      await recordFilesOf(embedder);
      await manager.activateInstalledModel(embedder);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model.task'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('FlutterEdgeAi.uninstallEmbedder()'),
          ),
        ),
      );

      expect(built.isClosed, isFalse);
      expect(copy.existsSync(), isTrue);
      expect(await records().isInstalled('model.task'), isTrue);
    });

    test(
      'a file another role starts reading while the inference model '
      'closes is refused after the close, and kept with its record',
      () async {
        final plugin = FlutterEdgeAiPlugin.instance;
        FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
        addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
        final manager =
            FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
        await manager.ensureInitialized();
        addTearDown(manager.clearActiveEmbeddingIdentity);
        final copy = await downloaded('model.task');
        final closing = Completer<void>();
        final release = Completer<void>();
        EngineRegistry.instance
          ..reset()
          ..registerAll([
            _Engine(
              onClose: () {
                closing.complete();
                return release.future;
              },
            ),
          ]);
        addTearDown(EngineRegistry.instance.reset);
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

        final refused = expectLater(
          FlutterEdgeAi.uninstallModel('model.task'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('FlutterEdgeAi.uninstallEmbedder()'),
            ),
          ),
        );
        await closing.future;
        final embedder = EmbeddingModelSpec(
          name: 'emb',
          modelSource: NetworkSource('https://a.example/m/model.task'),
          tokenizerSource: NetworkSource('https://a.example/m/tok.json'),
        );
        expect(embedder.files.first.filename, 'model.task');
        // Activation is refused for a file with no record.
        await recordFilesOf(embedder);
        await manager.activateInstalledModel(embedder);
        release.complete();
        await refused;

        expect(built.isClosed, isTrue);
        expect(copy.existsSync(), isTrue);
        expect(await records().isInstalled('model.task'), isTrue);
        expect(manager.activeEmbeddingModel, embedder);
      },
    );

    test('a record whose core copy an active model reads is refused: '
        'Android copies a bundled resource once, under its name', () async {
      debugBundledResourcesAreCopies = true;
      final apk = Directory('${root.path}/apk')..createSync();
      File('${apk.path}/gemma.task').writeAsBytesSync(_modelBytes);
      await useServices(fileSystem: _ApkAssets(apk));
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromBundled('gemma.task').install();
      final copy = File(
        await ServiceRegistry.instance.fileSystemService.getWriteTargetPath(
          'gemma.task',
        ),
      );
      expect(copy.existsSync(), isTrue);
      // Another record of the same resource.
      await saveRecord('alias.task', BundledSource('gemma.task'));

      await expectLater(
        FlutterEdgeAi.uninstallModel('alias.task'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains("FlutterEdgeAi.uninstallModel('gemma.task')"),
          ),
        ),
      );

      expect(copy.existsSync(), isTrue, reason: 'the active model reads it');
      expect(await records().isInstalled('alias.task'), isTrue);
      expect(FlutterEdgeAi.activeModelSpec, isNotNull);
    });

    test('a cached inactive model built from a record sharing the copy is '
        'closed before the copy goes', () async {
      // Android's copy of a bundled resource, shared with a 2.8 download of
      // its name; an install storage v2 download has a directory of its own.
      await useServicesOn28();
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      final copy = await downloaded('gemma.task');
      EngineRegistry.instance
        ..reset()
        ..registerAll([_Engine()]);
      addTearDown(EngineRegistry.instance.reset);
      final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      await FlutterEdgeAi.clearActiveInferenceIdentity();
      // A record of a bundled resource of that name: Android copies it to
      // the downloaded file's path.
      debugBundledResourcesAreCopies = true;
      await saveRecord('alias.task', BundledSource('gemma.task'));

      await FlutterEdgeAi.uninstallModel('alias.task');

      expect(built.isClosed, isTrue, reason: 'it read the copy');
      expect(copy.existsSync(), isFalse);
      expect(await records().isInstalled('alias.task'), isFalse);
    });

    test('a record sharing the copy installed while the inference model '
        'closes has its cached model closed too', () async {
      // As above: a copy two 2.8 records share.
      await useServicesOn28();
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      SttRegistry.instance
        ..reset()
        ..registerAll([_Stt()]);
      addTearDown(SttRegistry.instance.reset);
      final closing = Completer<void>();
      final release = Completer<void>();
      EngineRegistry.instance
        ..reset()
        ..registerAll([
          _Engine(
            onClose: () {
              closing.complete();
              return release.future;
            },
          ),
        ]);
      addTearDown(EngineRegistry.instance.reset);
      // An inference model built from alias.bin, whose record is a bundled
      // resource Android copies to shared.task's path.
      await downloaded('alias.bin');
      await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      debugBundledResourcesAreCopies = true;
      await saveRecord('alias.bin', BundledSource('shared.task'));

      final uninstall = FlutterEdgeAi.uninstallModel('alias.bin');
      await closing.future;
      // Meanwhile: a download of shared.task, a recognizer built from it,
      // then not active any more.
      await FlutterEdgeAi.installStt()
          .modelFromNetwork('https://a.example/m/shared.task')
          .tokenizerFromNetwork('https://a.example/m/stt_tok.json')
          .ofType(SttModelType.moonshine)
          .install();
      final recognizer = await FlutterEdgeAi.getActiveStt() as _Recognizer;
      await FlutterEdgeAi.clearActiveSttIdentity();
      release.complete();
      await uninstall;

      expect(recognizer.closeCalls, 1, reason: 'its copy was deleted');
    });

    test('a model installed from another source under the name while the '
        'inference model closes is not uninstalled', () async {
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      final closing = Completer<void>();
      final release = Completer<void>();
      EngineRegistry.instance
        ..reset()
        ..registerAll([
          _Engine(
            onClose: () {
              if (!closing.isCompleted) closing.complete();
              return release.future;
            },
          ),
        ]);
      addTearDown(EngineRegistry.instance.reset);
      final copy = await downloaded('m.task');
      await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

      final uninstall = FlutterEdgeAi.uninstallModel('m.task')
          .then<Object?>((_) => null, onError: (Object e) => e);
      await closing.future;
      // Meanwhile: the name installed again from another source, and made
      // active.
      // It replaces the active model of its slot: published, then made
      // active once the removal running in the cache ends.
      final installing = FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromNetwork('https://b.example/m/m.task').install();
      await _until(() async {
        final source = (await records().loadModel('m.task'))?.source;
        return source is NetworkSource &&
            source.url == 'https://b.example/m/m.task';
      });
      release.complete();
      final error = await uninstall;
      await installing;

      expect(error, isA<StateError>());
      expect(
        '$error',
        contains('m.task was installed again from another source'),
      );
      final record = (await records().loadModel('m.task'))!;
      expect(
        (record.source as NetworkSource).url,
        'https://b.example/m/m.task',
      );
      // The new model's file is there; the old one went with the
      // installation the new one replaced (7.5), not with this uninstall.
      expect(File(record.v2Path!).existsSync(), isTrue);
      expect(copy.existsSync(), isFalse);
      expect(
        FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel,
        isNotNull,
        reason: 'the new model stays active',
      );
    });

    test('two uninstalls of one name at once both end without an '
        'error', () async {
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      final closing = Completer<void>();
      final release = Completer<void>();
      EngineRegistry.instance
        ..reset()
        ..registerAll([
          _Engine(
            onClose: () {
              if (!closing.isCompleted) closing.complete();
              return release.future;
            },
          ),
        ]);
      addTearDown(EngineRegistry.instance.reset);
      final copy = await downloaded('m.task');
      await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

      final first = FlutterEdgeAi.uninstallModel('m.task');
      await closing.future;
      final second = FlutterEdgeAi.uninstallModel('m.task');
      release.complete();
      await first;
      await second;

      expect(copy.existsSync(), isFalse);
      expect(await records().isInstalled('m.task'), isFalse);
    });

    test('an uninstall a foreign record refuses leaves the model built from '
        'the file open', () async {
      // Panel on #910: the refusal comes before the cached model is closed
      // for the removal, not from inside it.
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      final copy = await downloaded('model.task');
      EngineRegistry.instance
        ..reset()
        ..registerAll([_Engine()]);
      addTearDown(EngineRegistry.instance.reset);
      final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      addTearDown(built.close);
      var closeListenerFired = false;
      built.addCloseListener(() => closeListenerFired = true);
      // A later release's record reads the copy through a link: only the
      // check of the copy the uninstall deletes finds it.
      final alias = Link('${user.path}/alias.task')..createSync(copy.path);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'model_reader.bin',
        jsonEncode({
          'id': 'reader.bin',
          'source': {'type': 'file', 'path': alias.path},
          'installedAt': '2026-12-01T10:00:00.000',
          'sizeBytes': 1,
          'type': 'ModelType.hologram',
          'hasLoraWeights': false,
        }),
      );
      final index = (jsonDecode(prefs.getString('model_index') ?? '[]') as List)
          .cast<String>();
      await prefs.setString(
        'model_index',
        jsonEncode([...index, 'reader.bin']),
      );

      await expectLater(
        FlutterEdgeAi.uninstallModel('model.task'),
        throwsA(isA<ModelStorageException>()),
      );
      expect(built.isClosed, isFalse, reason: 'closed by a refused uninstall');
      expect(closeListenerFired, isFalse);
      expect(copy.existsSync(), isTrue);
      expect(
        identical(await FlutterEdgeAi.getActiveModel(maxTokens: 1024), built),
        isTrue,
        reason: 'still the cached model',
      );
    });

    for (final (name, shell) in [
      ('mobile', FlutterEdgeAiMobile.new),
      ('desktop', () => FlutterEdgeAiDesktop.instance),
    ]) {
      test('a model of a file a foreign record owns is refused as a newer '
          'version\'s, not as missing ($name)', () async {
        // Panel on #910: isModelInstalled(name) is true for it, so "not
        // installed, use installModel()" contradicted it.
        final plugin = FlutterEdgeAiPlugin.instance;
        FlutterEdgeAiPlugin.instance = shell();
        addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await manager.ensureInitialized();
        EngineRegistry.instance
          ..reset()
          ..registerAll([_Engine()]);
        addTearDown(EngineRegistry.instance.reset);
        File(await coreReadPath('future.task')).writeAsBytesSync(_modelBytes);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'model_future.task',
          jsonEncode({
            'id': 'future.task',
            'source': {
              'type': 'network',
              'url': 'https://a.example/m/future.task',
            },
            'installedAt': '2026-12-01T10:00:00.000',
            'sizeBytes': _modelBytes.length,
            'type': 'ModelType.hologram',
            'hasLoraWeights': false,
          }),
        );
        final index = (jsonDecode(
          prefs.getString('model_index') ?? '[]',
        ) as List).cast<String>();
        await prefs.setString(
          'model_index',
          jsonEncode([...index, 'future.task']),
        );
        await activateInstalledModel(
          manager,
          InferenceModelSpec(
            name: 'future',
            modelSource: ModelSource.network('https://a.example/m/future.task'),
            modelType: ModelType.gemmaIt,
            fileType: ModelFileType.task,
          ),
        );

        await expectLater(
          FlutterEdgeAi.getActiveModel(maxTokens: 1024),
          throwsA(
            isA<ModelStorageException>().having(
              (e) => e.message,
              'message',
              contains('newer version of the app'),
            ),
          ),
        );
      });
    }

    test('the active built-in OS model, which reads no file, stays open and '
        'active when a record of its carrier name is uninstalled', () async {
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await manager.ensureInitialized();
      final copy = await downloaded('nano.task');
      // A built-in model whose spec's carrier name is that record's.
      final builtIn = InferenceModelSpec(
        name: 'nano',
        modelSource: NetworkSource('https://a.example/m/nano.task'),
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      );
      expect(builtIn.files.single.filename, 'nano.task');
      await activateInstalledModel(manager, builtIn);
      EngineRegistry.instance
        ..reset()
        ..registerAll([_Engine()]);
      addTearDown(EngineRegistry.instance.reset);
      final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      addTearDown(built.close);

      await FlutterEdgeAi.uninstallModel('nano.task');

      expect(built.isClosed, isFalse, reason: 'it reads no file');
      expect(FlutterEdgeAi.activeModelSpec?.fileType, ModelFileType.builtIn);
      expect(copy.existsSync(), isFalse);
      expect(await records().isInstalled('nano.task'), isFalse);
    });

    test('a record sharing the copy of the active built-in model\'s carrier '
        'name is not refused: that model reads no file', () async {
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await manager.ensureInitialized();
      await downloaded('nano.task');
      await activateInstalledModel(
        manager,
        InferenceModelSpec(
          name: 'nano',
          modelSource: NetworkSource('https://a.example/m/nano.task'),
          modelType: ModelType.general,
          fileType: ModelFileType.builtIn,
        ),
      );
      // A bundled resource Android copies to nano.task's path.
      debugBundledResourcesAreCopies = true;
      await saveRecord('other.task', BundledSource('nano.task'));

      await FlutterEdgeAi.uninstallModel('other.task');

      expect(await records().isInstalled('other.task'), isFalse);
      expect(FlutterEdgeAi.activeModelSpec?.fileType, ModelFileType.builtIn);
    });

    group('a built-in OS model\'s installation (no file, design 11)', () {
      /// The installed fileless manifests (files: []).
      Future<List<InstallationManifest>> fileless() async => [
        for (final stored in await ManifestStore(
          SharedPreferencesInstallStateStore(),
        ).readAll())
          if (stored case OwnManifest(:final manifest)
              when manifest.files.isEmpty)
            manifest,
      ];

      Future<InferenceInstallation> installBuiltIn(
        String name, {
        bool activate = true,
      }) => FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      ).fromBundled(name).install(activate: activate);

      Future<void> useMobile() async {
        final plugin = FlutterEdgeAiPlugin.instance;
        FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
        addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      }

      test('its result names its own installation, not a record of a file '
          'named like its carrier (#975 delta M2)', () async {
        await useMobile();
        // A 2.8 file installed under the carrier's name.
        await saveRecord('nano', ModelSource.bundled('nano'));

        final installation = await installBuiltIn('nano', activate: false);

        expect(
          installation.installationId,
          InstallationDraft.fileless(
            InferenceModelSpec(
              name: 'nano',
              modelSource: ModelSource.bundled('nano'),
              modelType: ModelType.general,
              fileType: ModelFileType.builtIn,
            ),
          ).installationId,
        );
      });

      test('an install publishes it, made active or not, once', () async {
        await useMobile();

        final installation = await installBuiltIn(
          'gemini-nano',
          activate: false,
        );

        final [manifest] = await fileless();
        expect(
          manifest.installationId,
          InstallationDraft.fileless(installation.spec).installationId,
        );
        expect(manifest.role, 'inference');
        expect(manifest.displayName, 'gemini-nano');
        expect(manifest.identity, {
          'family': 'general',
          'fileType': 'builtIn',
          'fileless': {'kind': 'builtIn', 'carrier': 'gemini-nano'},
        });
        expect(FlutterEdgeAi.activeModelSpec, isNull);

        await installBuiltIn('gemini-nano');

        final [again] = await fileless();
        expect(again.installationId, manifest.installationId);
        expect(again.rev, 1, reason: 'installed already: not written again');
        expect(again.installedAt, manifest.installedAt);
        expect(FlutterEdgeAi.activeModelSpec?.fileType, ModelFileType.builtIn);
        // listInstalledModels and isModelInstalled stay record-only.
        expect(await FlutterEdgeAi.listInstalledModels(), isEmpty);
        expect(await FlutterEdgeAi.isModelInstalled('gemini-nano'), isFalse);
        await expectStorageInvariants();
      });

      test('ensureModelReadyFromSpec publishes it too', () async {
        await useMobile();
        final spec = InferenceModelSpec(
          name: 'apple-foundation-models',
          modelSource: ModelSource.bundled('apple-foundation-models'),
          modelType: ModelType.general,
          fileType: ModelFileType.builtIn,
        );

        await FlutterEdgeAiPlugin.instance.modelManager
            .ensureModelReadyFromSpec(spec);

        final [manifest] = await fileless();
        expect(manifest.displayName, 'apple-foundation-models');
        expect(FlutterEdgeAi.activeModelSpec?.fileType, ModelFileType.builtIn);
      });

      test('uninstallModel of its carrier closes the active model built from '
          'it, clears it, and removes the installation', () async {
        await useMobile();
        EngineRegistry.instance
          ..reset()
          ..registerAll([_Engine()]);
        addTearDown(EngineRegistry.instance.reset);
        await installBuiltIn('nano');
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        addTearDown(built.close);

        await FlutterEdgeAi.uninstallModel('nano');

        expect(built.isClosed, isTrue);
        expect(FlutterEdgeAi.activeModelSpec, isNull);
        expect(await persistedIdentity(), isNull);
        expect(await fileless(), isEmpty);
        await expectLater(
          FlutterEdgeAi.uninstallModel('nano'),
          throwsA(
            isA<Exception>().having(
              (e) => '$e',
              'message',
              contains('Model not found: nano'),
            ),
          ),
        );
      });

      test('an installation that is not active goes alone', () async {
        await useMobile();
        await installBuiltIn('a', activate: false);
        await installBuiltIn('b');

        await FlutterEdgeAi.uninstallModel('a');

        expect((await fileless()).map((m) => m.displayName), ['b']);
        expect(FlutterEdgeAi.activeModelSpec?.name, 'b');
      });

      test('a file of the carrier\'s name answers first (9.3 (a)): its '
          'uninstall leaves the installation', () async {
        await useMobile();
        final copy = await downloaded('nano');
        await installBuiltIn('nano', activate: false);

        await FlutterEdgeAi.uninstallModel('nano');

        expect(copy.existsSync(), isFalse);
        expect((await fileless()).single.displayName, 'nano');
        await expectStorageInvariants();
      });

      test('the active built-in model an earlier release made active is no '
          'installation: its carrier is "Model not found", and it stays '
          'active (F11, Sasha 2026-12-10)', () async {
        await useMobile();
        // What 2.8 left: the active identity, and no installation.
        await activateInstalledModel(
          FlutterEdgeAiPlugin.instance.modelManager,
          InferenceModelSpec(
            name: 'gemini-nano',
            modelSource: ModelSource.bundled('gemini-nano'),
            modelType: ModelType.general,
            fileType: ModelFileType.builtIn,
          ),
        );
        expect(await fileless(), isEmpty, reason: 'the premise');

        await expectLater(
          FlutterEdgeAi.uninstallModel('gemini-nano'),
          throwsA(
            isA<Exception>().having(
              (e) => '$e',
              'message',
              contains('Model not found: gemini-nano'),
            ),
          ),
        );

        expect(FlutterEdgeAi.activeModelSpec?.name, 'gemini-nano');
        expect(await persistedIdentity(), isNotNull);
      });

      test('the model built from such a built-in model stays open', () async {
        await useMobile();
        EngineRegistry.instance
          ..reset()
          ..registerAll([_Engine()]);
        addTearDown(EngineRegistry.instance.reset);
        await activateInstalledModel(
          FlutterEdgeAiPlugin.instance.modelManager,
          InferenceModelSpec(
            name: 'gemini-nano',
            modelSource: ModelSource.bundled('gemini-nano'),
            modelType: ModelType.general,
            fileType: ModelFileType.builtIn,
          ),
        );
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        addTearDown(built.close);

        await expectLater(
          FlutterEdgeAi.uninstallModel('gemini-nano'),
          throwsException,
        );

        expect(built.isClosed, isFalse);
      });

      InferenceModelSpec builtInSpec(String name, {ModelType? type}) =>
          InferenceModelSpec(
            name: name,
            modelSource: ModelSource.bundled(name),
            modelType: type ?? ModelType.general,
            fileType: ModelFileType.builtIn,
          );

      /// What a later release, or a broken write, leaves at [spec]'s id.
      Future<void> storeRaw(InferenceModelSpec spec, String raw) =>
          SharedPreferencesInstallStateStore().put(
            'inst_${InstallationDraft.fileless(spec).installationId}',
            raw,
          );

      String rawOf(
        InferenceModelSpec spec, {
        required int schema,
        Object? rev = 1,
      }) {
        final id = InstallationDraft.fileless(spec).installationId;
        return jsonEncode({
          'schema': schema,
          'installationId': id,
          'role': 'inference',
          'displayName': spec.name,
          'state': 'installed',
          'rev': rev,
          'identity': {
            'family': spec.modelType.name,
            'fileType': 'builtIn',
            'fileless': {'kind': 'builtIn', 'carrier': spec.name},
          },
          'installedAt': '2026-12-01T08:00:00.000Z',
          'files': <Object>[],
        });
      }

      Future<List<String>> printsOf(Future<void> Function() body) async {
        final printed = <String>[];
        await runZoned(
          body,
          zoneSpecification: ZoneSpecification(
            print: (_, _, _, line) => printed.add(line),
          ),
        );
        return printed;
      }

      test('one carrier is one slot: an install under another model type '
          'replaces the earlier installation (new first)', () async {
        await useMobile();
        await installBuiltIn('nano');

        await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.builtIn,
        ).fromBundled('nano').install(activate: false);

        final [manifest] = await fileless();
        expect(manifest.identity?['family'], 'gemmaIt');
      });

      test(
        'a later release\'s manifest at its id is kept: the install '
        'writes nothing, and an uninstall by its carrier is refused',
        () async {
          await useMobile();
          final spec = builtInSpec('nano');
          final raw = rawOf(spec, schema: 2);
          await storeRaw(spec, raw);

          // Nothing installed and nothing made active: refused, as a newer
          // version's (#975 panel F12).
          await expectLater(
            installBuiltIn('nano', activate: false),
            throwsA(isA<ModelStorageException>()),
          );

          final key = 'inst_${InstallationDraft.fileless(spec).installationId}';
          expect(await SharedPreferencesInstallStateStore().read(key), raw);
          expect(await fileless(), isEmpty);
          await expectLater(
            FlutterEdgeAi.uninstallModel('nano'),
            throwsA(isA<ModelStorageException>()),
          );
          expect(await SharedPreferencesInstallStateStore().read(key), raw);
        },
      );

      test('a later release\'s manifest of the carrier under another model '
          'type holds the slot: the install writes nothing', () async {
        await useMobile();
        await storeRaw(
          builtInSpec('nano', type: ModelType.gemmaIt),
          rawOf(builtInSpec('nano', type: ModelType.gemmaIt), schema: 2),
        );

        // Refused, as a newer version's (#975 panel F12).
        await expectLater(
          installBuiltIn('nano', activate: false),
          throwsA(isA<ModelStorageException>()),
        );

        expect(await fileless(), isEmpty);
      });

      test('an uninstall a later release\'s manifest refuses leaves the '
          'model built from it open', () async {
        await useMobile();
        EngineRegistry.instance
          ..reset()
          ..registerAll([_Engine()]);
        addTearDown(EngineRegistry.instance.reset);
        await installBuiltIn('nano');
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        addTearDown(built.close);
        await storeRaw(
          builtInSpec('nano', type: ModelType.gemmaIt),
          rawOf(builtInSpec('nano', type: ModelType.gemmaIt), schema: 2),
        );

        await expectLater(
          FlutterEdgeAi.uninstallModel('nano'),
          throwsA(isA<ModelStorageException>()),
        );

        expect(built.isClosed, isFalse);
        expect(FlutterEdgeAi.activeModelSpec?.name, 'nano');
      });

      test('a manifest of the carrier this release cannot read is said '
          'when an uninstall skips it', () async {
        await useMobile();
        final spec = builtInSpec('nano');
        await storeRaw(spec, rawOf(spec, schema: 1, rev: 'one'));

        late Object error;
        final printed = await printsOf(() async {
          try {
            await FlutterEdgeAi.uninstallModel('nano');
          } catch (e) {
            error = e;
          }
        });

        expect('$error', contains('Model not found: nano'));
        expect(printed.join('\n'), contains('nano'));
        expect(printed.join('\n'), contains('WARNING'));
      });

      test('deleteModel of a built-in spec removes its installation and '
          'never a file installation named like its carrier', () async {
        await useMobile();
        final copy = await downloaded('nano');
        await installBuiltIn('nano', activate: false);
        final manager = FlutterEdgeAiPlugin.instance.modelManager;

        await manager.deleteModel(builtInSpec('nano'));

        expect(await fileless(), isEmpty);
        expect(copy.existsSync(), isTrue);
        expect(await records().isInstalled('nano'), isTrue);
      });

      test('of two uninstalls of one carrier at once, the second says '
          'not found', () async {
        await useMobile();
        await installBuiltIn('nano', activate: false);

        Future<String> uninstall() =>
            FlutterEdgeAi.uninstallModel('nano')
                .then((_) => 'ok', onError: (Object e) => '$e');
        final results = await Future.wait([uninstall(), uninstall()]);

        expect(results.where((r) => r == 'ok'), hasLength(1));
        expect(
          results.where((r) => r.contains('Model not found: nano')),
          hasLength(1),
        );
      });

      test('an uninstall that passed its check while another one closed '
          'the model finds nothing left in its lane step: not found', () async {
        await useMobile();
        Future<String>? second;
        EngineRegistry.instance
          ..reset()
          ..registerAll([
            _Engine(
              // While the first uninstall closes the model, a second starts
              // and passes its check (the installation is still there).
              onClose: () async {
                second ??= FlutterEdgeAi.uninstallModel('nano')
                    .then((_) => 'ok', onError: (Object e) => '$e');
                await Future<void>.delayed(const Duration(milliseconds: 50));
              },
            ),
          ]);
        addTearDown(EngineRegistry.instance.reset);
        await installBuiltIn('nano');
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        addTearDown(built.close);

        await FlutterEdgeAi.uninstallModel('nano');

        expect(await second, contains('Model not found: nano'));
      });

      test('an uninstall queued behind an install of the carrier finds its '
          'installation (the check is a lane step)', () async {
        await useMobile();
        final held = Completer<void>();
        final step = ServiceRegistry.instance.lifecycleLane.run(
          () => held.future,
        );
        final install = installBuiltIn('nano', activate: false);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final uninstall = FlutterEdgeAi.uninstallModel('nano')
            .then((_) => 'ok', onError: (Object e) => '$e');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        held.complete();
        await step;
        await install;

        expect(await uninstall, 'ok');
        expect(await fileless(), isEmpty);
      });

      test('an uninstall removes only the installation it found: '
          'one of the carrier under another model type that an install made '
          'active while the model closed stays, and stays active', () async {
        await useMobile();
        Future<void>? reinstall;
        EngineRegistry.instance
          ..reset()
          ..registerAll([
            _Engine(
              onClose: () async {
                reinstall ??= FlutterEdgeAi.installModel(
                  modelType: ModelType.gemmaIt,
                  fileType: ModelFileType.builtIn,
                ).fromBundled('nano').install();
                await reinstall;
              },
            ),
          ]);
        addTearDown(EngineRegistry.instance.reset);
        await installBuiltIn('nano');
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        addTearDown(built.close);

        try {
          await FlutterEdgeAi.uninstallModel('nano');
        } on Exception {
          // Its installation was replaced meanwhile: nothing of it is left.
        }

        final [manifest] = await fileless();
        expect(manifest.identity?['family'], 'gemmaIt');
        expect(FlutterEdgeAi.activeModelSpec?.modelType, ModelType.gemmaIt);
      });

      test('an identity that cannot be cleared keeps the '
          'installation, so the uninstall can be retried', () async {
        await useMobile();
        await installBuiltIn('nano');
        final failing = _RemoveFails(SharedPreferencesStorePlatform.instance);
        SharedPreferencesStorePlatform.instance = failing;
        addTearDown(
          () => SharedPreferencesStorePlatform.instance = failing.inner,
        );
        failing.fail = true;

        await expectLater(
          FlutterEdgeAi.uninstallModel('nano'),
          throwsStateError,
        );

        failing.fail = false;
        expect(await fileless(), hasLength(1), reason: 'kept for a retry');
        await FlutterEdgeAi.uninstallModel('nano');
        expect(await fileless(), isEmpty);
        expect(FlutterEdgeAi.activeModelSpec, isNull);
      });

      test('activating a built-in model names no installation in its '
          'identity', () async {
        await useMobile();
        await installBuiltIn('nano');

        expect(
          (await persistedIdentity())?[PreferencesKeys.activeInstallationId],
          isNull,
        );
      });

      test('it stays across a restart', () async {
        await useMobile();
        await installBuiltIn('nano');

        // A new process: new services and a new plugin, whose restore reads
        // the active identity again.
        await useServices();
        FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
        await ServiceRegistry.instance.v2Storage!.recover();

        expect((await fileless()).single.displayName, 'nano');
        expect(FlutterEdgeAi.activeModelSpec?.name, 'nano', reason: 'restored');
        await FlutterEdgeAi.uninstallModel('nano');
        expect(await fileless(), isEmpty);
        expect(FlutterEdgeAi.activeModelSpec, isNull);
        expect(await persistedIdentity(), isNull);
      });
    });

    test('a model built from another file stays open', () async {
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      // What initialize() does first: a restore at the uninstall would
      // replace the active spec and rebuild the model for that reason.
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      EngineRegistry.instance
        ..reset()
        ..registerAll([_Engine()]);
      addTearDown(EngineRegistry.instance.reset);
      await fromFile(userFile('other/other.task').path);
      await downloaded('model.task');
      final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      addTearDown(built.close);

      await FlutterEdgeAi.uninstallModel('other.task');

      expect(built.isClosed, isFalse);
      expect(await FlutterEdgeAi.getActiveModel(maxTokens: 1024), same(built));
    });

    test('removing the active download clears it too', () async {
      final copy = await downloaded('model.task');
      expect(FlutterEdgeAi.activeModelSpec, isNotNull);

      await FlutterEdgeAi.uninstallModel('model.task');

      expect(copy.existsSync(), isFalse);
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      expect(await persistedIdentity(), isNull);
    });

    test('removing the active model\'s LoRA clears the identity', () async {
      final installation = await fromFile(
        userFile('model.task').path,
        lora: userFile('adapter.bin').path,
      );
      final lora = installation.spec.files.singleWhere(
        (file) => file.prefsKey == PreferencesKeys.installedLoraFileName,
      );

      await FlutterEdgeAi.uninstallModel(lora.filename);

      expect(FlutterEdgeAi.activeModelSpec, isNull);
      expect(await persistedIdentity(), isNull);
    });

    test('removing a file the active model does not use keeps the '
        'identity', () async {
      await fromFile(userFile('other/other.task').path);
      final active = userFile('active/active.task');
      await fromFile(active.path);

      await FlutterEdgeAi.uninstallModel('other.task');

      expect(
        FlutterEdgeAi.activeModelSpec?.modelSource,
        FileSource(active.path),
      );
      expect(
        (await persistedIdentity())?[PreferencesKeys.activeInferenceFilename],
        'active.task',
      );
    });

    test('removing the active model before anything read it after a start '
        'clears it', () async {
      await downloaded('model.task');
      // A started app whose model manager has not restored the active model
      // yet.
      final restarted = MobileModelManager();
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = _PluginWith(restarted);
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);

      await FlutterEdgeAi.uninstallModel('model.task');

      expect(restarted.activeInferenceModel, isNull);
      expect(await persistedIdentity(), isNull);
    });

    test('an identity clear that fails leaves the record, and the retry '
        'clears it', () async {
      final copy = await downloaded('model.task');
      final active = FlutterEdgeAi.activeModelSpec;
      expect(active, isNotNull);
      final manager = _ClearFailsOnce(active!);
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = _PluginWith(manager);
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);

      await expectLater(
        FlutterEdgeAi.uninstallModel('model.task'),
        throwsA(isA<StateError>()),
      );
      expect(copy.existsSync(), isFalse);
      expect(await records().isInstalled('model.task'), isTrue);

      await FlutterEdgeAi.uninstallModel('model.task');

      expect(manager.activeInferenceModel, isNull);
      expect(await records().isInstalled('model.task'), isFalse);
    });

    test('a file delete that fails leaves the identity, and the retry '
        'clears it', () async {
      final copy = await downloaded('model.task');
      await useServices(fileSystem: _UndeletableFileSystem(copy.path));

      await expectLater(
        FlutterEdgeAi.uninstallModel('model.task'),
        throwsA(isA<FileSystemException>()),
      );
      expect(FlutterEdgeAi.activeModelSpec, isNotNull);
      expect(await persistedIdentity(), isNotNull);
      expect(await records().isInstalled('model.task'), isTrue);

      await useServices();
      await FlutterEdgeAi.uninstallModel('model.task');

      expect(copy.existsSync(), isFalse);
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      expect(await persistedIdentity(), isNull);
    });
  });
}

/// The plugin with [modelManager] in place of its own.
final class _PluginWith extends FlutterEdgeAiPlugin {
  _PluginWith(this.modelManager);

  @override
  final ModelFileManager modelManager;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A model manager with [_active] as the active inference model, whose first
/// clear of it fails, as a storage write can.
final class _ClearFailsOnce extends ModelFileManager {
  _ClearFailsOnce(this._active);

  ModelSpec? _active;
  var _clears = 0;

  @override
  ModelSpec? get activeInferenceModel => _active;

  // No other role is active: uninstallModel asks each before it removes.
  @override
  ModelSpec? get activeEmbeddingModel => null;

  @override
  ModelSpec? get activeSttModel => null;

  @override
  ModelSpec? get activeTtsModel => null;

  @override
  Future<void> ensureInitialized() async {}

  @override
  Future<void> clearActiveInferenceIdentity() async {
    if (++_clears == 1) throw StateError('the identity was not removed');
    _active = null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Builds a model for any file, without opening it.
final class _Engine implements InferenceEngineProvider {
  _Engine({this.onClose});

  /// Called by each model this engine built when it closes; the close ends
  /// when what it returns completes.
  final FutureOr<void> Function()? onClose;

  @override
  String get name => 'Fake';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => true;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async => _Model(onClose);
}

final class _Model extends InferenceModel {
  _Model([this.onClose]);

  final FutureOr<void> Function()? onClose;
  bool _closed = false;

  @override
  Future<void> closeModel() async {
    if (_closed) return;
    _closed = true;
    await onClose?.call();
  }

  // The shell only closes and listens to the model it caches.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Writes a model-sized file for each download.
class _Downloads implements DownloadService {
  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    await File(targetPath).writeAsBytes(_modelBytes);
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

/// A file system whose bundled resources are files in [bundle], read in
/// place as the iOS bundle is; a resource the bundle does not hold is not
/// found, as on iOS.
class _BundleFiles extends PlatformFileSystemService {
  _BundleFiles(this.bundle);
  final Directory bundle;

  @override
  Future<String> getBundledResourcePath(String resourceName) async {
    final resource = File(path.join(bundle.path, resourceName));
    if (!resource.existsSync()) {
      throw Exception('Bundled resource not found: $resourceName');
    }
    return resource.path;
  }
}

/// A file system whose bundled resources are the files in [apk], copied into
/// core's directory under their resource name on each lookup, as Android
/// copies an asset out of the APK.
class _ApkAssets extends PlatformFileSystemService {
  _ApkAssets(this.apk);
  final Directory apk;

  @override
  Future<String> getBundledResourcePath(String resourceName) async {
    final asset = File(path.join(apk.path, resourceName));
    if (!asset.existsSync()) {
      throw Exception('Failed to copy asset from Android assets');
    }
    final copy = await getWriteTargetPath(resourceName);
    await asset.copy(copy);
    return copy;
  }
}

/// A file system that cannot delete one file, the way Windows refuses to
/// delete a model a live engine has mapped.
class _UndeletableFileSystem extends PlatformFileSystemService {
  _UndeletableFileSystem(this.locked);
  final String locked;

  @override
  Future<void> deleteFile(String filePath) async {
    if (path.equals(filePath, locked)) {
      throw FileSystemException('The file is in use', filePath);
    }
    await super.deleteFile(filePath);
  }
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

class _Stt implements SttBackendProvider {
  @override
  String get name => 'FakeSTT';
  @override
  int get priority => 0;
  @override
  bool canHandle(SttModelSpec spec) => true;
  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) async => _Recognizer();
}

final class _Recognizer extends SpeechRecognizer {
  int closeCalls = 0;

  @override
  String? language;

  @override
  Future<String> transcribe(Uint8List pcm16kMono, {String? language}) async =>
      '';

  @override
  Future<void> closeModel() async {
    closeCalls++;
  }
}

/// Waits until [done] holds: an install that replaces the active model
/// publishes its files, then waits for the removal running in its role's
/// cache before it is made active (Q3).
Future<void> _until(Future<bool> Function() done) async {
  for (var i = 0; i < 2000; i++) {
    if (await done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('timed out');
}

/// The store platform, whose removals of the active identity fail while
/// [fail] is set (as a refused write does).
final class _RemoveFails extends SharedPreferencesStorePlatform {
  _RemoveFails(this.inner);

  final SharedPreferencesStorePlatform inner;
  bool fail = false;

  /// Install storage's own keys still go: only the identity is refused.
  @override
  Future<bool> remove(String key) async =>
      (!fail || key.contains('fea_v2_')) && await inner.remove(key);

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      inner.setValue(valueType, key, value);

  @override
  Future<bool> clear() => inner.clear();

  @override
  Future<Map<String, Object>> getAll() => inner.getAll();

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) => inner.getAllWithParameters(parameters);

  @override
  Future<bool> clearWithParameters(ClearParameters parameters) =>
      inner.clearWithParameters(parameters);
}
