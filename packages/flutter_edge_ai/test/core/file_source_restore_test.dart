// Models installed from a file the app owns (`fromFile`) across a restart and
// an uninstall.
//
// A FileSource install is used in place: nothing is copied into core's model
// directory, and the file stays the app's. Where a file is and whose it is
// come from that file's own repository record. After a restart core restores
// only what is still installed, and no uninstall, retry or model switch may
// delete the app's file — while core's own copies still go.
//
// Run: flutter test test/core/file_source_restore_test.dart

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/active_image_gen_identity.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show TtsModelTypeManifest;
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart'
    show decodeFailureForLog;
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show MobileModelManager, ModelFileSystemManager;

import '../catalog/catalog_fixtures.dart'
    show CatalogDecisionProvider, CatalogImageGeneratorProvider;

/// Over the 1 MB floor install validation applies to model files.
final _modelBytes = Uint8List(1024 * 1024 + 1);

/// Over the floor for small companions (tokenizers).
final _tokenizerBytes = Uint8List(2048);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory fakeDocuments;
  late Directory fakeAppSupport;
  late Directory userDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    fakeDocuments = await Directory.systemTemp.createTemp('fe_docs_');
    fakeAppSupport = await Directory.systemTemp.createTemp('fe_support_');
    userDir = await Directory.systemTemp.createTemp('fe_user_');
    PathProviderPlatform.instance = _FixedPathProviderPlatform(
      documentsPath: fakeDocuments.path,
      appSupportPath: fakeAppSupport.path,
    );
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
  });

  tearDown(() async {
    ServiceRegistry.reset();
    for (final dir in [fakeDocuments, fakeAppSupport, userDir]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  File userFile(String name, Uint8List bytes) =>
      File('${userDir.path}/$name')..writeAsBytesSync(bytes);

  /// A file at [filename]'s place in core's own directory — where an app on
  /// Android or iOS keeps a model in its Documents, which is that directory.
  Future<File> coreDirFile(String filename, Uint8List bytes) async {
    final path = await ServiceRegistry.instance.fileSystemService
        .getWriteTargetPath(filename);
    return File(path)
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
  }

  Future<void> saveRecord(
    String id,
    ModelSource source, {
    repo.ModelType type = repo.ModelType.inference,
  }) => ServiceRegistry.instance.modelRepository.saveModel(
    repo.ModelInfo(
      id: id,
      source: source,
      installedAt: DateTime.now(),
      sizeBytes: _modelBytes.length,
      type: type,
      hasLoraWeights: false,
    ),
  );

  Future<void> writeInferenceIdentity(String filename, ModelSource source) =>
      SharedPreferences.getInstance().then(
        (prefs) =>
            ActiveIdentityStore.write(prefs, ActiveIdentityKind.inference, {
              PreferencesKeys.activeInferenceModelType: ModelType.gemmaIt.name,
              PreferencesKeys.activeInferenceFileType: ModelFileType.task.name,
              PreferencesKeys.activeInferenceFilename: filename,
              PreferencesKeys.activeInferenceSource: source.encode(),
            }),
      );

  /// A new manager restores from what the previous run persisted, the way a
  /// restarted app does. The plugin's own manager restores only once per
  /// process, so it cannot stand in for a restart.
  Future<MobileModelManager> restart() async {
    final manager = MobileModelManager();
    await manager.initialize();
    return manager;
  }

  Future<void> installTask(File model) => FlutterEdgeAi.installModel(
    modelType: ModelType.gemmaIt,
    fileType: ModelFileType.task,
  ).fromFile(model.path).install();

  Future<SttModelSpec> installStt(File model, File tokenizer) async =>
      (await FlutterEdgeAi.installStt()
              .modelFromFile(model.path)
              .tokenizerFromFile(tokenizer.path)
              .ofType(SttModelType.moonshine)
              .install())
          .spec;

  /// What a `fromFile` install leaves for [file] under [filename]: its record
  /// and its registration.
  Future<void> installedInPlace(
    String filename,
    File file,
    repo.ModelType type,
  ) async {
    await saveRecord(filename, FileSource(file.path), type: type);
    final registry = ServiceRegistry.instance.protectedFilesRegistry;
    await registry.protect(filename);
    await registry.registerExternalPath(filename, file.path);
  }

  /// The per-field STT identity of a release before the tokenizer names were
  /// namespaced.
  Future<void> writeLegacySttIdentity() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      PreferencesKeys.activeSttFilename,
      'picked-stt.tflite',
    );
    await prefs.setString(
      PreferencesKeys.activeSttTokenizerFilename,
      'tokenizer.json',
    );
    await prefs.setString(
      PreferencesKeys.activeSttModelType,
      SttModelType.moonshine.name,
    );
  }

  Future<void> expectForgotten(String filename) async {
    final registry = ServiceRegistry.instance.protectedFilesRegistry;
    expect(await registry.getExternalPath(filename), isNull, reason: filename);
    expect(await registry.isProtected(filename), isFalse, reason: filename);
  }

  group('inference restore', () {
    test('a fromFile model is active and installed after a restart', () async {
      final model = userFile('picked-model.task', _modelBytes);
      await installTask(model);

      final restarted = await restart();

      final spec = restarted.activeInferenceModel as InferenceModelSpec?;
      expect(spec, isNotNull, reason: 'the file is still there');
      expect(spec!.modelSource, FileSource(model.path));
      expect(spec.modelType, ModelType.gemmaIt);
      expect(spec.fileType, ModelFileType.task);
      expect(spec.loraSource, isNull);
      expect(await restarted.isModelInstalled(spec), isTrue);
    });

    test(
      'a model installed with a LoRA has it again after a restart',
      () async {
        final model = userFile('picked-model.task', _modelBytes);
        final lora = userFile('adapter.bin', _modelBytes);
        final installed = (await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.task,
        ).fromFile(model.path).withLoraFromFile(lora.path).install()).spec;

        final restarted = await restart();

        final spec = restarted.activeInferenceModel as InferenceModelSpec?;
        expect(spec, isNotNull);
        // Without it the model loads with no adapter and says nothing.
        expect(spec!.loraSource, isNotNull, reason: 'the LoRA was dropped');
        expect(
          spec.files.map((f) => f.filename),
          installed.files.map((f) => f.filename),
        );
        final paths = await restarted.getModelFilePaths(spec);
        expect(paths?[PreferencesKeys.installedLoraFileName], lora.path);
        expect(await restarted.isModelInstalled(spec), isTrue);
      },
    );

    test('a model whose LoRA file is gone restores nothing, rather than '
        'the model without it', () async {
      final model = userFile('picked-model.task', _modelBytes);
      final lora = userFile('adapter.bin', _modelBytes);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromFile(model.path).withLoraFromFile(lora.path).install();
      lora.deleteSync();

      expect((await restart()).activeInferenceModel, isNull);
    });

    test('a fromFile model whose file is gone restores nothing', () async {
      final model = userFile('picked-model.task', _modelBytes);
      await installTask(model);
      model.deleteSync();

      expect((await restart()).activeInferenceModel, isNull);
    });

    test('a fromFile model the app can no longer read is still restored, '
        'for the engine\'s open to report', () async {
      final model = userFile('picked-model.task', _modelBytes);
      await installTask(model);
      // Stat still works, open does not: a revoked sandbox grant or
      // shared-storage permission looks like this. It is not "no model".
      Process.runSync('chmod', ['000', model.path]);
      addTearDown(() => Process.runSync('chmod', ['644', model.path]));

      final restarted = await restart();
      final spec = restarted.activeInferenceModel as InferenceModelSpec?;

      expect(spec, isNotNull);
      expect(spec!.modelSource, FileSource(model.path));
      expect(await restarted.isModelInstalled(spec), isTrue);
    }, skip: Platform.isWindows ? 'POSIX permissions' : false);

    test('an uninstalled fromFile model is not restored', () async {
      final model = userFile('picked-model.task', _modelBytes);
      await installTask(model);
      // Drops the record and keeps the app's file.
      await FlutterEdgeAi.uninstallModel('picked-model.task');
      // Releases up to 2.5.2 kept the identity: the missing record alone
      // keeps the model from being restored.
      await writeInferenceIdentity('picked-model.task', FileSource(model.path));

      expect((await restart()).activeInferenceModel, isNull);
      expect(model.existsSync(), isTrue);
    });

    test(
      'an uninstalled fromFile model in core\'s directory is not restored',
      () async {
        // The app's file stays at core's own path, so only the missing record
        // says the model is gone.
        final model = await coreDirFile('staged.task', _modelBytes);
        await installTask(model);
        await FlutterEdgeAi.uninstallModel('staged.task');
        // The identity an older release kept, as above.
        await writeInferenceIdentity('staged.task', FileSource(model.path));

        expect((await restart()).activeInferenceModel, isNull);
        expect(model.existsSync(), isTrue);
      },
    );

    test('a downloaded model is restored from core\'s directory', () async {
      final file = await coreDirFile('downloaded.task', _modelBytes);
      final source = NetworkSource('https://example.com/downloaded.task');
      await saveRecord('downloaded.task', source);
      await writeInferenceIdentity('downloaded.task', source);

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.modelSource, FileSource(file.path));
    });

    test('an identity naming core\'s own copy of the name is not followed; the '
        'file\'s record decides', () async {
      // A re-activated restored spec can carry core's copy as its source,
      // and that copy can be another model's file of the name now.
      final copy = await coreDirFile('gemma.task', _modelBytes);
      final picked = userFile('gemma.task', _modelBytes);
      await installedInPlace('gemma.task', picked, repo.ModelType.inference);
      await writeInferenceIdentity('gemma.task', FileSource(copy.path));

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.modelSource, FileSource(picked.path));
    });

    test('a file with the same name elsewhere does not stand in for a '
        'fromFile model that is gone', () async {
      final model = userFile('picked-model.task', _modelBytes);
      await installTask(model);
      model.deleteSync();
      // Core's directory, and the Documents core used on desktop before
      // 0.15.1: neither file is the one the app installed.
      await coreDirFile('picked-model.task', _modelBytes);
      File('${fakeDocuments.path}/picked-model.task')
          .writeAsBytesSync(_modelBytes);

      expect((await restart()).activeInferenceModel, isNull);
    });
  });

  group('stt restore', () {
    test('a fromFile model and tokenizer are active and installed after a '
        'restart', () async {
      final model = userFile('picked-stt.tflite', _modelBytes);
      final tokenizer = userFile('tokenizer.json', _tokenizerBytes);
      await installStt(model, tokenizer);

      final restarted = await restart();

      final spec = restarted.activeSttModel as SttModelSpec?;
      expect(spec, isNotNull, reason: 'both files are still there');
      expect(spec!.modelSource, FileSource(model.path));
      expect(spec.tokenizerSource, FileSource(tokenizer.path));
      expect(await restarted.isModelInstalled(spec), isTrue);
    });

    test('an uninstalled fromFile model is not restored', () async {
      final model = userFile('picked-stt.tflite', _modelBytes);
      final tokenizer = userFile('tokenizer.json', _tokenizerBytes);
      final spec = await installStt(model, tokenizer);
      // A process killed between deleteModel and clearActiveSttIdentity.
      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(spec);

      expect((await restart()).activeSttModel, isNull);
    });

    test('an app\'s tokenizer named the old way is used in place, not '
        'renamed, and is installed under its new name', () async {
      // Releases before the tokenizer names were namespaced recorded the plain
      // name. Migrating renames core's copy — never a file the app owns; only
      // its record and registration move to the new name.
      final model = await coreDirFile('picked-stt.tflite', _modelBytes);
      final tokenizer = await coreDirFile('tokenizer.json', _tokenizerBytes);
      await installedInPlace('picked-stt.tflite', model, repo.ModelType.stt);
      await installedInPlace('tokenizer.json', tokenizer, repo.ModelType.stt);
      await writeLegacySttIdentity();

      final restarted = await restart();
      final spec = restarted.activeSttModel as SttModelSpec?;

      expect(tokenizer.existsSync(), isTrue, reason: 'not renamed');
      expect(spec, isNotNull);
      expect(spec!.tokenizerSource, FileSource(tokenizer.path));
      expect(await restarted.isModelInstalled(spec), isTrue);
      final registry = ServiceRegistry.instance.protectedFilesRegistry;
      expect(
        await registry.getExternalPath('picked-stt__tokenizer.json'),
        tokenizer.path,
      );
      await expectForgotten('tokenizer.json');

      await restarted.deleteModel(spec);

      expect(tokenizer.existsSync(), isTrue);
      final repository = ServiceRegistry.instance.modelRepository;
      expect(await repository.isInstalled('tokenizer.json'), isFalse);
      expect(
        await repository.isInstalled('picked-stt__tokenizer.json'),
        isFalse,
      );
      await expectForgotten('picked-stt__tokenizer.json');
    });

    test('a downloaded tokenizer migrated to its new name is still core\'s: '
        'an uninstall deletes it', () async {
      final source = NetworkSource('https://example.com/stt');
      await coreDirFile('picked-stt.tflite', _modelBytes);
      await coreDirFile('tokenizer.json', _tokenizerBytes);
      await saveRecord('picked-stt.tflite', source, type: repo.ModelType.stt);
      await saveRecord('tokenizer.json', source, type: repo.ModelType.stt);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        PreferencesKeys.activeSttFilename,
        'picked-stt.tflite',
      );
      await prefs.setString(
        PreferencesKeys.activeSttTokenizerFilename,
        'tokenizer.json',
      );
      await prefs.setString(
        PreferencesKeys.activeSttModelType,
        SttModelType.moonshine.name,
      );
      final restarted = await restart();
      final spec = restarted.activeSttModel as SttModelSpec?;
      expect(spec, isNotNull, reason: 'migrated and restored');
      final migrated = File((spec!.tokenizerSource as FileSource).path);
      expect(migrated.existsSync(), isTrue);

      await restarted.deleteModel(spec);

      expect(migrated.existsSync(), isFalse);
    });

    test(
      'a tokenizer with no record is neither renamed nor restored',
      () async {
        final model = await coreDirFile('picked-stt.tflite', _modelBytes);
        final tokenizer = await coreDirFile('tokenizer.json', _tokenizerBytes);
        // The model is installed; only the tokenizer's record is gone.
        await installedInPlace('picked-stt.tflite', model, repo.ModelType.stt);
        await writeLegacySttIdentity();

        final restarted = await restart();

        expect(restarted.activeSttModel, isNull);
        expect(tokenizer.existsSync(), isTrue, reason: 'not renamed');
        expect(
          await ServiceRegistry.instance.modelRepository.loadModel(
            'picked-stt__tokenizer.json',
          ),
          isNull,
        );
      },
    );

    test('a migration an earlier launch left half done is finished without '
        'rewriting its record', () async {
      // The record was copied to the new name; the old one and the persisted
      // name were not changed yet.
      final source = NetworkSource('https://example.com/stt');
      await coreDirFile('picked-stt.tflite', _modelBytes);
      final tokenizer = await coreDirFile(
        'picked-stt__tokenizer.json',
        _tokenizerBytes,
      );
      await saveRecord('picked-stt.tflite', source, type: repo.ModelType.stt);
      await saveRecord('tokenizer.json', source, type: repo.ModelType.stt);
      await saveRecord(
        'picked-stt__tokenizer.json',
        source,
        type: repo.ModelType.stt,
      );
      await writeLegacySttIdentity();

      final spec = (await restart()).activeSttModel as SttModelSpec?;

      expect(spec?.tokenizerSource, FileSource(tokenizer.path));
      final repository = ServiceRegistry.instance.modelRepository;
      expect(
        (await repository.loadModel('picked-stt__tokenizer.json'))?.source,
        source,
        reason: 'core\'s download stays core\'s',
      );
      expect(await repository.isInstalled('tokenizer.json'), isFalse);
      expect(
        (await SharedPreferences.getInstance()).getString(
          PreferencesKeys.activeSttTokenizerFilename,
        ),
        'picked-stt__tokenizer.json',
      );
    });

    test('a newer install under the new name is not overwritten by the old '
        'record', () async {
      // The app's old tokenizer is still recorded under the plain name; a
      // newer download of this model was installed under the new name and
      // the app stopped before activating it.
      final appTokenizer = userFile('tokenizer.json', _tokenizerBytes);
      await installedInPlace(
        'tokenizer.json',
        appTokenizer,
        repo.ModelType.stt,
      );
      final download = NetworkSource('https://example.com/stt-v2');
      await coreDirFile('picked-stt.tflite', _modelBytes);
      final newer = await coreDirFile(
        'picked-stt__tokenizer.json',
        _tokenizerBytes,
      );
      await saveRecord('picked-stt.tflite', download, type: repo.ModelType.stt);
      await saveRecord(
        'picked-stt__tokenizer.json',
        download,
        type: repo.ModelType.stt,
      );
      await writeLegacySttIdentity();

      final spec = (await restart()).activeSttModel as SttModelSpec?;

      expect(spec?.tokenizerSource, FileSource(newer.path));
      final repository = ServiceRegistry.instance.modelRepository;
      expect(
        (await repository.loadModel('picked-stt__tokenizer.json'))?.source,
        download,
      );
      expect(
        (await repository.loadModel('tokenizer.json'))?.source,
        FileSource(appTokenizer.path),
        reason: 'the older install\'s record is not this migration\'s',
      );
    });
  });

  group('embedding restore', () {
    test('a tokenizer the app installed before the names were namespaced is '
        'used in place, on this launch and the next', () async {
      final model = await coreDirFile('embedder.tflite', _modelBytes);
      final tokenizer = await coreDirFile(
        'sentencepiece.model',
        _tokenizerBytes,
      );
      await installedInPlace(
        'embedder.tflite',
        model,
        repo.ModelType.embedding,
      );
      await installedInPlace(
        'sentencepiece.model',
        tokenizer,
        repo.ModelType.embedding,
      );
      // The per-field identity releases before the one-key record wrote.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        PreferencesKeys.activeEmbeddingFilename,
        'embedder.tflite',
      );
      await prefs.setString(
        PreferencesKeys.activeEmbeddingTokenizerFilename,
        'sentencepiece.model',
      );
      await prefs.setString(
        PreferencesKeys.activeEmbeddingSource,
        FileSource(model.path).encode(),
      );
      await prefs.setString(
        PreferencesKeys.activeEmbeddingTokenizerSource,
        FileSource(tokenizer.path).encode(),
      );

      final first =
          (await restart()).activeEmbeddingModel as EmbeddingModelSpec?;

      expect(tokenizer.existsSync(), isTrue, reason: 'not renamed');
      expect(first?.tokenizerSource, FileSource(tokenizer.path));

      final next =
          (await restart()).activeEmbeddingModel as EmbeddingModelSpec?;

      expect(next?.modelSource, FileSource(model.path));
      expect(next?.tokenizerSource, FileSource(tokenizer.path));
    });

    test('a legacy embedder whose records are gone is not restored', () async {
      // An older release's per-field identity, its files still in core's
      // directory, its records gone: an uninstall that kept the files.
      await coreDirFile('embedder.tflite', _modelBytes);
      await coreDirFile('embedder__sentencepiece.model', _tokenizerBytes);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        PreferencesKeys.activeEmbeddingFilename,
        'embedder.tflite',
      );
      await prefs.setString(
        PreferencesKeys.activeEmbeddingTokenizerFilename,
        'embedder__sentencepiece.model',
      );

      expect((await restart()).activeEmbeddingModel, isNull);
    });

    test('an uninstalled fromFile embedder is not restored', () async {
      final model = userFile('embedder.tflite', _modelBytes);
      final tokenizer = userFile('sentencepiece.model', _tokenizerBytes);
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromFile(model.path)
          .tokenizerFromFile(tokenizer.path)
          .install();
      // A process killed between deleteModel and clearActiveEmbeddingIdentity.
      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(
        installation.spec,
      );

      expect((await restart()).activeEmbeddingModel, isNull);
    });

    test('the identity\'s picks are followed while their files are there, '
        'whatever the records of the names say now', () async {
      File pickedIn(String dir, String name, Uint8List bytes) =>
          File('${userDir.path}/$dir/$name')
            ..createSync(recursive: true)
            ..writeAsBytesSync(bytes);
      final model = pickedIn('old', 'embedder.tflite', _modelBytes);
      final tokenizer = pickedIn('old', 'sentencepiece.model', _tokenizerBytes);
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromFile(model.path)
          .tokenizerFromFile(tokenizer.path)
          .install();
      // Another role's pick of the names repoints their records.
      final [modelFile, tokenizerFile] = installation.spec.files;
      await saveRecord(
        modelFile.filename,
        FileSource(pickedIn('new', 'embedder.tflite', _modelBytes).path),
        type: repo.ModelType.embedding,
      );
      await saveRecord(
        tokenizerFile.filename,
        FileSource(
          pickedIn('new', 'sentencepiece.model', _tokenizerBytes).path,
        ),
        type: repo.ModelType.embedding,
      );

      final spec =
          (await restart()).activeEmbeddingModel as EmbeddingModelSpec?;

      expect(spec?.modelSource, FileSource(model.path));
      expect(spec?.tokenizerSource, FileSource(tokenizer.path));
    });
  });

  group('tts restore', () {
    /// A bundle of [type] in core's directory, and its active identity.
    Future<List<String>> placeBundle(TtsModelType type) async {
      final names = [
        for (final fn in type.manifest) FileNameUtils.namespaced(type.name, fn),
      ];
      for (final name in names) {
        await coreDirFile(name, _tokenizerBytes);
      }
      await ActiveIdentityStore.write(
        await SharedPreferences.getInstance(),
        ActiveIdentityKind.tts,
        {
          PreferencesKeys.activeTtsName: 'voice',
          PreferencesKeys.activeTtsModelType: type.name,
        },
      );
      return names;
    }

    test('a downloaded bundle is restored', () async {
      final type = TtsModelType.values.first;
      for (final name in await placeBundle(type)) {
        await saveRecord(
          name,
          NetworkSource('https://example.com/$name'),
          type: repo.ModelType.tts,
        );
      }

      expect((await restart()).activeTtsModel, isNotNull);
    });

    test('a bundle whose records are gone is not restored', () async {
      await placeBundle(TtsModelType.values.first);

      expect((await restart()).activeTtsModel, isNull);
    });
  });

  group('a file picked anew under the same name', () {
    File pickedIn(String dir, String name, Uint8List bytes) =>
        File('${userDir.path}/$dir/$name')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes);

    /// Installs [model] with [lora] and returns the LoRA's record name.
    Future<String> installWithLora(File model, File lora) async {
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromFile(model.path).withLoraFromFile(lora.path).install();
      return installation.spec.files[1].filename;
    }

    test('is the inference model after a restart, not the old one', () async {
      final old = pickedIn('old', 'picked-model.task', _modelBytes);
      final picked = pickedIn('new', 'picked-model.task', _modelBytes);
      await installTask(old);
      await installTask(picked);

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.modelSource, FileSource(picked.path));
    });

    test('is the STT model after a restart', () async {
      await installStt(
        pickedIn('old', 'picked-stt.tflite', _modelBytes),
        pickedIn('old', 'tokenizer.json', _tokenizerBytes),
      );
      final model = pickedIn('new', 'picked-stt.tflite', _modelBytes);
      final tokenizer = pickedIn('new', 'tokenizer.json', _tokenizerBytes);
      await installStt(model, tokenizer);

      final spec = (await restart()).activeSttModel as SttModelSpec?;

      expect(spec?.modelSource, FileSource(model.path));
      expect(spec?.tokenizerSource, FileSource(tokenizer.path));
    });

    test('is the embedder after a restart', () async {
      Future<void> install(File model, File tokenizer) =>
          FlutterEdgeAi.installEmbedder()
              .modelFromFile(model.path)
              .tokenizerFromFile(tokenizer.path)
              .install();
      await install(
        pickedIn('old', 'embedder.tflite', _modelBytes),
        pickedIn('old', 'sentencepiece.model', _tokenizerBytes),
      );
      final model = pickedIn('new', 'embedder.tflite', _modelBytes);
      final tokenizer = pickedIn('new', 'sentencepiece.model', _tokenizerBytes);
      await install(model, tokenizer);

      final spec =
          (await restart()).activeEmbeddingModel as EmbeddingModelSpec?;

      expect(spec?.modelSource, FileSource(model.path));
      expect(spec?.tokenizerSource, FileSource(tokenizer.path));
    });

    test(
      'through ensureModelReadyFromSpec is the model after a restart',
      () async {
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        Future<void> ready(File model) => manager.ensureModelReadyFromSpec(
          InferenceModelSpec(
            name: 'picked-model',
            modelSource: FileSource(model.path),
            modelType: ModelType.gemmaIt,
          ),
        );
        await ready(pickedIn('old', 'picked-model.task', _modelBytes));
        final picked = pickedIn('new', 'picked-model.task', _modelBytes);

        await ready(picked);

        final spec =
            (await restart()).activeInferenceModel as InferenceModelSpec?;
        expect(spec?.modelSource, FileSource(picked.path));
      },
    );

    test('leaves the LoRA installed with the model alone', () async {
      final lora = pickedIn('lora', 'adapter.bin', _tokenizerBytes);
      final loraId = await installWithLora(
        pickedIn('old', 'picked-model.task', _modelBytes),
        lora,
      );
      // Installed again, the record would take the new size.
      lora.writeAsBytesSync(Uint8List(_tokenizerBytes.length * 2));

      await installWithLora(
        pickedIn('new', 'picked-model.task', _modelBytes),
        lora,
      );

      final record = await ServiceRegistry.instance.modelRepository.loadModel(
        loraId,
      );
      expect(record?.sizeBytes, _tokenizerBytes.length);
    });

    test('is the LoRA, when only the LoRA is picked anew', () async {
      final model = pickedIn('model', 'picked-model.task', _modelBytes);
      await installWithLora(
        model,
        pickedIn('old', 'adapter.bin', _tokenizerBytes),
      );
      final lora = pickedIn('new', 'adapter.bin', _tokenizerBytes);

      final loraId = await installWithLora(model, lora);

      final record = await ServiceRegistry.instance.modelRepository.loadModel(
        loraId,
      );
      expect(record?.source, FileSource(lora.path));
    });

    test('replaces core\'s download, which is deleted', () async {
      final download = await coreDirFile('picked-model.task', _modelBytes);
      await saveRecord(
        'picked-model.task',
        NetworkSource('https://example.com/picked-model.task'),
      );
      final picked = pickedIn('new', 'picked-model.task', _modelBytes);

      await installTask(picked);

      expect(download.existsSync(), isFalse, reason: 'nothing else frees it');
      expect(picked.existsSync(), isTrue);
      expect(
        (await ServiceRegistry.instance.modelRepository.loadModel(
          'picked-model.task',
        ))?.source,
        FileSource(picked.path),
      );
    });

    test(
      'replaces the STT and embedder downloads, which are deleted',
      () async {
        Future<List<File>> downloaded(
          List<String> names,
          repo.ModelType type,
        ) => Future.wait([
          for (final name in names)
            () async {
              final file = await coreDirFile(name, _modelBytes);
              await saveRecord(
                name,
                NetworkSource('https://example.com/$name'),
                type: type,
              );
              return file;
            }(),
        ]);
        final copies = [
          ...await downloaded([
            'picked-stt.tflite',
            'picked-stt__tokenizer.json',
          ], repo.ModelType.stt),
          ...await downloaded([
            'embedder.tflite',
            'embedder__sentencepiece.model',
          ], repo.ModelType.embedding),
        ];

        await installStt(
          pickedIn('new', 'picked-stt.tflite', _modelBytes),
          pickedIn('new', 'tokenizer.json', _tokenizerBytes),
        );
        await FlutterEdgeAi.installEmbedder()
            .modelFromFile(pickedIn('new', 'embedder.tflite', _modelBytes).path)
            .tokenizerFromFile(
              pickedIn('new', 'sentencepiece.model', _tokenizerBytes).path,
            )
            .install();

        for (final copy in copies) {
          expect(copy.existsSync(), isFalse, reason: copy.path);
        }
      },
    );

    test('replaces a downloaded LoRA, which is deleted', () async {
      final model = pickedIn('model', 'picked-model.task', _modelBytes);
      final loraId = await installWithLora(
        model,
        pickedIn('old', 'adapter.bin', _tokenizerBytes),
      );
      final download = await coreDirFile(loraId, _tokenizerBytes);
      await saveRecord(loraId, NetworkSource('https://example.com/a.bin'));

      await installWithLora(
        model,
        pickedIn('new', 'adapter.bin', _tokenizerBytes),
      );

      expect(download.existsSync(), isFalse);
    });

    test('keeps core\'s download when the app picks that very file', () async {
      final download = await coreDirFile('picked-model.task', _modelBytes);
      await saveRecord(
        'picked-model.task',
        NetworkSource('https://example.com/picked-model.task'),
      );

      await installTask(download);

      expect(download.existsSync(), isTrue);
      expect(
        (await ServiceRegistry.instance.modelRepository.loadModel(
          'picked-model.task',
        ))?.source,
        isA<NetworkSource>(),
        reason: 'core\'s copy handed back stays core\'s',
      );
    });

    test('at the same path, after the file is gone, says so', () async {
      final picked = pickedIn('old', 'picked-model.task', _modelBytes);
      await installTask(picked);
      picked.deleteSync();

      await expectLater(installTask(picked), throwsA(anything));
    });
  });

  // Two roles can pick two files of one name: an ORT-GenAI LLM folder and a
  // Whisper folder both load from `genai_config.json`. The record of the name
  // is the last pick; each role's active identity names its own. A restart
  // restores each model from the file its identity picked (rule R, #1106).
  group('two roles pick files of one name', () {
    /// What [body] says through `debugPrint`, where restore notices go.
    Future<List<String>> noticesOf(Future<void> Function() body) async {
      final said = <String>[];
      final sink = debugPrint;
      debugPrint = (message, {wrapWidth}) => said.add(message ?? '');
      try {
        await body();
      } finally {
        debugPrint = sink;
      }
      return said;
    }

    File pickedIn(String dir, String name, Uint8List bytes) =>
        File('${userDir.path}/$dir/$name')
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes);

    Future<void> installLlm(File config) => FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
    ).fromFile(config.path).install();

    Future<void> installWhisper(File config, File tokenizer) =>
        FlutterEdgeAi.installStt()
            .modelFromFile(config.path)
            .tokenizerFromFile(tokenizer.path)
            .ofType(SttModelType.whisper)
            .install();

    Future<String?> recordedPath(String name) async =>
        switch ((await ServiceRegistry.instance.modelRepository.loadModel(name))
            ?.source) {
          FileSource(:final path) => path,
          _ => null,
        };

    for (final llmFirst in [true, false]) {
      test('an LLM folder and a Whisper folder are each restored from their '
          'own (${llmFirst ? 'LLM' : 'Whisper'} first)', () async {
        final llm = pickedIn('qwen', 'genai_config.json', _tokenizerBytes);
        final whisper = pickedIn(
          'whisper',
          'genai_config.json',
          _tokenizerBytes,
        );
        final tokenizer = pickedIn(
          'whisper',
          'tokenizer.json',
          _tokenizerBytes,
        );
        if (llmFirst) {
          await installLlm(llm);
          await installWhisper(whisper, tokenizer);
        } else {
          await installWhisper(whisper, tokenizer);
          await installLlm(llm);
        }
        // What the current release leaves: the record names the last pick.
        expect(
          await recordedPath('genai_config.json'),
          llmFirst ? whisper.path : llm.path,
        );

        final restarted = await restart();

        final inference = restarted.activeInferenceModel as InferenceModelSpec?;
        final stt = restarted.activeSttModel as SttModelSpec?;
        expect(inference?.modelSource, FileSource(llm.path));
        expect(stt?.modelSource, FileSource(whisper.path));
        expect(stt?.tokenizerSource, FileSource(tokenizer.path));
      });
    }

    test('an LLM and an embedder of one file name are each restored from '
        'their own', () async {
      final llm = pickedIn('llm', 'model.tflite', _modelBytes);
      final embedder = pickedIn('embedder', 'model.tflite', _modelBytes);
      final tokenizer = pickedIn(
        'embedder',
        'sentencepiece.model',
        _tokenizerBytes,
      );
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromFile(llm.path).install();
      await FlutterEdgeAi.installEmbedder()
          .modelFromFile(embedder.path)
          .tokenizerFromFile(tokenizer.path)
          .install();

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(llm.path),
      );
      final restoredEmbedder =
          restarted.activeEmbeddingModel as EmbeddingModelSpec?;
      expect(restoredEmbedder?.modelSource, FileSource(embedder.path));
      expect(restoredEmbedder?.tokenizerSource, FileSource(tokenizer.path));
    });

    for (final embedderFirst in [true, false]) {
      test('an embedder and a decision model of one file name are each '
          'restored from their own '
          '(${embedderFirst ? 'embedder' : 'decision model'} first)', () async {
        final embedder = pickedIn('embedder', 'model.litertlm', _modelBytes);
        final decision = pickedIn('decision', 'model.litertlm', _modelBytes);
        DecisionModelRegistry.instance.registerAll([CatalogDecisionProvider()]);
        addTearDown(DecisionModelRegistry.instance.reset);
        Future<void> installEmbedder() => FlutterEdgeAi.installEmbedder()
            .modelFromFile(embedder.path)
            .install();
        Future<void> installDecision() => FlutterEdgeAi.installDecisionModel()
            .fromFile(decision.path)
            .install();
        if (embedderFirst) {
          await installEmbedder();
          await installDecision();
        } else {
          await installDecision();
          await installEmbedder();
        }

        final restarted = await restart();

        expect(
          (restarted.activeEmbeddingModel as EmbeddingModelSpec?)?.modelSource,
          FileSource(embedder.path),
        );
        expect(
          (restarted.activeDecisionModel as DecisionModelSpec?)
              ?.files
              .single
              .source,
          FileSource(decision.path),
        );
      });
    }

    test('an LLM and an image generator of one file name are each restored '
        'from their own', () async {
      ImageGeneratorRegistry.instance.registerAll([
        CatalogImageGeneratorProvider(),
      ]);
      addTearDown(ImageGeneratorRegistry.instance.reset);
      final image = pickedIn('image', 'model.gguf', _modelBytes);
      final llm = pickedIn('llm', 'model.gguf', _modelBytes);
      await FlutterEdgeAi.installImageGenerator()
          .fromFile(image.path)
          .install();
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.gguf,
      ).fromFile(llm.path).install();

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(llm.path),
      );
      expect(
        (restarted.activeImageGenModel as ImageGenModelSpec?)
            ?.files
            .single
            .source,
        FileSource(image.path),
      );
    });

    test('a pick whose file is gone is not restored, and the other role\'s '
        'file of the name does not stand in for it', () async {
      final llm = pickedIn('qwen', 'genai_config.json', _tokenizerBytes);
      final whisper = pickedIn('whisper', 'genai_config.json', _tokenizerBytes);
      await installLlm(llm);
      await installWhisper(
        whisper,
        pickedIn('whisper', 'tokenizer.json', _tokenizerBytes),
      );
      llm.deleteSync();

      late MobileModelManager restarted;
      final said = await noticesOf(() async => restarted = await restart());

      expect(restarted.activeInferenceModel, isNull);
      expect(
        said,
        contains(
          allOf(contains('not on disk at ${llm.path}'), contains('picked')),
        ),
      );
      expect(
        (restarted.activeSttModel as SttModelSpec?)?.modelSource,
        FileSource(whisper.path),
      );
    });

    test(
      'the name both share is not uninstalled under the other role\'s '
      'model; that role\'s own uninstall leaves the first restorable',
      () async {
        final llm = pickedIn('qwen', 'genai_config.json', _tokenizerBytes);
        final whisper = pickedIn(
          'whisper',
          'genai_config.json',
          _tokenizerBytes,
        );
        await installLlm(llm);
        await installWhisper(
          whisper,
          pickedIn('whisper', 'tokenizer.json', _tokenizerBytes),
        );

        await expectLater(
          FlutterEdgeAi.uninstallModel('genai_config.json'),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('uninstallStt'),
            ),
          ),
        );
        await FlutterEdgeAi.uninstallStt();

        final restarted = await restart();
        expect(
          (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
          FileSource(llm.path),
        );
        expect(restarted.activeSttModel, isNull);
        expect(llm.existsSync() && whisper.existsSync(), isTrue);
      },
    );

    test('per-field identity keys of a release before 2.1.1 are not '
        'followed: the record decides', () async {
      // Written one by one, those keys can pair one model's file name with
      // another model's source.
      final picked = pickedIn('old', 'gemma.task', _modelBytes);
      final recorded = pickedIn('new', 'gemma.task', _modelBytes);
      await installedInPlace('gemma.task', recorded, repo.ModelType.inference);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        PreferencesKeys.activeInferenceModelType,
        ModelType.gemmaIt.name,
      );
      await prefs.setString(
        PreferencesKeys.activeInferenceFileType,
        ModelFileType.task.name,
      );
      await prefs.setString(
        PreferencesKeys.activeInferenceFilename,
        'gemma.task',
      );
      await prefs.setString(
        PreferencesKeys.activeInferenceSource,
        FileSource(picked.path).encode(),
      );

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.modelSource, FileSource(recorded.path));
    });

    test('the STT tokenizer follows its identity too', () async {
      final whisper = pickedIn('whisper', 'genai_config.json', _tokenizerBytes);
      final tokenizer = pickedIn('whisper', 'tokenizer.json', _tokenizerBytes);
      await installWhisper(whisper, tokenizer);
      final spec =
          (await ServiceRegistry.instance.modelRepository.listInstalled())
              .firstWhere((r) => r.id.endsWith('tokenizer.json'));
      await saveRecord(
        spec.id,
        FileSource(pickedIn('other', 'tokenizer.json', _tokenizerBytes).path),
        type: repo.ModelType.stt,
      );

      final stt = (await restart()).activeSttModel as SttModelSpec?;

      expect(stt?.tokenizerSource, FileSource(tokenizer.path));
    });

    test('the LoRA follows its identity too', () async {
      final model = pickedIn('model', 'picked-model.task', _modelBytes);
      final lora = pickedIn('lora', 'adapter.bin', _tokenizerBytes);
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ).fromFile(model.path).withLoraFromFile(lora.path).install();
      await saveRecord(
        installation.spec.files[1].filename,
        FileSource(pickedIn('other', 'adapter.bin', _tokenizerBytes).path),
      );

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.loraSource, FileSource(lora.path));
    });

    /// Rewrites the one-key identity of [kind] as the per-field keys a
    /// release before 2.1.1 wrote.
    Future<void> asPerFieldKeys(ActiveIdentityKind kind) async {
      final prefs = await SharedPreferences.getInstance();
      final fields = ActiveIdentityStore.read(prefs, kind)!;
      await prefs.remove(kind.key);
      for (final MapEntry(:key, :value) in fields.entries) {
        await prefs.setString(key, value);
      }
    }

    Future<Map<String, Object?>> storedData() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return {for (final key in prefs.getKeys()) key: prefs.get(key)};
    }

    test('a pick at core\'s copy that is set aside says so, naming both '
        'files', () async {
      final copy = await coreDirFile('gemma.task', _modelBytes);
      final recorded = pickedIn('new', 'gemma.task', _modelBytes);
      await installedInPlace('gemma.task', recorded, repo.ModelType.inference);
      await writeInferenceIdentity('gemma.task', FileSource(copy.path));

      final said = await noticesOf(restart);

      expect(
        said,
        contains(
          allOf(
            contains('is, or may be, core\'s own copy'),
            contains(copy.path),
            contains(recorded.path),
          ),
        ),
      );
    });

    test('a pick at core\'s copy whose record names that file, spelled '
        'another way, is restored without a notice', () async {
      // An app's own file at <Documents>/<name> on Android or iOS.
      final copy = await coreDirFile('gemma.task', _modelBytes);
      final link = Link('${userDir.path}/core')..createSync(copy.parent.path);
      await installedInPlace(
        'gemma.task',
        File('${link.path}/gemma.task'),
        repo.ModelType.inference,
      );
      await writeInferenceIdentity('gemma.task', FileSource(copy.path));

      InferenceModelSpec? spec;
      final said = await noticesOf(() async {
        spec = (await restart()).activeInferenceModel as InferenceModelSpec?;
      });

      expect(spec?.modelSource, FileSource('${link.path}/gemma.task'));
      expect(said, isNot(contains(contains('may be, core'))));
    });

    test('an identity source this release cannot read is named by its file '
        'and role, never printed', () async {
      final recorded = pickedIn('new', 'gemma.task', _modelBytes);
      await installedInPlace('gemma.task', recorded, repo.ModelType.inference);
      final prefs = await SharedPreferences.getInstance();
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.inference, {
        PreferencesKeys.activeInferenceModelType: ModelType.gemmaIt.name,
        PreferencesKeys.activeInferenceFileType: ModelFileType.task.name,
        PreferencesKeys.activeInferenceFilename: 'gemma.task',
        PreferencesKeys.activeInferenceSource:
            '{"kind":"later","url":"https://a.example/m?token=SECRET"}',
      });

      InferenceModelSpec? spec;
      final said = await noticesOf(() async {
        spec = (await restart()).activeInferenceModel as InferenceModelSpec?;
      });

      expect(spec?.modelSource, FileSource(recorded.path));
      expect(
        said,
        contains(
          allOf(
            contains('active inference restore'),
            contains('gemma.task'),
            contains('cannot be read'),
          ),
        ),
      );
      expect(said, isNot(contains(contains('SECRET'))));
    });

    const secret = '{"kind":"later","url":"https://a.example/m?token=SECRET"}';

    /// Replaces the source field [sourceKey] of [kind]'s stored identity
    /// with one this release cannot read; returns the file name the
    /// identity stores under [filenameKey].
    Future<String> unreadableSource(
      ActiveIdentityKind kind,
      String sourceKey,
      String filenameKey,
    ) async {
      final prefs = await SharedPreferences.getInstance();
      final fields = Map.of(ActiveIdentityStore.read(prefs, kind)!);
      expect(fields, contains(sourceKey));
      fields[sourceKey] = secret;
      await ActiveIdentityStore.write(prefs, kind, fields);
      return fields[filenameKey]!;
    }

    for (final (role, label, install, kind, sourceKey, filenameKey, says) in [
      (
        'inference',
        'an LLM',
        () => installTask(pickedIn('m', 'picked-model.task', _modelBytes)),
        ActiveIdentityKind.inference,
        PreferencesKeys.activeInferenceSource,
        PreferencesKeys.activeInferenceFilename,
        'cannot be read',
      ),
      (
        'inference',
        'a LoRA',
        () =>
            FlutterEdgeAi.installModel(
                  modelType: ModelType.gemmaIt,
                  fileType: ModelFileType.task,
                )
                .fromFile(pickedIn('m', 'picked-model.task', _modelBytes).path)
                .withLoraFromFile(
                  pickedIn('l', 'adapter.bin', _tokenizerBytes).path,
                )
                .install(),
        ActiveIdentityKind.inference,
        PreferencesKeys.activeInferenceLoraSource,
        PreferencesKeys.activeInferenceLoraFilename,
        'cannot be read',
      ),
      (
        'STT',
        'an STT model',
        () => installStt(
          pickedIn('s', 'picked-stt.tflite', _modelBytes),
          pickedIn('s', 'tokenizer.json', _tokenizerBytes),
        ),
        ActiveIdentityKind.stt,
        PreferencesKeys.activeSttSource,
        PreferencesKeys.activeSttFilename,
        'stored source is not',
      ),
      (
        'STT',
        'an STT tokenizer',
        () => installStt(
          pickedIn('s', 'picked-stt.tflite', _modelBytes),
          pickedIn('s', 'tokenizer.json', _tokenizerBytes),
        ),
        ActiveIdentityKind.stt,
        PreferencesKeys.activeSttTokenizerSource,
        PreferencesKeys.activeSttTokenizerFilename,
        'cannot be read',
      ),
      (
        'decision',
        'a decision model',
        () async {
          DecisionModelRegistry.instance.registerAll([
            CatalogDecisionProvider(),
          ]);
          addTearDown(DecisionModelRegistry.instance.reset);
          await FlutterEdgeAi.installDecisionModel()
              .fromFile(pickedIn('d', 'model.litertlm', _modelBytes).path)
              .install();
        },
        ActiveIdentityKind.decision,
        PreferencesKeys.activeDecisionSource,
        PreferencesKeys.activeDecisionFilename,
        'cannot be read',
      ),
    ]) {
      test('$label source its identity stores unreadably is named by role and '
          'file, never printed', () async {
        await install();
        final file = await unreadableSource(kind, sourceKey, filenameKey);

        final said = await noticesOf(restart);

        expect(
          said,
          contains(
            allOf(
              contains('active $role restore'),
              contains(says == 'cannot be read' ? 'for $file $says' : file),
              contains(says),
            ),
          ),
        );
        expect(said, isNot(contains(contains('SECRET'))));
      });
    }

    test('an embedding or image generation identity that is not JSON is '
        'refused without printing it', () async {
      const stored =
          '{"name":"m","modelSource":"network|https://a.example/m?token=SECRET",}';
      final embedding = ActiveEmbeddingIdentityRecord.decode(stored).rejection;
      final imageGen = ActiveImageGenIdentityRecord.decode(stored).rejection;
      for (final rejection in [embedding, imageGen]) {
        expect(rejection, contains('not valid JSON'));
        expect(rejection, isNot(contains('SECRET')));
      }
      await (await SharedPreferences.getInstance()).setString(
        PreferencesKeys.activeImageGenIdentityRecord,
        stored,
      );

      final said = await noticesOf(restart);

      expect(said, contains(contains('active image generator restore')));
      expect(said, isNot(contains(contains('SECRET'))));
    });

    test('a schema version that is not a number is refused without printing '
        'it', () {
      const stored =
          '{"active":true,"name":"m","schemaVersion":'
          '{"modelSource":"network|https://a.example/m?token=SECRET"}}';
      for (final rejection in [
        ActiveEmbeddingIdentityRecord.decode(stored).rejection,
        ActiveImageGenIdentityRecord.decode(stored).rejection,
      ]) {
        expect(rejection, contains('schema version (not a number)'));
        expect(rejection, isNot(contains('SECRET')));
      }
    });

    test('decodeFailureForLog names the failure, never the value', () {
      expect(
        decodeFailureForLog(const FormatException('bad', 'SECRET', 3)),
        'it is not valid JSON at offset 3',
      );
      expect(
        decodeFailureForLog(const FormatException('SECRET')),
        'it is not valid JSON',
      );
      expect(
        decodeFailureForLog(StateError('SECRET')),
        'it could not be decoded (StateError)',
      );
    });

    test('a start changes nothing stored: no record, identity or '
        'registration', () async {
      final llm = pickedIn('qwen', 'genai_config.json', _tokenizerBytes);
      await installLlm(llm);
      await installWhisper(
        pickedIn('whisper', 'genai_config.json', _tokenizerBytes),
        pickedIn('whisper', 'tokenizer.json', _tokenizerBytes),
      );
      final before = await storedData();

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(llm.path),
      );
      expect(await storedData(), before);
    });

    test(
      'after the other role\'s uninstall the name\'s record still names '
      'that role\'s pick, and the first role is restored from its own',
      () async {
        final llm = pickedIn('qwen', 'genai_config.json', _tokenizerBytes);
        final whisper = pickedIn(
          'whisper',
          'genai_config.json',
          _tokenizerBytes,
        );
        await installLlm(llm);
        await installWhisper(
          whisper,
          pickedIn('whisper', 'tokenizer.json', _tokenizerBytes),
        );

        await FlutterEdgeAi.uninstallStt();

        expect(await recordedPath('genai_config.json'), whisper.path);
        expect(
          ((await restart()).activeInferenceModel as InferenceModelSpec?)
              ?.modelSource,
          FileSource(llm.path),
        );
      },
    );

    test('a start without a Documents directory (Linux without '
        'xdg-user-dirs) still restores each role\'s pick', () async {
      final llm = pickedIn('qwen', 'genai_config.json', _tokenizerBytes);
      final whisper = pickedIn('whisper', 'genai_config.json', _tokenizerBytes);
      await installLlm(llm);
      await installWhisper(
        whisper,
        pickedIn('whisper', 'tokenizer.json', _tokenizerBytes),
      );
      PathProviderPlatform.instance = _FixedPathProviderPlatform(
        documentsPath: null,
        appSupportPath: fakeAppSupport.path,
      );

      final restarted = await restart();

      expect(
        (restarted.activeInferenceModel as InferenceModelSpec?)?.modelSource,
        FileSource(llm.path),
      );
      expect(
        (restarted.activeSttModel as SttModelSpec?)?.modelSource,
        FileSource(whisper.path),
      );
    });

    test('an identity naming the copy a desktop release before 0.15.1 kept '
        'in Documents is not followed: the record decides', () async {
      final legacyCopy = File('${fakeDocuments.path}/gemma.task')
        ..writeAsBytesSync(_modelBytes);
      final recorded = pickedIn('new', 'gemma.task', _modelBytes);
      await installedInPlace('gemma.task', recorded, repo.ModelType.inference);
      await writeInferenceIdentity('gemma.task', FileSource(legacyCopy.path));

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.modelSource, FileSource(recorded.path));
    });

    test('an identity naming where core writes the name is not followed '
        'while only the earlier Documents holds a copy', () async {
      File('${fakeDocuments.path}/gemma.task').writeAsBytesSync(_modelBytes);
      final writeTarget = await ServiceRegistry.instance.fileSystemService
          .getWriteTargetPath('gemma.task');
      final recorded = pickedIn('new', 'gemma.task', _modelBytes);
      await installedInPlace('gemma.task', recorded, repo.ModelType.inference);
      await writeInferenceIdentity('gemma.task', FileSource(writeTarget));

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.modelSource, FileSource(recorded.path));
    });

    test('an identity naming core\'s copy through a link to core\'s directory '
        'is not followed: the record decides', () async {
      // Android's /data/user/0 and /data/data, iOS's /var and /private/var.
      final copy = await coreDirFile('gemma.task', _modelBytes);
      final link = Link('${userDir.path}/core')..createSync(copy.parent.path);
      final recorded = pickedIn('new', 'gemma.task', _modelBytes);
      await installedInPlace('gemma.task', recorded, repo.ModelType.inference);
      await writeInferenceIdentity(
        'gemma.task',
        FileSource('${link.path}/gemma.task'),
      );

      final spec =
          (await restart()).activeInferenceModel as InferenceModelSpec?;

      expect(spec?.modelSource, FileSource(recorded.path));
    });

    test('per-field STT identity keys of a release before 2.1.1 are not '
        'followed: the record decides', () async {
      final whisper = pickedIn('whisper', 'genai_config.json', _tokenizerBytes);
      await installWhisper(
        whisper,
        pickedIn('whisper', 'tokenizer.json', _tokenizerBytes),
      );
      await asPerFieldKeys(ActiveIdentityKind.stt);
      final recorded = pickedIn('other', 'genai_config.json', _tokenizerBytes);
      await saveRecord(
        'genai_config.json',
        FileSource(recorded.path),
        type: repo.ModelType.stt,
      );

      final stt = (await restart()).activeSttModel as SttModelSpec?;

      expect(stt?.modelSource, FileSource(recorded.path));
    });

    test('per-field decision identity keys of a release before 2.1.1 are not '
        'followed: the record decides', () async {
      DecisionModelRegistry.instance.registerAll([CatalogDecisionProvider()]);
      addTearDown(DecisionModelRegistry.instance.reset);
      final decision = pickedIn('decision', 'model.litertlm', _modelBytes);
      await FlutterEdgeAi.installDecisionModel()
          .fromFile(decision.path)
          .install();
      await asPerFieldKeys(ActiveIdentityKind.decision);
      final recorded = pickedIn('other', 'model.litertlm', _modelBytes);
      await saveRecord(
        'model.litertlm',
        FileSource(recorded.path),
        type: repo.ModelType.decision,
      );

      final restarted = await restart();

      expect(
        (restarted.activeDecisionModel as DecisionModelSpec?)
            ?.files
            .single
            .source,
        FileSource(recorded.path),
      );
    });

    test('per-field embedder keys that pair the file name with another '
        'model\'s source restore the recorded file, on this start and the '
        'next', () async {
      final model = pickedIn('mine', 'embedder.tflite', _modelBytes);
      final tokenizer = pickedIn(
        'mine',
        'sentencepiece.model',
        _tokenizerBytes,
      );
      final other = pickedIn('other', 'embedder.tflite', _modelBytes);
      final otherTokenizer = pickedIn(
        'other',
        'sentencepiece.model',
        _tokenizerBytes,
      );
      await installedInPlace(
        'embedder.tflite',
        model,
        repo.ModelType.embedding,
      );
      await installedInPlace(
        'sentencepiece.model',
        tokenizer,
        repo.ModelType.embedding,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        PreferencesKeys.activeEmbeddingFilename,
        'embedder.tflite',
      );
      await prefs.setString(
        PreferencesKeys.activeEmbeddingTokenizerFilename,
        'sentencepiece.model',
      );
      await prefs.setString(
        PreferencesKeys.activeEmbeddingSource,
        FileSource(other.path).encode(),
      );
      await prefs.setString(
        PreferencesKeys.activeEmbeddingTokenizerSource,
        FileSource(otherTokenizer.path).encode(),
      );

      for (final start in ['first', 'next']) {
        final spec =
            (await restart()).activeEmbeddingModel as EmbeddingModelSpec?;
        expect(spec?.modelSource, FileSource(model.path), reason: start);
        expect(
          spec?.tokenizerSource,
          FileSource(tokenizer.path),
          reason: start,
        );
        // The one-key identity the first start migrated to names the files
        // restored, not the per-field sources.
        final stored = ActiveEmbeddingIdentityRecord.decode(
          prefs.getString(PreferencesKeys.activeEmbeddingIdentityRecord)!,
        ).record!;
        expect(
          stored.modelSource,
          FileSource(model.path).encode(),
          reason: start,
        );
        expect(
          stored.tokenizerSource,
          FileSource(tokenizer.path).encode(),
          reason: start,
        );
      }
    });
  });

  group('storage cleanup', () {
    test('counts a .gguf file in core\'s directory', () async {
      // Protected, so the orphan scan inside getStorageInfo skips it without
      // asking the downloader, which does not answer on a test host. The
      // extension filter that would drop the file comes first either way.
      await coreDirFile('model.gguf', _modelBytes);

      final stats = await ModelFileSystemManager.getStorageInfo(
        protectedFiles: ['model.gguf'],
      );

      expect(stats.totalFiles, 1);
      expect(stats.totalSizeBytes, _modelBytes.length);
    });

    test(
      'never counts an installed app file in core\'s directory as an orphan',
      () async {
        // Its record has the namespaced name, the file keeps its own.
        final model = await coreDirFile('picked-stt.tflite', _modelBytes);
        final tokenizer = await coreDirFile('tokenizer.json', _tokenizerBytes);
        await installedInPlace('picked-stt.tflite', model, repo.ModelType.stt);
        await installedInPlace('tokenizer.json', tokenizer, repo.ModelType.stt);
        await writeLegacySttIdentity();
        final restarted = await restart();

        final orphans = await restarted.getOrphanedFiles();

        expect(orphans.map((orphan) => orphan.filename), isEmpty);
      },
      // An unprotected file reaches the downloader, which does not answer on
      // a test host: a regression shows up as this timeout.
      timeout: const Timeout(Duration(seconds: 10)),
    );
  });

  group('uninstall keeps the app\'s files and forgets them', () {
    test('an STT model uninstalled after a restart', () async {
      final model = userFile('picked-stt.tflite', _modelBytes);
      final tokenizer = userFile('tokenizer.json', _tokenizerBytes);
      final installed = await installStt(model, tokenizer);
      final restarted = await restart();
      final active = restarted.activeSttModel;
      expect(active, isNotNull);

      await restarted.deleteModel(active!);

      expect(model.existsSync(), isTrue);
      expect(tokenizer.existsSync(), isTrue);
      expect(await restarted.isModelInstalled(installed), isFalse);
      for (final file in installed.files) {
        await expectForgotten(file.filename);
      }
    });

    test('an embedder uninstalled in the same run', () async {
      final model = userFile('embedder.tflite', _modelBytes);
      final tokenizer = userFile('sentencepiece.model', _tokenizerBytes);
      final installation = await FlutterEdgeAi.installEmbedder()
          .modelFromFile(model.path)
          .tokenizerFromFile(tokenizer.path)
          .install();

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(
        installation.spec,
      );

      expect(model.existsSync(), isTrue);
      expect(tokenizer.existsSync(), isTrue);
      for (final file in installation.spec.files) {
        await expectForgotten(file.filename);
      }
    });

    test('a fromFile model through uninstallModel', () async {
      final model = userFile('picked-model.task', _modelBytes);
      await installTask(model);

      await FlutterEdgeAi.uninstallModel('picked-model.task');

      expect(model.existsSync(), isTrue);
      expect(
        await ServiceRegistry.instance.modelRepository.isInstalled(
          'picked-model.task',
        ),
        isFalse,
      );
      await expectForgotten('picked-model.task');
    });

    test(
      'an app\'s file in core\'s directory survives a repeated uninstall',
      () async {
        final model = await coreDirFile('staged.task', _modelBytes);
        await installTask(model);
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        final spec = manager.activeInferenceModel;
        expect(spec, isNotNull);

        await manager.deleteModel(spec!);
        // A retry, or the same call after a restart, finds no record.
        await manager.deleteModel(spec);

        expect(model.existsSync(), isTrue);
      },
    );

    test('core\'s download is deleted although an older uninstall left the '
        'name registered as the app\'s', () async {
      // Releases up to 2.2.0 never unregistered a fromFile install.
      final registry = ServiceRegistry.instance.protectedFilesRegistry;
      await registry.protect('model.task');
      await registry.registerExternalPath(
        'model.task',
        '${userDir.path}/model.task',
      );
      final download = await coreDirFile('model.task', _modelBytes);
      final source = NetworkSource('https://example.com/model.task');
      await saveRecord('model.task', source);

      await FlutterEdgeAiPlugin.instance.modelManager.deleteModel(
        InferenceModelSpec(
          name: 'model',
          modelSource: source,
          modelType: ModelType.gemmaIt,
        ),
      );

      expect(download.existsSync(), isFalse);
      await expectForgotten('model.task');
    });

    test('the file delete cleanups go through keeps the app\'s file and '
        'deletes core\'s', () async {
      // A replace-policy switch's task cleanup and the resume checker delete
      // through deleteModelFile; it decides by the record, like an uninstall.
      final appFile = await coreDirFile('picked-model.task', _modelBytes);
      await installTask(appFile);
      // Recorded in a container iOS has since moved; the file is here now.
      final moved = await coreDirFile('moved.task', _modelBytes);
      await saveRecord(
        'moved.task',
        FileSource('${userDir.path}/OldContainer/Documents/moved.task'),
      );
      final partial = await coreDirFile('partial.task', _modelBytes);

      for (final name in ['picked-model.task', 'moved.task', 'partial.task']) {
        await ModelFileSystemManager.deleteModelFile(name);
      }

      expect(appFile.existsSync(), isTrue);
      expect(moved.existsSync(), isTrue);
      expect(partial.existsSync(), isFalse);
    });
  });
}

/// PathProviderPlatform stub with fixed, distinct Documents and
/// ApplicationSupport paths.
class _FixedPathProviderPlatform extends PathProviderPlatform {
  _FixedPathProviderPlatform({
    required this.documentsPath,
    required this.appSupportPath,
  });

  final String? documentsPath;
  final String appSupportPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;

  @override
  Future<String?> getApplicationSupportPath() async => appSupportPath;

  @override
  Future<String?> getTemporaryPath() async => Directory.systemTemp.path;
}
