// Directory (ORT-GenAI) install: `installModel(fileType: onnx).fromHuggingFace(repo)`
// with a resolver that returns a multi-file `ResolvedHfModel` installs every
// file into a per-model subdirectory with its BARE leaf name, builds a directory
// InferenceModelSpec whose primary is genai_config.json, restores that spec on a
// cold relaunch, and cleans up the subdir on delete.
//
// Run: flutter test test/core/api/onnx_directory_install_test.dart

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/embedding/embedding_pass.dart';
import 'package:flutter_edge_ai/src/lifecycle/close_notifier.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show DirectoryBundleFile, InferenceModelSpec;
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/registry/hugging_face_resolver.dart';
import 'package:flutter_edge_ai/src/registry/hugging_face_resolver_registry.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart'
    show FileNameUtils;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show FlutterEdgeAiMobile, MobileModelManager;

import '../../support/installed_records.dart';
import '../../support/v2_test_root.dart';

const _modelId = 'org__repo__cpu';
const _dirModel = ResolvedHfModel(
  file: 'genai_config.json', // primary (bare leaf)
  url: 'https://huggingface.co/org/repo/resolve/main/cpu/genai_config.json',
  fileType: ModelFileType.onnx,
  family: ModelType.qwen3, // manifest declares the family
  directoryName: _modelId,
  files: [
    ResolvedHfFile(
      name: 'genai_config.json',
      url: 'https://huggingface.co/org/repo/resolve/main/cpu/genai_config.json',
    ),
    ResolvedHfFile(
      name: 'model.onnx',
      url: 'https://huggingface.co/org/repo/resolve/main/cpu/model.onnx',
    ),
    ResolvedHfFile(
      name: 'tokenizer.json',
      url: 'https://huggingface.co/org/repo/resolve/main/cpu/tokenizer.json',
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory fakeDocuments;
  late Directory fakeAppSupport;
  late _FixtureDownloadService download;

  setUp(() async {
    fakeDocuments = await Directory.systemTemp.createTemp('fg_onnx_docs_');
    fakeAppSupport = await Directory.systemTemp.createTemp('fg_onnx_support_');
    PathProviderPlatform.instance = _FixedPathProviderPlatform(
      documentsPath: fakeDocuments.path,
      appSupportPath: fakeAppSupport.path,
    );
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    HuggingFaceResolverRegistry.instance.reset();
    download = _FixtureDownloadService(
      Uint8List.fromList(List.filled(2048, 7)),
    );
  });

  tearDown(() async {
    ServiceRegistry.reset();
    HuggingFaceResolverRegistry.instance.reset();
    for (final d in [fakeDocuments, fakeAppSupport]) {
      if (await d.exists()) await d.delete(recursive: true);
    }
  });

  Future<String> storageDir() =>
      ServiceRegistry.instance.fileSystemService.getModelStorageDirectory();

  test('installs every file into <modelId>/ with bare names; spec is a '
      'directory model whose primary is genai_config.json', () async {
    await ServiceRegistry.initialize(downloadService: download);
    HuggingFaceResolverRegistry.instance.registerAll([
      _ScriptedResolver(ModelFileType.onnx, _dirModel),
    ]);

    final install = await FlutterEdgeAi.installModel(
      modelType: ModelType.general, // manifest overrides → qwen3
      fileType: ModelFileType.onnx,
    ).fromHuggingFace('org/repo').install();

    // Each file landed under <modelId>/ with its BARE leaf name, in its
    // installation's directory.
    for (final name in ['genai_config.json', 'model.onnx', 'tokenizer.json']) {
      expect(
        await installedV2Path('$_modelId/$name'),
        isNotNull,
        reason: '$name must be inside the $_modelId subdir with its bare name',
      );
    }
    // Downloaded from the resolver's pinned URLs, bare-named in the subdir.
    expect(
      download.requestedUrls,
      containsAll(_dirModel.files!.map((f) => f.url)),
    );

    // The active spec is a directory model (3 files), family from the manifest.
    final spec = install.spec;
    expect(spec.directoryFiles, isNotNull);
    expect(spec.directoryFiles!.length, 3);
    expect(spec.modelType, ModelType.qwen3);
    expect(spec.name, _modelId);

    // getModelFilePaths.values.first (the engine's modelPath) resolves to
    // genai_config.json INSIDE the subdir → File(modelPath).parent == the dir.
    final manager =
        FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
    final paths = await manager.getModelFilePaths(spec);
    expect(paths, isNotNull);
    final modelPath = paths!.values.first;
    expect(p.basename(modelPath), 'genai_config.json');
    expect(p.basename(File(modelPath).parent.path), _modelId);
  });

  group('member sizes', () {
    // A fresh shell: an earlier test left its directory model active, and
    // an install with sizes refuses to write over the files it reads.
    setUp(() {
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
    });

    ResolvedHfModel withSizes(int Function(String name) sizeOf) =>
        ResolvedHfModel(
          file: _dirModel.file,
          url: _dirModel.url,
          fileType: _dirModel.fileType,
          family: _dirModel.family,
          directoryName: _dirModel.directoryName,
          files: [
            for (final f in _dirModel.files!)
              ResolvedHfFile(
                name: f.name,
                url: f.url,
                sizeBytes: sizeOf(f.name),
              ),
          ],
        );

    test(
      'members of the size the resolver gave install and activate',
      () async {
        await ServiceRegistry.initialize(downloadService: download);
        HuggingFaceResolverRegistry.instance.registerAll([
          _ScriptedResolver(ModelFileType.onnx, withSizes((_) => 2048)),
        ]);
        final install = await FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ).fromHuggingFace('org/repo').install();
        expect(FlutterEdgeAi.activeModelSpec?.name, install.spec.name);
      },
    );

    test('a member of another size fails the install before it activates, '
        'and is deleted with its record', () async {
      await ServiceRegistry.initialize(downloadService: download);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(
          ModelFileType.onnx,
          withSizes((name) => name == 'model.onnx' ? 4096 : 2048),
        ),
      ]);
      await expectLater(
        FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ).fromHuggingFace('org/repo').install(),
        throwsA(
          isA<ModelValidationException>().having(
            (e) => e.message,
            'message',
            contains('model.onnx is 2048 bytes, 4096 expected'),
          ),
        ),
      );
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      // Install storage v2 deletes what the failed attempt wrote: the
      // members that passed too (design 7.2's rollback), and publishes
      // nothing.
      expect(await installedV2Path('$_modelId/model.onnx'), isNull);
      expect(await installedV2Path('$_modelId/genai_config.json'), isNull);
      expect(await FlutterEdgeAi.listInstalledModels(), isEmpty);
    });
  });

  // A scripted resolver: this checks what core forwards and returns on the
  // directory path, not which folder the ONNX resolver picks for the hint
  // (flutter_edge_ai_onnx's own tests hold that).
  test('a preferredBackend hint reaches the resolver, and the backend of the '
      'directory it picked comes back on install.runtime', () async {
    await ServiceRegistry.initialize(downloadService: download);
    const gpuDir = ResolvedHfModel(
      file: 'genai_config.json',
      url:
          'https://huggingface.co/org/repo/resolve/main/webgpu/genai_config.json',
      fileType: ModelFileType.onnx,
      family: ModelType.qwen3,
      directoryName: 'org__repo__webgpu',
      runtime: ModelRuntimeDefaults(preferredBackend: PreferredBackend.gpu),
      files: [
        ResolvedHfFile(
          name: 'genai_config.json',
          url:
              'https://huggingface.co/org/repo/resolve/main/webgpu/genai_config.json',
        ),
        ResolvedHfFile(
          name: 'model.onnx',
          url: 'https://huggingface.co/org/repo/resolve/main/webgpu/model.onnx',
        ),
        ResolvedHfFile(
          name: 'tokenizer.json',
          url:
              'https://huggingface.co/org/repo/resolve/main/webgpu/tokenizer.json',
        ),
      ],
    );
    final resolver = _ScriptedResolver(ModelFileType.onnx, gpuDir);
    HuggingFaceResolverRegistry.instance.registerAll([resolver]);

    final install =
        await FlutterEdgeAi.installModel(
              modelType: ModelType.general,
              fileType: ModelFileType.onnx,
            )
            .fromHuggingFace('org/repo', preferredBackend: PreferredBackend.gpu)
            .install();

    expect(resolver.lastBackend, PreferredBackend.gpu);
    expect(install.spec.name, 'org__repo__webgpu');
    expect(install.runtime?.preferredBackend, PreferredBackend.gpu);
  });

  test('progress says 100 only once the directory model is active', () async {
    await ServiceRegistry.initialize(downloadService: download);
    HuggingFaceResolverRegistry.instance.registerAll([
      _ScriptedResolver(ModelFileType.onnx, _dirModel),
    ]);
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final atHundred = <String?>[];
    final progress = <int>[];
    await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
    ).fromHuggingFace('org/repo').withProgress((p) {
      progress.add(p);
      if (p == 100) atHundred.add(manager.activeInferenceModel?.name);
    }).install();
    expect(atHundred, [_modelId]);
    expect(progress.last, 100);
  });

  test('the directory model restores on a cold relaunch (repository is the '
      'source of truth, not a FileSource)', () async {
    await ServiceRegistry.initialize(downloadService: download);
    HuggingFaceResolverRegistry.instance.registerAll([
      _ScriptedResolver(ModelFileType.onnx, _dirModel),
    ]);
    await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
    ).fromHuggingFace('org/repo').install();

    // Installation persists the active identity before completing, so a cold
    // relaunch can read it immediately without an artificial delay.

    // Cold relaunch: a fresh manager restores from persisted identity + repo.
    final fresh = MobileModelManager();
    await fresh.initialize();

    expect(fresh.activeInferenceModel, isNotNull);
    final restored = fresh.activeInferenceModel! as InferenceModelSpec;
    expect(restored.directoryFiles, isNotNull);
    expect(restored.directoryFiles!.length, 3);
    expect(restored.name, _modelId);
    expect(restored.modelType, ModelType.qwen3);
    // The restored spec still resolves inside the subdir (no bare-leaf drift).
    final paths = await fresh.getModelFilePaths(restored);
    expect(paths, isNotNull);
    expect(p.basename(paths!.values.first), 'genai_config.json');
    expect(await fresh.isModelInstalled(restored), isTrue);
  });

  test('deleteModel removes the per-model subdirectory', () async {
    await ServiceRegistry.initialize(downloadService: download);
    HuggingFaceResolverRegistry.instance.registerAll([
      _ScriptedResolver(ModelFileType.onnx, _dirModel),
    ]);
    final install = await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
    ).fromHuggingFace('org/repo').install();

    final dir = Directory((await installedV2Path(_modelId))!);
    expect(dir.existsSync(), isTrue);

    final manager =
        FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
    await manager.deleteModel(install.spec);

    expect(
      dir.parent.existsSync(),
      isFalse,
      reason: 'the emptied installation directory must be removed',
    );
  });

  test('restore by installation: the active directory model reads its own '
      'installation, though another of its directory (published, not yet '
      'made active) answers its names', () async {
    await ServiceRegistry.initialize(downloadService: download);
    HuggingFaceResolverRegistry.instance.registerAll([
      _ScriptedResolver(ModelFileType.onnx, _dirModel),
    ]);
    final install = await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
    ).fromHuggingFace('org/repo').install();
    final own = InstallationDraft.of(install.spec).dir;
    final spec = install.spec;
    final members = [
      for (final f in spec.directoryFiles!)
        DirectoryBundleFile.member(
          modelId: _modelId,
          bareName: f.filename.substring(_modelId.length + 1),
          primaryName: 'genai_config.json',
          source: ModelSource.network('https://other.example/${f.filename}'),
        ),
    ];
    final other = InferenceModelSpec(
      name: spec.name,
      modelSource: members.first.source,
      modelType: spec.modelType,
      fileType: spec.fileType,
      directoryFiles: members,
    );
    await ServiceRegistry.instance.v2Storage!.install(
      InstallationDraft.of(other),
    );

    final fresh = MobileModelManager();
    await fresh.initialize();
    final paths = await fresh.getModelFilePaths(fresh.activeInferenceModel!);

    expect(paths, isNotNull);
    for (final path in paths!.values) {
      expect(p.split(path), contains(own), reason: path);
    }
  });

  group('uninstallModel by the model\'s name', () {
    test('removes every file, record and the subdirectory, and clears the '
        'active identity', () async {
      await ServiceRegistry.initialize(downloadService: download);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(ModelFileType.onnx, _dirModel),
      ]);
      final install = await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
      ).fromHuggingFace('org/repo').install();
      expect(FlutterEdgeAi.activeModelSpec, isNotNull);
      final dir = Directory((await installedV2Path(_modelId))!);

      await FlutterEdgeAi.uninstallModel(install.spec.name);

      expect(dir.parent.existsSync(), isFalse);
      expect(await FlutterEdgeAi.listInstalledModels(), isEmpty);
      expect(FlutterEdgeAi.activeModelSpec, isNull);
      // A cold start finds nothing to restore.
      final fresh = MobileModelManager();
      await fresh.initialize();
      expect(fresh.activeInferenceModel, isNull);
    });

    test('a name with neither a record nor members still throws', () async {
      await ServiceRegistry.initialize(downloadService: download);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(ModelFileType.onnx, _dirModel),
      ]);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
      ).fromHuggingFace('org/repo').install();

      // A prefix of the subdirectory's name is not the model.
      await expectLater(
        FlutterEdgeAi.uninstallModel('org__repo'),
        throwsA(isA<Exception>()),
      );
      expect(await FlutterEdgeAi.listInstalledModels(), hasLength(3));
    });

    for (final (name, shell) in [
      ('mobile', FlutterEdgeAiMobile.new),
      ('desktop', () => FlutterEdgeAiDesktop.instance),
    ]) {
      test('closes the model getActiveModel built before its files go '
          '($name)', () async {
        await ServiceRegistry.initialize(downloadService: download);
        final plugin = FlutterEdgeAiPlugin.instance;
        FlutterEdgeAiPlugin.instance = shell();
        addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
        HuggingFaceResolverRegistry.instance.registerAll([
          _ScriptedResolver(ModelFileType.onnx, _dirModel),
        ]);
        final install = await FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ).fromHuggingFace('org/repo').install();
        final weights = File((await installedV2Path('$_modelId/model.onnx'))!);
        bool? weightsAtClose;
        EngineRegistry.instance
          ..reset()
          ..registerAll([
            _Engine(onClose: () => weightsAtClose = weights.existsSync()),
          ]);
        addTearDown(EngineRegistry.instance.reset);
        final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
        addTearDown(built.close);

        await FlutterEdgeAi.uninstallModel(install.spec.name);

        expect(built.isClosed, isTrue);
        expect(weightsAtClose, isTrue, reason: 'closed while the files were');
        expect(weights.existsSync(), isFalse);
        await expectLater(
          FlutterEdgeAi.getActiveModel(maxTokens: 1024),
          throwsA(isA<NoActiveModelError>()),
        );
      });
    }
  });

  test('a directory model installed again from another source while its '
      'model closes is not uninstalled (Codex #941 P1)', () async {
    await ServiceRegistry.initialize(downloadService: download);
    final plugin = FlutterEdgeAiPlugin.instance;
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
    addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
    await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
    HuggingFaceResolverRegistry.instance.registerAll([
      _ScriptedResolver(ModelFileType.onnx, _dirModel),
    ]);
    Future<InferenceInstallation> install() => FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
    ).fromHuggingFace('org/repo').install();
    final first = await install();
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
    await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

    final uninstall = FlutterEdgeAi.uninstallModel(
      first.spec.name,
    ).then<Object?>((_) => null, onError: (Object e) => e);
    await closing.future;
    // Meanwhile: the same directory from another revision.
    String moved(String url) => url.replaceFirst('/main/', '/rev2/');
    HuggingFaceResolverRegistry.instance
      ..reset()
      ..registerAll([
        _ScriptedResolver(
          ModelFileType.onnx,
          ResolvedHfModel(
            file: _dirModel.file,
            url: moved(_dirModel.url),
            fileType: ModelFileType.onnx,
            family: ModelType.qwen3,
            directoryName: _modelId,
            files: [
              for (final f in _dirModel.files!)
                ResolvedHfFile(name: f.name, url: moved(f.url)),
            ],
          ),
        ),
      ]);
    // It replaces the active model of its slot: published, then made active
    // once the removal running in the cache ends.
    final installing = install();
    await _until(() async {
      final source = (await ServiceRegistry.instance.modelRepository.loadModel(
        '$_modelId/model.onnx',
      ))?.source;
      return source is NetworkSource && source.url.contains('/rev2/');
    });
    release.complete();
    final error = await uninstall;
    await installing;

    expect(error, isA<StateError>());
    expect('$error', contains('installed again from another source'));
    final record = (await ServiceRegistry.instance.modelRepository.loadModel(
      '$_modelId/model.onnx',
    ))!;
    expect(File(record.v2Path!).existsSync(), isTrue);
    expect((record.source as NetworkSource).url, contains('/rev2/'));
  });

  test('a directory model the 2.8 path installed (an identity with no '
      'installation) is restored from its records', () async {
    ServiceRegistry.debugInstallStorageV2 = false;
    addTearDown(() => ServiceRegistry.debugInstallStorageV2 = true);
    await ServiceRegistry.initialize(downloadService: download);
    HuggingFaceResolverRegistry.instance.registerAll([
      _ScriptedResolver(ModelFileType.onnx, _dirModel),
    ]);
    await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
    ).fromHuggingFace('org/repo').install();

    // The upgrade: 2.9 starts with install storage v2 on, its records over
    // the 2.8 ones.
    ServiceRegistry.reset();
    ServiceRegistry.debugInstallStorageV2 = true;
    await ServiceRegistry.initialize(downloadService: download);
    final fresh = MobileModelManager();
    await fresh.initialize();
    final active = fresh.activeInferenceModel as InferenceModelSpec?;
    expect(active?.directoryFiles, hasLength(3));
    final paths = await fresh.getModelFilePaths(active!);
    for (final path in paths!.values) {
      expect(p.isWithin(p.join(await storageDir(), _modelId), path), isTrue);
    }
  });

  group('uninstallModel and a member another role reads', () {
    // Two roles' records of one file name read one file only on the 2.8
    // path (fromFile, bundled and adopted installs); an install storage v2
    // installation has a directory of its own, which no other reads.
    setUp(() => ServiceRegistry.debugInstallStorageV2 = false);
    tearDown(() => ServiceRegistry.debugInstallStorageV2 = true);

    // A URL's last segment is decoded: `%2F` gives the embedder a file name
    // with a slash, the name of a directory model's member.
    // Its tokenizer is outside the directory, recorded: activation is
    // refused for a file with no record.
    Future<EmbeddingModelSpec> embedderOnMember() async {
      final spec = EmbeddingModelSpec(
        name: 'emb',
        modelSource: NetworkSource(
          'https://a.example/m/$_modelId%2Fmodel.onnx',
        ),
        tokenizerSource: NetworkSource('https://a.example/m/tok.json'),
        tokenizerFilename: 'emb_tok.json',
      );
      expect(spec.files.first.filename, '$_modelId/model.onnx');
      await recordFilesOf(spec);
      return spec;
    }

    Future<(MobileModelManager, InferenceInstallation, File)>
    installDir() async {
      await ServiceRegistry.initialize(downloadService: download);
      final plugin = FlutterEdgeAiPlugin.instance;
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      addTearDown(() => FlutterEdgeAiPlugin.instance = plugin);
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as MobileModelManager;
      await manager.ensureInitialized();
      addTearDown(manager.clearActiveEmbeddingIdentity);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(ModelFileType.onnx, _dirModel),
      ]);
      final install = await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
      ).fromHuggingFace('org/repo').install();
      final weights = File(p.join(await storageDir(), _modelId, 'model.onnx'));
      return (manager, install, weights);
    }

    final refusal = throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        contains('FlutterEdgeAi.uninstallEmbedder()'),
      ),
    );

    test('is refused before the model built from the directory is '
        'closed', () async {
      final (manager, install, weights) = await installDir();
      EngineRegistry.instance
        ..reset()
        ..registerAll([_Engine()]);
      addTearDown(EngineRegistry.instance.reset);
      final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      addTearDown(built.close);
      await manager.activateInstalledModel(await embedderOnMember());

      await expectLater(
        FlutterEdgeAi.uninstallModel(install.spec.name),
        refusal,
      );

      expect(built.isClosed, isFalse);
      expect(weights.existsSync(), isTrue);
      // The directory's three members and the embedder's tokenizer.
      expect(await FlutterEdgeAi.listInstalledModels(), hasLength(4));
    });

    test('made active while that model closes, is refused after the '
        'close', () async {
      final (manager, install, weights) = await installDir();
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
        FlutterEdgeAi.uninstallModel(install.spec.name),
        refusal,
      );
      await closing.future;
      await manager.activateInstalledModel(await embedderOnMember());
      release.complete();
      await refused;

      expect(built.isClosed, isTrue);
      expect(weights.existsSync(), isTrue);
      // The directory's three members and the embedder's tokenizer.
      expect(await FlutterEdgeAi.listInstalledModels(), hasLength(4));
    });

    // Only the manager's deleteModel reaches this: uninstallModel refuses a
    // directory whose member another role's active model reads.
    test('deleteModel keeps a member another active model reads, and the '
        'directory it is in', () async {
      final (manager, install, weights) = await installDir();
      await manager.activateInstalledModel(await embedderOnMember());

      // As uninstallModel does: the directory model's identity goes first.
      await manager.clearActiveInferenceIdentity();
      await manager.deleteModel(install.spec);

      expect(weights.existsSync(), isTrue, reason: 'the embedder reads it');
      expect(weights.parent.existsSync(), isTrue);
      expect(
        File(p.join(weights.parent.path, 'genai_config.json')).existsSync(),
        isFalse,
        reason: 'the members nobody else reads go',
      );

      // The reader's own uninstall takes the member, and the empty
      // directory with it.
      await FlutterEdgeAi.uninstallEmbedder();

      expect(weights.existsSync(), isFalse);
      expect(weights.parent.existsSync(), isFalse);
    });

    // Pins the alias check's null-aware element: names of the directory the
    // cached embedder does not have must not match an unrelated active
    // embedder's names, which it does not have either.
    test('a cached inactive embedder on one member does not make an '
        'unrelated active embedder an alias', () async {
      final (_, install, weights) = await installDir();
      download = _FixtureDownloadService(Uint8List(1024 * 1024 + 16));
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(downloadService: download);
      EmbeddingRegistry.instance
        ..reset()
        ..registerAll([_Embedding()]);
      addTearDown(EmbeddingRegistry.instance.reset);
      await FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://a.example/m/$_modelId%2Fmodel.onnx')
          .tokenizerFromNetwork('https://a.example/m/tok.json')
          .install();
      final cached = await FlutterEdgeAi.getActiveEmbedder();
      await FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://a.example/m/other.tflite')
          .tokenizerFromNetwork('https://a.example/m/other.json')
          .install();

      await FlutterEdgeAi.uninstallModel(install.spec.name);

      expect(cached.isClosed, isTrue);
      expect(weights.existsSync(), isFalse);
    });
  });

  group('review fixes (codex)', () {
    test('a directory model without directoryName is rejected (no repo-only '
        'fallback that would collide EP variants)', () async {
      await ServiceRegistry.initialize(downloadService: download);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(
          ModelFileType.onnx,
          const ResolvedHfModel(
            file: 'genai_config.json',
            url:
                'https://huggingface.co/org/repo/resolve/main/genai_config.json',
            fileType: ModelFileType.onnx,
            // directoryName omitted → must throw, not fall back to repo-only.
            files: [
              ResolvedHfFile(
                name: 'genai_config.json',
                url:
                    'https://huggingface.co/org/repo/resolve/main/genai_config.json',
              ),
            ],
          ),
        ),
      ]);

      await expectLater(
        FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ).fromHuggingFace('org/repo').install(),
        throwsArgumentError,
      );
    });

    test('a traversing directoryName ("..") is rejected before any download '
        '(would let deleteModel escape the storage dir)', () async {
      await ServiceRegistry.initialize(downloadService: download);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(
          ModelFileType.onnx,
          const ResolvedHfModel(
            file: 'genai_config.json',
            url:
                'https://huggingface.co/org/repo/resolve/main/genai_config.json',
            fileType: ModelFileType.onnx,
            directoryName: '..', // traversal — must be refused
            files: [
              ResolvedHfFile(
                name: 'genai_config.json',
                url:
                    'https://huggingface.co/org/repo/resolve/main/genai_config.json',
              ),
              ResolvedHfFile(
                name: 'model.onnx',
                url: 'https://huggingface.co/org/repo/resolve/main/model.onnx',
              ),
            ],
          ),
        ),
      ]);
      await expectLater(
        FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ).fromHuggingFace('org/repo').install(),
        throwsArgumentError,
      );
      expect(download.requestedUrls, isEmpty);
    });

    test('a directory bundle with no .onnx weight is refused', () async {
      await ServiceRegistry.initialize(downloadService: download);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(
          ModelFileType.onnx,
          const ResolvedHfModel(
            file: 'genai_config.json',
            url:
                'https://huggingface.co/org/repo/resolve/main/cpu/genai_config.json',
            fileType: ModelFileType.onnx,
            directoryName: 'org__repo__cpu',
            files: [
              ResolvedHfFile(
                name: 'genai_config.json',
                url:
                    'https://huggingface.co/org/repo/resolve/main/cpu/genai_config.json',
              ),
              ResolvedHfFile(
                name: 'tokenizer.json',
                url:
                    'https://huggingface.co/org/repo/resolve/main/cpu/tokenizer.json',
              ),
            ],
          ),
        ),
      ]);
      await expectLater(
        FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ).fromHuggingFace('org/repo').install(),
        throwsA(isA<StateError>()),
      );
    });

    test('sanitizeHfDirName rejects a dot-only / empty result', () {
      expect(() => FileNameUtils.sanitizeHfDirName('..'), throwsArgumentError);
      expect(() => FileNameUtils.sanitizeHfDirName('.'), throwsArgumentError);
      expect(() => FileNameUtils.sanitizeHfDirName('@@'), throwsArgumentError);
      // A normal repo/variant sanitizes to a safe single segment.
      expect(
        FileNameUtils.sanitizeHfDirName(
          'org/repo',
          variant: 'cpu_and_mobile/x',
        ),
        'org__repo__cpu_and_mobile__x',
      );
    });

    test(
      'LoRA + a directory model is rejected (not silently dropped)',
      () async {
        await ServiceRegistry.initialize(downloadService: download);
        HuggingFaceResolverRegistry.instance.registerAll([
          _ScriptedResolver(ModelFileType.onnx, _dirModel),
        ]);

        await expectLater(
          FlutterEdgeAi.installModel(
                modelType: ModelType.general,
                fileType: ModelFileType.onnx,
              )
              .fromHuggingFace('org/repo')
              .withLoraFromNetwork('https://example.com/adapter.bin')
              .install(),
          throwsArgumentError,
        );
      },
    );

    test('a file name with a path-traversal segment is rejected before any '
        'download', () async {
      await ServiceRegistry.initialize(downloadService: download);
      HuggingFaceResolverRegistry.instance.registerAll([
        _ScriptedResolver(
          ModelFileType.onnx,
          const ResolvedHfModel(
            file: 'genai_config.json',
            url:
                'https://huggingface.co/org/repo/resolve/main/cpu/genai_config.json',
            fileType: ModelFileType.onnx,
            directoryName: 'org__repo__cpu',
            files: [
              ResolvedHfFile(
                name: 'genai_config.json',
                url:
                    'https://huggingface.co/org/repo/resolve/main/cpu/genai_config.json',
              ),
              ResolvedHfFile(
                name: '../victim.onnx', // escapes the model directory
                url:
                    'https://huggingface.co/org/repo/resolve/main/cpu/model.onnx',
              ),
            ],
          ),
        ),
      ]);

      await expectLater(
        FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
        ).fromHuggingFace('org/repo').install(),
        throwsArgumentError,
      );
      expect(download.requestedUrls, isEmpty);
    });

    test('two directory specs with different members are not equal', () {
      InferenceModelSpec dir(List<String> leaves) => InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.network(
          'https://huggingface.co/o/r/resolve/main/m/genai_config.json',
        ),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
        directoryFiles: [
          for (final leaf in leaves)
            DirectoryBundleFile.member(
              modelId: 'm',
              bareName: leaf,
              primaryName: 'genai_config.json',
              source: ModelSource.network(
                'https://huggingface.co/o/r/resolve/main/m/$leaf',
              ),
            ),
        ],
      );
      final a = dir(['genai_config.json', 'model.onnx']);
      final b = dir(['genai_config.json', 'model.onnx', 'tokenizer.json']);
      expect(a == b, isFalse);
      expect(a.hashCode == b.hashCode, isFalse);
      expect(a == dir(['genai_config.json', 'model.onnx']), isTrue);
    });

    test('an empty directory bundle is rejected by InferenceModelSpec — a '
        'release guard, not a debug-only assert (else files.first throws far '
        'downstream)', () {
      expect(
        () => InferenceModelSpec(
          name: 'm',
          modelSource: ModelSource.network(
            'https://huggingface.co/o/r/resolve/main/m/genai_config.json',
          ),
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
          directoryFiles: const [],
        ),
        throwsArgumentError,
      );
    });
  });
}

/// Builds a model for any spec, without opening a file.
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

final class _Model with CloseNotifier implements InferenceModel {
  _Model([this.onClose]);

  final FutureOr<void> Function()? onClose;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await onClose?.call();
    fireCloseListeners();
  }

  // The shell only closes and listens to the model it caches.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ScriptedResolver implements HuggingFaceResolver {
  _ScriptedResolver(this.forFileType, this.result);
  final ModelFileType forFileType;
  final ResolvedHfModel result;
  PreferredBackend? lastBackend;
  @override
  String get name => 'scripted-dir';
  @override
  int get priority => 0;
  @override
  ModelManagementType get type => ModelManagementType.inference;
  @override
  bool canResolve(String repo, {ModelFileType? fileType}) =>
      fileType == forFileType;
  @override
  Future<ResolvedHfModel> resolve(
    String repo, {
    String? token,
    String? platform,
    PreferredBackend? preferredBackend,
  }) async {
    lastBackend = preferredBackend;
    return result;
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

/// Writes [bytes] to the requested target path, creating parent dirs (a
/// directory install targets `<storage>/<modelId>/<file>`). Records URLs.
class _FixtureDownloadService implements DownloadService {
  _FixtureDownloadService(this.bytes);
  final Uint8List bytes;
  final List<String> requestedUrls = [];

  Future<void> _write(String targetPath) async {
    final f = File(targetPath);
    if (!await f.parent.exists()) await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes);
  }

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    requestedUrls.add(url);
    await _write(targetPath);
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
    requestedUrls.add(url);
    await _write(targetPath);
    yield 100;
  }
}

final class _Embedding extends EmbeddingBackendProvider {
  @override
  String get name => 'FakeEmbedding';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async => const EmbeddingPassDescriptor<String>(
    engineTag: 'Fake',
    factory: _buildPass,
    config: 'fake',
    activeBackend: PreferredBackend.cpu,
  );
}

EmbeddingPass _buildPass(String _) => _Pass();

final class _Pass extends EmbeddingPass {
  @override
  Future<EmbeddingPassInfo> load() async =>
      const EmbeddingPassInfo(dimension: 3);

  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) async =>
      const [1.0, 0.0, 0.0];

  @override
  Future<void> close() async {}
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
