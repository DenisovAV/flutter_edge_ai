// Install storage v2, C5: recovery at start (design 7.3 as cut down for
// PR 2): the root sentinel, the replay of downloads that finished while the
// app was dead, then the sweep of `i/`, which keeps what a manifest
// names and every part a live download or a held completion is for.
//
// Run: flutter test test/core/storage/v2_recovery_test.dart

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../support/v2_test_root.dart' show DraftDirs;

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/handlers/network_source_handler.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/mobile/background_completions.dart';
import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart';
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

  /// Parts the downloader does not answer for (null).
  late Set<String> unanswered;
  late LifecycleLane lane;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('fea_v2_recovery_');
    store = InMemoryInstallStateStore();
    held = {};
    calls = [];
    unanswered = {};
    lane = LifecycleLane();
  });

  tearDown(() => temp.delete(recursive: true));

  String installs(String rest) => p.join(temp.path, 'i', rest);

  File put(String rest, [int size = 8]) => File(installs(rest))
    ..createSync(recursive: true)
    ..writeAsBytesSync(Uint8List(size));

  Future<void> recover({
    bool replayed = true,
    Set<String> installing = const {},
  }) => recoverV2Installs(
    installing: () => installing,
    store: store,
    lane: lane,
    root: () async => temp.path,
    replay: () async {
      calls.add('replay');
      return replayed;
    },
    partIsHeld: (part) async {
      calls.add('held? ${p.relative(part, from: installs(''))}');
      if (unanswered.contains(part)) return null;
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

  test('a manifest this release cannot read is said at the start, once, '
      'and kept (#975 panel F9)', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    await store.put('inst_embedding:00000000000000c2', '{not json');
    final printed = <String>[];
    await runZoned(
      recover,
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );

    expect(printed.where((l) => l.contains('cannot be read')), [
      allOf(
        contains('WARNING'),
        contains('embedding:00000000000000c2'),
        contains('not JSON'),
      ),
    ]);
    expect(store.snapshot.keys, contains('inst_embedding:00000000000000c2'));
  });

  test('without the root sentinel nothing is swept and nothing asked: the '
      'store does not speak for i/ (before iOS protected data is '
      'available it reads empty)', () async {
    put('01234567/x.task');
    await recover();
    expect(left(), [p.join('01234567', 'x.task')]);
    expect(calls, isEmpty);
  });

  test('the sweep deletes what no manifest names, and keeps what one '
      'names', () async {
    await publish(draft, {'a.task': 8});
    put('${draft.dir}/a.task');
    put('${draft.dir}/a.task.part');
    put('fedcba98/b.task');
    put('fedcba98/b.task.part');
    put('stray');

    await recover();

    expect(left(), [p.join(draft.dir, 'a.task')]);
    expect(Directory(installs('fedcba98')).existsSync(), isFalse);
  });

  test('a file an own manifest\'s directory holds but the manifest does not '
      'name (a byte delete that failed) is swept; a later release\'s '
      'directory is not touched', () async {
    await publish(draft, {'a.task': 8});
    put('${draft.dir}/a.task');
    put('${draft.dir}/old_lora.bin');
    await store.put(
      'inst_inference:0000000000000001',
      '{"schema":2,"installationId":"inference:0000000000000001",'
          '"role":"inference","files":[{"artifact":"v2:0000000000000001/x"}]}',
    );
    put('00000000/x');
    put('00000000/y');

    await recover();

    expect(left()..sort(), [
      p.join('00000000', 'x'),
      p.join('00000000', 'y'),
      p.join(draft.dir, 'a.task'),
    ]);
  });

  test('a file a later release\'s manifest names in an own installation\'s '
      'directory is kept', () async {
    await publish(draft, {'a.task': 8});
    put('${draft.dir}/a.task');
    put('${draft.dir}/shared.bin');
    await store.put(
      'inst_inference:0000000000000001',
      '{"schema":2,"installationId":"inference:0000000000000001",'
          '"role":"inference","files":[{"artifact":"v2:${draft.hex}/'
          'shared.bin"}]}',
    );

    await recover();

    expect(left()..sort(), [
      p.join(draft.dir, 'a.task'),
      p.join(draft.dir, 'shared.bin'),
    ]);
  });

  test('a part a live download or a held completion is for is kept, with its '
      'directory', () async {
    await publish(draft, {'a.task': 8});
    put('${draft.dir}/a.task');
    held
      ..add(put('${draft.dir}/a.task.part').path)
      ..add(put('fedcba98/sub/b.task.part').path);
    put('fedcba98/c.task.part');

    await recover();

    expect(left()..sort(), [
      p.join(draft.dir, 'a.task'),
      p.join(draft.dir, 'a.task.part'),
      p.join('fedcba98', 'c.task.part'),
      p.join('fedcba98', 'sub', 'b.task.part'),
    ]);
  });

  test('the directory of an install that runs now is not touched', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    put('fedcba98/b.task.part');
    put('01234567/c.task.part');
    await recover(installing: {'fedcba98'});
    expect(left(), [p.join('fedcba98', 'b.task.part')]);
  });

  test('an installed manifest whose required file is missing or of another '
      'size is dropped, as uninstalled (a backup restore brings the store '
      'back without the files); an intact one stays', () async {
    final b = InstallationDraft.of(
      InferenceModelSpec(
        name: 'b',
        modelSource: ModelSource.network('https://example.com/b.task'),
        modelType: ModelType.gemmaIt,
      ),
    );
    final c = InstallationDraft.of(
      InferenceModelSpec(
        name: 'c',
        modelSource: ModelSource.network('https://example.com/c.task'),
        modelType: ModelType.gemmaIt,
      ),
    );
    await publish(draft, {'a.task': 8});
    put('${draft.dir}/a.task');
    await publish(b, {'b.task': 8}); // missing
    await publish(c, {'c.task': 8});
    put('${c.dir}/c.task', 3); // another size

    await recover();

    expect(store.snapshot.keys, contains('inst_${draft.installationId}'));
    expect(store.snapshot.keys, isNot(contains('inst_${b.installationId}')));
    expect(store.snapshot.keys, isNot(contains('inst_${c.installationId}')));
    expect(left(), [p.join(draft.dir, 'a.task')]);
  });

  test('decision F alone, as the start runs it before the restore: drops '
      'the installation whose file is missing, says so in release builds, '
      'deletes no byte, and reads nothing without the sentinel', () async {
    final b = InstallationDraft.of(
      InferenceModelSpec(
        name: 'b',
        modelSource: ModelSource.network('https://example.com/b.task'),
        modelType: ModelType.gemmaIt,
      ),
    );
    await publish(draft, {'a.task': 8});
    put('${draft.dir}/a.task');
    put('${draft.dir}/stray');
    await publish(b, {'b.task': 8}); // missing

    final printed = <String>[];
    Future<void> drop() => runZoned(
      () => dropUninstalledInstalls(
        store: store,
        root: () async => temp.path,
        lane: lane,
      ),
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
    await drop();

    expect(store.snapshot.keys, contains('inst_${draft.installationId}'));
    expect(store.snapshot.keys, isNot(contains('inst_${b.installationId}')));
    expect(printed, [
      allOf(contains('WARNING'), contains('b is not installed any more')),
    ]);
    expect(left()..sort(), [
      p.join(draft.dir, 'a.task'),
      p.join(draft.dir, 'stray'),
    ]);

    store = InMemoryInstallStateStore();
    await store.put(
      'inst_${b.installationId}',
      b
          .manifest(sizes: {'b.task': 8}, installedAt: DateTime.utc(2026))
          .encode(),
    );
    await drop();
    expect(store.snapshot.keys, ['inst_${b.installationId}']);
  });

  test('a restore that brings back no i/ at all (the whole root is '
      'outside backups) drops every installed manifest', () async {
    await publish(draft, {'a.task': 8});
    expect(Directory(installs('')).existsSync(), isFalse);

    await recover();

    expect(
      store.snapshot.keys,
      isNot(contains('inst_${draft.installationId}')),
    );
  });

  test(
    'a part that appears after the downloader was asked (a background '
    'download moved into place meanwhile) is kept, with its directory',
    () async {
      await publish(draft, {'a.task': 8});
      put('${draft.dir}/a.task');
      put('fedcba98/b.task.part');
      // The lane held until the asking is over: the parts appear after the
      // listing that asks, before the step that deletes.
      final hold = Completer<void>();
      final held = lane.run(() => hold.future);
      var asked = false;
      final recovering = recoverV2Installs(
        store: store,
        lane: lane,
        root: () async => temp.path,
        replay: () async => true,
        partIsHeld: (part) async {
          asked = true;
          return false;
        },
      );
      while (!asked) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      put('01234567/c.task.part');
      put('${draft.dir}/a2.task.part');
      hold.complete();
      await held;
      await recovering;
      expect(left()..sort(), [
        p.join('01234567', 'c.task.part'),
        p.join(draft.dir, 'a.task'),
        p.join(draft.dir, 'a2.task.part'),
      ]);
    },
  );

  test('a downloader that does not answer is asked no more: every part not '
      'asked is kept, and the sweep goes on', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    // Both unanswered: which one the listing gives first does not matter.
    unanswered
      ..add(put('11111111/a.task.part').path)
      ..add(put('22222222/b.task.part').path);
    put('33333333/x');

    await recover();

    expect(calls.where((c) => c.startsWith('held?')), hasLength(1));
    expect(left()..sort(), [
      p.join('11111111', 'a.task.part'),
      p.join('22222222', 'b.task.part'),
    ]);
  });

  test('the replay and the downloader\'s answers are had outside the lane; '
      'only the deletes wait for it', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    put('fedcba98/b.task.part');
    final gate = Completer<void>();
    unawaited(lane.run(() => gate.future));

    final recovery = recover();
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(calls, contains('replay'));
    expect(calls.where((c) => c.startsWith('held?')), hasLength(1));
    expect(left(), hasLength(1), reason: 'the delete waits for the lane');

    gate.complete();
    await recovery;
    expect(left(), isEmpty);
  });

  test('the replay runs before any part is looked up; a failed replay '
      'sweeps nothing', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    put('fedcba98/b.task.part');

    await recover(replayed: false);
    expect(left(), hasLength(1));
    expect(calls, ['replay']);

    calls.clear();
    await recover();
    expect(calls, ['replay', 'held? ${p.join('fedcba98', 'b.task.part')}']);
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
    put('11111111/x');
    put('22222222/y');
    put('44444444/w');
    put('33333333/z');

    await recover();

    expect(left()..sort(), [
      p.join('11111111', 'x'),
      p.join('22222222', 'y'),
      p.join('44444444', 'w'),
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
    final part = put('${draft.dir}/a.task.part', 1500).path;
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
    expect(File(installs('${draft.dir}/a.task')).lengthSync(), 1500);
  });

  test('a model that finished while the app was dead is still kept when the '
      'app is killed again before installing it: the second start restores '
      'the completion, and the sweep keeps its part', () async {
    await store.put(rootSentinelKey, rootSentinelValue);
    final part = put('${draft.dir}/a.task.part', 1500).path;
    final finished = TaskStatusUpdate(
      DownloadTask(
        taskId: 'a',
        url: 'https://example.invalid/a.task',
        filename: 'a.task.part',
        group: SmartDownloader.downloadGroup,
      ),
      TaskStatus.complete,
      null,
      null,
      const {'content-length': '1500'},
      200,
    );

    /// One start of the app over [store], with core's wiring: the replay
    /// delivers [replay], and the recovery asks the completions whether
    /// they hold the part (task id `a`).
    Future<BackgroundCompletions> start(List<TaskUpdate> replay) async {
      final updates = StreamController<TaskUpdate>.broadcast();
      final completions = BackgroundCompletions(
        updates: () => updates.stream,
        resume: () async => replay.forEach(updates.add),
        group: SmartDownloader.downloadGroup,
        partPathOf: (_) async => part,
      )..attachStore(store);
      await recoverV2Installs(
        installing: () => const {},
        store: store,
        lane: lane,
        root: () async => temp.path,
        replay: completions.reconcile,
        partIsHeld: (path) async => path == part && completions.holds('a'),
      );
      await completions.debugStoreSettled;
      return completions;
    }

    // The first start replays the finish; the app dies before the install.
    expect((await start([finished])).holds('a'), isTrue);
    expect(File(part).existsSync(), isTrue);

    // The second start has nothing to replay.
    expect((await start(const [])).holds('a'), isTrue);
    expect(File(part).existsSync(), isTrue, reason: 'not swept');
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
