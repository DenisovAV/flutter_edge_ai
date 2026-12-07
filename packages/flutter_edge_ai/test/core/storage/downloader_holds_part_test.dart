// The recovery's question to core's downloader (Android, #873): is a part
// held by a completion or a task the downloader still has? A downloader
// that never answers keeps the part.
//
// Run: flutter test test/core/storage/downloader_holds_part_test.dart

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_edge_ai/src/di/platform/mobile_service_factory.dart';

void main() {
  const part = '/root/installs/0123456789abcdef/m.task.part';
  final asked = <String>[];

  Future<bool?> held({
    bool completion = false,
    Future<Object?> Function()? task,
  }) => downloaderHoldsPart(
    part,
    taskIdFor: (p) async => 'id:$p',
    holds: (id) => completion && id == 'id:$part',
    taskForId: (id) {
      asked.add(id);
      return task?.call() ?? Future<Object?>.value();
    },
  );

  setUp(asked.clear);

  test('a held completion keeps the part, without asking for a task', () async {
    expect(await held(completion: true), isTrue);
    expect(asked, isEmpty);
  });

  test('a task the downloader has keeps the part', () async {
    expect(await held(task: () async => Object()), isTrue);
    expect(asked, ['id:$part']);
  });

  test('no completion and no task: the part is not held', () async {
    expect(await held(task: () async => null), isFalse);
  });

  test('a downloader that fails to answer, or a task id that cannot be '
      'derived, is no answer, not a failed recovery', () async {
    expect(
      await held(task: () async => throw StateError('no task store')),
      isNull,
    );
    expect(
      await downloaderHoldsPart(
        part,
        taskIdFor: (_) async => throw StateError('no path_provider'),
        holds: (_) => false,
        taskForId: (_) async => null,
      ),
      isNull,
    );
  });

  test('a downloader that never answers is no answer after 5 s', () {
    FakeAsync().run((async) {
      var done = false;
      bool? answer = false;
      held(task: () => Completer<Object?>().future).then((v) {
        done = true;
        answer = v;
      });
      async.elapse(const Duration(seconds: 4));
      expect(done, isFalse, reason: 'still waiting');
      async.elapse(const Duration(seconds: 1));
      expect(done, isTrue);
      expect(answer, isNull);
    });
  });
}
