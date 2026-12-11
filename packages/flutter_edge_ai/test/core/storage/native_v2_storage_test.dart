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

import '../../support/v2_test_root.dart' show DraftDirs;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/handlers/fetched_file.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart'
    show debugWindowsPaths;
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/native_v2_storage.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;

void main() {
  late Directory root;
  late InMemoryInstallStateStore store;
  late InMemoryModelRepository legacy;
  late NativeV2Storage v2;
  late List<String> forgotten;

  setUp(() async {
    forgotten = [];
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
      forgetLegacy: (name) async => forgotten.add(name),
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

  test('a native network or asset spec installs through v2, a 2.8 record '
      'of its name or not; another source does not; a name v2 cannot hold '
      'is refused by name', () async {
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
    expect(
      await v2.draftFor(llm('https://a.example/m.task')),
      isNotNull,
      reason: 'a name is 2.8 or v2: the v2 install takes it from 2.8',
    );

    // A file named like a part: the sweep would take it for one.
    await expectLater(
      v2.draftFor(llm('https://a.example/m.task.part')),
      throwsA(
        isA<ModelStorageException>().having(
          (e) => e.message,
          'message',
          allOf(contains('m.task.part'), contains('.part')),
        ),
      ),
    );

    // A name Windows cannot hold: off Windows it installs as any other.
    expect(
      await v2.draftFor(llm('https://a.example/gemma:2b.task')),
      isNotNull,
    );
    debugWindowsPaths = true;
    addTearDown(() => debugWindowsPaths = null);
    await expectLater(
      v2.draftFor(llm('https://a.example/gemma:2b.task')),
      throwsA(
        isA<ModelStorageException>().having(
          (e) => e.message,
          'message',
          contains('gemma:2b.task'),
        ),
      ),
    );
  });

  group('pinOf for a load', () {
    final spec = llm('https://a.example/pinned.task');
    String id() => InstallationDraft.of(spec).installationId;

    test(
      'a pinned installation gives its pin, for a load as for an install',
      () async {
        final d = InstallationDraft.of(
          spec,
        ).fromCatalog((name: 'catalog_a', variant: 'tiny'));
        await store.put(
          'inst_${d.installationId}',
          d
              .manifest(
                sizes: {for (final f in d.files) f.path: 1},
                installedAt: DateTime.utc(2026),
              )
              .encode(),
        );
        for (final forLoad in [false, true]) {
          final pin = await v2.pinOf(spec, forLoad: forLoad);
          expect(pin?.pin.name, 'catalog_a');
        }
      },
    );

    final builtIn = InferenceModelSpec(
      name: 'os-model',
      modelSource: ModelSource.bundled('os-model'),
      modelType: ModelType.general,
      fileType: ModelFileType.builtIn,
    );
    for (final (kind, model, idOf) in [
      ('file', spec, () => id()),
      (
        'built-in',
        builtIn,
        () => InstallationDraft.fileless(builtIn).installationId,
      ),
    ]) {
      for (final (why, raw, remedy) in [
        ('cannot be read', 'not json', 'Install it again.'),
        (
          'was written by a newer version of the app',
          null, // a later schema, filled below
          'Update the app to load it.',
        ),
      ]) {
        test('a $kind model whose manifest $why refuses a load, saying '
            '"$remedy", and is no pin to an install', () async {
          var value = raw;
          if (value == null) {
            final d = kind == 'file'
                ? InstallationDraft.of(model)
                : InstallationDraft.fileless(model);
            final json = d
                .manifest(
                  sizes: {for (final f in d.files) f.path: 1},
                  installedAt: DateTime.utc(2026),
                )
                .encode();
            value = json.replaceFirst('"schema":1', '"schema":2');
            expect(value, isNot(json), reason: 'the schema was rewritten');
          }
          await store.put('inst_${idOf()}', value);
          expect(await v2.pinOf(model), isNull);
          await expectLater(
            v2.pinOf(model, forLoad: true),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                allOf(contains(idOf()), contains(why), contains(remedy)),
              ),
            ),
          );
        });
      }
    }

    test('a damaged installation keeps its pin, a built-in model\'s as a '
        'file model\'s', () async {
      final d = InstallationDraft.fileless(
        builtIn,
      ).fromCatalog((name: 'catalog_a', variant: 'os'));
      final json = d
          .manifest(sizes: const {}, installedAt: DateTime.utc(2026))
          .encode();
      await store.put('inst_${d.installationId}', json);
      expect((await v2.pinOf(builtIn))?.pin.name, 'catalog_a');

      final damaged = json.replaceFirst(
        '"state":"installed"',
        '"state":"damaged"',
      );
      expect(damaged, isNot(json), reason: 'the state was rewritten');
      await store.put('inst_${d.installationId}', damaged);
      for (final forLoad in [false, true]) {
        final pin = await v2.pinOf(builtIn, forLoad: forLoad);
        expect(pin?.pin.name, 'catalog_a');
      }
    });

    test('a root that cannot be opened refuses a load of a spec found by its '
        'files', () async {
      final broken = NativeV2Storage(
        store: store,
        legacy: legacy,
        lane: LifecycleLane(),
        fetch: (source, part, {cancelToken, onProgress}) =>
            throw UnimplementedError(),
        openRoot: () async => throw const FileSystemException('no root'),
        replay: () async => true,
        partIsHeld: (_) async => false,
        forgetLegacy: (name) async {},
      );
      final restored = InferenceModelSpec(
        name: 'pinned',
        modelSource: ModelSource.file('${root.path}/fea/i/0000/pinned.task'),
        modelType: ModelType.gemmaIt,
      );
      expect(await broken.pinOf(restored), isNull);
      await expectLater(
        broken.pinOf(restored, forLoad: true),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('install root'),
          ),
        ),
      );
    });
  });

  test('the files of a spec are its own installation\'s, though another '
      'installed later answers for the name', () async {
    final older = llm('https://a.example/shared.task');
    await publish(older, DateTime.utc(2026, 12, 1));
    await publish(embedder, DateTime.utc(2026, 12, 2));

    final olderDigest = InstallationDraft.of(older).dir;
    expect(await v2.filesOf(older), {
      'shared.task': p.join(root.path, 'i', olderDigest, 'shared.task'),
    });
    expect(
      (await v2.records.loadModel('shared.task'))!.v2Path,
      contains(InstallationDraft.of(embedder).dir),
    );
    expect(await v2.filesOf(llm('https://b.example/shared.task')), isNull);
  });

  group('clearFor, before a 2.8-path install (fromFile, bundled)', () {
    Future<String> installedDir(ModelSpec spec, DateTime at) async {
      await publish(spec, at);
      final d = InstallationDraft.of(spec);
      for (final f in d.files) {
        File(p.join(root.path, 'i', d.dir, f.path))
          ..createSync(recursive: true)
          ..writeAsStringSync('v2');
      }
      return p.join(root.path, 'i', d.dir);
    }

    test('the installation of its slot listing its names is uninstalled '
        'whole', () async {
      final older = llm('https://a.example/m.task');
      final dir = await installedDir(older, DateTime.utc(2026, 12, 1));

      await v2.clearFor(
        InferenceModelSpec(
          name: 'm',
          modelSource: ModelSource.file('/user/m.task'),
          modelType: ModelType.gemmaIt,
        ),
      );

      expect(Directory(dir).existsSync(), isFalse);
      expect(await v2.filesOf(older), isNull);
      expect(await v2.records.loadModel('m.task'), isNull);
    });

    test('a name of another role\'s installation is refused by name, and '
        'nothing changes', () async {
      final dir = await installedDir(embedder, DateTime.utc(2026, 12, 1));

      await expectLater(
        v2.clearFor(
          InferenceModelSpec(
            name: 'shared',
            modelSource: ModelSource.file('/user/shared.task'),
            modelType: ModelType.gemmaIt,
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'shared.task belongs to shared; uninstall it first.',
          ),
        ),
      );
      expect(Directory(dir).existsSync(), isTrue);
      expect(await v2.filesOf(embedder), isNotNull);
    });

    test('a companion name of another model of the role is refused, and '
        'nothing changes', () async {
      final other = EmbeddingModelSpec(
        name: 'other',
        modelSource: ModelSource.network('https://e.example/other.tflite'),
        tokenizerSource: ModelSource.network('https://e.example/t.model'),
        tokenizerFilename: 'shared.model',
      );
      final dir = await installedDir(other, DateTime.utc(2026, 12, 1));

      await expectLater(
        v2.clearFor(
          EmbeddingModelSpec(
            name: 'mine',
            modelSource: ModelSource.file('/user/mine.tflite'),
            tokenizerSource: ModelSource.file('/user/t.model'),
            tokenizerFilename: 'shared.model',
          ),
        ),
        throwsA(isA<StateError>()),
      );
      expect(Directory(dir).existsSync(), isTrue);
    });
  });

  group('removeReplaced between two installs of one slot', () {
    final older = llm('https://a.example/m.task');
    final newer = llm('https://b.example/m.task');
    Future<void> installed(ModelSpec spec, DateTime at) async {
      await publish(spec, at);
      final d = InstallationDraft.of(spec);
      File(p.join(root.path, 'i', d.dir, 'm.task'))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
    }

    test('only an installation published before it goes: of two installs '
        'that ran at once, the later published stays', () async {
      await installed(newer, DateTime.utc(2026, 12, 2));
      await installed(older, DateTime.utc(2026, 12, 1));

      await v2.removeReplaced(InstallationDraft.of(older));
      expect(await v2.filesOf(newer), isNotNull, reason: 'published later');

      await v2.removeReplaced(InstallationDraft.of(newer));
      expect(await v2.filesOf(older), isNull);
      expect(await v2.filesOf(newer), isNotNull);
    });

    test('an installation an active model reads stays', () async {
      await installed(older, DateTime.utc(2026, 12, 1));
      await installed(newer, DateTime.utc(2026, 12, 2));

      await v2.removeReplaced(
        InstallationDraft.of(newer),
        active: () => [older],
      );

      expect(await v2.filesOf(older), isNotNull);
    });

    test('so does one a restored active model reads by its files', () async {
      await installed(older, DateTime.utc(2026, 12, 1));
      await installed(newer, DateTime.utc(2026, 12, 2));
      final d = InstallationDraft.of(older);
      final restored = InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.file(p.join(root.path, 'i', d.dir, 'm.task')),
        modelType: ModelType.gemmaIt,
      );

      await v2.removeReplaced(
        InstallationDraft.of(newer),
        active: () => [restored],
      );

      expect(await v2.filesOf(older), isNotNull);
    });

    test('one no longer installed replaces nothing', () async {
      await installed(older, DateTime.utc(2026, 12, 1));

      await v2.removeReplaced(InstallationDraft.of(newer));

      expect(await v2.filesOf(older), isNotNull);
      expect(forgotten, isEmpty);
    });

    test('a store that refuses the delete fails nothing: the install is '
        'complete (decision J)', () async {
      await installed(older, DateTime.utc(2026, 12, 1));
      await installed(newer, DateTime.utc(2026, 12, 2));
      final refusing = NativeV2Storage(
        store: _RefusingRemove(store),
        legacy: legacy,
        lane: LifecycleLane(),
        fetch: (source, part, {cancelToken, onProgress}) =>
            throw UnimplementedError(),
        openRoot: () async => root.path,
        replay: () async => true,
        partIsHeld: (_) async => false,
        forgetLegacy: (name) async => forgotten.add(name),
      );

      await refusing.removeReplaced(InstallationDraft.of(newer));

      expect(await v2.filesOf(older), isNotNull, reason: 'stays');
      expect(forgotten, ['m.task']);
    });
  });

  test('installationListing: the one installation of a role listing the '
      'names, none when a 2.8 record of one names another source or is an '
      'app\'s file', () async {
    final spec = llm('https://a.example/m.task');
    await publish(spec, DateTime.utc(2026, 12, 1));
    final id = InstallationDraft.of(spec).installationId;
    expect(await v2.installationListing('inference', ['m.task']), id);
    expect(await v2.installationListing('embedding', ['m.task']), isNull);

    Future<void> record(ModelSource source) => legacy.saveModel(
      repo.ModelInfo(
        id: 'm.task',
        source: source,
        installedAt: DateTime.utc(2026),
        sizeBytes: 1,
        type: repo.ModelType.inference,
        hasLoraWeights: false,
      ),
    );
    await record(ModelSource.network('https://a.example/m.task'));
    expect(await v2.installationListing('inference', ['m.task']), id);
    await record(ModelSource.network('https://b.example/m.task'));
    expect(await v2.installationListing('inference', ['m.task']), isNull);
    await record(ModelSource.file('/user/m.task'));
    expect(await v2.installationListing('inference', ['m.task']), isNull);
  });

  test('removeReplaced forgets the 2.8 records of the names the new '
      'installation took', () async {
    final next = llm('https://b.example/m.task');
    await publish(next, DateTime.utc(2026, 12, 2));

    await v2.removeReplaced(InstallationDraft.of(next));

    expect(forgotten, ['m.task']);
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
        p.join(root.path, 'i', InstallationDraft.of(spec).dir, name);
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

    test('a pinned installation that loses one file by name keeps its pin; '
        'one that loses its last file goes with it', () async {
      final withLora = InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.network('https://m.example/m.task'),
        loraSource: ModelSource.network('https://m.example/l.bin'),
        modelType: ModelType.gemmaIt,
      );
      final d = InstallationDraft.of(
        withLora,
      ).fromCatalog((name: 'catalog_a', variant: 'tiny'));
      await store.put(
        'inst_${d.installationId}',
        d
            .manifest(
              sizes: {for (final f in d.files) f.path: 1},
              installedAt: DateTime.utc(2026, 12, 1),
            )
            .encode(),
      );
      for (final f in d.files) {
        File(fileOf(withLora, f.path))
          ..createSync(recursive: true)
          ..writeAsStringSync('x');
      }

      await v2.records.deleteModel(d.files[1].path);

      expect((await v2.pinOf(withLora))?.pin.name, 'catalog_a');
      await v2.records.deleteModel('m.task');
      expect(await v2.pinOf(withLora), isNull);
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
        forgetLegacy: (_) async {},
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
        forgetLegacy: (_) async {},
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

        // After the kept-part install, which takes the real clock.
        await publish(newer, DateTime.utc(2100));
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
        forgetLegacy: (_) async {},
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
        forgetLegacy: (_) async {},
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
        forgetLegacy: (_) async {},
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
      File(p.join(root.path, 'i', d.dir, d.files.first.path))
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
    }

    await v2.removeReplaced(InstallationDraft.of(next));

    expect(await v2.filesOf(old), isNull);
    expect(
      Directory(
        p.join(root.path, 'i', InstallationDraft.of(old).dir),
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
    final stray = Directory(p.join(root.path, 'i', '01234567'))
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
      'characters is refused by name', () async {
    NativeV2Storage onWindows(String rootPath) => NativeV2Storage(
      store: store,
      legacy: legacy,
      lane: LifecycleLane(),
      fetch: (source, part, {cancelToken, onProgress}) =>
          throw UnimplementedError(),
      openRoot: () async => rootPath,
      replay: () async => true,
      partIsHeld: (_) async => false,
      forgetLegacy: (_) async {},
      platform: TargetPlatform.windows,
    );
    // <root>\i\<8 hex>\<name>.part.
    const root = r'C:\Users\me\AppData\Local\fea\_\app';
    String name(int length) => '${'n' * (length - 5)}.task';
    final fits = 259 - (root.length + 1 + 1 + 1 + 8 + 1 + 5);
    expect(
      await onWindows(root).draftFor(llm('https://a.example/${name(fits)}')),
      isNotNull,
    );
    await expectLater(
      onWindows(root).draftFor(llm('https://a.example/${name(fits + 1)}')),
      throwsA(
        isA<ModelStorageException>().having(
          (e) => e.message,
          'message',
          allOf(contains('260'), contains(name(fits + 1))),
        ),
      ),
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
      forgetLegacy: (_) async {},
    );
    final old = InstallationDraft.of(llm('https://a.example/shared.task'));
    await storage.install(old);
    File(p.join(root.path, 'i', old.dir, 'shared.task')).deleteSync();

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

/// A store whose removes fail, as a refused SharedPreferences write.
final class _RefusingRemove implements InstallStateStore {
  _RefusingRemove(this._inner);
  final InstallStateStore _inner;
  @override
  Future<String?> read(String key) => _inner.read(key);
  @override
  Future<Map<String, String>> readPrefix(String prefix) =>
      _inner.readPrefix(prefix);
  @override
  Future<void> put(String key, String value) => _inner.put(key, value);
  @override
  Future<void> remove(String key) async => throw StateError('refused: $key');
}
