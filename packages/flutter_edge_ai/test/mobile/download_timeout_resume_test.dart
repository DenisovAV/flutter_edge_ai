// Android ends a background_downloader worker after 9 minutes. A model
// download that needs longer must continue from its partial data, not start
// again from byte 0: for Hugging Face URLs too, and when the paused task is
// not rescheduled before core's resume watchdog fires.
//
// The native side is a fake on background_downloader's method channel that
// does what background_downloader 9.8.0's Android runner does with a task
// (`DownloadTaskRunner.timeoutResult`, `prepResumeAfterFailure`): a task with
// `allowPause` pauses at the time limit, keeps its resume data and enqueues
// itself again; one without fails with "Task timed out" and keeps nothing.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_edge_ai/src/domain/download_exception.dart';
import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../support/connectivity_channels.dart';

/// A Hugging Face URL: core turned pause off for these up to 2.9.0.
const _hfUrl =
    'https://huggingface.co/litert-community/model/resolve/main/model.litertlm';

const _selfHostedUrl = 'https://models.example.com/model.litertlm';

const _nativeChannel = MethodChannel('com.bbflight.background_downloader');

/// background_downloader 9.8.0's Android side, as far as a model download
/// uses it.
final class _FakeNative {
  _FakeNative(this.tempDir) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, _handle);
  }

  /// Where the partial files go.
  final Directory tempDir;

  /// Tasks enqueued fresh, in order (a resume is not one).
  final enqueued = <DownloadTask>[];

  /// The resumes core asked for.
  final resumed = <String>[];

  /// The cancels core asked for.
  final cancelled = <String>[];

  /// Task ids whose STORED resume data the native side keeps. A task
  /// enqueued again carries its resume data in the WorkManager job instead,
  /// and `doEnqueue` clears the stored copy.
  final resumeData = <String>{};

  /// Tasks the native side holds: enqueued, running or paused.
  final held = <String, DownloadTask>{};

  /// Held tasks a worker is running now.
  final running = <String>{};

  /// Held tasks the native side keeps paused (`NativeStore` paused tasks).
  final paused = <String>{};

  /// Tasks waiting in the app's holding queue for their enqueue.
  final holdingQueue = <String>{};

  /// The partial file of each task.
  final partials = <String, File>{};

  /// background_downloader refuses every `resume`.
  var refuseResume = false;

  /// `taskCanResume` calls waiting for their task to run.
  final _canResumeWaiters = <String, List<Completer<bool>>>{};

  void dispose() => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .setMockMethodCallHandler(_nativeChannel, null);

  /// Every method core called, in order.
  final calls = <String>[];

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'enqueue':
        final json = (call.arguments as List<Object?>).first! as String;
        final task = Task.createFromJsonString(json) as DownloadTask;
        enqueued.add(task);
        held[task.taskId] = task;
        partials[task.taskId] = File(
          '${tempDir.path}/partial-${enqueued.length}',
        )..writeAsStringSync('partial');
        return true;
      case 'taskCanResume':
        final id = Task.createFromJsonString(call.arguments as String).taskId;
        if (resumeData.contains(id)) return true;
        // BDPlugin.awaitTaskCanResume: true at once for a running task (the
        // server accepted ranges); for one the native side holds but no
        // worker runs, true once it runs.
        if (running.contains(id)) return true;
        if (held.containsKey(id)) {
          final waiter = Completer<bool>();
          _canResumeWaiters.putIfAbsent(id, () => []).add(waiter);
          return waiter.future;
        }
        return false;
      case 'resume':
        // methodResume needs STORED resume data: refused for a task
        // WorkManager holds (doEnqueue deleted it).
        final json = (call.arguments as List<Object?>).first! as String;
        final task = Task.createFromJsonString(json) as DownloadTask;
        if (refuseResume || !resumeData.remove(task.taskId)) return false;
        paused.remove(task.taskId);
        resumed.add(task.taskId);
        held[task.taskId] = task;
        _status(task, TaskStatus.enqueued);
        return true;
      case 'getResumeData':
        final id = call.arguments as String;
        final task = held[id] ?? enqueued.lastWhere((t) => t.taskId == id);
        return resumeData.contains(id)
            ? jsonEncode(ResumeData(task, partials[id]!.path, 7).toJson())
            : null;
      case 'removeResumeData':
        resumeData.remove(call.arguments as String?);
        return null;
      case 'pausedTasks':
        return [
          for (final id in paused)
            if (held[id] case final task?) jsonEncode(task.toJson()),
        ];
      case 'allTasks':
        // WorkManager, JobScheduler and the holding queue: not the paused
        // store.
        return [
          for (final MapEntry(key: id, value: task) in held.entries)
            if (!paused.contains(id) || holdingQueue.contains(id))
              jsonEncode(task.toJson()),
        ];
      case 'taskForId':
        final task = held[call.arguments as String];
        return task == null ? null : jsonEncode(task.toJson());
      case 'cancelTasksWithIds':
        final ids = (call.arguments as List<Object?>).cast<String>();
        cancelled.addAll(ids);
        for (final id in ids) {
          held.remove(id);
          running.remove(id);
          paused.remove(id);
        }
        return true;
    }
    return null;
  }

  void _status(DownloadTask task, TaskStatus status, [TaskException? e]) =>
      FileDownloader().downloaderForTesting.processStatusUpdate(
        TaskStatusUpdate(task, status, e),
      );

  void _progress(DownloadTask task, double progress) => FileDownloader()
      .downloaderForTesting
      .processProgressUpdate(TaskProgressUpdate(task, progress));

  void run(DownloadTask task, double progress) {
    running.add(task.taskId);
    for (final waiter in _canResumeWaiters.remove(task.taskId) ?? []) {
      waiter.complete(true);
    }
    _status(task, TaskStatus.running);
    _progress(task, progress);
  }

  /// The 9-minute limit, as `DownloadTaskRunner.timeoutResult` handles it: a
  /// task that may pause is paused and enqueued again with its resume data
  /// in the job (WorkManager may defer that job), one that may not fails.
  void timeOut(DownloadTask task) {
    running.remove(task.taskId);
    if (!task.allowPause) {
      held.remove(task.taskId);
      _status(
        task,
        TaskStatus.failed,
        TaskConnectionException('Task timed out'),
      );
      return;
    }
    _progress(task, progressPaused);
    _status(task, TaskStatus.paused);
    _status(task, TaskStatus.enqueued);
  }

  /// The app dies in the second between the 9-minute pause and the task's
  /// new enqueue: background_downloader keeps a paused task with no stored
  /// resume data.
  void dieDuringTimeoutPause(DownloadTask task) {
    running.remove(task.taskId);
    paused.add(task.taskId);
    _progress(task, progressPaused);
    _status(task, TaskStatus.paused);
  }

  /// The 9-minute limit in an app with a holding queue
  /// (`Config.holdingQueue`): the re-enqueue only joins the queue, and the
  /// paused record stays, without stored resume data, until a slot frees.
  void timeOutIntoHoldingQueue(DownloadTask task) {
    running.remove(task.taskId);
    paused.add(task.taskId);
    holdingQueue.add(task.taskId);
    _progress(task, progressPaused);
    _status(task, TaskStatus.paused);
  }

  /// A slot frees: `doEnqueue` deletes the paused record and posts
  /// `enqueued`.
  void slotFrees(DownloadTask task) {
    holdingQueue.remove(task.taskId);
    paused.remove(task.taskId);
    _status(task, TaskStatus.enqueued);
  }

  /// `FileDownloader().pause(task)`: paused, with stored resume data.
  void userPause(DownloadTask task) {
    running.remove(task.taskId);
    paused.add(task.taskId);
    resumeData.add(task.taskId);
    _progress(task, progressPaused);
    _status(task, TaskStatus.paused);
  }

  /// A connection lost mid-transfer: the partial is kept only when the task
  /// may pause (`prepResumeAfterFailure`). The failed task is not held.
  void connectionLost(DownloadTask task) {
    running.remove(task.taskId);
    held.remove(task.taskId);
    if (task.allowPause) resumeData.add(task.taskId);
    _status(
      task,
      TaskStatus.failed,
      TaskConnectionException('Connection reset'),
    );
  }

  /// The attached task fails on the native side for good.
  void fail(DownloadTask task, String description) {
    running.remove(task.taskId);
    held.remove(task.taskId);
    _status(task, TaskStatus.failed, TaskResumeException(description));
  }

  void complete(DownloadTask task) {
    running.remove(task.taskId);
    held.remove(task.taskId);
    resumeData.remove(task.taskId);
    _status(task, TaskStatus.complete);
  }
}

/// A download through core's public download entry point, with what it
/// reported.
final class _Download {
  _Download(String target, {String url = _hfUrl}) {
    _subscription =
        SmartDownloader.downloadWithProgress(
          url: url,
          targetPath: target,
        ).listen(
          progress.add,
          onError: (Object e) => error = e,
          onDone: () {
            done = true;
          },
        );
  }

  late final StreamSubscription<int> _subscription;
  final progress = <int>[];
  Object? error;
  var done = false;

  Future<void> cancel() => _subscription.cancel();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String support;

  setUpAll(() async {
    mockConnectivityChannels();
    FileDownloader(persistentStorage: _MemoryStorage());
    root = await Directory.systemTemp.createTemp('fea_dl_timeout_');
    Directory dir(String name) => Directory('${root.path}/$name')..createSync();
    support = dir('support').path;
    PathProviderPlatform.instance = _Paths(
      documents: dir('documents').path,
      support: support,
      temporary: dir('tmp').path,
    );
  });

  tearDownAll(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  late _FakeNative native;

  setUp(() async {
    SmartDownloader.clearConfiguration();
    await FileDownloader().resetUpdates();
    SmartDownloader.debugResetBackgroundCompletions(resume: () async {});
    native = _FakeNative(Directory('${root.path}/tmp'));
  });

  tearDown(() async {
    native.dispose();
    SmartDownloader.clearConfiguration();
    await FileDownloader().resetUpdates();
  });

  /// Lets core run until it has enqueued [count] tasks fresh.
  Future<void> untilEnqueued({int count = 1}) async {
    for (var i = 0; i < 50 && native.enqueued.length < count; i++) {
      await pumpEventQueue();
    }
    expect(native.enqueued, hasLength(count));
  }

  /// A download of [target] that attaches to the task the native side
  /// holds, once it listens: the attach path asks for stored resume data
  /// right after its listener is attached.
  Future<_Download> attaching(String target) async {
    final asked = native.calls.where((m) => m == 'getResumeData').length;
    final download = _Download(target, url: _selfHostedUrl);
    addTearDown(download.cancel);
    for (var i = 0; i < 200; i++) {
      if (native.calls.where((m) => m == 'getResumeData').length > asked) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await pumpEventQueue();
    return download;
  }

  /// Lets core run, its 2-second retry backoff included.
  Future<void> settle() async {
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(seconds: 3));
    await pumpEventQueue();
  }

  test('a Hugging Face download may pause', () async {
    final download = _Download('$support/hf_pause.litertlm');
    addTearDown(download.cancel);
    await untilEnqueued();
    expect(native.enqueued.single.allowPause, isTrue);
    native.complete(native.enqueued.single);
    await pumpEventQueue();
    expect(download.done, isTrue);
  });

  test('a Hugging Face download cut at the 9-minute limit continues from '
      'its partial data, not from byte 0', () async {
    final download = _Download('$support/hf_timeout.litertlm');
    addTearDown(download.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.62);
    native.timeOut(task);
    await settle();
    native.run(task, 0.63);
    native.complete(task);
    await pumpEventQueue();

    expect(download.error, isNull);
    expect(download.done, isTrue);
    // One task, never enqueued again from byte 0.
    expect(native.enqueued, hasLength(1));
    expect(download.progress, [62, 63, 100]);
  });

  test('a Hugging Face download that lost its connection is resumed from '
      'its partial data, not restarted', () async {
    final download = _Download('$support/hf_failed.litertlm');
    addTearDown(download.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.40);
    native.connectionLost(task);
    await settle();
    expect(native.resumed, [task.taskId]);
    native.run(task, 0.41);
    native.complete(task);
    await pumpEventQueue();

    expect(download.error, isNull);
    expect(download.done, isTrue);
    expect(native.enqueued, hasLength(1));
    expect(download.progress, [40, 41, 100]);
  });

  test('a paused download Android has not rescheduled within the watchdog '
      'keeps its partial data, and the next download continues it', () async {
    final previous = resumeWatchdogTimeout;
    resumeWatchdogTimeout = const Duration(milliseconds: 200);
    addTearDown(() => resumeWatchdogTimeout = previous);
    final target = '$support/hf_deferred.litertlm';
    // Not a Hugging Face URL: this holds whether or not one may pause.
    final first = _Download(target, url: _selfHostedUrl);
    addTearDown(first.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.70);
    // Doze: the job enqueued again does not run within the watchdog.
    native.timeOut(task);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await pumpEventQueue();

    expect(first.error, isA<DownloadException>());
    expect('${first.error}', contains('may continue it'));
    expect(native.cancelled, isEmpty);
    expect(native.held, contains(task.taskId));

    // The install is tried again: it attaches to the same task.
    final second = await attaching(target);
    native.run(task, 0.71);
    native.complete(task);
    await pumpEventQueue();

    expect(second.error, isNull);
    expect(second.done, isTrue);
    expect(second.progress, [71, 100]);
    expect(native.enqueued, hasLength(1));
  });

  group('with the watchdog at 200 ms', () {
    setUp(() {
      final previous = resumeWatchdogTimeout;
      resumeWatchdogTimeout = const Duration(milliseconds: 200);
      addTearDown(() => resumeWatchdogTimeout = previous);
    });

    Future<void> pastWatchdog() async {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await pumpEventQueue();
    }

    test('an install that attaches to a task Android still defers fails '
        'within the watchdog and keeps the task', () async {
      final target = '$support/hf_attach_deferred.litertlm';
      final first = _Download(target, url: _selfHostedUrl);
      addTearDown(first.cancel);
      await untilEnqueued();
      final task = native.enqueued.single;
      native.run(task, 0.70);
      native.timeOut(task);
      await pastWatchdog();
      expect(first.error, isA<DownloadException>());

      // Still deferred: no event comes, and background_downloader answers
      // taskCanResume only once the job runs.
      final second = _Download(target, url: _selfHostedUrl);
      addTearDown(second.cancel);
      await pastWatchdog();
      await pastWatchdog();

      expect(second.error, isA<DownloadException>());
      expect('${second.error}', contains('may continue it'));
      expect(native.cancelled, isEmpty);
      expect(native.held, contains(task.taskId));
      expect(native.enqueued, hasLength(1));
    });

    test('a download resumed after a lost connection that waits past the '
        'watchdog keeps its partial data', () async {
      final download = _Download('$support/hf_offline.litertlm');
      addTearDown(download.cancel);
      await untilEnqueued();
      final task = native.enqueued.single;
      native.run(task, 0.40);
      native.connectionLost(task);
      await settle();
      expect(native.resumed, [task.taskId]);
      // Offline: the resumed job waits for a network.
      await pastWatchdog();

      expect(download.error, isA<DownloadException>());
      expect('${download.error}', contains('may continue it'));
      expect(native.cancelled, isEmpty);
      expect(native.held, contains(task.taskId));
      expect(native.partials[task.taskId]!.existsSync(), isTrue);
    });

    test('a task the native side no longer holds is purged, and the error '
        'says the download starts over', () async {
      final download = _Download('$support/hf_dropped.litertlm');
      addTearDown(download.cancel);
      await untilEnqueued();
      final task = native.enqueued.single;
      native.run(task, 0.50);
      native.timeOut(task);
      native.held.remove(task.taskId);
      await pastWatchdog();

      expect(download.error, isA<DownloadException>());
      expect('${download.error}', contains('starts it over'));
      expect(native.cancelled, [task.taskId]);
    });
  });

  test('an attached task the user paused, whose resume background_downloader '
      'refuses, is started again', () async {
    final previous = resumeWatchdogTimeout;
    resumeWatchdogTimeout = const Duration(milliseconds: 200);
    addTearDown(() => resumeWatchdogTimeout = previous);
    final target = '$support/hf_refused.litertlm';
    final first = _Download(target, url: _selfHostedUrl);
    addTearDown(first.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.30);
    native.userPause(task);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(first.error, isA<DownloadException>());

    native.refuseResume = true;
    final second = _Download(target, url: _selfHostedUrl);
    addTearDown(second.cancel);
    await untilEnqueued(count: 2);
    native.complete(native.enqueued.last);
    await pumpEventQueue();

    expect(second.error, isNull);
    expect(second.done, isTrue);
  });

  test('an attached task that fails for good is started again, not '
      'reported as failed', () async {
    final previous = resumeWatchdogTimeout;
    resumeWatchdogTimeout = const Duration(milliseconds: 200);
    addTearDown(() => resumeWatchdogTimeout = previous);
    final target = '$support/hf_etag.litertlm';
    final first = _Download(target, url: _selfHostedUrl);
    addTearDown(first.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.30);
    native.timeOut(task);
    await Future<void>.delayed(const Duration(milliseconds: 500));

    final second = await attaching(target);
    native.fail(task, 'Cannot resume: ETag is not identical, or is weak');
    await settle();
    await untilEnqueued(count: 2);
    native.complete(native.enqueued.last);
    await pumpEventQueue();

    expect(second.error, isNull);
    expect(second.done, isTrue);
  });

  test('a resume background_downloader refuses after a failure starts the '
      'download again and deletes the old partial file', () async {
    final download = _Download('$support/hf_abandon.litertlm');
    addTearDown(download.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    final partial = native.partials[task.taskId]!;
    native.refuseResume = true;
    native.run(task, 0.40);
    native.connectionLost(task);
    await settle();

    expect(native.enqueued, hasLength(2));
    expect(partial.existsSync(), isFalse);
    native.complete(native.enqueued.last);
    await pumpEventQueue();
    expect(download.done, isTrue);
  });

  test('an install while the task runs attaches to it and does not start it '
      'over', () async {
    final target = '$support/hf_running.litertlm';
    final first = _Download(target, url: _selfHostedUrl);
    addTearDown(first.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.30);
    await pumpEventQueue();

    final second = await attaching(target);
    native.run(task, 0.31);
    native.complete(task);
    await pumpEventQueue();

    expect(native.cancelled, isEmpty);
    expect(native.resumed, isEmpty);
    expect(native.enqueued, hasLength(1));
    expect(second.error, isNull);
    expect(second.done, isTrue);
  });

  test('an install attached to a deferred task goes on when the task runs, '
      'without starting it over', () async {
    final previous = resumeWatchdogTimeout;
    resumeWatchdogTimeout = const Duration(milliseconds: 200);
    addTearDown(() => resumeWatchdogTimeout = previous);
    final target = '$support/hf_deferred_runs.litertlm';
    final first = _Download(target, url: _selfHostedUrl);
    addTearDown(first.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.60);
    native.timeOut(task);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(first.error, isA<DownloadException>());

    resumeWatchdogTimeout = const Duration(seconds: 30);
    final second = await attaching(target);
    native.run(task, 0.61);
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
    }
    native.complete(task);
    await pumpEventQueue();

    expect(native.cancelled, isEmpty);
    expect(native.enqueued, hasLength(1));
    expect(second.error, isNull);
    expect(second.done, isTrue);
  });

  test('a dropped task is purged before the error reaches the caller, so '
      'an install retried from the error handler is not cancelled', () async {
    final previous = resumeWatchdogTimeout;
    resumeWatchdogTimeout = const Duration(milliseconds: 200);
    addTearDown(() => resumeWatchdogTimeout = previous);
    List<String>? cancelledAtError;
    final subscription =
        SmartDownloader.downloadWithProgress(
          url: _hfUrl,
          targetPath: '$support/hf_retry_from_error.litertlm',
        ).listen(
          (_) {},
          onError: (Object _) {
            cancelledAtError = List.of(native.cancelled);
          },
        );
    addTearDown(subscription.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    native.run(task, 0.50);
    native.timeOut(task);
    native.held.remove(task.taskId);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await pumpEventQueue();

    expect(cancelledAtError, [task.taskId]);
  });

  test('a resume that made progress gives its attempt back: a fourth lost '
      'connection still resumes', () async {
    final download = _Download('$support/hf_flaky.litertlm');
    addTearDown(download.cancel);
    await untilEnqueued();
    final task = native.enqueued.single;
    var at = 0.10;
    native.run(task, at);
    for (var drop = 0; drop < 4; drop++) {
      native.connectionLost(task);
      await settle();
      at += 0.10;
      native.run(task, at);
      await pumpEventQueue();
    }
    native.complete(task);
    await pumpEventQueue();

    expect(native.resumed, hasLength(4));
    expect(native.enqueued, hasLength(1));
    expect(download.error, isNull);
    expect(download.done, isTrue);
  });

  group('a task left paused without resume data', () {
    setUp(() {
      final previous = resumeWatchdogTimeout;
      resumeWatchdogTimeout = const Duration(milliseconds: 200);
      addTearDown(() => resumeWatchdogTimeout = previous);
    });

    test('is not kept by the watchdog: purged, and the error says the '
        'download starts over', () async {
      final download = _Download('$support/hf_dead_pause.litertlm');
      addTearDown(download.cancel);
      await untilEnqueued();
      final task = native.enqueued.single;
      native.run(task, 0.80);
      native.dieDuringTimeoutPause(task);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await pumpEventQueue();

      expect('${download.error}', contains('starts it over'));
      expect(native.cancelled, [task.taskId]);
    });

    test('is started over by the next install instead of waiting', () async {
      final target = '$support/hf_dead_pause_next.litertlm';
      final first = _Download(target, url: _selfHostedUrl);
      await untilEnqueued();
      final task = native.enqueued.single;
      native.run(task, 0.80);
      // As after a process death: the install that started it is gone.
      await first.cancel();
      native.dieDuringTimeoutPause(task);

      final second = _Download(target, url: _selfHostedUrl);
      addTearDown(second.cancel);
      await untilEnqueued(count: 2);
      native.complete(native.enqueued.last);
      await pumpEventQueue();

      expect(native.cancelled, [task.taskId]);
      expect(second.error, isNull);
      expect(second.done, isTrue);
    });
  });

  group('a task paused in an app\'s holding queue', () {
    setUp(() {
      final previous = resumeWatchdogTimeout;
      resumeWatchdogTimeout = const Duration(milliseconds: 200);
      addTearDown(() => resumeWatchdogTimeout = previous);
    });

    test('is kept by the watchdog, and the next install attaches and goes '
        'on when a slot frees', () async {
      final target = '$support/hf_holding_queue.litertlm';
      final first = _Download(target, url: _selfHostedUrl);
      addTearDown(first.cancel);
      await untilEnqueued();
      final task = native.enqueued.single;
      native.run(task, 0.40);
      native.timeOutIntoHoldingQueue(task);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await pumpEventQueue();

      expect('${first.error}', contains('may continue it'));
      expect(native.cancelled, isEmpty);

      resumeWatchdogTimeout = const Duration(seconds: 30);
      final second = await attaching(target);
      native.slotFrees(task);
      native.run(task, 0.41);
      native.complete(task);
      await pumpEventQueue();

      expect(native.cancelled, isEmpty);
      expect(native.enqueued, hasLength(1));
      expect(second.error, isNull);
      expect(second.done, isTrue);
    });
  });
}

/// The `progress` background_downloader sends with a pause.
const progressPaused = -5.0;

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
