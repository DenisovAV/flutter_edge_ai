// Install storage v2, C6: every file of an installed manifest reads as a
// record, ahead of the 2.8 records, and its location is its file under the
// v2 root. The 2.8 fallback goes in 2c.
//
// Run: flutter test test/core/storage/manifest_model_repository_test.dart

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;

import '../../support/v2_test_root.dart' show DraftDirs;

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/lifecycle/activation_step.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show coreCopyLocation;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show DirectoryBundleFile;
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/manifest_model_repository.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;

import '../../support/temp_path_provider.dart';

void main() {
  const root = '/data/root';
  late InMemoryInstallStateStore store;
  late InMemoryModelRepository legacy;
  late ManifestModelRepository repository;
  late List<String> forgotten;

  setUp(() {
    forgotten = [];
    store = InMemoryInstallStateStore();
    legacy = InMemoryModelRepository();
    repository = ManifestModelRepository(
      legacy: legacy,
      store: store,
      root: () async => root,
      forgetName: (id) async => forgotten.add(id),
    );
  });

  final embedder = InstallationDraft.of(
    EmbeddingModelSpec(
      name: 'emb',
      modelSource: ModelSource.network('https://example.com/emb.tflite'),
      tokenizerSource: ModelSource.network('https://example.com/t.model'),
    ),
  );

  Future<void> publish(InstallationDraft d, {DateTime? at, int size = 10}) =>
      store.put(
        'inst_${d.installationId}',
        d
            .manifest(
              sizes: {for (final f in d.files) f.path: size},
              installedAt: at ?? DateTime.utc(2026, 12, 1),
            )
            .encode(),
      );

  repo.ModelInfo legacyRecord(String id) => repo.ModelInfo(
    id: id,
    source: ModelSource.network('https://example.com/$id'),
    installedAt: DateTime.utc(2026),
    sizeBytes: 5,
    type: repo.ModelType.inference,
    hasLoraWeights: false,
  );

  test('each file of an installed manifest reads as a record with its '
      'source, size, role and location', () async {
    await publish(embedder);

    final model = (await repository.loadModel('emb.tflite'))!;
    expect(
      (model.source as NetworkSource).url,
      'https://example.com/emb.tflite',
    );
    expect(model.sizeBytes, 10);
    expect(model.type, repo.ModelType.embedding);
    expect(model.installedAt, DateTime.utc(2026, 12, 1));
    expect(model.v2Path, p.join(root, 'i', embedder.dir, 'emb.tflite'));
    expect((await repository.loadModel('emb__t.model'))!.v2Path, isNotNull);
    expect(await repository.isInstalled('emb.tflite'), isTrue);
    expect(await coreCopyLocation(model), model.v2Path);
  });

  test('a record of a v2 file is not written as a 2.8 record', () async {
    await publish(embedder);
    final record = (await repository.loadModel('emb.tflite'))!;
    await expectLater(repository.saveModel(record), throwsArgumentError);
    expect(await legacy.isInstalled('emb.tflite'), isFalse);
  });

  test('a 2.8 record reads as before, with no v2 location', () async {
    await legacy.saveModel(legacyRecord('old.task'));
    final record = (await repository.loadModel('old.task'))!;
    expect(record.v2Path, isNull);
    expect(record.sizeBytes, 5);
    expect(await repository.isInstalled('old.task'), isTrue);
    expect(await repository.isInstalled('none.task'), isFalse);
    expect(await repository.loadModel('none.task'), isNull);
  });

  test('the list holds both, a manifest\'s file ahead of a 2.8 record of '
      'its name', () async {
    await publish(embedder);
    await legacy.saveModel(legacyRecord('old.task'));
    await legacy.saveModel(legacyRecord('emb.tflite'));

    final listed = {
      for (final r in await repository.listInstalled()) r.id: r.v2Path,
    };
    expect(
      listed.keys,
      unorderedEquals(['emb.tflite', 'emb__t.model', 'old.task']),
    );
    expect(listed['emb.tflite'], isNotNull);
    expect(listed['old.task'], isNull);
    expect((await repository.loadModel('emb.tflite'))!.v2Path, isNotNull);
  });

  test('of two manifests naming one file, the later install answers', () async {
    final a = _inference('https://example.com/a/m.task');
    final b = _inference('https://example.com/b/m.task');
    await publish(a, at: DateTime.utc(2026, 12, 2), size: 2);
    await publish(b, at: DateTime.utc(2026, 12, 1), size: 1);

    final record = (await repository.loadModel('m.task'))!;
    expect(record.sizeBytes, 2);
    expect(record.v2Path, contains(a.dir));
    expect(
      [for (final r in await repository.listInstalled()) r.id],
      ['m.task'],
    );
  });

  test('a later release\'s manifest and one this release cannot read name '
      'no record', () async {
    await store.put('inst_inference:0000000000000001', 'not json');
    await store.put(
      'inst_inference:0000000000000002',
      '{"schema":2,"installationId":"inference:0000000000000002",'
          '"role":"inference","files":[{"path":"x.task",'
          '"artifact":"v2:0000000000000002/x.task"}]}',
    );
    expect(await repository.loadModel('x.task'), isNull);
    expect(await repository.listInstalled(), isEmpty);

    // Read past them: an own manifest whose key sorts after them answers.
    await publish(_inference('https://example.com/a/m.task'));
    expect(await repository.isInstalled('m.task'), isTrue);
  });

  test('a damaged installation names no record', () async {
    final damaged =
        embedder
            .manifest(
              sizes: {for (final f in embedder.files) f.path: 1},
              installedAt: DateTime.utc(2026),
            )
            .toJson()
          ..['state'] = 'damaged';
    await store.put('inst_${embedder.installationId}', jsonEncode(damaged));
    expect(await repository.loadModel('emb.tflite'), isNull);
  });

  test(
    'a directory member\'s location has the platform\'s separators',
    () async {
      final draft = InstallationDraft.of(
        InferenceModelSpec(
          name: 'phi',
          modelSource: ModelSource.network(
            'https://example.com/phi/model.onnx',
          ),
          modelType: ModelType.general,
          fileType: ModelFileType.onnx,
          directoryFiles: [
            DirectoryBundleFile.member(
              modelId: 'phi',
              bareName: 'model.onnx',
              primaryName: 'model.onnx',
              source: ModelSource.network('https://example.com/phi/model.onnx'),
            ),
          ],
        ),
      );
      await publish(draft);
      expect(
        (await repository.loadModel('phi/model.onnx'))!.v2Path,
        p.join(root, 'i', draft.dir, 'phi', 'model.onnx'),
      );
    },
  );

  test('writes and foreign records are the 2.8 repository\'s', () async {
    await repository.saveModel(legacyRecord('w.task'));
    expect(await legacy.isInstalled('w.task'), isTrue);
    await repository.deleteModel('w.task');
    expect(await legacy.isInstalled('w.task'), isFalse);
    expect(await repository.isUnknownRecord('w.task'), isFalse);
    expect(await repository.listUnknownRecordFileNames(), isEmpty);
    expect(await repository.listUnknownRecordOwnedFileNames(), isEmpty);
  });

  test('an activation reads a manifest\'s files where they are under the v2 '
      'root', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await useTempPathProvider();
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('fea_v2_repo_');
    addTearDown(() => dir.delete(recursive: true));
    ServiceRegistry.reset();
    addTearDown(ServiceRegistry.reset);
    await ServiceRegistry.initialize(
      modelRepository: ManifestModelRepository(
        legacy: legacy,
        store: store,
        root: () async => dir.path,
        forgetName: (_) async {},
      ),
    );
    await publish(embedder);
    final spec = EmbeddingModelSpec(
      name: 'emb',
      modelSource: ModelSource.network('https://example.com/emb.tflite'),
      tokenizerSource: ModelSource.network('https://example.com/t.model'),
    );
    var activated = 0;

    await expectLater(
      runActivationStep(spec, activate: () async => activated++),
      throwsA(isA<StateError>()),
      reason: 'the files are not there yet',
    );
    for (final f in embedder.files) {
      File(p.join(dir.path, 'i', embedder.dir, f.path))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
    }
    await runActivationStep(spec, activate: () async => activated++);
    expect(activated, 1);
  });

  test('deleteModel (9.3 (a)): install storage v2 forgets the name, then '
      'the 2.8 record of it goes', () async {
    await legacy.saveModel(legacyRecord('old.task'));
    await repository.deleteModel('old.task');
    expect(forgotten, ['old.task']);
    expect(await legacy.isInstalled('old.task'), isFalse);
  });
}

InstallationDraft _inference(String url) => InstallationDraft.of(
  InferenceModelSpec(
    name: 'm',
    modelSource: ModelSource.network(url),
    modelType: ModelType.gemmaIt,
  ),
);
