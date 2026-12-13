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

/// background_downloader's Android side, as far as a model download uses it.
final class _FakeNative {
  _FakeNative() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, _handle);
  }

  /// Tasks enqueued fresh, in order (a resume is not one).
  final enqueued = <DownloadTask>[];

  /// The resumes core asked for.
  final resumed = <String>[];

  /// The cancels core asked for.
  final cancelled = <String>[];

  /// Task ids whose partial data is kept for a resume.
  final resumeData = <String>{};

  /// Tasks the native side holds: enqueued, running or paused.
  final held = <String, DownloadTask>{};

  void dispose() => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .setMockMethodCallHandler(_nativeChannel, null);

  Future<Object?> _handle(MethodCall call) async {
    switch (call.method) {
      case 'enqueue':
        final json = (call.arguments as List<Object?>).first! as String;
        final task = Task.createFromJsonString(json) as DownloadTask;
        enqueued.add(task);
        held[task.taskId] = task;
        return true;
      case 'taskCanResume':
        final task = Task.createFromJsonString(call.arguments as String);
        return resumeData.contains(task.taskId);
      case 'resume':
        final json = (call.arguments as List<Object?>).first! as String;
        final task = Task.createFromJsonString(json) as DownloadTask;
        if (!resumeData.contains(task.taskId)) return false;
        resumed.add(task.taskId);
        held[task.taskId] = task;
        return true;
      case 'taskForId':
        final task = held[call.arguments as String];
        return task == null ? null : jsonEncode(task.toJson());
      case 'cancelTasksWithIds':
        final ids = (call.arguments as List<Object?>).cast<String>();
        cancelled.addAll(ids);
        for (final id in ids) {
          held.remove(id);
          resumeData.remove(id);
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

  void running(DownloadTask task, double progress) {
    _status(task, TaskStatus.running);
    _progress(task, progress);
  }

  /// The 9-minute limit, as `DownloadTaskRunner.timeoutResult` handles it.
  /// [reschedule]: WorkManager runs the enqueued job again right away.
  void timeOut(DownloadTask task, {bool reschedule = true}) {
    if (!task.allowPause) {
      held.remove(task.taskId);
      _status(
        task,
        TaskStatus.failed,
        TaskConnectionException('Task timed out'),
      );
      return;
    }
    resumeData.add(task.taskId);
    _progress(task, progressPaused);
    _status(task, TaskStatus.paused);
    if (reschedule) _status(task, TaskStatus.enqueued);
  }

  /// A connection lost mid-transfer: the partial is kept only when the task
  /// may pause (`prepResumeAfterFailure`).
  void connectionLost(DownloadTask task) {
    if (task.allowPause) {
      resumeData.add(task.taskId);
    } else {
      held.remove(task.taskId);
    }
    _status(
      task,
      TaskStatus.failed,
      TaskConnectionException('Connection reset'),
    );
  }

  void complete(DownloadTask task) {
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
    native = _FakeNative();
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
    native.running(task, 0.62);
    native.timeOut(task);
    await settle();
    native.running(task, 0.63);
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
    native.running(task, 0.40);
    native.connectionLost(task);
    await settle();
    expect(native.resumed, [task.taskId]);
    native.running(task, 0.41);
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
    native.running(task, 0.70);
    // Doze: the job enqueued again does not run within the watchdog.
    native.timeOut(task);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await pumpEventQueue();

    expect(first.error, isA<DownloadException>());
    expect(native.cancelled, isEmpty);
    expect(native.resumeData, contains(task.taskId));
    expect(native.held, contains(task.taskId));

    // The install is tried again: it attaches to the same task.
    final second = _Download(target, url: _selfHostedUrl);
    addTearDown(second.cancel);
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
    }
    native.running(task, 0.71);
    native.complete(task);
    await pumpEventQueue();

    expect(second.error, isNull);
    expect(second.done, isTrue);
    expect(second.progress, [71, 100]);
    expect(native.enqueued, hasLength(1));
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
