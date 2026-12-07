// Install storage v2 through the model manager: a spec's files are those of
// its own installation, even where another installation, of another role,
// installed later, answers for a file name.
//
// Run: flutter test test/core/storage/v2_spec_paths_test.dart

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';

import '../../support/temp_path_provider.dart';
import '../../support/v2_test_root.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await useTempPathProvider();
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(downloadService: _NoDownloads());
  });

  tearDown(ServiceRegistry.reset);

  /// Publishes [spec] as installed at [at], with its files on disk, and
  /// returns its installation's directory.
  Future<String> publish(ModelSpec spec, DateTime at) async {
    final draft = InstallationDraft.of(spec);
    final dir = p.join(await testV2Root(), 'installs', draft.digest);
    for (final f in draft.files) {
      File(p.join(dir, f.path))
        ..createSync(recursive: true)
        ..writeAsBytesSync(List.filled(_size, 1));
    }
    await ManifestStore(SharedPreferencesInstallStateStore()).put(
      draft.manifest(
        sizes: {for (final f in draft.files) f.path: _size},
        installedAt: at,
      ),
    );
    return dir;
  }

  test('a spec\'s files are its own installation\'s, not those of another '
      'role\'s installation of the same file name installed later', () async {
    final llm = InferenceModelSpec(
      name: 'shared',
      modelSource: ModelSource.network('https://a.example/shared.task'),
      modelType: ModelType.gemmaIt,
    );
    final stt = SttModelSpec(
      name: 'shared',
      modelSource: ModelSource.network('https://s.example/shared.task'),
      tokenizerSource: ModelSource.network('https://s.example/tok.json'),
      sttModelType: SttModelType.moonshine,
    );
    final llmDir = await publish(llm, DateTime.utc(2026, 12, 1));
    final sttDir = await publish(stt, DateTime.utc(2026, 12, 2));
    final manager = FlutterEdgeAiMobile().modelManager;

    expect(
      (await manager.getModelFilePaths(llm))!.values.single,
      p.join(llmDir, 'shared.task'),
    );
    expect(
      (await manager.getModelFilePaths(stt))!.values.first,
      p.join(sttDir, 'shared.task'),
    );
    // Checked on its own file: the other installation's one going does not
    // touch it.
    File(p.join(sttDir, 'shared.task')).deleteSync();
    expect(await manager.validateModel(llm), isTrue);
    expect(await manager.validateModel(stt), isFalse);
  });

  test('the start drops an installation whose file came back of another '
      'size before it restores the active model from it', () async {
    final llm = InferenceModelSpec(
      name: 'restored',
      modelSource: ModelSource.network('https://a.example/restored.task'),
      modelType: ModelType.gemmaIt,
    );
    await SharedPreferencesInstallStateStore().put('root', '{"schema":1}');
    final dir = await publish(llm, DateTime.utc(2026, 12, 1));
    File(p.join(dir, 'restored.task')).writeAsBytesSync([1, 2, 3]);
    await ActiveIdentityStore.write(
      await SharedPreferences.getInstance(),
      ActiveIdentityKind.inference,
      {
        PreferencesKeys.activeInferenceModelType: ModelType.gemmaIt.name,
        PreferencesKeys.activeInferenceFileType: ModelFileType.task.name,
        PreferencesKeys.activeInferenceFilename: 'restored.task',
        PreferencesKeys.activeInferenceSource: llm.modelSource.encode(),
      },
    );

    final manager = FlutterEdgeAiMobile().modelManager;
    await manager.ensureInitialized();

    expect(manager.activeInferenceModel, isNull);
    expect(await manager.isModelInstalled(llm), isFalse);
  });

  test('the start, off Android, recovers before it ends: a directory no '
      'manifest names is gone once the manager is initialized', () async {
    await SharedPreferencesInstallStateStore().put('root', '{"schema":1}');
    final stray = Directory(
      p.join(await testV2Root(), 'installs', '0123456789abcdef'),
    )..createSync(recursive: true);
    File(p.join(stray.path, 'x.task.part')).writeAsStringSync('x');

    await FlutterEdgeAiMobile().modelManager.ensureInitialized();

    expect(stray.existsSync(), isFalse);
  });
}

/// Above the least size a model file can have.
const _size = 2 * 1024 * 1024;

/// No download: the tests publish their files themselves.
final class _NoDownloads implements DownloadService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
