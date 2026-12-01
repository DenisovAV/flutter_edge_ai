// The lifecycle lane (design 8): one FIFO per isolate, never reentered.
//
// Run: flutter test test/core/storage/lifecycle_lane_test.dart

import 'dart:async';

import 'package:fake_async/fake_async.dart';

import 'package:flutter_edge_ai/src/model_management/lifecycle_lane.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('steps run one at a time, in the order they were queued', () async {
    final lane = LifecycleLane();
    final log = <String>[];
    final gate = Completer<void>();
    final first = lane.run('a', () async {
      log.add('a start');
      await gate.future;
      log.add('a end');
    });
    final second = lane.run('b', () async => log.add('b'));
    await Future<void>.delayed(Duration.zero);
    expect(log, ['a start']);
    expect(lane.pending, 2);
    gate.complete();
    await Future.wait([first, second]);
    expect(log, ['a start', 'a end', 'b']);
    expect(lane.pending, 0);
  });

  test('a failed step does not stop the next one', () async {
    final lane = LifecycleLane();
    await expectLater(
      lane.run('fails', () async => throw StateError('x')),
      throwsStateError,
    );
    expect(await lane.run('next', () async => 7), 7);
  });

  test('item 34: a step that throws synchronously on an idle lane is a '
      'failed future, and the lane goes on', () async {
    final lane = LifecycleLane();
    Future<int> throwsNow() => throw StateError('sync');
    await expectLater(lane.run('sync throw', throwsNow), throwsStateError);
    expect(lane.pending, 0);
    expect(await lane.run('next', () async => 7), 7);
  });

  test(
    'a call from inside a step throws instead of waiting for itself',
    () async {
      final lane = LifecycleLane();
      Object? inner;
      await lane.run('outer', () async {
        expect(lane.inStep, isTrue);
        try {
          await lane.run('inner', () async {});
        } catch (e) {
          inner = e;
        }
      });
      expect(inner, isA<StateError>());
      expect(lane.inStep, isFalse);
    },
  );

  test('a step queued inside a fake-async zone that is then left does not '
      'hold the next one (a widget test that ends)', () async {
    final lane = LifecycleLane();
    fakeAsync((async) {
      unawaited(lane.run('first', () async => 1));
      async.flushMicrotasks();
    });
    expect(
      await lane
          .run('second', () async => 2)
          .timeout(const Duration(seconds: 2)),
      2,
    );
  });
}
