// The web shares SharedPreferencesModelRepository with native, and its
// cleanupStorage deletes nothing, so a foreign record (a later release's, see
// ModelInfo.isForeignRecord) needs to survive the repository: not loaded, not
// deleted, not rewritten.
@TestOn('browser')
library;

import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_edge_ai/src/model_management/model_activation.dart'
    show activateInstalledModel;
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_opfs_interop_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_opfs_service.dart';
import 'package:flutter_edge_ai/src/model_management/managers/web_model_manager.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    show ModelInfo;
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/installed_records.dart';

void main() {
  const id = 'future-image.bin';
  final record = jsonEncode({
    'id': id,
    'source': {'type': 'network', 'url': 'https://example.com/$id'},
    'installedAt': '2026-12-01T10:00:00.000',
    'sizeBytes': 2048,
    'type': 'ModelType.hologram',
    'hasLoraWeights': false,
  });

  late SharedPreferences prefs;
  late SharedPreferencesModelRepository repository;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    await prefs.setString('model_$id', record);
    await prefs.setString('model_index', jsonEncode([id]));
    repository = SharedPreferencesModelRepository();
  });

  test('is not loaded or listed, and stays stored and indexed', () async {
    expect(await repository.loadModel(id), isNull);
    expect(await repository.listInstalled(), isEmpty);
    expect(prefs.getString('model_$id'), record);
    expect(prefs.getString('model_index'), jsonEncode([id]));
    expect(await repository.listUnknownRecordFileNames(), contains(id));
    expect(await repository.isUnknownRecord(id), isTrue);
    // No model of this release to activate or restore.
    expect(await repository.isInstalled(id), isFalse);
  });

  test('a known type with an unknown source type is kept too', () async {
    final other = jsonEncode({
      'id': 'other.bin',
      'source': {'type': 'teleport'},
      'installedAt': '2026-12-01T10:00:00.000',
      'sizeBytes': 1,
      'type': 'ModelType.inference',
      'hasLoraWeights': false,
    });
    await prefs.setString('model_other.bin', other);
    await prefs.setString('model_index', jsonEncode([id, 'other.bin']));

    expect(await repository.loadModel('other.bin'), isNull);
    expect(prefs.getString('model_other.bin'), other);
    expect(await repository.isUnknownRecord('other.bin'), isTrue);
  });

  test('is neither rewritten nor deleted', () async {
    await expectLater(
      repository.saveModel(
        ModelInfo(
          id: id,
          source: ModelSource.network('https://example.com/other.bin'),
          installedAt: DateTime(2026),
          sizeBytes: 1,
          type: repo.ModelType.inference,
          hasLoraWeights: false,
        ),
      ),
      throwsA(isA<StateError>()),
    );
    await repository.deleteModel(id);
    expect(prefs.getString('model_$id'), record);
  });

  test(
    'making a spec of its file ready is refused before any request',
    () async {
      // Panel on #910: the web's ensureModelReadyFromSpec decided from
      // isInstalled alone, which is false for this record, and downloaded the
      // file under its name before saveModel threw.
      final downloads = _RecordingWebDownloads();
      ServiceRegistry.reset();
      addTearDown(ServiceRegistry.reset);
      await ServiceRegistry.initialize(downloadService: downloads);
      final spec = InferenceModelSpec(
        name: 'future-image',
        modelSource: ModelSource.network('https://example.com/$id'),
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.binary,
      );

      await expectLater(
        WebModelManager().ensureModelReadyFromSpec(spec),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            contains('newer version of the app'),
          ),
        ),
      );
      expect(downloads.calls, isEmpty, reason: 'nothing requested or written');
      expect(prefs.getString('model_$id'), record);
    },
  );

  test(
    'a load of an STT model of its file is refused as a newer version\'s',
    () async {
      // Panel on #910: the web shell's createSttModel found no paths for it
      // (isInstalled is false) and said "STT model file paths not found".
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
      ServiceRegistry.reset();
      addTearDown(ServiceRegistry.reset);
      await ServiceRegistry.initialize();
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
      await manager.ensureInitialized();
      final spec = SttModelSpec(
        name: 'future-stt',
        modelSource: ModelSource.network('https://example.com/$id'),
        tokenizerSource: ModelSource.network(
          'https://example.com/stt_tokenizer.json',
        ),
        sttModelType: SttModelType.moonshine,
      );
      // The tokenizer's record; the model's is the newer version's.
      await recordFilesOf(spec);
      await activateInstalledModel(manager, spec);

      await expectLater(
        FlutterEdgeAi.getActiveStt(),
        throwsA(
          isA<ModelStorageException>().having(
            (e) => e.message,
            'message',
            contains('newer version of the app'),
          ),
        ),
      );
    },
  );
}

/// Records every download or cache call: none may come for a file a foreign
/// record owns. The registry reads its cache service at start, which is not
/// a call on a file.
final class _RecordingWebDownloads implements WebDownloadService {
  final calls = <Symbol>[];

  @override
  late final WebCacheService cacheService = _RecordingCache(calls);

  @override
  WebOPFSService? get opfsService => null;

  @override
  WebStorageMode get webStorageMode => WebStorageMode.cacheApi;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    return super.noSuchMethod(invocation);
  }
}

final class _RecordingCache implements WebCacheService {
  _RecordingCache(this.calls);

  final List<Symbol> calls;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    return super.noSuchMethod(invocation);
  }
}
