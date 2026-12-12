// A download's task must come back from Android with the creation time core
// gave it, or [isUpdateOf] drops every update and the install never ends.
//
// background_downloader's Android Task is a kotlinx.serialization class whose
// `creationTime` defaults to `System.currentTimeMillis()`, encoded with a
// `Json` that leaves `encodeDefaults` off (the default one in 9.5, `bdJson`
// from 9.8). The generated serializer writes
// the field only when it differs from its default evaluated AT ENCODE TIME
// (`creationTime != System.currentTimeMillis()`), so a task encoded in the
// millisecond of its creation time loses it. Decoded again natively (the
// WorkManager input data, TaskWorker) it becomes the decode time, a few
// milliseconds later; decoded in Dart (an update) it becomes epoch 0. Both
// shapes were seen on an API 37 emulator, and both are modelled here.
import 'dart:convert';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Android side's `Json.encodeToString(task)` at [nowMs].
String _androidEncode(Map<String, dynamic> json, int nowMs) {
  final out = Map<String, dynamic>.of(json);
  if (out['creationTime'] == nowMs) out.remove('creationTime');
  return jsonEncode(out);
}

/// The Android side's `Json.decodeFromString<Task>(json)` at [nowMs].
Map<String, dynamic> _androidDecode(String json, int nowMs) {
  final map = jsonDecode(json) as Map<String, dynamic>;
  map.putIfAbsent('creationTime', () => nowMs);
  return map;
}

DownloadTask _build() => buildModelDownloadTask(
  taskId: 'abc',
  url: 'https://example.invalid/model.bin',
  token: null,
  baseDirectory: BaseDirectory.applicationSupport,
  directory: 'models',
  filename: 'model.bin',
  allowPause: true,
);

void main() {
  test('every update of a fresh download is its own, whatever millisecond '
      'Android encodes the task in', () {
    final task = _build();
    // Android encodes the task only after the build returned, so no earlier
    // than this millisecond (the build's own, unless the clock ticked since);
    // 12 ms from enqueue to the worker's decode, as measured.
    final built = DateTime.now().millisecondsSinceEpoch;
    for (var enqueuedAt = built; enqueuedAt < built + 20; enqueuedAt++) {
      final workerAt = enqueuedAt + 12;
      // methodEnqueue → doEnqueue: the WorkManager input data.
      final inputData = _androidEncode(task.toJson(), enqueuedAt);
      // TaskWorker decodes it, then posts `running` at once.
      final running = _androidEncode(
        _androidDecode(inputData, workerAt),
        workerAt,
      );
      final update = TaskStatusUpdate(
        Task.createFromJson(jsonDecode(running) as Map<String, dynamic>),
        TaskStatus.running,
      );
      expect(
        isUpdateOf(update, task),
        isTrue,
        reason:
            'enqueued at +${enqueuedAt - built} ms: the update came back '
            'created at ${update.task.creationTime.millisecondsSinceEpoch}, '
            'the task at ${task.creationTime.millisecondsSinceEpoch}; the '
            'download drops it and waits forever',
      );
    }
  });

  test('an earlier task under the same id is still not this one (#873)', () {
    final task = _build();
    final earlier = DownloadTask(
      taskId: task.taskId,
      url: task.url,
      filename: task.filename,
      creationTime: task.creationTime.subtract(const Duration(minutes: 5)),
    );
    expect(
      isUpdateOf(TaskStatusUpdate(earlier, TaskStatus.complete), task),
      isFalse,
    );
  });
}
