// Install storage v2 in a registry: which specs it installs, and where the
// files of a spec's own installation are, whichever installation answers
// for a file name.
//
// Run: flutter test test/core/storage/native_v2_storage_test.dart

import 'dart:async';
import 'dart:convert';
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

  group('uninstall and the name-keyed deletes never take another '
      'installation\'s other files', () {
    EmbeddingModelSpec emb(String model) => EmbeddingModelSpec(
      name: model,
      modelSource: ModelSource.network('https://e.example/$model'),
      tokenizerSource: ModelSource.network('https://e.example/tok.json'),
      tokenizerFilename: 'shared.json',
    );
    String fileOf(ModelSpec spec, String name) =>
        p.join(root.path, 'installs', InstallationDraft.of(spec).digest, name);
    Future<void> installed(ModelSpec spec, DateTime at) async {
      await publish(spec, at);
      for (final f in InstallationDraft.of(spec).files) {
        File(fileOf(spec, f.path))
          ..createSync(recursive: true)
          ..writeAsStringSync('x');
      }
    }

    final a = emb('a.tflite');
    final b = emb('b.tflite');

    test('uninstall of a spec takes its own installation only, and names '
        'its files', () async {
      await installed(a, DateTime.utc(2026, 12, 1));
      await installed(b, DateTime.utc(2026, 12, 2));

      expect(await v2.uninstall(b), {'b.tflite', 'shared.json'});

      expect(await v2.filesOf(b), isNull);
      expect(Directory(p.dirname(fileOf(b, 'b.tflite'))).existsSync(), isFalse);
      expect(await v2.filesOf(a), isNotNull);
      expect(File(fileOf(a, 'a.tflite')).existsSync(), isTrue);
      expect(File(fileOf(a, 'shared.json')).existsSync(), isTrue);
      expect(await v2.uninstall(b), isEmpty, reason: 'nothing left');
    });

    test('a record deleted by name (uninstallModel, a 2.8 install\'s '
        'verification) leaves every installation listing it, with its bytes '
        'there, and nothing else: a required file included', () async {
      await installed(a, DateTime.utc(2026, 12, 1));
      await installed(b, DateTime.utc(2026, 12, 2));

      await v2.records.deleteModel('shared.json');

      expect(await v2.records.loadModel('shared.json'), isNull);
      for (final (spec, model) in [(a, 'a.tflite'), (b, 'b.tflite')]) {
        expect(File(fileOf(spec, 'shared.json')).existsSync(), isFalse);
        expect(File(fileOf(spec, model)).existsSync(), isTrue);
        expect(await v2.records.loadModel(model), isNotNull);
      }
    });

    test('release (a 2.8 install takes a name) does the same', () async {
      await installed(a, DateTime.utc(2026, 12, 1));

      await v2.release({'shared.json'});

      expect(File(fileOf(a, 'shared.json')).existsSync(), isFalse);
      expect(File(fileOf(a, 'a.tflite')).existsSync(), isTrue);
      expect(await v2.records.loadModel('a.tflite'), isNotNull);
    });

    test('a name an installation lists last takes the installation, '
        'directory included; an optional file (a LoRA) leaves its '
        'manifest, whose rev rises', () async {
      final withLora = InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.network('https://m.example/m.task'),
        loraSource: ModelSource.network('https://m.example/l.bin'),
        modelType: ModelType.gemmaIt,
      );
      await installed(withLora, DateTime.utc(2026, 12, 1));
      final lora = InstallationDraft.of(withLora).files[1].path;

      await v2.records.deleteModel(lora);

      final stored =
          jsonDecode(
                store
                    .snapshot['inst_${InstallationDraft.of(withLora).installationId}']!,
              )
              as Map<String, dynamic>;
      expect(stored['rev'], 2);
      expect(File(fileOf(withLora, lora)).existsSync(), isFalse);
      expect(File(fileOf(withLora, 'm.task')).existsSync(), isTrue);

      await v2.records.deleteModel('m.task');
      expect(await v2.filesOf(withLora), isNull);
      expect(
        Directory(p.dirname(fileOf(withLora, 'm.task'))).existsSync(),
        isFalse,
      );
    });

    test('bytes that cannot be deleted are left for the next start; the '
        'record goes, and nothing throws', () async {
      if (Platform.isWindows) return; // directory permissions differ
      await installed(a, DateTime.utc(2026, 12, 1));
      final dir = p.dirname(fileOf(a, 'a.tflite'));
      Process.runSync('chmod', ['555', dir]);
      addTearDown(() => Process.runSync('chmod', ['755', dir]));

      await v2.records.deleteModel('shared.json');

      expect(await v2.records.loadModel('shared.json'), isNull);
      expect(File(fileOf(a, 'shared.json')).existsSync(), isTrue);
    });

    test('an installation an install writes now keeps its bytes: that '
        'install publishes it again', () async {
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
      await storage.install(InstallationDraft.of(a));
      File(fileOf(a, 'a.tflite')).deleteSync();
      gate = Completer<void>();
      final repair = storage.install(InstallationDraft.of(a));
      while (fetching.length < 3) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      await storage.records.deleteModel('shared.json');
      expect(
        File(fileOf(a, 'shared.json')).existsSync(),
        isTrue,
        reason: 'a name-keyed delete leaves its bytes too',
      );
      final printed = <String>[];
      await runZoned(
        () => storage.uninstall(a),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(printed, [contains('installs it again')]);
      expect(File('${fileOf(a, 'a.tflite')}.part').existsSync(), isTrue);
      gate.complete();
      await repair;
      expect(await storage.filesOf(a), isNotNull);
    });

    /// [a] installed, then a repair of it that keeps its model's part and
    /// fails on its tokenizer: a part kept for reuse, no install running.
    Future<NativeV2Storage> withKeptPart() async {
      var failing = false;
      final storage = NativeV2Storage(
        store: store,
        legacy: legacy,
        lane: LifecycleLane(),
        fetch: (source, part, {cancelToken, onProgress}) async {
          if (failing && part.endsWith('shared.json.part')) {
            throw const HttpException('refused');
          }
          File(part).writeAsBytesSync(List.filled(4, 1));
          return FetchedFile(4);
        },
        openRoot: () async => root.path,
        replay: () async => true,
        partIsHeld: (_) async => false,
      );
      await storage.install(InstallationDraft.of(a));
      File(fileOf(a, 'a.tflite')).deleteSync();
      File(fileOf(a, 'shared.json')).deleteSync();
      failing = true;
      await expectLater(
        storage.install(InstallationDraft.of(a)),
        throwsA(isA<HttpException>()),
      );
      expect(File('${fileOf(a, 'a.tflite')}.part').existsSync(), isTrue);
      return storage;
    }

    test('a part kept for reuse is no install running: the uninstall takes '
        'the directory, the part included', () async {
      final storage = await withKeptPart();

      await storage.uninstall(a);

      expect(Directory(p.dirname(fileOf(a, 'a.tflite'))).existsSync(), isFalse);
    });

    test(
      'a part kept for reuse does not keep a replaced installation',
      () async {
        final storage = await withKeptPart();
        final newer = EmbeddingModelSpec(
          name: 'a.tflite',
          modelSource: ModelSource.network('https://other.example/a.tflite'),
          tokenizerSource: ModelSource.network('https://e.example/tok.json'),
          tokenizerFilename: 'shared.json',
        );

        await storage.removeReplaced(InstallationDraft.of(newer));

        expect(await storage.filesOf(a), isNull);
        expect(
          Directory(p.dirname(fileOf(a, 'a.tflite'))).existsSync(),
          isFalse,
        );
      },
    );

    test('a spec of another source than the installation of its names and '
        'role (its URL changed since): that installation is its slot, as a '
        '2.8 file of that name was, and goes', () async {
      final moved = EmbeddingModelSpec(
        name: 'a.tflite',
        modelSource: ModelSource.network('https://moved.example/a.tflite'),
        tokenizerSource: ModelSource.network('https://e.example/tok.json'),
        tokenizerFilename: 'shared.json',
      );
      await installed(a, DateTime.utc(2026, 12, 1));

      expect(await v2.uninstall(moved), {'a.tflite', 'shared.json'});
      expect(await v2.filesOf(a), isNull);
      expect(Directory(p.dirname(fileOf(a, 'a.tflite'))).existsSync(), isFalse);
    });

    test('a restored spec two installations of its role could be (one not '
        'yet replaced by the other) takes neither', () async {
      final other = EmbeddingModelSpec(
        name: 'a.tflite',
        modelSource: ModelSource.network('https://other.example/a.tflite'),
        tokenizerSource: ModelSource.network('https://e.example/tok.json'),
        tokenizerFilename: 'shared.json',
      );
      await installed(a, DateTime.utc(2026, 12, 1));
      await installed(other, DateTime.utc(2026, 12, 2));
      final restored = EmbeddingModelSpec(
        name: 'a.tflite',
        modelSource: ModelSource.file(fileOf(a, 'a.tflite')),
        tokenizerSource: ModelSource.file(fileOf(other, 'shared.json')),
        tokenizerFilename: 'shared.json',
      );

      expect(await v2.uninstall(restored), isEmpty);
      expect(await v2.filesOf(a), isNotNull);
      expect(await v2.filesOf(other), isNotNull);
    });

    test('a spec of another source (bundled, or kept on the 2.8 path) has '
        'no installation to restore from, though one of its names and role '
        'is installed: its activation writes none', () async {
      await installed(a, DateTime.utc(2026, 12, 1));
      final bundled = EmbeddingModelSpec(
        name: 'a.tflite',
        modelSource: ModelSource.bundled('a.tflite'),
        tokenizerSource: ModelSource.bundled('shared.json'),
        tokenizerFilename: 'shared.json',
      );
      expect(await v2.installationOf(bundled), isNull);
      expect(
        await v2.installationOf(a),
        InstallationDraft.of(a).installationId,
      );
      final restored = EmbeddingModelSpec(
        name: 'a.tflite',
        modelSource: ModelSource.file(fileOf(a, 'a.tflite')),
        tokenizerSource: ModelSource.file(fileOf(a, 'shared.json')),
        tokenizerFilename: 'shared.json',
      );
      expect(
        await v2.installationOf(restored),
        InstallationDraft.of(a).installationId,
        reason: 'a spec restored from its files is that installation',
      );
    });

    test('an installation that no longer lists every file of the spec (a '
        '2.8 install took a name) names no active model', () async {
      await installed(a, DateTime.utc(2026, 12, 1));
      await v2.release({'shared.json'});
      expect(await v2.installationOf(a), isNull);
    });

    test('an installation not installed names no active model, and gives no '
        'sources', () async {
      final d = InstallationDraft.of(a);
      await store.put(
        'inst_${d.installationId}',
        d
            .manifest(
              sizes: {for (final f in d.files) f.path: 1},
              installedAt: DateTime.utc(2026),
            )
            .encode()
            .replaceFirst('"state":"installed"', '"state":"damaged"'),
      );
      expect(store.snapshot['inst_${d.installationId}'], contains('"damaged"'));
      expect(await v2.installationOf(a), isNull);
      expect(await v2.sourcesOfInstallation(d.installationId), isNull);
    });

    test('an uninstall of a model install storage v2 does not hold opens '
        'nothing: a root that cannot open does not fail it', () async {
      final storage = NativeV2Storage(
        store: store,
        legacy: legacy,
        lane: LifecycleLane(),
        fetch: (source, part, {cancelToken, onProgress}) =>
            throw UnimplementedError(),
        openRoot: () async => throw StateError('no root'),
        replay: () async => true,
        partIsHeld: (_) async => false,
      );
      final ownFile = InferenceModelSpec(
        name: 'mine',
        modelSource: ModelSource.file('/user/mine.task'),
        modelType: ModelType.gemmaIt,
      );
      expect(await storage.uninstall(ownFile), isEmpty);
      expect(await storage.uninstall(llm('https://a.example/x.task')), isEmpty);
    });

    test('a record deleted by name waits for the lane', () async {
      final lane = LifecycleLane();
      final storage = NativeV2Storage(
        store: store,
        legacy: legacy,
        lane: lane,
        fetch: (source, part, {cancelToken, onProgress}) =>
            throw UnimplementedError(),
        openRoot: () async => root.path,
        replay: () async => true,
        partIsHeld: (_) async => false,
      );
      await installed(a, DateTime.utc(2026, 12, 1));
      final hold = Completer<void>();
      final held = lane.run(() => hold.future);
      var done = false;
      final deleting = storage.records
          .deleteModel('shared.json')
          .then((_) => done = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(done, isFalse);
      expect(File(fileOf(a, 'shared.json')).existsSync(), isTrue);
      hold.complete();
      await held;
      await deleting;
      expect(File(fileOf(a, 'shared.json')).existsSync(), isFalse);
    });

    test('an uninstall waits for the lane', () async {
      final lane = LifecycleLane();
      final storage = NativeV2Storage(
        store: store,
        legacy: legacy,
        lane: lane,
        fetch: (source, part, {cancelToken, onProgress}) =>
            throw UnimplementedError(),
        openRoot: () async => root.path,
        replay: () async => true,
        partIsHeld: (_) async => false,
      );
      await installed(a, DateTime.utc(2026, 12, 1));
      final hold = Completer<void>();
      final held = lane.run(() => hold.future);
      var done = false;
      final uninstalling = storage.uninstall(a).then((_) => done = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(done, isFalse);
      expect(await storage.filesOf(a), isNotNull);
      hold.complete();
      await held;
      await uninstalling;
      expect(await storage.filesOf(a), isNull);
    });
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
    // The helper locks with POSIX fcntl, through python3.
    if (Platform.isWindows || !_hasPython3) return;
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

    final printed = <String>[];
    await runZoned(
      v2.recover,
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    expect(stray.existsSync(), isTrue, reason: 'not this instance\'s to sweep');
    expect(
      printed.where((l) => l.contains('WARNING')),
      isEmpty,
      reason: 'a lock another process holds is no failure',
    );

    other.kill();
    await other.exitCode;
    await v2.recover();
    expect(stray.existsSync(), isFalse);
  });

  test('another running instance holding the root: the start check drops '
      'nothing either (its store may show what it installs now)', () async {
    // The helper locks with POSIX fcntl, through python3.
    if (Platform.isWindows || !_hasPython3) return;
    await store.put('root', '{"schema":1}');
    await publish(embedder, DateTime.utc(2026, 12, 1)); // its files missing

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

    await v2.dropUninstalled();
    expect(await v2.records.isInstalled('shared.task'), isTrue);

    other.kill();
    await other.exitCode;
    await v2.dropUninstalled();
    expect(await v2.records.isInstalled('shared.task'), isFalse);
  });

  test('only a lock another process holds reads as held; any other lock '
      'error (no lock support on the file system, a refusal) is said', () {
    FileSystemException error(int code) =>
        FileSystemException('lock', '/r/.lock', OSError('', code));
    for (final (platform, held, other) in [
      (TargetPlatform.windows, 33, 5), // ERROR_LOCK_VIOLATION; access denied
      (TargetPlatform.linux, 11, 37), // EAGAIN; ENOLCK
      (TargetPlatform.android, 11, 37),
      (TargetPlatform.macOS, 35, 77), // EAGAIN; ENOLCK
      (TargetPlatform.iOS, 35, 77),
    ]) {
      expect(lockHeldElsewhere(error(held), platform: platform), isTrue);
      expect(
        lockHeldElsewhere(error(13), platform: platform),
        platform != TargetPlatform.windows,
      );
      expect(lockHeldElsewhere(error(other), platform: platform), isFalse);
    }
    expect(
      lockHeldElsewhere(
        const FileSystemException('lock'),
        platform: TargetPlatform.linux,
      ),
      isFalse,
    );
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

/// Whether python3, which the lock tests' other process runs, is here.
final bool _hasPython3 = () {
  try {
    return Process.runSync('python3', ['--version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}();
