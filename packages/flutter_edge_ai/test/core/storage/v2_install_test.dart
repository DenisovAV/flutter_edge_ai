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

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('fea_v2_install_');
    store = _Store();
    lane = LifecycleLane();
    fetch = _Fetch(store);
    installer = V2Install(
      store: store,
      root: temp.path,
      lane: lane,
      fetch: fetch.call,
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

  String dirOf(InstallationDraft d) => p.join(temp.path, 'installs', d.digest);
  String finalOf(InstallationDraft d, String path) => p.join(dirOf(d), path);
  List<String> filesUnder(String dir) => Directory(dir).existsSync()
      ? [
          for (final e in Directory(dir).listSync(recursive: true))
            if (e is File) p.relative(e.path, from: dir),
        ]
      : const [];
  Future<OwnManifest?> manifestOf(InstallationDraft d) async =>
      await ManifestStore(store).read(d.installationId) as OwnManifest?;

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
    expect(
      [for (final f in manifest.files) (f.artifact, f.sizeBytes)],
      [
        ('v2:${embedder.digest}/emb.tflite', 1000),
        ('v2:${embedder.digest}/emb__t.model', 300),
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
      expect(store.values['fea_v2_root'], '{"schema":1}');
    };
    await installer.install(embedder);
    await installer.install(_inference('b'));
    expect(store.puts.where((k) => k == 'fea_v2_root'), hasLength(1));
  });

  test('an install of what is installed intact transfers nothing and writes '
      'nothing', () async {
    await installer.install(embedder);
    fetch.parts.clear();
    store.puts.clear();

    final manifest = await installer.install(embedder);

    expect(fetch.parts, isEmpty);
    expect(store.puts, isEmpty);
    expect(manifest.rev, 1);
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
      'leaves nothing behind', () async {
    await expectLater(
      installer.install(embedder, expectedSizes: {'emb__t.model': 301}),
      throwsA(
        isA<ModelValidationException>()
            .having((e) => e.actualSize, 'actualSize', 300)
            .having((e) => e.message, 'message', contains('emb__t.model')),
      ),
    );
    expect(filesUnder(dirOf(embedder)), isEmpty);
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

    expect(filesUnder(dirOf(embedder)), ['emb.tflite']);
    expect(File(finalOf(embedder, 'emb.tflite')).lengthSync(), 5);
    expect((await manifestOf(embedder))!.manifest.rev, 1);
  });

  test('a cancelled install deletes its parts', () async {
    final token = CancelToken();
    fetch.onFetch = (part) {
      if (part.endsWith('emb__t.model.part')) token.cancel();
    };
    await expectLater(
      installer.install(embedder, cancelToken: token),
      throwsA(isA<DownloadCancelledException>()),
    );
    expect(filesUnder(dirOf(embedder)), isEmpty);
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
    expect(filesUnder(dirOf(embedder)), isEmpty);
    expect(await manifestOf(embedder), isNull);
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
    fetch.onFetch = (_) => unawaited(lane.run(() => second.future));
    final repair = installer.install(embedder);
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

  group('a second install of an installation that is being installed', () {
    late Completer<void> hold;
    late Future<InstallationManifest> first;

    setUp(() async {
      hold = Completer<void>();
      fetch.onFetch = (_) => fetch.waitFor = hold.future;
      first = installer.install(embedder);
      await pumpEventQueue();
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
    expect(filesUnder(dirOf(embedder)), isEmpty);

    fetch.onFetch = null;
    expect((await installer.install(embedder)).rev, 2);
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
    expect(jsonDecode(store.values['fea_v2_root']!), {'schema': 1});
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
    return FetchedFile(size, recorded: () async => log.add('recorded $part'));
  }
}
