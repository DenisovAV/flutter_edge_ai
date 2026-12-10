// Install storage v2, C4: the install transaction (design 7.2 as cut down
// for PR 2): plan in the lane, transfer into each file's part outside it,
// then verify, rename and write the manifest in one lane step. A failure
// before the manifest deletes what this attempt wrote.
//
// Run: flutter test test/core/storage/v2_install_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../support/v2_test_root.dart' show DraftDirs;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/handlers/fetched_file.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show DirectoryBundleFile;
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_install.dart';

void main() {
  late Directory temp;
  late _Store store;
  late LifecycleLane lane;
  late _Fetch fetch;
  late V2Install installer;
  late List<String> flagged;
  late bool flagFails;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('fea_v2_install_');
    store = _Store();
    lane = LifecycleLane();
    fetch = _Fetch(store);
    flagged = [];
    flagFails = false;
    installer = V2Install(
      store: store,
      root: temp.path,
      lane: lane,
      fetch: fetch.call,
      excludeFromBackup: (dir) async {
        if (flagFails) throw StateError('flag refused');
        flagged.add(dir);
      },
      now: () => DateTime.utc(2026, 12, 7),
    );
  });

  tearDown(() => temp.delete(recursive: true));

  final embedder = InstallationDraft.of(
    EmbeddingModelSpec(
      name: 'emb',
      modelSource: ModelSource.network('https://example.com/emb.tflite'),
      tokenizerSource: ModelSource.network('https://example.com/t.model'),
    ),
  );
  final embedderSpec = EmbeddingModelSpec(
    name: 'emb',
    modelSource: ModelSource.network('https://example.com/emb.tflite'),
    tokenizerSource: ModelSource.network('https://example.com/t.model'),
  );

  String dirOf(InstallationDraft d) => p.join(temp.path, 'i', d.dir);
  String finalOf(InstallationDraft d, String path) => p.join(dirOf(d), path);
  List<String> filesUnder(String dir) => Directory(dir).existsSync()
      ? [
          for (final e in Directory(dir).listSync(recursive: true))
            if (e is File) p.relative(e.path, from: dir),
        ]
      : const [];
  Future<OwnManifest?> manifestOf(InstallationDraft d) async =>
      await ManifestStore(store).read(d.installationId) as OwnManifest?;

  group('an expected SHA-256 (PR 10; the shared check of FileExpectation)', () {
    // The fetcher writes zeros: emb.tflite is 1000 bytes of them.
    final embSha = sha256.convert(Uint8List(1000)).toString();
    final wrong = 'ab' * 32;

    test('the right hash publishes, and the manifest records it', () async {
      await installer.install(embedder, expectedSha256: {'emb.tflite': embSha});

      final files = (await manifestOf(embedder))!.manifest.files;
      expect(files.singleWhere((f) => f.path == 'emb.tflite').sha256, embSha);
      expect(files.singleWhere((f) => f.path != 'emb.tflite').sha256, isNull);
    });

    test('another hash is refused before anything is published, its part '
        'deleted', () async {
      await expectLater(
        installer.install(embedder, expectedSha256: {'emb.tflite': wrong}),
        throwsA(
          isA<ModelValidationException>().having(
            (e) => e.message,
            'message',
            allOf(contains(embSha), contains(wrong)),
          ),
        ),
      );
      expect(await manifestOf(embedder), isNull);
      // Its own part goes; the other file's stays for the next install, as
      // after a size refusal.
      expect(filesUnder(dirOf(embedder)), isNot(contains('emb.tflite.part')));
    });

    test('an installation installed unhashed is fetched again for a hash, '
        'and then records it', () async {
      await installer.install(embedder);
      final fetched = fetch.parts.length;

      await installer.install(embedder, expectedSha256: {'emb.tflite': embSha});

      expect(fetch.parts.length, fetched + 1, reason: 'emb.tflite again');
      expect(
        (await manifestOf(
          embedder,
        ))!.manifest.files.singleWhere((f) => f.path == 'emb.tflite').sha256,
        embSha,
      );
    });
  });

  group('catalog pins at publish (design 13.3)', () {
    const ours = (name: 'catalog_a', variant: 'tiny/seq256');
    test('a catalog install records its pin', () async {
      await installer.install(embedder.fromCatalog(ours));
      expect((await manifestOf(embedder))!.manifest.catalog, ours);
    });

    test(
      'an app\'s reinstall of a pinned installation keeps the pin',
      () async {
        await installer.install(embedder.fromCatalog(ours));
        // The files gone: the app's install writes them again.
        Directory(dirOf(embedder)).deleteSync(recursive: true);

        await installer.install(embedder);

        expect((await manifestOf(embedder))!.manifest.catalog, ours);
      },
    );

    test('a catalog install whose installation goes between its plan and its '
        'pin fails, naming it', () async {
      await installer.install(embedder);

      final pinning = installer.install(embedder.fromCatalog(ours));
      // Between the plan's lane step and the pin's: an uninstall.
      unawaited(
        lane.run(() async => store.remove('inst_${embedder.installationId}')),
      );

      await expectLater(
        pinning,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains(embedder.displayName),
          ),
        ),
      );
      expect(await manifestOf(embedder), isNull);
    });

    test('a catalog install over an unpinned installation pins it, one write '
        'and nothing downloaded', () async {
      await installer.install(embedder);
      final before = (await manifestOf(embedder))!.manifest;
      final fetched = fetch.parts.length;

      await installer.install(embedder.fromCatalog(ours));

      final after = (await manifestOf(embedder))!.manifest;
      expect(after.catalog, ours);
      expect(after.rev, before.rev + 1);
      expect(fetch.parts, hasLength(fetched));
    });

    test('another catalog\'s install of a pinned installation is refused, '
        'naming both', () async {
      await installer.install(embedder.fromCatalog(ours));

      await expectLater(
        installer.install(
          embedder.fromCatalog((name: 'catalog_b', variant: 'other')),
        ),
        throwsA(
          isA<ModelStorageException>()
              .having((e) => e.operation, 'operation', 'catalogPin')
              .having(
                (e) => e.message,
                'message',
                allOf(contains('catalog_a'), contains('catalog_b')),
              ),
        ),
      );
      expect((await manifestOf(embedder))!.manifest.catalog, ours);
    });
  });

  test('an installation whose directory (the first 8 hex digits of its id) '
      'another installation has is refused by name, nothing written', () async {
    final twin = 'embedding:${embedder.hex.substring(0, 8)}ffffffff';
    await store.put('inst_$twin', 'not json');

    await expectLater(
      installer.install(embedder),
      throwsA(
        isA<ModelStorageException>()
            .having((e) => e.operation, 'operation', 'v2Directory')
            .having((e) => e.message, 'message', contains(twin)),
      ),
    );
    expect(fetch.parts, isEmpty);
    expect(Directory(dirOf(embedder)).existsSync(), isFalse);
  });

  test('a later install of a slot is published after the earlier one, '
      'though the clock is within the same millisecond', () async {
    final at = DateTime.utc(2026, 12, 7, 8);
    final clock = [
      at.add(const Duration(microseconds: 5000)),
      at.add(const Duration(microseconds: 5400)),
    ];
    final timed = V2Install(
      store: store,
      root: temp.path,
      lane: lane,
      fetch: fetch.call,
      excludeFromBackup: (_) async {},
      now: () => clock.removeAt(0),
    );
    InstallationDraft from(String host) => InstallationDraft.of(
      InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.network('https://$host/m.task'),
        modelType: ModelType.gemmaIt,
      ),
    );
    await timed.install(from('a.example'));
    await timed.install(from('b.example'));

    // As stored: a manifest keeps the millisecond.
    final first = (await manifestOf(from('a.example')))!.manifest;
    final second = (await manifestOf(from('b.example')))!.manifest;
    expect(second.installedAt.isAfter(first.installedAt), isTrue);
  });

  test(
    'a 2.8 copy that may not be moved (Windows) is downloaded, and the '
    'active model reading it is not counted against an expectation',
    () async {
      fetch.sizes['https://example.com/m.task'] = 1000;
      final copy = File(p.join(temp.path, 'legacy', 'm.task'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(Uint8List(1000));
      final spec = InferenceModelSpec(
        name: 'm',
        modelSource: ModelSource.network('https://example.com/m.task'),
        modelType: ModelType.gemmaIt,
      );
      final windows = V2Install(
        store: store,
        root: temp.path,
        lane: lane,
        fetch: fetch.call,
        excludeFromBackup: (_) async {},
        legacyCopy: (name) async => (
          path: copy.path,
          source: ModelSource.network('https://example.com/m.task'),
          role: 'inference',
          movable: false,
        ),
      );

      await windows.install(
        InstallationDraft.of(spec),
        expectedSizes: {'m.task': 1000},
        active: [
          InferenceModelSpec(
            name: 'm',
            modelSource: ModelSource.file(copy.path),
            modelType: ModelType.gemmaIt,
          ),
        ],
      );

      expect(fetch.parts, hasLength(1), reason: 'downloaded');
      expect(copy.existsSync(), isTrue, reason: 'not moved');
    },
  );

  test('a takeover move that fails puts the copies moved before it back '
      'and takes the manifest back', () async {
    final model = File(p.join(temp.path, 'legacy', 'emb.tflite'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(Uint8List(1000));
    final tokenizer = File(p.join(temp.path, 'legacy', 'tok'))
      ..writeAsBytesSync(Uint8List(300));
    // Its target is taken by a directory that is not empty: the move and
    // the copy of the second file both fail.
    File(p.join(finalOf(embedder, 'emb__t.model'), 'x'))
      ..createSync(recursive: true)
      ..writeAsStringSync('x');
    final failing = V2Install(
      store: store,
      root: temp.path,
      lane: lane,
      fetch: fetch.call,
      excludeFromBackup: (_) async {},
      legacyCopy: (name) async => (
        path: name == 'emb.tflite' ? model.path : tokenizer.path,
        source: ModelSource.network(
          name == 'emb.tflite'
              ? 'https://example.com/emb.tflite'
              : 'https://example.com/t.model',
        ),
        role: 'embedding',
        movable: true,
      ),
    );

    await expectLater(
      failing.install(embedder),
      throwsA(isA<ModelStorageException>()),
    );

    expect(model.existsSync(), isTrue, reason: 'put back');
    expect(tokenizer.existsSync(), isTrue);
    expect(await manifestOf(embedder), isNull);
    expect(fetch.parts, isEmpty, reason: 'nothing downloaded');
  });

  test(
    'a failed takeover in a reinstall that replaced a file of the '
    'installation leaves no manifest naming bytes it no longer has',
    () async {
      if (Platform.isWindows) return; // directory permissions differ
      await installer.install(embedder);
      final model = File(p.join(temp.path, 'legacy', 'emb.tflite'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(Uint8List(1200));
      // A copy that can be neither moved (its directory is read-only) nor
      // copied (the file is unreadable).
      final locked = Directory(p.join(temp.path, 'locked'))..createSync();
      final tokenizer = File(p.join(locked.path, 'tok'))
        ..writeAsBytesSync(Uint8List(400));
      Process.runSync('chmod', ['000', tokenizer.path]);
      Process.runSync('chmod', ['555', locked.path]);
      addTearDown(() {
        Process.runSync('chmod', ['755', locked.path]);
        Process.runSync('chmod', ['644', tokenizer.path]);
      });
      final failing = V2Install(
        store: store,
        root: temp.path,
        lane: lane,
        fetch: fetch.call,
        excludeFromBackup: (_) async {},
        legacyCopy: (name) async => (
          path: name == 'emb.tflite' ? model.path : tokenizer.path,
          source: ModelSource.network(
            name == 'emb.tflite'
                ? 'https://example.com/emb.tflite'
                : 'https://example.com/t.model',
          ),
          role: 'embedding',
          movable: true,
        ),
      );

      await expectLater(
        failing.install(
          embedder,
          expectedSizes: {'emb.tflite': 1200, 'emb__t.model': 400},
        ),
        throwsA(isA<ModelStorageException>()),
      );

      expect(model.existsSync(), isTrue, reason: 'put back');
      expect(
        await manifestOf(embedder),
        isNull,
        reason: 'the previous manifest named the model file this replaced',
      );
    },
  );

  test('a fresh install transfers each file into its part, renames it and '
      'writes the manifest, then says the files are recorded', () async {
    final manifest = await installer.install(embedder);

    expect(fetch.parts, [
      '${finalOf(embedder, 'emb.tflite')}.part',
      '${finalOf(embedder, 'emb__t.model')}.part',
    ]);
    expect(filesUnder(dirOf(embedder))..sort(), ['emb.tflite', 'emb__t.model']);
    expect(manifest.rev, 1);
    expect(manifest.state, InstallationState.installed);
    expect(flagged, [
      dirOf(embedder),
    ], reason: 'excluded from backup once written');
    expect(
      [for (final f in manifest.files) (f.artifact, f.sizeBytes)],
      [
        ('v2:${embedder.hex}/emb.tflite', 1000),
        ('v2:${embedder.hex}/emb__t.model', 300),
      ],
    );
    expect((await manifestOf(embedder))!.manifest.encode(), manifest.encode());
    expect(fetch.log.where((e) => e.startsWith('recorded')), hasLength(2));
    expect(
      fetch.log.indexOf('put inst_${embedder.installationId}'),
      lessThan(fetch.log.indexWhere((e) => e.startsWith('recorded'))),
      reason: 'a held completion is used up only once the manifest is there',
    );
  });

  test('the root sentinel is written before the first installation '
      'directory exists, once', () async {
    fetch.onFetch = (_) {
      expect(store.values['root'], '{"schema":1}');
    };
    await installer.install(embedder);
    await installer.install(_inference('b'));
    expect(store.puts.where((k) => k == 'root'), hasLength(1));
  });

  test('an install of what is installed intact transfers nothing and writes '
      'nothing', () async {
    await installer.install(embedder);
    fetch.parts.clear();
    store.puts.clear();

    final progress = <int>[];
    final manifest = await installer.install(
      embedder,
      progress: [progress.add, progress.add],
    );

    expect(fetch.parts, isEmpty);
    expect(store.puts, isEmpty);
    expect(manifest.rev, 1);
    expect(progress, [100, 100], reason: 'each installed file is done');
  });

  test('a missing or resized file is transferred again, alone, and the '
      'manifest raises its rev', () async {
    await installer.install(embedder);
    File(finalOf(embedder, 'emb__t.model')).deleteSync();
    File(finalOf(embedder, 'emb.tflite')).writeAsBytesSync(Uint8List(5));
    fetch.parts.clear();

    final manifest = await installer.install(embedder);

    expect(fetch.parts..sort(), [
      '${finalOf(embedder, 'emb.tflite')}.part',
      '${finalOf(embedder, 'emb__t.model')}.part',
    ]);
    expect(manifest.rev, 2);

    File(finalOf(embedder, 'emb__t.model')).deleteSync();
    fetch.parts.clear();
    await installer.install(embedder);
    expect(fetch.parts, ['${finalOf(embedder, 'emb__t.model')}.part']);
  });

  test('an installed file of another size than expected is transferred '
      'again', () async {
    await installer.install(embedder);
    fetch.parts.clear();
    fetch.sizes['https://example.com/t.model'] = 400;

    await installer.install(embedder, expectedSizes: {'emb__t.model': 400});

    expect(fetch.parts, ['${finalOf(embedder, 'emb__t.model')}.part']);
  });

  test('a file of another size than expected fails the install, which '
      'publishes nothing', () async {
    await expectLater(
      installer.install(embedder, expectedSizes: {'emb__t.model': 301}),
      throwsA(
        isA<ModelValidationException>()
            .having((e) => e.actualSize, 'actualSize', 300)
            .having((e) => e.message, 'message', contains('emb__t.model')),
      ),
    );
    // The part of another size goes; the one that passed stays for the
    // next install.
    expect(filesUnder(dirOf(embedder)), ['emb.tflite.part']);
    expect(await manifestOf(embedder), isNull);
    expect(fetch.log.where((e) => e.startsWith('recorded')), isEmpty);
  });

  test('a transfer that fails deletes the parts of this attempt and keeps '
      'the files installed before', () async {
    await installer.install(embedder);
    File(finalOf(embedder, 'emb__t.model')).deleteSync();
    File(finalOf(embedder, 'emb.tflite')).writeAsBytesSync(Uint8List(5));
    fetch.failing = 'https://example.com/t.model';

    await expectLater(
      installer.install(embedder),
      throwsA(isA<HttpException>()),
    );

    // The failed part goes; the finished one stays for the next install.
    expect(filesUnder(dirOf(embedder))..sort(), [
      'emb.tflite',
      'emb.tflite.part',
    ]);
    expect(File(finalOf(embedder, 'emb.tflite')).lengthSync(), 5);
    expect((await manifestOf(embedder))!.manifest.rev, 1);
  });

  test('a cancelled install deletes the part it was writing', () async {
    final token = CancelToken();
    fetch.onFetch = (part) {
      if (part.endsWith('emb__t.model.part')) token.cancel();
    };
    await expectLater(
      installer.install(embedder, cancelToken: token),
      throwsA(isA<DownloadCancelledException>()),
    );
    // The cancelled part goes; the finished one stays.
    expect(filesUnder(dirOf(embedder)), ['emb.tflite.part']);
    expect(await manifestOf(embedder), isNull);
  });

  test('a transfer that ends as the install is cancelled is not '
      'published', () async {
    final token = CancelToken();
    fetch.onFetch = (part) {
      if (part.endsWith('emb__t.model.part')) token.cancel();
    };
    fetch.ignoresCancel = true;
    await expectLater(
      installer.install(embedder, cancelToken: token),
      throwsA(isA<DownloadCancelledException>()),
    );
    // Both transfers finished: their parts stay for the next install.
    expect(filesUnder(dirOf(embedder))..sort(), [
      'emb.tflite.part',
      'emb__t.model.part',
    ]);
    expect(await manifestOf(embedder), isNull);
  });

  test('a kept part of another size than the next install expects is '
      'refused at publish, not downloaded again: its source gives the same '
      'bytes', () async {
    fetch.failing = 'https://example.com/t.model';
    await expectLater(installer.install(embedder), throwsA(anything));
    fetch.failing = null;
    fetch.parts.clear();

    await expectLater(
      installer.install(embedder, expectedSizes: {'emb.tflite': 1200}),
      throwsA(isA<ModelValidationException>()),
    );
    expect(fetch.parts, ['${finalOf(embedder, 'emb__t.model')}.part']);
  });

  test('a part that finished before the install was stopped is used by the '
      'next install of it, which transfers only the others', () async {
    fetch.failing = 'https://example.com/t.model';
    await expectLater(installer.install(embedder), throwsA(anything));
    expect(filesUnder(dirOf(embedder)), [
      'emb.tflite.part',
    ], reason: 'the finished part stays; the failed one goes');
    fetch.failing = null;
    fetch.parts.clear();

    final progress = <String>[];
    final manifest = await installer.install(
      embedder,
      progress: [(p) => progress.add('m $p'), (p) => progress.add('t $p')],
    );

    expect(fetch.parts, ['${finalOf(embedder, 'emb__t.model')}.part']);
    expect(progress.first, 'm 100', reason: 'done before any transfer');
    expect(manifest.files.first.sizeBytes, 1000);
    expect(
      fetch.log.where((e) => e.startsWith('recorded')),
      hasLength(2),
      reason: 'the reused part is recorded once published',
    );
  });

  test('a finished part of another size than expected is deleted, and its '
      'next install transfers it again', () async {
    fetch.failing = 'https://example.com/t.model';
    await expectLater(installer.install(embedder), throwsA(anything));
    fetch.failing = null;
    await expectLater(
      installer.install(embedder, expectedSizes: {'emb.tflite': 999}),
      throwsA(isA<ModelValidationException>()),
    );
    // The reused part of another size goes; the new one stays.
    expect(filesUnder(dirOf(embedder)), ['emb__t.model.part']);
    fetch.parts.clear();
    await installer.install(embedder);
    expect(fetch.parts, ['${finalOf(embedder, 'emb.tflite')}.part']);
  });

  test('a part refused at publish is not kept for reuse: its directory is '
      'not left by the recovery as an install that runs', () async {
    final draft = _inference('one');
    await expectLater(
      installer.install(draft, expectedSizes: {'one.task': 999}),
      throwsA(isA<ModelValidationException>()),
    );
    expect(installer.keptDirs, isEmpty);
    expect(installer.installingDirs, isEmpty);
  });

  test('a part that is not the one this process finished is transferred '
      'again', () async {
    fetch.failing = 'https://example.com/t.model';
    await expectLater(installer.install(embedder), throwsA(anything));
    fetch.failing = null;
    File('${finalOf(embedder, 'emb.tflite')}.part').writeAsBytesSync([1, 2]);
    fetch.parts.clear();
    await installer.install(embedder);
    expect(fetch.parts, hasLength(2));
  });

  test('readyFiles: what an install would not transfer now, with its size: '
      'files installed intact, and parts this process finished', () async {
    expect(await installer.readyFiles(embedder), isEmpty);
    await installer.install(embedder);
    expect(await installer.readyFiles(embedder), {
      'emb.tflite': 1000,
      'emb__t.model': 300,
    });
    File(finalOf(embedder, 'emb.tflite')).deleteSync();
    expect(await installer.readyFiles(embedder), {'emb__t.model': 300});

    final other = InstallationDraft.of(
      EmbeddingModelSpec(
        name: 'emb',
        modelSource: ModelSource.network('https://other.example/emb.tflite'),
        tokenizerSource: ModelSource.network('https://example.com/t.model'),
      ),
    );
    fetch.failing = 'https://example.com/t.model';
    await expectLater(installer.install(other), throwsA(anything));
    expect(await installer.readyFiles(other), {'emb.tflite': 64});
  });

  test('an install whose only shared file with another model of its role is '
      'a companion is refused before anything is transferred', () async {
    EmbeddingModelSpec emb(String model) => EmbeddingModelSpec(
      name: model,
      modelSource: ModelSource.network('https://example.com/$model.tflite'),
      tokenizerSource: ModelSource.network('https://example.com/$model.model'),
      tokenizerFilename: 'shared_tok.model',
    );
    await installer.install(InstallationDraft.of(emb('a')));
    fetch.parts.clear();
    await expectLater(
      installer.install(InstallationDraft.of(emb('b'))),
      throwsA(
        isA<StateError>()
            .having((e) => e.message, 'message', contains('shared_tok.model'))
            .having((e) => e.message, 'message', contains('a')),
      ),
    );
    expect(fetch.parts, isEmpty);
  });

  group('nothing published is deleted', () {
    test('when a held completion fails to be used up after the manifest: the '
        'install is complete (decision J), and the failure is said', () async {
      fetch.recordedFails = true;
      final printed = <String>[];
      await runZoned(
        () => installer.install(embedder),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(printed, hasLength(2)); // one per file
      expect(printed, everyElement(contains('consume failed')));
      expect(await manifestOf(embedder), isNotNull);
      expect(File(finalOf(embedder, 'emb.tflite')).existsSync(), isTrue);
      expect(File(finalOf(embedder, 'emb__t.model')).existsSync(), isTrue);
    });

    test('when the backup flag fails: the install refuses before it '
        'transfers anything, and nothing is published (D3)', () async {
      flagFails = true;
      await expectLater(
        installer.install(embedder),
        throwsA(
          isA<ModelStorageException>()
              .having((e) => e.operation, 'operation', 'v2BackupFlag')
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('emb was not installed'),
                  contains('flag refused'),
                  contains('Nothing was downloaded'),
                ),
              ),
        ),
      );
      expect(fetch.parts, isEmpty);
      expect(await manifestOf(embedder), isNull);
      flagFails = false;
      await installer.install(embedder);
      expect(await manifestOf(embedder), isNotNull);
    });

    test('when a repair\'s manifest write fails, the file it renamed over '
        'one the stored manifest names stays', () async {
      await installer.install(embedder);
      File(finalOf(embedder, 'emb.tflite')).writeAsBytesSync(Uint8List(5));
      store.failing = 'inst_${embedder.installationId}';
      await expectLater(
        installer.install(embedder),
        throwsA(isA<InstallStateWriteException>()),
      );
      // The repaired bytes, of the size the stored manifest names.
      expect(File(finalOf(embedder, 'emb.tflite')).lengthSync(), 1000);
      store.failing = null;
      fetch.parts.clear();
      expect((await installer.install(embedder)).rev, 1);
      expect(fetch.parts, isEmpty);
    });
  });

  test('readyFiles leaves out a file of another size than expected: it is '
      'transferred again', () async {
    await installer.install(embedder);
    expect(
      await installer.readyFiles(
        embedder,
        expectedSizes: {'emb__t.model': 400},
      ),
      {'emb.tflite': 1000},
    );
  });

  test('a later install of a file name answers for it though the clock '
      'says the same time (installedAt is kept strictly later)', () async {
    final other = InstallationDraft.of(
      EmbeddingModelSpec(
        name: 'emb',
        modelSource: ModelSource.network('https://other.example/emb.tflite'),
        tokenizerSource: ModelSource.network('https://example.com/t.model'),
      ),
    );
    final first = await installer.install(embedder);
    final second = await installer.install(other);
    expect(second.installedAt.isAfter(first.installedAt), isTrue);
  });

  test('a manifest write that fails deletes the files this attempt '
      'renamed', () async {
    store.failing = 'inst_${embedder.installationId}';
    await expectLater(
      installer.install(embedder),
      throwsA(isA<InstallStateWriteException>()),
    );
    expect(filesUnder(dirOf(embedder)), isEmpty);
  });

  test('the plan waits for a lane step that runs, and so does the '
      'publish', () async {
    final first = Completer<void>();
    unawaited(lane.run(() => first.future));
    final install = installer.install(embedder);
    await pumpEventQueue();
    expect(fetch.parts, isEmpty, reason: 'planned in the lane');
    first.complete();
    await install;

    File(finalOf(embedder, 'emb__t.model')).deleteSync();
    fetch.parts.clear();
    // A step queued while the file transfers holds the lane at the publish.
    final second = Completer<void>();
    final fetched = Completer<void>();
    fetch.onFetch = (_) {
      unawaited(lane.run(() => second.future));
      fetched.complete();
    };
    final repair = installer.install(embedder);
    await fetched.future;
    await pumpEventQueue();
    expect(fetch.parts, hasLength(1));
    expect(
      (await manifestOf(embedder))!.manifest.rev,
      1,
      reason: 'the publish waits for the lane',
    );
    second.complete();
    expect((await repair).rev, 2);
  });

  test('a file the active model of this installation reads is not '
      'rewritten under an expectation', () async {
    await installer.install(embedder);
    File(finalOf(embedder, 'emb__t.model')).deleteSync();
    fetch.parts.clear();

    await expectLater(
      installer.install(
        embedder,
        expectedSizes: {'emb__t.model': 300},
        active: [embedderSpec],
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('the active embedding model emb reads'),
        ),
      ),
    );
    expect(fetch.parts, isEmpty);

    // Without an expectation it is rewritten, as a 2.8 install does.
    await installer.install(embedder, active: [embedderSpec]);
    expect(fetch.parts, hasLength(1));
  });

  test('a file of this installation of another size than expected is kept '
      'when the active model reads it', () async {
    await installer.install(embedder);
    fetch.parts.clear();
    await expectLater(
      installer.install(
        embedder,
        expectedSizes: {'emb__t.model': 400},
        active: [embedderSpec],
      ),
      throwsA(
        isA<ModelValidationException>()
            .having((e) => e.actualSize, 'actualSize', 300)
            .having((e) => e.message, 'message', contains('so it was kept')),
      ),
    );
    expect(fetch.parts, isEmpty);
    expect(File(finalOf(embedder, 'emb__t.model')).lengthSync(), 300);
  });

  test('a file name another installation\'s active model reads is not '
      'written under an expectation, and nothing is transferred', () async {
    final other = EmbeddingModelSpec(
      name: 'emb',
      modelSource: ModelSource.network('https://other.example/emb.tflite'),
      tokenizerSource: ModelSource.network('https://example.com/t.model'),
    );
    await expectLater(
      installer.install(
        InstallationDraft.of(other),
        expectedSizes: {'emb.tflite': 1000},
        active: [embedderSpec],
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('the active embedding model emb reads'),
        ),
      ),
    );
    expect(fetch.parts, isEmpty);
    // Without an expectation it installs, as a 2.8 install replaces it.
    await installer.install(
      InstallationDraft.of(other),
      active: [embedderSpec],
    );
    expect(fetch.parts, hasLength(2));
  });

  test('a part of another size than expected is deleted, and so said; a '
      'delete that fails is the cause', () async {
    await expectLater(
      installer.install(embedder, expectedSizes: {'emb__t.model': 301}),
      throwsA(
        isA<ModelValidationException>()
            .having((e) => e.message, 'message', contains('was deleted'))
            .having((e) => e.cause, 'cause', isNull),
      ),
    );
    if (Platform.isWindows) return; // directory permissions differ
    fetch.onFetch = (part) {
      if (part.endsWith('emb__t.model.part')) {
        Process.runSync('chmod', ['555', p.dirname(part)]);
      }
    };
    addTearDown(() => Process.runSync('chmod', ['755', dirOf(embedder)]));
    await expectLater(
      installer.install(embedder, expectedSizes: {'emb__t.model': 301}),
      throwsA(
        isA<ModelValidationException>()
            .having((e) => e.cause, 'cause', isNotNull)
            .having(
              (e) => e.message,
              'message',
              contains('Deleting it failed'),
            ),
      ),
    );
    Process.runSync('chmod', ['755', dirOf(embedder)]);
    expect(await manifestOf(embedder), isNull);
  });

  group('a second install of an installation that is being installed', () {
    late Completer<void> hold;
    late Future<InstallationManifest> first;

    setUp(() async {
      hold = Completer<void>();
      final started = Completer<void>();
      fetch.onFetch = (_) {
        fetch.waitFor = hold.future;
        started.complete();
      };
      first = installer.install(embedder);
      await started.future;
      expect(fetch.parts, hasLength(1), reason: 'the first one transfers');
      fetch.onFetch = null;
    });

    test('joins it: it transfers nothing, gets 100 per file once the first '
        'is published, and ends with its manifest', () async {
      final progress = <String>[];
      var ended = false;
      final second = installer.install(
        embedder,
        progress: [
          (p) => progress.add('model $p'),
          (p) => progress.add('tok $p'),
        ],
      )..then((_) => ended = true);
      await pumpEventQueue();
      expect(ended, isFalse);
      expect(progress, isEmpty);

      hold.complete();
      final manifest = await second;
      expect(manifest.encode(), (await first).encode());
      expect(fetch.parts, hasLength(2), reason: 'each file once');
      expect(progress, ['model 100', 'tok 100']);
    });

    test('a catalog install that joins an app\'s records its pin once the '
        'first is published', () async {
      const pin = (name: 'catalog_a', variant: 'tiny/seq256');
      final second = installer.install(embedder.fromCatalog(pin));
      hold.complete();
      await first;

      expect((await second).catalog, pin);
      expect((await manifestOf(embedder))!.manifest.catalog, pin);
      expect(fetch.parts, hasLength(2), reason: 'each file once');
    });

    test('another catalog\'s install that joins a catalog install is refused, '
        'naming both', () async {
      // The first one, in flight, is the app's: pinned by a catalog install
      // that joins it, then another catalog joins that one.
      final pinned = installer.install(
        embedder.fromCatalog((name: 'catalog_a', variant: 'tiny')),
      );
      final other = installer.install(
        embedder.fromCatalog((name: 'catalog_b', variant: 'other')),
      );
      hold.complete();
      await first;
      await pinned;

      await expectLater(
        other,
        throwsA(
          isA<ModelStorageException>()
              .having((e) => e.operation, 'operation', 'catalogPin')
              .having(
                (e) => e.message,
                'message',
                allOf(contains('catalog_a'), contains('catalog_b')),
              ),
        ),
      );
      expect((await manifestOf(embedder))!.manifest.catalog?.name, 'catalog_a');
    });

    test('ends with the first one\'s error', () async {
      fetch.failing = 'https://example.com/t.model';
      final second = installer.install(embedder);
      hold.complete();
      await expectLater(first, throwsA(isA<HttpException>()));
      await expectLater(second, throwsA(isA<HttpException>()));
    });

    test('its cancel stops only its own wait', () async {
      final token = CancelToken();
      final second = installer.install(embedder, cancelToken: token);
      token.cancel();
      await expectLater(second, throwsA(isA<DownloadCancelledException>()));
      hold.complete();
      expect((await first).rev, 1);
    });

    test('its expected sizes are checked against what was published, which '
        'stays', () async {
      final second = installer.install(
        embedder,
        expectedSizes: {'emb__t.model': 301},
      );
      hold.complete();
      await expectLater(
        second,
        throwsA(
          isA<ModelValidationException>()
              .having((e) => e.actualSize, 'actualSize', 300)
              .having((e) => e.expectedSize, 'expectedSize', 301),
        ),
      );
      expect(await manifestOf(embedder), isNotNull);
      expect(File(finalOf(embedder, 'emb__t.model')).existsSync(), isTrue);
    });
  });

  test('a progress callback that throws does not leave the installation '
      'held: the next install of it runs', () async {
    await installer.install(embedder);
    File(finalOf(embedder, 'emb__t.model')).deleteSync();
    await expectLater(
      installer.install(
        embedder,
        progress: [(_) => throw StateError('disposed'), null],
      ),
      throwsStateError,
    );
    final again = await installer
        .install(embedder)
        .timeout(const Duration(seconds: 5));
    expect(again.rev, 2);
  });

  test('a second install joined to one its caller cancels installs '
      'again', () async {
    final hold = Completer<void>();
    final started = Completer<void>();
    fetch.onFetch = (_) {
      fetch.waitFor = hold.future;
      if (!started.isCompleted) started.complete();
    };
    final token = CancelToken();
    final first = installer.install(embedder, cancelToken: token);
    await started.future;
    fetch.onFetch = null;
    final second = installer.install(embedder);
    await pumpEventQueue();
    token.cancel();
    hold.complete();
    await expectLater(first, throwsA(isA<DownloadCancelledException>()));
    final manifest = await second.timeout(const Duration(seconds: 5));
    expect(manifest.rev, 1);
    expect(await manifestOf(embedder), isNotNull);
  });

  test('a failed install lets the next one of it run', () async {
    fetch.failing = 'https://example.com/t.model';
    await expectLater(installer.install(embedder), throwsA(anything));
    fetch.failing = null;
    expect((await installer.install(embedder)).rev, 1);
  });

  test('a skipped file that is gone by the publish fails the install, '
      'which can be run again', () async {
    await installer.install(embedder);
    File(finalOf(embedder, 'emb__t.model')).deleteSync();
    fetch.onFetch = (_) => File(finalOf(embedder, 'emb.tflite')).deleteSync();

    await expectLater(
      installer.install(embedder),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('emb.tflite'),
        ),
      ),
    );
    // The finished part stays for the next install.
    expect(filesUnder(dirOf(embedder)), ['emb__t.model.part']);

    fetch.onFetch = null;
    expect((await installer.install(embedder)).rev, 2);
  });

  test('the installation directory is flagged right after it is created, '
      'before any file is written into it, and only it (D3)', () async {
    final flaggedAtFetch = <List<String>>[];
    fetch.onFetch = (_) => flaggedAtFetch.add([...flagged]);
    await installer.install(embedder);
    expect(flaggedAtFetch.first, [dirOf(embedder)]);
    expect(flagged, [dirOf(embedder)], reason: 'no file, no second flag');
  });

  test('once published, the install is not one that runs: an uninstall '
      'then takes it whole', () async {
    final during = <Set<String>>[];
    fetch.onRecorded = () => during.add(installer.inFlightDirs);
    await installer.install(embedder);
    expect(during, [isEmpty, isEmpty]);
  });

  test('an install that ends after another of its installation began '
      'leaves that one in flight', () async {
    final hold = Completer<void>();
    Future<InstallationManifest>? second;
    var neverFetched = false;
    fetch.onRecorded = () async {
      if (second != null) return;
      fetch.waitFor = hold.future;
      final fetched = fetch.parts.length;
      // Another size than published: it transfers again.
      second = installer.install(embedder, expectedSizes: {'emb.tflite': 1200});
      // Bounded: a failure here would be caught by the installer's
      // recorded() and only printed, so it is reported after the install.
      for (var i = 0; fetch.parts.length == fetched; i++) {
        if (i == 400) {
          neverFetched = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    };
    await installer.install(embedder);

    expect(neverFetched, isFalse, reason: 'the second install never fetched');
    expect(installer.inFlightDirs, {embedder.dir});
    hold.complete();
    await expectLater(second, throwsA(isA<ModelValidationException>()));
  });

  test('a directory member lands under its own subdirectory', () async {
    final draft = InstallationDraft.of(
      InferenceModelSpec(
        name: 'phi',
        modelSource: ModelSource.network('https://example.com/phi/model.onnx'),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
        directoryFiles: [
          for (final n in ['model.onnx', 'genai_config.json'])
            DirectoryBundleFile.member(
              modelId: 'phi',
              bareName: n,
              primaryName: 'model.onnx',
              source: ModelSource.network('https://example.com/phi/$n'),
            ),
        ],
      ),
    );
    await installer.install(draft);
    expect(filesUnder(dirOf(draft))..sort(), [
      p.join('phi', 'genai_config.json'),
      p.join('phi', 'model.onnx'),
    ]);
  });

  test('an asset and a network file of one installation', () async {
    final draft = _inference('a', source: ModelSource.asset('assets/a.task'));
    await installer.install(draft);
    expect(filesUnder(dirOf(draft)), ['a.task']);
    expect(jsonDecode(store.values['root']!), {'schema': 1});
  });
}

InstallationDraft _inference(String name, {ModelSource? source}) =>
    InstallationDraft.of(
      InferenceModelSpec(
        name: name,
        modelSource:
            source ?? ModelSource.network('https://example.com/$name.task'),
        modelType: ModelType.gemmaIt,
      ),
    );

final class _Store implements InstallStateStore {
  final values = <String, String>{};
  final puts = <String>[];
  String? failing;
  late final List<String> log;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<Map<String, String>> readPrefix(String prefix) async => {
    for (final e in values.entries)
      if (e.key.startsWith(prefix)) e.key: e.value,
  };

  @override
  Future<void> put(String key, String value) async {
    if (key == failing) throw InstallStateWriteException(key, 'refused');
    puts.add(key);
    log.add('put $key');
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async => values.remove(key);
}

final class _Fetch {
  _Fetch(_Store store) {
    store.log = log;
  }

  final parts = <String>[];
  final log = <String>[];
  final sizes = <String, int>{
    'https://example.com/emb.tflite': 1000,
    'https://example.com/t.model': 300,
  };
  String? failing;
  bool ignoresCancel = false;
  bool recordedFails = false;
  FutureOr<void> Function()? onRecorded;
  Future<void>? waitFor;
  void Function(String part)? onFetch;

  Future<FetchedFile> call(
    ModelSource source,
    String part, {
    CancelToken? cancelToken,
    void Function(int percent)? onProgress,
  }) async {
    parts.add(part);
    final key = switch (source) {
      NetworkSource(:final url) => url,
      AssetSource(:final path) => path,
      _ => throw ArgumentError(source),
    };
    expect(Directory(p.dirname(part)).existsSync(), isTrue);
    final size = sizes[key] ?? 64;
    File(part).writeAsBytesSync(Uint8List(size));
    onFetch?.call(part);
    if (waitFor case final wait?) {
      waitFor = null;
      await wait;
    }
    if (!ignoresCancel) cancelToken?.throwIfCancelled();
    if (key == failing) throw const HttpException('refused');
    onProgress?.call(100);
    return FetchedFile(
      size,
      recorded: () async {
        if (recordedFails) throw StateError('consume failed');
        await onRecorded?.call();
        log.add('recorded $part');
      },
    );
  }
}
