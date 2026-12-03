// #873: how core wires the capture of downloads that finished while the app was
// closed. Each test here fails if one connection is undone: the stream the
// capture listens to (and moves to when it changes), the task id it is asked
// with, the Android gates, the startup reclaim going through it (and stopping
// when the replay failed), the registry handing it to the network handler,
// and a download listening only to its own task. What the capture itself
// keeps is held by background_completions_test.dart.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:background_downloader/background_downloader.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_edge_ai/src/mobile/background_completions.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/handlers/network_source_handler.dart';
import 'package:flutter_edge_ai/src/infrastructure/background_completed_downloads.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart'
    show MobileModelManager;
import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/src/model.dart' show ModelType;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/asset_loader.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/services/completed_downloads.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _url = 'https://example.invalid/model.litertlm';

/// background_downloader's channel to its native side.
const _nativeChannel = MethodChannel('com.bbflight.background_downloader');

TaskStatusUpdate _complete(
  String taskId, {
  String url = _url,
  DateTime? creationTime,
}) => _completeOf(
  DownloadTask(
    taskId: taskId,
    url: url,
    filename: 'model.litertlm',
    group: SmartDownloader.downloadGroup,
    updates: Updates.statusAndProgress,
    creationTime: creationTime,
  ),
);

TaskStatusUpdate _completeOf(Task task) => TaskStatusUpdate(
  task,
  TaskStatus.complete,
  null,
  null,
  const {'content-length': '2048'},
  200,
);

/// As background_downloader delivers an update: its own dispatch, through
/// core's group callback.
void _deliver(TaskUpdate update) => update is TaskStatusUpdate
    ? FileDownloader().downloaderForTesting.processStatusUpdate(update)
    : FileDownloader().downloaderForTesting.processProgressUpdate(
        update as TaskProgressUpdate,
      );

Future<bool> _inactive(String _) async => false;

/// The tasks core enqueues, from here to the end of the test, a resume
/// included (background_downloader resumes through `enqueue` with the resume
/// data). The native side takes each task and does nothing with it; no task
/// exists before.
List<Task> _captureEnqueues() {
  final enqueued = <Task>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_nativeChannel, (call) async {
    if (call.method == 'enqueue') {
      final json = (call.arguments as List<Object?>).first! as String;
      enqueued.add(Task.createFromJsonString(json));
      return true;
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_nativeChannel, null));
  return enqueued;
}

/// Lets core's download run until it has enqueued its task.
Future<void> _untilEnqueued(List<Task> enqueued, {int count = 1}) async {
  for (var i = 0; i < 50 && enqueued.length < count; i++) {
    await pumpEventQueue();
  }
}

/// The lines [body] prints in every build: core's, not its debug log.
Future<List<String>> _printed(Future<void> Function() body) async {
  final lines = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) {
        if (line.startsWith('[flutter_edge_ai] ')) lines.add(line);
      },
    ),
  );
  return lines;
}

class _Downloads extends Mock implements DownloadService {}

/// Core's [CompletedDownloads] as on Android, running [afterLookup] once its
/// lookup has answered: before the install checks the file and records it.
final class _AfterLookup implements CompletedDownloads {
  _AfterLookup(this.afterLookup);

  final void Function() afterLookup;
  static const _core = BackgroundCompletedDownloads(isAndroid: true);

  /// What the lookups answered.
  final found = <CompletedDownload?>[];

  @override
  Future<CompletedDownload?> completedWhileAway(
    String url,
    String targetPath, {
    CancelToken? cancelToken,
  }) async {
    final completion = await _core.completedWhileAway(
      url,
      targetPath,
      cancelToken: cancelToken,
    );
    found.add(completion);
    afterLookup();
    return completion;
  }

  @override
  Future<void> consume(String targetPath, CompletedDownload completion) =>
      _core.consume(targetPath, completion);

  @override
  Future<void> forget(String targetPath) => _core.forget(targetPath);
}

/// An asset bundle holding one asset, of [bytes] bytes.
final class _Assets implements AssetLoader {
  _Assets(this.bytes);

  final int bytes;

  @override
  Future<Uint8List> loadAsset(String path) async => Uint8List(bytes);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String support;

  // Once per file: background_downloader caches each base directory's path
  // for the process, so the paths must not change between tests.
  setUpAll(() async {
    // Its default storage runs in an isolate of its own, which cannot reach
    // the fake paths below; the download path's task lookup reads it.
    FileDownloader(persistentStorage: _MemoryStorage());
    root = await Directory.systemTemp.createTemp('fe_873_wiring_');
    Directory dir(String name) => Directory('${root.path}/$name')..createSync();
    support = dir('support').path;
    PathProviderPlatform.instance = _Paths(
      documents: dir('documents').path,
      support: support,
      // Not the system temp directory, which holds all of these: a path under
      // it would split as BaseDirectory.temporary.
      temporary: dir('tmp').path,
    );
  });

  tearDownAll(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SmartDownloader.clearConfiguration();
    await FileDownloader().resetUpdates();
    SmartDownloader.debugResetBackgroundCompletions();
  });

  tearDown(() async {
    SmartDownloader.clearConfiguration();
    await FileDownloader().resetUpdates();
    SmartDownloader.debugResetBackgroundCompletions();
    ServiceRegistry.reset();
  });

  group('the stream core captures from', () {
    test('the group fan-out: a replay through background_downloader\'s own '
        'dispatch is kept', () async {
      // As retrieveLocallyStoredData() replays: processStatusUpdate, the real
      // group-callback dispatch.
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => FileDownloader().downloaderForTesting
            .processStatusUpdate(_complete('model')),
      );
      final completion = await SmartDownloader.backgroundCompletions.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      expect(completion?.totalBytes, 2048);
    });

    test('a host hub, not a callback of core\'s own (#445)', () async {
      final hub = StreamController<TaskUpdate>.broadcast();
      addTearDown(hub.close);
      SmartDownloader.configureDownloadUpdatesStream(hub.stream);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => hub.add(_complete('model')),
      );
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        ),
        isNotNull,
      );
      expect(SmartDownloader.debugGroupFanOutIsLive, isFalse);
    });

    test('a host hub fed from FileDownloader().updates: two hops later, the '
        'replay is still kept', () async {
      // The host forwards background_downloader's own stream into the hub it
      // configured, so the replay reaches core through two streams.
      final hub = StreamController<TaskUpdate>.broadcast();
      addTearDown(hub.close);
      final forward = FileDownloader().updates.listen(hub.add);
      addTearDown(forward.cancel);
      SmartDownloader.configureDownloadUpdatesStream(hub.stream);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => FileDownloader().downloaderForTesting
            .processStatusUpdate(_complete('model')),
      );
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        ),
        isNotNull,
      );
    });
  });

  group('the task id core asks with', () {
    test('is the one a download to that path is given', () async {
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      expect(
        taskId,
        computeTaskId(BaseDirectory.applicationSupport, '', 'model.litertlm'),
      );
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => FileDownloader().downloaderForTesting
            .processStatusUpdate(_complete(taskId)),
      );
      final asked = <String>[];
      final completion = await SmartDownloader.debugCompletedWhileAway(
        _url,
        target,
        isAndroid: true,
        isActive: (id) async {
          asked.add(id);
          return false;
        },
      );
      expect(completion?.totalBytes, 2048);
      expect(asked, [taskId]);
    });

    test('a completion for another path is not this one', () async {
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async =>
            FileDownloader().downloaderForTesting.processStatusUpdate(
              _complete(await SmartDownloader.taskIdFor('$support/other.task')),
            ),
      );
      expect(
        await SmartDownloader.debugCompletedWhileAway(
          _url,
          '$support/model.litertlm',
          isAndroid: true,
          isActive: _inactive,
        ),
        isNull,
      );
    });

    test('an install cancelled while it looked: nothing used, and the '
        'completion kept for the next install', () async {
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => _deliver(_complete(taskId)),
      );
      final token = CancelToken();
      expect(
        await SmartDownloader.debugCompletedWhileAway(
          _url,
          target,
          isAndroid: true,
          isActive: (_) async {
            token.cancel('user');
            return false;
          },
          cancelToken: token,
        ),
        isNull,
      );
      expect(
        await SmartDownloader.debugCompletedWhileAway(
          _url,
          target,
          isAndroid: true,
          isActive: _inactive,
        ),
        isNotNull,
      );
    });

    test('core\'s CompletedDownloads: a lookup leaves the completion, and '
        'consume drops it', () async {
      const completed = BackgroundCompletedDownloads(isAndroid: true);
      // Its task lookup asks background_downloader's native side: no task.
      _captureEnqueues();
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => _deliver(_complete(taskId)),
      );
      final found = await completed.completedWhileAway(_url, target);
      expect(found?.totalBytes, 2048);
      expect(await completed.completedWhileAway(_url, target), same(found));
      await completed.consume(target, found!);
      expect(await completed.completedWhileAway(_url, target), isNull);
    });

    test('core\'s CompletedDownloads: consume leaves a completion kept for '
        'the path since the lookup', () async {
      const completed = BackgroundCompletedDownloads(isAndroid: true);
      _captureEnqueues();
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => _deliver(_complete(taskId)),
      );
      final found = await completed.completedWhileAway(_url, target);
      expect(found, isNotNull);
      // The path downloaded again and finished, unclaimed (#873 gap).
      _deliver(_complete(taskId));
      await pumpEventQueue();
      await completed.consume(target, found!);
      final newer = await completed.completedWhileAway(_url, target);
      expect(newer, isNotNull);
      expect(newer, isNot(same(found)));
    });

    test('core\'s CompletedDownloads: a download core starts for the path '
        'after the lookup drops the completion, even once let go', () async {
      const completed = BackgroundCompletedDownloads(isAndroid: true);
      _captureEnqueues();
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => _deliver(_complete(taskId)),
      );
      final found = await completed.completedWhileAway(_url, target);
      expect(found, isNotNull);
      SmartDownloader.backgroundCompletions
        ..claim(taskId)
        ..release(taskId);
      expect(await completed.completedWhileAway(_url, target), isNull);
    });

    test('a lookup that fails is printed in release builds, with its stack '
        'trace, and is no evidence', () async {
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => _deliver(_complete(taskId)),
      );
      BackgroundCompletion? completion;
      final lines = await _printed(
        () async => completion = await SmartDownloader.debugCompletedWhileAway(
          _url,
          target,
          isAndroid: true,
          isActive: (_) async =>
              throw PlatformException(code: 'taskForId', message: 'gone'),
        ),
      );
      expect(completion, isNull);
      expect(lines.single, startsWith('[flutter_edge_ai] WARNING: '));
      expect(lines.single, contains('PlatformException(taskForId: gone)'));
      expect(lines.single, contains('background_completions_wiring_test.dart'));
    });

    test('a lookup that fails after the install was cancelled says so, not '
        'that the model is downloaded', () async {
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => _deliver(_complete(taskId)),
      );
      final token = CancelToken();
      final lines = await _printed(
        () => SmartDownloader.debugCompletedWhileAway(
          _url,
          target,
          isAndroid: true,
          isActive: (_) async {
            token.cancel('user');
            throw PlatformException(code: 'taskForId', message: 'gone');
          },
          cancelToken: token,
        ),
      );
      expect(lines.single, contains('the install was cancelled'));
      expect(lines.single, isNot(contains('downloading the model')));
    });
  });

  group('Android only', () {
    test(
      'completedWhileAway: nothing elsewhere, not even the replay',
      () async {
        var resumes = 0;
        SmartDownloader.debugResetBackgroundCompletions(
          resume: () async {
            resumes += 1;
            _deliver(
              _complete(
                await SmartDownloader.taskIdFor('$support/model.litertlm'),
              ),
            );
          },
        );
        // The host the tests run on is not Android.
        expect(
          await const BackgroundCompletedDownloads().completedWhileAway(
            _url,
            '$support/model.litertlm',
          ),
          isNull,
        );
        expect(
          await SmartDownloader.debugCompletedWhileAway(
            _url,
            '$support/model.litertlm',
            isAndroid: false,
            isActive: _inactive,
          ),
          isNull,
        );
        expect(resumes, 0);
      },
    );

    test('the startup reclaim: nothing elsewhere', () async {
      var resumes = 0;
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => resumes += 1,
      );
      var swept = false;
      await MobileModelManager().reclaimOrphanedDownloadTemps(
        delay: Duration.zero,
        recordsAndSweep: () async => swept = true,
      );
      expect(resumes, 0);
      expect(swept, isFalse);
    });
  });

  group('the startup reclaim', () {
    Future<void> reclaim(Future<void> Function() recordsAndSweep) =>
        MobileModelManager().reclaimOrphanedDownloadTemps(
          isAndroid: true,
          delay: Duration.zero,
          recordsAndSweep: recordsAndSweep,
        );

    test('makes the one replay through the capture, then sweeps', () async {
      var resumes = 0;
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => resumes += 1,
      );
      // background_downloader's own replay is not made outside the capture:
      // that one would deliver the stored updates to nobody.
      FileDownloader().downloaderForTesting.retrievedLocallyStoredData = false;
      var swept = false;
      await reclaim(() async => swept = true);
      expect(resumes, 1);
      expect(swept, isTrue);
      expect(
        FileDownloader().downloaderForTesting.retrievedLocallyStoredData,
        isFalse,
      );
      // An install afterwards reuses that replay rather than making another.
      await SmartDownloader.backgroundCompletions.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      expect(resumes, 1);
    });

    test('after an install made the replay, only waits for it', () async {
      var resumes = 0;
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async => resumes += 1,
      );
      await SmartDownloader.backgroundCompletions.lookUp(
        'model',
        _url,
        isActive: _inactive,
      );
      var swept = false;
      await reclaim(() async => swept = true);
      expect(resumes, 1);
      expect(swept, isTrue);
    });

    test('waits its delay before the replay', () {
      fakeAsync((async) {
        var resumes = 0;
        SmartDownloader.debugResetBackgroundCompletions(
          resume: () async => resumes += 1,
        );
        MobileModelManager().reclaimOrphanedDownloadTemps(
          isAndroid: true,
          recordsAndSweep: () async {},
        );
        async.elapse(const Duration(milliseconds: 4900));
        expect(resumes, 0);
        async.elapse(const Duration(milliseconds: 200));
        expect(resumes, 1);
      });
    });

    test('a replay that failed: no sweep', () async {
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async =>
            throw PlatformException(code: 'resume', message: 'stored entry'),
      );
      var swept = false;
      await _printed(() => reclaim(() async => swept = true));
      expect(swept, isFalse);
    });
  });

  group('the capture stays subscribed (#873 gap)', () {
    // The real replay is a method-channel call, not served in tests.
    setUp(
      () =>
          SmartDownloader.debugResetBackgroundCompletions(resume: () async {}),
    );

    test('moves to a hub configured after the replay', () async {
      await SmartDownloader.backgroundCompletions.reconcile();
      final hub = StreamController<TaskUpdate>.broadcast();
      addTearDown(hub.close);
      SmartDownloader.configureDownloadUpdatesStream(hub.stream);
      hub.add(_complete('model'));
      await pumpEventQueue();
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        ),
        isNotNull,
      );
    });

    // FlutterEdgeAi.reset() resets the registry, and initialize() sets it up
    // again. The handler is the registry's, but past the Android gate: these
    // tests run on the host.
    NetworkSourceHandler handler({
      CompletedDownloads completed = const BackgroundCompletedDownloads(
        isAndroid: true,
      ),
      DownloadService? downloadService,
    }) {
      final registry = ServiceRegistry.instance;
      return NetworkSourceHandler(
        downloadService: downloadService ?? registry.downloadService,
        fileSystem: registry.fileSystemService,
        repository: registry.modelRepository,
        completedDownloads: completed,
      );
    }

    final source = NetworkSource(_url);

    /// An install of [source] downloading, its task enqueued: the tasks
    /// enqueued, the target path, and the error the install ends with.
    Future<(List<Task>, String, Object? Function())> downloading() async {
      await SmartDownloader.backgroundCompletions.reconcile();
      await ServiceRegistry.initialize();
      final target = await ServiceRegistry.instance.fileSystemService
          .getWriteTargetPath('model.litertlm');
      final enqueued = _captureEnqueues();
      Object? error;
      final install = handler()
          .installWithProgress(source)
          .listen((_) {}, onError: (Object e) => error = e);
      addTearDown(install.cancel);
      await _untilEnqueued(enqueued);
      expect(enqueued, hasLength(1));
      return (enqueued, target, () => error);
    }

    /// The next install of [source] records the file at [target], with no
    /// task enqueued beyond [enqueuedSoFar].
    Future<void> expectRecorded(
      String target,
      List<Task> enqueued,
      int enqueuedSoFar,
    ) async {
      await handler().install(source);
      expect(enqueued, hasLength(enqueuedSoFar));
      final record = await ServiceRegistry.instance.modelRepository.loadModel(
        'model.litertlm',
      );
      expect(record?.sizeBytes, 2048);
      // Recorded: the completion is consumed.
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          await SmartDownloader.taskIdFor(target),
          _url,
          isActive: _inactive,
        ),
        isNull,
      );
    }

    /// A completion of [source] for its path, delivered with a file of
    /// [fileBytes] there: the target path and the tasks enqueued from now.
    Future<(String, List<Task>)> finishedWhileClosed({
      int fileBytes = 2048,
    }) async {
      await SmartDownloader.backgroundCompletions.reconcile();
      await ServiceRegistry.initialize();
      final target = await ServiceRegistry.instance.fileSystemService
          .getWriteTargetPath('model.litertlm');
      // The task lookup asks background_downloader's native side: no task.
      final enqueued = _captureEnqueues();
      File(target).writeAsBytesSync(List.filled(fileBytes, 0));
      _deliver(_complete(await SmartDownloader.taskIdFor(target)));
      await pumpEventQueue();
      return (target, enqueued);
    }

    test('an install cancelled after the lookup found the completion leaves '
        'it: the next install records the file without enqueuing', () async {
      final (target, enqueued) = await finishedWhileClosed();
      final token = CancelToken();
      final completed = _AfterLookup(() => token.cancel('user'));
      await expectLater(
        handler(completed: completed).install(source, cancelToken: token),
        throwsA(isA<DownloadCancelledException>()),
      );
      expect(completed.found, [isNotNull]);
      expect(
        await ServiceRegistry.instance.modelRepository.loadModel(
          'model.litertlm',
        ),
        isNull,
      );
      await expectRecorded(target, enqueued, 0);
    });

    test('a download core starts for the path after the lookup drops the '
        'completion: the next install downloads', () async {
      final (target, enqueued) = await finishedWhileClosed();
      final taskId = await SmartDownloader.taskIdFor(target);
      final token = CancelToken();
      final completed = _AfterLookup(() {
        SmartDownloader.backgroundCompletions
          ..claim(taskId)
          ..release(taskId);
        token.cancel('user');
      });
      await expectLater(
        handler(completed: completed).install(source, cancelToken: token),
        throwsA(isA<DownloadCancelledException>()),
      );
      expect(completed.found, [isNotNull]);
      final install = handler().install(source);
      await _untilEnqueued(enqueued);
      expect(enqueued, hasLength(1));
      // Let the download finish.
      _deliver(_completeOf(enqueued.single));
      await install;
    });

    test('an asset copied over the path drops the completion: a network '
        'install of the path then downloads, though the sizes match', () async {
      // The asset is the size the finished download stated.
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(assetLoader: _Assets(2048));
      final (target, enqueued) = await finishedWhileClosed();
      await installPlanned(
        await planInstall(
          InferenceModelSpec(
            name: 'model',
            modelSource: AssetSource('assets/model.litertlm'),
            modelType: ModelType.gemmaIt,
          ).files,
        ),
        modelType: repo.ModelType.inference,
      );
      expect(
        (await ServiceRegistry.instance.modelRepository.loadModel(
          'model.litertlm',
        ))?.source,
        isA<AssetSource>(),
      );
      final install = handler().install(source);
      await _untilEnqueued(enqueued);
      expect(enqueued, hasLength(1));
      _deliver(_completeOf(enqueued.single));
      await install;
      expect(File(target).lengthSync(), 2048);
    });

    test('a file of another size: the completion is consumed, so it is not '
        'tried again', () async {
      final (target, enqueued) = await finishedWhileClosed(fileBytes: 1000);
      // Downloads nothing: what is left is what the lookup left.
      final downloads = _Downloads();
      when(
        () => downloads.download(
          any(),
          any(),
          token: any(named: 'token'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) async {});
      await handler(downloadService: downloads).install(source);
      verify(
        () => downloads.download(
          _url,
          target,
          token: any(named: 'token'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).called(1);
      expect(enqueued, isEmpty);
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          await SmartDownloader.taskIdFor(target),
          _url,
          isActive: _inactive,
        ),
        isNull,
      );
    });

    test('FlutterEdgeAi.reset() during a download: the task completes after '
        're-initialisation, and the next install of that URL records it '
        'without enqueuing', () async {
      final (enqueued, target, error) = await downloading();
      ServiceRegistry.reset();
      await pumpEventQueue();
      expect(error(), isA<DownloadUpdatesReleasedException>());
      await ServiceRegistry.initialize();

      // The native task runs on and finishes, with nobody listening to it.
      File(target).writeAsBytesSync(List.filled(2048, 0));
      _deliver(_completeOf(enqueued.single));
      await pumpEventQueue();
      await expectRecorded(target, enqueued, 1);
    });

    test('... and when it completes before initialize(): core\'s silent '
        'callback hands it to the capture, as background_downloader will not '
        'store it', () async {
      final (enqueued, target, error) = await downloading();
      ServiceRegistry.reset();
      await pumpEventQueue();
      expect(error(), isA<DownloadUpdatesReleasedException>());

      File(target).writeAsBytesSync(List.filled(2048, 0));
      _deliver(_completeOf(enqueued.single));
      await pumpEventQueue();

      await ServiceRegistry.initialize();
      await expectRecorded(target, enqueued, 1);
    });

    test('a failed task that core resumed, then FlutterEdgeAi.reset(): the '
        'resumed task\'s completion is kept for the next install', () async {
      final (enqueued, target, error) = await downloading();
      final task = enqueued.single;

      // It fails, and core resumes the same Task. background_downloader
      // clears a failed task's resume data while it processes the update, so
      // the data core's handler finds is stored after that, before the
      // handler runs.
      _deliver(TaskStatusUpdate(task, TaskStatus.failed));
      await FileDownloader().downloaderForTesting.setResumeData(
        ResumeData(task, 'partial', 1024),
      );
      await _untilEnqueued(enqueued, count: 2);
      expect(enqueued, hasLength(2));
      expect(
        isUpdateOf(TaskStatusUpdate(enqueued.last, TaskStatus.running), task),
        isTrue,
      );
      _deliver(TaskStatusUpdate(task, TaskStatus.running));
      await pumpEventQueue();

      ServiceRegistry.reset();
      await pumpEventQueue();
      expect(error(), isA<DownloadUpdatesReleasedException>());
      await ServiceRegistry.initialize();

      File(target).writeAsBytesSync(List.filled(2048, 0));
      _deliver(_completeOf(task));
      await pumpEventQueue();
      await expectRecorded(target, enqueued, 2);
    });

    test('after a release, listens again to the next fan-out core makes, '
        'and not before', () async {
      await SmartDownloader.backgroundCompletions.reconcile();
      SmartDownloader.clearConfiguration();
      expect(SmartDownloader.backgroundCompletions.debugIsListening, isFalse);
      expect(SmartDownloader.debugGroupFanOutIsLive, isFalse);
      SmartDownloader.debugResolveUpdatesStream();
      expect(SmartDownloader.backgroundCompletions.debugIsListening, isTrue);
      _deliver(_complete('model'));
      await pumpEventQueue();
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          'model',
          _url,
          isActive: _inactive,
        ),
        isNotNull,
      );
    });
  });

  group('a download listens to its own task only', () {
    test('the stored complete of an earlier task, replayed after the install '
        'stopped waiting for it, does not finish the new download', () async {
      final target = '$support/model.litertlm';
      final taskId = await SmartDownloader.taskIdFor(target);
      final gate = Completer<void>();
      SmartDownloader.debugResetBackgroundCompletions(
        resume: () async {
          await gate.future;
          _deliver(_complete(taskId, creationTime: DateTime(2026, 11, 1)));
        },
        replayWaitLimit: const Duration(milliseconds: 20),
      );

      // The install stops waiting for the replay ...
      final lines = await _printed(() async {
        expect(
          await SmartDownloader.debugCompletedWhileAway(
            _url,
            target,
            isAndroid: true,
            isActive: _inactive,
          ),
          isNull,
        );
      });
      expect(lines.single, contains('did not answer within'));

      // ... and downloads: a new task under the same id.
      final enqueued = _captureEnqueues();
      final progress = <int>[];
      var done = false;
      Object? error;
      final subscription =
          SmartDownloader.downloadWithProgress(
            url: _url,
            targetPath: target,
          ).listen(
            progress.add,
            onError: (Object e) => error = e,
            onDone: () => done = true,
          );
      addTearDown(subscription.cancel);
      await _untilEnqueued(enqueued);
      expect(enqueued.single.taskId, taskId);

      // The replay comes late, with the earlier task's stored complete.
      gate.complete();
      await pumpEventQueue();
      expect(progress, isNot(contains(100)));
      expect(done, isFalse);
      // The capture does not keep it either: core claimed the id.
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          taskId,
          _url,
          isActive: _inactive,
        ),
        isNull,
      );

      // The new task's own complete finishes it, and the download it
      // finished keeps its claim: the capture does not keep that complete.
      _deliver(_completeOf(enqueued.single));
      await pumpEventQueue();
      expect(error, isNull);
      expect(progress.last, 100);
      expect(done, isTrue);
      _deliver(_completeOf(enqueued.single));
      await pumpEventQueue();
      expect(
        await SmartDownloader.backgroundCompletions.lookUp(
          taskId,
          _url,
          isActive: _inactive,
        ),
        isNull,
      );
    });

    test('an update whose task a hub rebuilt is dropped, with one warning '
        'naming the cause', () async {
      final target = '$support/model.litertlm';
      final hub = StreamController<TaskUpdate>.broadcast();
      addTearDown(hub.close);
      SmartDownloader.configureDownloadUpdatesStream(hub.stream);
      final enqueued = _captureEnqueues();
      final progress = <int>[];
      var done = false;
      // In the zone the warning is printed from: the download's own.
      final lines = await _printed(() async {
        final subscription = SmartDownloader.downloadWithProgress(
          url: _url,
          targetPath: target,
        ).listen(progress.add, onError: (_) {}, onDone: () => done = true);
        addTearDown(subscription.cancel);
        await _untilEnqueued(enqueued);
        final own = enqueued.single;
        final rebuilt = DownloadTask(
          taskId: own.taskId,
          url: own.url,
          filename: own.filename,
          group: own.group,
          updates: Updates.statusAndProgress,
          creationTime: own.creationTime.add(const Duration(seconds: 1)),
        );
        hub
          ..add(_completeOf(rebuilt))
          ..add(_completeOf(rebuilt));
        await pumpEventQueue();
        expect(progress, isNot(contains(100)));
        expect(done, isFalse);
        hub.add(_completeOf(own));
        await pumpEventQueue();
      });
      expect(done, isTrue);
      expect(
        lines.single,
        allOf(
          startsWith('[flutter_edge_ai] WARNING: '),
          contains('ignored an update for download'),
          contains('the download hub forwards a Task it rebuilt'),
          contains('downloadUpdatesStream'),
        ),
      );
    });

    test('without a hub, the warning names only an earlier task\'s stored '
        'update', () async {
      final target = '$support/model.litertlm';
      final enqueued = _captureEnqueues();
      final lines = await _printed(() async {
        final subscription = SmartDownloader.downloadWithProgress(
          url: _url,
          targetPath: target,
        ).listen((_) {}, onError: (_) {});
        addTearDown(subscription.cancel);
        await _untilEnqueued(enqueued);
        _deliver(
          _complete(enqueued.single.taskId, creationTime: DateTime(2026, 11)),
        );
        await pumpEventQueue();
      });
      expect(
        lines.single,
        allOf(
          contains('ignored an update for download'),
          contains("It is an earlier task's stored update."),
          isNot(contains('hub')),
        ),
      );
    });

    test('isUpdateOf: same id and creation time, at millisecond precision', () {
      final task = DownloadTask(
        taskId: 'model',
        url: _url,
        filename: 'model.litertlm',
        creationTime: DateTime.fromMicrosecondsSinceEpoch(1764000000123456),
      );
      // As the native side sends it back: milliseconds only.
      final echoed = DownloadTask(
        taskId: 'model',
        url: _url,
        filename: 'model.litertlm',
        creationTime: DateTime.fromMillisecondsSinceEpoch(1764000000123),
      );
      final earlier = DownloadTask(
        taskId: 'model',
        url: _url,
        filename: 'model.litertlm',
        creationTime: DateTime.fromMillisecondsSinceEpoch(1764000000122),
      );
      expect(isUpdateOf(_completeOf(echoed), task), isTrue);
      expect(isUpdateOf(_completeOf(earlier), task), isFalse);
      expect(
        isUpdateOf(
          _completeOf(
            DownloadTask(
              taskId: 'other',
              url: _url,
              filename: 'model.litertlm',
              creationTime: echoed.creationTime,
            ),
          ),
          task,
        ),
        isFalse,
      );
    });
  });

  group('the registry', () {
    NetworkSourceHandler networkHandler() =>
        ServiceRegistry.instance.networkHandler as NetworkSourceHandler;

    test('gives core\'s own downloader the completions', () async {
      ServiceRegistry.reset();
      await ServiceRegistry.initialize();
      expect(
        networkHandler().completedDownloads,
        isA<BackgroundCompletedDownloads>(),
      );
    });

    test('an injected DownloadService gets none', () async {
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(downloadService: _Downloads());
      expect(networkHandler().completedDownloads, isNull);
    });
  });
}

class _Paths extends PathProviderPlatform {
  _Paths({
    required this.documents,
    required this.support,
    required this.temporary,
  });

  final String documents;
  final String support;
  final String temporary;

  @override
  Future<String?> getApplicationDocumentsPath() async => documents;

  @override
  Future<String?> getApplicationSupportPath() async => support;

  @override
  Future<String?> getApplicationCachePath() async => temporary;

  @override
  Future<String?> getTemporaryPath() async => temporary;

  @override
  Future<String?> getLibraryPath() async => '$support/Library';
}

/// background_downloader's storage, in memory.
final class _MemoryStorage implements PersistentStorage {
  final _records = <String, TaskRecord>{};
  final _paused = <String, Task>{};
  final _resume = <String, ResumeData>{};

  @override
  (String, int) get currentDatabaseVersion => ('memory', 1);

  @override
  Future<(String, int)> get storedDatabaseVersion async =>
      currentDatabaseVersion;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> storeTaskRecord(TaskRecord record) async =>
      _records[record.taskId] = record;

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) async =>
      _records[taskId];

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() async => [
    ..._records.values,
  ];

  @override
  Future<void> removeTaskRecord(String? taskId) async =>
      taskId == null ? _records.clear() : _records.remove(taskId);

  @override
  Future<void> storePausedTask(Task task) async => _paused[task.taskId] = task;

  @override
  Future<Task?> retrievePausedTask(String taskId) async => _paused[taskId];

  @override
  Future<List<Task>> retrieveAllPausedTasks() async => [..._paused.values];

  @override
  Future<void> removePausedTask(String? taskId) async =>
      taskId == null ? _paused.clear() : _paused.remove(taskId);

  @override
  Future<void> storeResumeData(ResumeData resumeData) async =>
      _resume[resumeData.taskId] = resumeData;

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async =>
      _resume[taskId];

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async => [..._resume.values];

  @override
  Future<void> removeResumeData(String? taskId) async =>
      taskId == null ? _resume.clear() : _resume.remove(taskId);
}
