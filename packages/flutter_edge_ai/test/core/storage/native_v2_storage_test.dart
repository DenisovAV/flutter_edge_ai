// Install storage v2 in a registry: which specs it installs, and where the
// files of a spec's own installation are, whichever installation answers
// for a file name.
//
// Run: flutter test test/core/storage/native_v2_storage_test.dart

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/native_v2_storage.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;

void main() {
  late Directory root;
  late InMemoryInstallStateStore store;
  late InMemoryModelRepository legacy;
  late NativeV2Storage v2;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('fea_v2_storage_');
    store = InMemoryInstallStateStore();
    legacy = InMemoryModelRepository();
    v2 = NativeV2Storage(
      store: store,
      legacy: legacy,
      lane: LifecycleLane(),
      fetch: (source, part, {cancelToken, onProgress}) =>
          throw UnimplementedError(),
      openRoot: () async => root.path,
      replay: () async => true,
      partIsHeld: (_) async => false,
    );
  });

  tearDown(() => root.delete(recursive: true));

  InferenceModelSpec llm(String url) => InferenceModelSpec(
    name: 'shared',
    modelSource: ModelSource.network(url),
    modelType: ModelType.gemmaIt,
  );
  final embedder = EmbeddingModelSpec(
    name: 'shared',
    modelSource: ModelSource.network('https://e.example/shared.task'),
    tokenizerSource: ModelSource.network('https://e.example/t.model'),
  );

  Future<void> publish(ModelSpec spec, DateTime at) {
    final d = InstallationDraft.of(spec);
    return store.put(
      'inst_${d.installationId}',
      d
          .manifest(
            sizes: {for (final f in d.files) f.path: 1},
            installedAt: at,
          )
          .encode(),
    );
  }

  test('a native network or asset spec with no 2.8 record installs through '
      'v2; one with a 2.8 record of any file, or another source, does '
      'not', () async {
    expect(await v2.draftFor(llm('https://a.example/m.task')), isNotNull);
    expect(
      await v2.draftFor(
        InferenceModelSpec(
          name: 'm',
          modelSource: ModelSource.file('/user/m.task'),
          modelType: ModelType.gemmaIt,
        ),
      ),
      isNull,
    );
    await legacy.saveModel(
      repo.ModelInfo(
        id: 'm.task',
        source: ModelSource.network('https://a.example/m.task'),
        installedAt: DateTime.utc(2026),
        sizeBytes: 1,
        type: repo.ModelType.inference,
        hasLoraWeights: false,
      ),
    );
    expect(await v2.draftFor(llm('https://a.example/m.task')), isNull);

    // A name its URL gave that no manifest of this release can hold.
    expect(await v2.draftFor(llm('https://a.example/gemma:2b.task')), isNull);
  });

  test('the files of a spec are its own installation\'s, though another '
      'installed later answers for the name', () async {
    final older = llm('https://a.example/shared.task');
    await publish(older, DateTime.utc(2026, 12, 1));
    await publish(embedder, DateTime.utc(2026, 12, 2));

    final olderDigest = InstallationDraft.of(older).digest;
    expect(await v2.filesOf(older), {
      'shared.task': p.join(root.path, 'installs', olderDigest, 'shared.task'),
    });
    expect(
      (await v2.records.loadModel('shared.task'))!.v2Path,
      contains(InstallationDraft.of(embedder).digest),
    );
    expect(await v2.filesOf(llm('https://b.example/shared.task')), isNull);
  });

  test('release: a name the 2.8 path installed again leaves every v2 '
      'installation listing it, bytes and reference; the 2.8 record '
      'stays', () async {
    final older = llm('https://a.example/m.task');
    await publish(older, DateTime.utc(2026, 12, 1));
    final dir = p.join(
      root.path,
      'installs',
      InstallationDraft.of(older).digest,
    );
    File(p.join(dir, 'm.task'))
      ..createSync(recursive: true)
      ..writeAsStringSync('v2');
    final record = repo.ModelInfo(
      id: 'm.task',
      source: ModelSource.file('/user/m.task'),
      installedAt: DateTime.utc(2026, 12, 3),
      sizeBytes: 1,
      type: repo.ModelType.inference,
      hasLoraWeights: false,
    );
    await legacy.saveModel(record);

    await v2.release({'m.task'});

    expect(Directory(dir).existsSync(), isFalse);
    expect(await v2.filesOf(older), isNull);
    expect((await v2.records.loadModel('m.task'))!.source, record.source);
  });
}
