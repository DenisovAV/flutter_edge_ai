// Not on Windows: the platform file system keeps models in the real
// %LOCALAPPDATA%\flutter_gemma there, whatever path_provider says.
@TestOn('!windows')
library;

// B125: an uninstall and an activation that run at the same time.
//
// Before the lifecycle lane an activation could complete while an uninstall
// was deleting: after the uninstall's last check, before its last write.
// The model it made active then read a file that was gone, or the
// uninstall cleared the identity of the model just made active.
//
// Each test blocks the uninstall at one await, runs the activation there,
// then lets the uninstall finish, and checks what is active against what is
// installed.
//
// Run: flutter test test/core/api/lifecycle_lane_race_test.dart

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/embedding/embedding_pass.dart';
import 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_edge_ai/src/model_management/model_activation.dart'
    show activateInstalledModel;
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';

import '../../support/installed_records.dart';

// Clears FileSourceHandler's size floors: 1 MB for model files, 1 KB for
// json and the like.
final _fixtureBytes = Uint8List(1024 * 1024 + 16);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory documents;
  late Directory appSupport;
  late FlutterEdgeAiPlugin previousPlugin;
  late _Gate deleteFileGate;
  late _Gate deleteRecordGate;
  late _Gate closeGate;

  Future<void> initServices() => ServiceRegistry.initialize(
    downloadService: _FixtureDownloadService(_fixtureBytes),
    fileSystemService: _GatedFileSystem(
      PlatformFileSystemService(),
      deleteFileGate,
    ),
    modelRepository: _GatedRepository(
      SharedPreferencesModelRepository(),
      deleteRecordGate,
    ),
  );

  setUp(() async {
    documents = await Directory.systemTemp.createTemp('fg_b125_docs_');
    appSupport = await Directory.systemTemp.createTemp('fg_b125_supp_');
    PathProviderPlatform.instance = _FixedPathProviderPlatform(
      documentsPath: documents.path,
      appSupportPath: appSupport.path,
    );
    SharedPreferences.setMockInitialValues({});
    previousPlugin = FlutterEdgeAiPlugin.instance;
    ServiceRegistry.reset();
    EmbeddingRegistry.instance.reset();
    deleteFileGate = _Gate();
    deleteRecordGate = _Gate();
    closeGate = _Gate();
    await initServices();
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
    EmbeddingRegistry.instance.registerAll([_FakeEmbeddingBackend(closeGate)]);
  });

  tearDown(() async {
    deleteFileGate.open();
    deleteRecordGate.open();
    closeGate.open();
    FlutterEdgeAiPlugin.instance = previousPlugin;
    ServiceRegistry.reset();
    EmbeddingRegistry.instance.reset();
    for (final dir in [documents, appSupport]) {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });

  /// Where [name]'s file is while it is installed (its record's location).
  Future<File> coreFile(String name) async =>
      File(await ModelFileSystemManager.getModelFilePath(name));

  Future<void> install(String name) => FlutterEdgeAi.installEmbedder()
      .modelFromNetwork('https://example.com/b125/$name.tflite')
      .tokenizerFromNetwork(
        'https://example.com/b125/${name}_tok.json',
        filename: '${name}_tok.json',
      )
      .install();

  /// Settles what [future] ends with, value or error, without failing the
  /// test on an error.
  Future<Object?> outcome(Future<void> future) =>
      future.then<Object?>((_) => null, onError: (Object e) => e);

  /// The services of the 2.8 path, for a race whose gate is the record
  /// delete inside the uninstall's lane step: an install storage v2
  /// uninstall is one lane step of the storage, joined from the same step
  /// (`native_v2_storage_test`), with nothing a test can hold inside it.
  Future<void> useServicesOn28() async {
    ServiceRegistry.reset();
    ServiceRegistry.debugInstallStorageV2 = false;
    addTearDown(() => ServiceRegistry.debugInstallStorageV2 = true);
    await initServices();
  }

  test('an activation that completes while uninstallModel deletes its file '
      'does not leave the active embedder reading a file that is gone '
      '(B125)', () async {
    await install('a');
    await install('b'); // B is active, A stays installed.

    deleteFileGate.block('a.tflite');
    final uninstall = outcome(FlutterEdgeAi.uninstallModel('a.tflite'));
    await deleteFileGate.entered;

    // A is installed and its file is still there: the install only
    // activates it.
    final activation = outcome(install('a'));
    // Give the activation every chance to complete inside the uninstall.
    await Future.any([activation, Future<void>.delayed(_settle)]);

    deleteFileGate.open();
    final uninstallError = await uninstall;
    final activationError = await activation;

    expect(uninstallError, isNull, reason: 'A was not active when it began');
    final active = FlutterEdgeAi.activeEmbedderSpec;
    if (active?.files.first.filename == 'a.tflite') {
      expect(
        await FlutterEdgeAi.isModelInstalled('a.tflite'),
        isTrue,
        reason: 'the active embedder must have its record',
      );
      expect(
        (await coreFile('a.tflite')).existsSync(),
        isTrue,
        reason: 'the active embedder must have its file',
      );
    } else {
      // The uninstall won: the activation is refused, and says to install
      // again.
      expect(activationError, isA<StateError>());
      expect('$activationError', contains('a.tflite has no install record'));
      expect(active?.files.first.filename, 'b.tflite');
    }
  });

  test('an embedder activated while uninstallEmbedder deletes the active '
      'one stays active (B125)', () async {
    await useServicesOn28();
    await install('a');
    await install('b'); // B is active.

    deleteRecordGate.block('b.tflite');
    final uninstall = outcome(FlutterEdgeAi.uninstallEmbedder());
    await deleteRecordGate.entered;

    final activation = outcome(install('a'));
    await Future.any([activation, Future<void>.delayed(_settle)]);

    deleteRecordGate.open();
    expect(await uninstall, isNull);
    expect(await activation, isNull);

    expect(
      FlutterEdgeAi.activeEmbedderSpec?.files.first.filename,
      'a.tflite',
      reason: 'A was made active after B was removed',
    );
    expect(await FlutterEdgeAi.isModelInstalled('b.tflite'), isFalse);
  });

  // The same order for the speech roles, whose uninstalls share the step.
  for (final (role, a, b, uninstall, active) in [
    (
      'stt',
      SttModelSpec(
        name: 'stt_a',
        modelSource: NetworkSource('https://example.com/b125/stt_a.tflite'),
        tokenizerSource: NetworkSource('https://example.com/b125/a.json'),
        sttModelType: SttModelType.moonshine,
      ),
      SttModelSpec(
        name: 'stt_b',
        modelSource: NetworkSource('https://example.com/b125/stt_b.tflite'),
        tokenizerSource: NetworkSource('https://example.com/b125/b.json'),
        sttModelType: SttModelType.moonshine,
      ),
      FlutterEdgeAi.uninstallStt,
      () => FlutterEdgeAiPlugin.instance.modelManager.activeSttModel,
    ),
    (
      'tts',
      TtsModelSpec.fromManifest(
        name: 'tts_a',
        ttsModelType: TtsModelType.matcha,
        sourceFor: (f) => ModelSource.network('https://example.com/a/$f'),
      ),
      TtsModelSpec.fromManifest(
        name: 'tts_b',
        ttsModelType: TtsModelType.inflect,
        sourceFor: (f) => ModelSource.network('https://example.com/b/$f'),
      ),
      FlutterEdgeAi.uninstallTts,
      () => FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel,
    ),
  ]) {
    test('a $role model activated while the active one is uninstalled '
        'stays active (B125)', () async {
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await manager.ensureInitialized();
      await recordFilesOf(a);
      await recordFilesOf(b);
      await activateInstalledModel(manager, b);

      deleteRecordGate.block(b.files.first.filename);
      final uninstalled = outcome(uninstall());
      await deleteRecordGate.entered;

      final activation = outcome(activateInstalledModel(manager, a));
      await Future.any([activation, Future<void>.delayed(_settle)]);

      deleteRecordGate.open();
      expect(await uninstalled, isNull);
      expect(await activation, isNull);
      expect(active()?.name, a.name, reason: 'activated after the uninstall');
    });
  }

  test('uninstallEmbedder deletes nothing when another embedder became '
      'active while the old one was closing', () async {
    await install('a');
    await install('b'); // B is active.
    final embedder = await FlutterEdgeAi.getActiveEmbedder();

    closeGate.block('close');
    final uninstall = outcome(FlutterEdgeAi.uninstallEmbedder());
    await closeGate.entered;

    // A becomes active while B's embedder is closing.
    expect(await outcome(install('a')), isNull);
    expect(FlutterEdgeAi.activeEmbedderSpec?.files.first.filename, 'a.tflite');

    closeGate.open();
    final error = await uninstall;

    expect(error, isA<StateError>());
    expect('$error', contains('a was made active while b was closing'));
    expect('$error', contains('b.tflite'), reason: 'only b reads it now');
    expect(
      FlutterEdgeAi.activeEmbedderSpec?.files.first.filename,
      'a.tflite',
      reason: 'the uninstall must not clear the embedder made active meanwhile',
    );
    expect(await FlutterEdgeAi.isModelInstalled('a.tflite'), isTrue);
    expect(
      await FlutterEdgeAi.isModelInstalled('b.tflite'),
      isTrue,
      reason: 'nothing is deleted when the uninstall is refused',
    );
    expect(() => embedder.dimension, returnsNormally);
  });

  for (final v2 in [true, false]) {
    test('uninstallEmbedder and the same model installed again with other '
        'files while it was closing: the replacement ends active '
        '(${v2 ? 'install storage v2' : 'the 2.8 path'})', () async {
      if (!v2) {
        // fromFile, bundled and adopted installs take the 2.8 path.
        ServiceRegistry.reset();
        ServiceRegistry.debugInstallStorageV2 = false;
        addTearDown(() => ServiceRegistry.debugInstallStorageV2 = true);
        await initServices();
      }
      await install('b'); // Active: b.tflite + b_tok.json.
      await FlutterEdgeAi.getActiveEmbedder();

      closeGate.block('close');
      final uninstall = outcome(FlutterEdgeAi.uninstallEmbedder());
      await closeGate.entered;

      // The same name, another tokenizer file: on install storage v2 it
      // replaces the active model of its slot, published, then made active
      // once the removal running in the cache ends.
      final installing = FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/b125/b.tflite')
          .tokenizerFromNetwork(
            'https://example.com/b125/other_tok.json',
            filename: 'b_other_tok.json',
          )
          .install();
      if (v2) {
        await _until(() => FlutterEdgeAi.isModelInstalled('b_other_tok.json'));
      } else {
        // On the 2.8 path nothing in the install waits for the cache.
        await installing;
      }

      closeGate.open();
      final error = await uninstall;
      await installing;

      if (v2) {
        // The replacement is made active only after the uninstall's removal
        // (Q3, inside the role's cache): the uninstall took the old
        // installation, its tokenizer with it, and the new one is active.
        expect(error, isNull);
        expect(await FlutterEdgeAi.isModelInstalled('b_tok.json'), isFalse);
      } else {
        expect(error, isA<StateError>());
        expect(
          '$error',
          contains(
            'b was installed again with other files (b.tflite, '
            'b_other_tok.json)',
          ),
        );
        expect(
          '$error',
          contains('stay installed: b_tok.json;'),
          reason:
              'b.tflite is read by the active model: not advised for removal',
        );
        expect(await FlutterEdgeAi.isModelInstalled('b_tok.json'), isTrue);
      }
      expect(await FlutterEdgeAi.isModelInstalled('b.tflite'), isTrue);
      expect(await FlutterEdgeAi.isModelInstalled('b_other_tok.json'), isTrue);
      expect(FlutterEdgeAi.activeEmbedderSpec?.files.map((f) => f.filename), [
        'b.tflite',
        'b_other_tok.json',
      ]);
    });
  }

  test(
    'uninstallEmbedder deletes nothing when another model with the same '
    'file names was installed while it was closing (Codex #941 P1)',
    () async {
      await install('b'); // Active: b.tflite + b_tok.json.
      await FlutterEdgeAi.getActiveEmbedder();

      closeGate.block('close');
      final uninstall = outcome(FlutterEdgeAi.uninstallEmbedder());
      await closeGate.entered;

      // The same file names, from other sources: a replacement, published,
      // then made active once the removal running in the cache ends.
      final installing = FlutterEdgeAi.installEmbedder()
          .modelFromNetwork('https://example.com/other/b.tflite')
          .tokenizerFromNetwork(
            'https://example.com/other/b_tok.json',
            filename: 'b_tok.json',
          )
          .install();
      await _until(() async {
        final source =
            (await ServiceRegistry.instance.modelRepository.loadModel(
              'b.tflite',
            ))?.source;
        return source is NetworkSource &&
            source.url == 'https://example.com/other/b.tflite';
      });

      closeGate.open();
      final error = await uninstall;
      await installing;

      expect(error, isA<StateError>());
      expect('$error', contains('b was installed again from other sources'));
      expect(await FlutterEdgeAi.isModelInstalled('b.tflite'), isTrue);
      expect(await FlutterEdgeAi.isModelInstalled('b_tok.json'), isTrue);
      expect((await coreFile('b.tflite')).existsSync(), isTrue);
      final active = FlutterEdgeAi.activeEmbedderSpec!;
      expect(
        (active.files.first.source as NetworkSource).url,
        'https://example.com/other/b.tflite',
        reason: 'the replacement stays active',
      );
    },
  );

  test('two uninstallEmbedder calls at once both end without an '
      'error', () async {
    await useServicesOn28();
    await install('b');

    deleteRecordGate.block('b.tflite');
    final first = outcome(FlutterEdgeAi.uninstallEmbedder());
    await deleteRecordGate.entered;
    final second = outcome(FlutterEdgeAi.uninstallEmbedder());
    deleteRecordGate.open();

    expect(await first, isNull);
    expect(await second, isNull);
    expect(FlutterEdgeAi.activeEmbedderSpec, isNull);
    expect(await FlutterEdgeAi.isModelInstalled('b.tflite'), isFalse);
  });

  test('uninstallEmbedder removes the model when the same files were made '
      'active again while it was closing', () async {
    await install('b');
    await FlutterEdgeAi.getActiveEmbedder();

    closeGate.block('close');
    final uninstall = outcome(FlutterEdgeAi.uninstallEmbedder());
    await closeGate.entered;
    await install('b'); // The same files: the install only activates it.

    closeGate.open();
    expect(await uninstall, isNull);
    expect(FlutterEdgeAi.activeEmbedderSpec, isNull);
    expect(await FlutterEdgeAi.isModelInstalled('b.tflite'), isFalse);
  });

  test('uninstallEmbedder still removes its files when the identity was '
      'cleared while the embedder was closing', () async {
    await install('b');
    await FlutterEdgeAi.getActiveEmbedder();
    final file = await coreFile('b.tflite');
    expect(file.existsSync(), isTrue);

    closeGate.block('close');
    final uninstall = outcome(FlutterEdgeAi.uninstallEmbedder());
    await closeGate.entered;
    await FlutterEdgeAi.clearActiveEmbeddingIdentity();

    closeGate.open();
    expect(await uninstall, isNull);
    expect(await FlutterEdgeAi.isModelInstalled('b.tflite'), isFalse);
    expect(await FlutterEdgeAi.isModelInstalled('b_tok.json'), isFalse);
    expect(file.existsSync(), isFalse);
  });
}

const _settle = Duration(milliseconds: 300);

/// Holds one named call until [open], and says when it is entered.
final class _Gate {
  String? _name;
  final _entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> get entered => _entered.future;

  void block(String name) => _name = name;

  void open() {
    if (!_released.isCompleted) _released.complete();
  }

  Future<void> pass(String name) async {
    if (_name != name || _entered.isCompleted) return;
    _entered.complete();
    await _released.future;
  }
}

/// The platform file system, with `deleteFile` held by a [_Gate].
final class _GatedFileSystem implements FileSystemService {
  _GatedFileSystem(this._inner, this._gate);

  final FileSystemService _inner;
  final _Gate _gate;

  @override
  Future<void> deleteFile(String path) async {
    await _gate.pass(path.split(Platform.pathSeparator).last);
    return _inner.deleteFile(path);
  }

  @override
  Future<void> writeFile(String path, Uint8List data) =>
      _inner.writeFile(path, data);

  @override
  Future<Uint8List> readFile(String path) => _inner.readFile(path);

  @override
  Future<bool> fileExists(String path) => _inner.fileExists(path);

  @override
  Future<int> getFileSize(String path) => _inner.getFileSize(path);

  @override
  Future<String> getWriteTargetPath(String filename) =>
      _inner.getWriteTargetPath(filename);

  @override
  Future<String> getReadTargetPath(String filename) =>
      _inner.getReadTargetPath(filename);

  @override
  Future<String> getBundledResourcePath(String resourceName) =>
      _inner.getBundledResourcePath(resourceName);

  @override
  Future<void> registerExternalFile(String filename, String externalPath) =>
      _inner.registerExternalFile(filename, externalPath);

  @override
  Future<String> getModelStorageDirectory() =>
      _inner.getModelStorageDirectory();

  @override
  Future<bool> adoptLegacyFile(String oldFilename, String newFilename) =>
      _inner.adoptLegacyFile(oldFilename, newFilename);
}

/// The SharedPreferences repository, with `deleteModel` held by a [_Gate].
final class _GatedRepository implements ModelRepository {
  _GatedRepository(this._inner, this._gate);

  final ModelRepository _inner;
  final _Gate _gate;

  @override
  Future<void> deleteModel(String id) async {
    await _gate.pass(id);
    return _inner.deleteModel(id);
  }

  @override
  Future<void> saveModel(ModelInfo info) => _inner.saveModel(info);

  @override
  Future<ModelInfo?> loadModel(String id) => _inner.loadModel(id);

  @override
  Future<List<ModelInfo>> listInstalled() => _inner.listInstalled();

  @override
  Future<bool> isInstalled(String id) => _inner.isInstalled(id);

  @override
  Future<List<String>> listUnknownRecordFileNames() =>
      _inner.listUnknownRecordFileNames();

  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() =>
      _inner.listUnknownRecordOwnedFileNames();

  @override
  Future<bool> isUnknownRecord(String id) => _inner.isUnknownRecord(id);
}

/// Claims every spec; its pass runs on the calling isolate, so the test's
/// [_Gate] can hold its close.
final class _FakeEmbeddingBackend extends EmbeddingBackendProvider {
  _FakeEmbeddingBackend(this._closeGate);

  final _Gate _closeGate;

  @override
  String get name => 'FakeEmbedding';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async => EmbeddingPassDescriptor<_Gate>(
    engineTag: 'Fake',
    factory: _FakePass.new,
    config: _closeGate,
    activeBackend: PreferredBackend.cpu,
    host: EmbeddingPassHost.callingIsolate,
  );
}

final class _FakePass extends EmbeddingPass {
  _FakePass(this._closeGate);

  final _Gate _closeGate;

  @override
  Future<EmbeddingPassInfo> load() async =>
      const EmbeddingPassInfo(dimension: 3);

  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) async =>
      const [1.0, 0.0, 0.0];

  @override
  Future<void> close() => _closeGate.pass('close');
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

/// Writes the fixture wherever a download would land, instead of fetching.
class _FixtureDownloadService implements DownloadService {
  _FixtureDownloadService(this.bytes);

  final Uint8List bytes;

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
    await File(targetPath).writeAsBytes(bytes);
    yield 100;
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
