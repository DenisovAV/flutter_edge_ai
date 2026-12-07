// Install storage v2, C5: recovery at start (design 7.3 as cut down for
// PR 2): the root sentinel, the replay of downloads that finished while the
// app was dead, then the sweep of `installs/`, which keeps what a manifest
// names and every part a live download or a held completion is for.
//
// Run: flutter test test/core/storage/v2_recovery_test.dart

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/handlers/network_source_handler.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_install.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_recovery.dart';
import 'package:flutter_edge_ai/src/services/completed_downloads.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';

void main() {
  late Directory temp;
  late InMemoryInstallStateStore store;
  late Set<String> held;
  late List<String> calls;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('fea_v2_recovery_');
    store = InMemoryInstallStateStore();
    held = {};
    calls = [];
  });

  tearDown(() => temp.delete(recursive: true));

  String installs(String rest) => p.join(temp.path, 'installs', rest);

  File put(String rest, [int size = 8]) => File(installs(rest))
    ..createSync(recursive: true)
    ..writeAsBytesSync(Uint8List(size));

  Future<void> recover({
    bool replayed = true,
    Set<String> installing = const {},
  }) => recoverV2Installs(
    installing: installing,
    store: store,
    root: () async => temp.path,
    replay: () async {
      calls.add('replay');
      return replayed;
    },
    partIsHeld: (part) async {
      calls.add('held? ${p.relative(part, from: installs(''))}');
      return held.contains(part);
    },
  );

  List<String> left() => Directory(installs('')).existsSync()
      ? [
          for (final e in Directory(installs('')).listSync(recursive: true))
            if (e is File) p.relative(e.path, from: installs('')),
        ]
      : const [];

  final draft = InstallationDraft.of(
    InferenceModelSpec(
      name: 'a',
      modelSource: ModelSource.network('https://example.com/a.task'),
      modelType: ModelType.gemmaIt,
    ),
  );

  Future<void> publish(InstallationDraft d, Map<String, int> sizes) async {
    await store.put(rootSentinelKey, rootSentinelValue);
    await store.put(
      'inst_${d.installationId}',
      d.manifest(sizes: sizes, installedAt: DateTime.utc(2026)).encode(),
    );
  }

  test('without the root sentinel nothing is swept and nothing asked: the '
      'store does not speak for installs/ (before iOS protected data is '
      'available it reads empty)', () async {
    put('0123456789abcdef/x.task');
    await recover();
    expect(left(), [p.join('0123456789abcdef', 'x.task')]);
    expect(calls, isEmpty);
  });

  test('the sweep deletes what no manifest names, and keeps what one '
      'names', () async {
    await publish(draft, {'a.task': 8});
    put('${draft.digest}/a.task');
    put('${draft.digest}/a.task.part');
    put('fedcba9876543210/b.task');
    put('fedcba9876543210/b.task.part');
    put('stray');

    await recover();

    expect(left(), [p.join(draft.digest, 'a.task')]);
    expect(Directory(installs('fedcba9876543210')).existsSync(), isFalse);
  });

  test('a part a live download or a held completion is for is kept, with its '
      'directory', () async {
    await publish(draft, {'a.task': 8});
    put('${draft.digest}/a.task');
    held
      ..add(put('${draft.digest}/a.task.part').path)
      ..add(put('fedcba9876543210/sub/b.task.part').path);
    put('fedcba9876543210/c.task.part');

    await recover();

    expect(left()..sort(), [
      p.join(draft.digest, 'a.task'),
      p.join(draft.digest, 'a.task.part'),
      p.join('fedcba9876543210', 'c.task.part'),
      p.join('fedcba9876543210', 'sub', 'b.task.part'),
    ]);
  });

  test('the directory of an install that runs now is not touched', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    put('fedcba9876543210/b.task.part');
    put('0123456789abcdef/c.task.part');
    await recover(installing: {'fedcba9876543210'});
    expect(left(), [p.join('fedcba9876543210', 'b.task.part')]);
  });

  test('the replay runs before any part is looked up; a failed replay '
      'sweeps nothing', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    put('fedcba9876543210/b.task.part');

    await recover(replayed: false);
    expect(left(), hasLength(1));
    expect(calls, ['replay']);

    calls.clear();
    await recover();
    expect(calls, [
      'replay',
      'held? ${p.join('fedcba9876543210', 'b.task.part')}',
    ]);
    expect(left(), isEmpty);
  });

  test('the directory of a later release\'s manifest, and of one this '
      'release cannot read, is kept', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    await store.put(
      'inst_inference:1111111111111111',
      '{"schema":2,"installationId":"inference:1111111111111111",'
          '"role":"inference","files":[{"artifact":"v2:4444444444444444/w"}]}',
    );
    await store.put('inst_inference:2222222222222222', 'not json');
    put('1111111111111111/x');
    put('2222222222222222/y');
    put('4444444444444444/w');
    put('3333333333333333/z');

    await recover();

    expect(left()..sort(), [
      p.join('1111111111111111', 'x'),
      p.join('2222222222222222', 'y'),
      p.join('4444444444444444', 'w'),
    ]);
  });

  test('a model that finished downloading while the app was dead survives '
      'the restart, and its next install downloads nothing', () async {
    final downloads = _Downloads();
    final completed = _Completed();
    final network = NetworkSourceHandler(
      downloadService: downloads,
      fileSystem: PlatformFileSystemService(),
      repository: InMemoryModelRepository(),
      completedDownloads: completed,
    );
    // The first run: the sentinel and the directory are written, the
    // download is enqueued, and the app dies; the download finishes.
    await store.put(rootSentinelKey, rootSentinelValue);
    final part = put('${draft.digest}/a.task.part', 1500).path;
    completed.parts.add(part);
    held.add(part);

    await recover();
    expect(File(part).existsSync(), isTrue);

    final manifest = await V2Install(
      store: store,
      root: temp.path,
      lane: LifecycleLane(),
      excludeFromBackup: (_) async {},
      fetch: (source, part, {cancelToken, onProgress}) => network.fetchTo(
        source as NetworkSource,
        part,
        cancelToken: cancelToken,
        onProgress: onProgress,
      ),
    ).install(draft);

    expect(downloads.targets, isEmpty, reason: 'nothing downloaded again');
    expect(manifest.files.single.sizeBytes, 1500);
    expect(completed.consumed, [part]);
    expect(File(installs('${draft.digest}/a.task')).lengthSync(), 1500);
  });
}

final class _Downloads implements DownloadService {
  final targets = <String>[];

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async => targets.add(targetPath);

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground,
  }) async* {
    targets.add(targetPath);
    await File(targetPath).writeAsBytes(Uint8List(1500));
    yield 100;
  }
}

final class _Completion implements CompletedDownload {
  @override
  int get totalBytes => 1500;
  @override
  String get statedBy => 'Content-Length';
}

final class _Completed implements CompletedDownloads {
  final parts = <String>{};
  final consumed = <String>[];

  @override
  Future<CompletedDownload?> completedWhileAway(
    String url,
    String targetPath, {
    CancelToken? cancelToken,
  }) async => parts.contains(targetPath) ? _Completion() : null;

  @override
  Future<void> consume(String targetPath, CompletedDownload completion) async {
    parts.remove(targetPath);
    consumed.add(targetPath);
  }
}
