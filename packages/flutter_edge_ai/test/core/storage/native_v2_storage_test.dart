// Install storage v2 in a registry: which specs it installs, and where the
// files of a spec's own installation are, whichever installation answers
// for a file name.
//
// Run: flutter test test/core/storage/native_v2_storage_test.dart

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/handlers/fetched_file.dart';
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

    // A file named like a part: the sweep would take it for one.
    expect(await v2.draftFor(llm('https://a.example/m.task.part')), isNull);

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

  test('removeReplaced: the installations a new one replaces go, manifest '
      'and directory; others stay', () async {
    final old = llm('https://a.example/m.task');
    final next = llm('https://b.example/m.task');
    final other = llm('https://a.example/o.task');
    for (final (spec, at) in [
      (old, DateTime.utc(2026, 12, 1)),
      (other, DateTime.utc(2026, 12, 1)),
      (next, DateTime.utc(2026, 12, 2)),
    ]) {
      await publish(spec, at);
      final d = InstallationDraft.of(spec);
      File(p.join(root.path, 'installs', d.digest, d.files.first.path))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
    }

    await v2.removeReplaced(InstallationDraft.of(next));

    expect(await v2.filesOf(old), isNull);
    expect(
      Directory(
        p.join(root.path, 'installs', InstallationDraft.of(old).digest),
      ).existsSync(),
      isFalse,
    );
    expect(await v2.filesOf(next), isNotNull);
    expect(await v2.filesOf(other), isNotNull);
  });

  test('another running instance of the app holding the root: the startup '
      'sweep deletes nothing; once it is gone, the sweep runs', () async {
    if (Platform.isWindows) return; // the helper locks with POSIX fcntl
    await store.put('root', '{"schema":1}');
    final stray = Directory(p.join(root.path, 'installs', '0123456789abcdef'))
      ..createSync(recursive: true);
    File(p.join(stray.path, 'x.task.part')).writeAsStringSync('x');

    final other = await Process.start('python3', [
      '-c',
      'import fcntl,sys,time\n'
          'f=open(sys.argv[1],"a")\n'
          'fcntl.lockf(f,fcntl.LOCK_EX)\n'
          'print("locked",flush=True)\n'
          'time.sleep(60)',
      p.join(root.path, '.lock'),
    ]);
    addTearDown(other.kill);
    await other.stdout.first;

    await v2.recover();
    expect(stray.existsSync(), isTrue, reason: 'not this instance\'s to sweep');

    other.kill();
    await other.exitCode;
    await v2.recover();
    expect(stray.existsSync(), isFalse);
  });

  test('on Windows a spec whose longest v2 path with .part reaches 260 '
      'characters stays on the 2.8 path', () async {
    NativeV2Storage onWindows(String rootPath) => NativeV2Storage(
      store: store,
      legacy: legacy,
      lane: LifecycleLane(),
      fetch: (source, part, {cancelToken, onProgress}) =>
          throw UnimplementedError(),
      openRoot: () async => rootPath,
      replay: () async => true,
      partIsHeld: (_) async => false,
      platform: TargetPlatform.windows,
    );
    // <root>\installs\<16 hex>\<name>.part: 9 + 1 + 16 + 1 + 5 around.
    const root = r'C:\Users\me\AppData\Local\flutter_edge_ai.v2\_\app';
    String name(int length) => '${'n' * (length - 5)}.task';
    final fits = 259 - (root.length + 1 + 8 + 1 + 16 + 1 + 5);
    expect(
      await onWindows(root).draftFor(llm('https://a.example/${name(fits)}')),
      isNotNull,
    );
    expect(
      await onWindows(
        root,
      ).draftFor(llm('https://a.example/${name(fits + 1)}')),
      isNull,
    );
    // Elsewhere the length is not checked.
    expect(
      await v2.draftFor(llm('https://a.example/${name(fits + 1)}')),
      isNotNull,
    );
  });

  test('removeReplaced leaves an installation an install of it is writing '
      'now: that install publishes it again', () async {
    var gate = Completer<void>()..complete();
    final fetching = <String>[];
    final storage = NativeV2Storage(
      store: store,
      legacy: legacy,
      lane: LifecycleLane(),
      fetch: (source, part, {cancelToken, onProgress}) async {
        fetching.add(part);
        File(part).writeAsBytesSync(List.filled(4, 1));
        await gate.future;
        return FetchedFile(4);
      },
      openRoot: () async => root.path,
      replay: () async => true,
      partIsHeld: (_) async => false,
    );
    final old = InstallationDraft.of(llm('https://a.example/shared.task'));
    await storage.install(old);
    File(p.join(root.path, 'installs', old.digest, 'shared.task')).deleteSync();

    gate = Completer<void>();
    final repair = storage.install(old);
    while (fetching.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await storage.removeReplaced(
      InstallationDraft.of(llm('https://b.example/shared.task')),
    );
    gate.complete();
    await repair;

    expect(
      await storage.filesOf(llm('https://a.example/shared.task')),
      isNotNull,
    );
  });
}
