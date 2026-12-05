// The lifecycle lane: one step at a time, in call order; a call from inside
// a step and a call after ServiceRegistry.reset() fail at once.
//
// Run: flutter test test/core/lifecycle/lifecycle_lane_test.dart

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('steps run one at a time, in the order they were called', () async {
    final lane = FifoLifecycleLane();
    final log = <String>[];
    final first = Completer<void>();

    final a = lane.run(() async {
      log.add('a starts');
      await first.future;
      log.add('a ends');
      return 1;
    });
    final b = lane.run(() async {
      log.add('b');
      return 2;
    });
    await pumpEventQueue();
    expect(log, ['a starts'], reason: 'b waits for a');

    first.complete();
    expect(await a, 1);
    expect(await b, 2);
    expect(log, ['a starts', 'a ends', 'b']);
  });

  test('a failed step fails its caller and the next step still runs', () async {
    final lane = FifoLifecycleLane();
    final failed = lane.run<void>(() async => throw StateError('step'));
    final next = lane.run(() async => 'next');

    await expectLater(failed, throwsA(isA<StateError>()));
    expect(await next, 'next');
  });

  test('a step that throws synchronously does not stop the lane', () async {
    final lane = FifoLifecycleLane();
    final failed = lane.run<void>(() => throw ArgumentError('sync'));
    await expectLater(failed, throwsArgumentError);
    expect(await lane.run(() async => 'after'), 'after');
  });

  test('a call from inside a step fails at once instead of waiting for '
      'that step', () async {
    final lane = FifoLifecycleLane();
    final other = FifoLifecycleLane();
    Object? inner;
    Object? innerOther;
    await lane.run(() async {
      await Future<void>.delayed(Duration.zero);
      inner = await lane
          .run(() async => 'never')
          .then<Object?>((v) => v, onError: (Object e) => e);
      innerOther = await other
          .run(() async => 'never')
          .then<Object?>((v) => v, onError: (Object e) => e);
    });
    expect(inner, isA<StateError>());
    expect('$inner', contains('from inside'));
    expect(innerOther, isA<StateError>(), reason: 'any lane, not only its own');
    expect(await lane.run(() async => 'after'), 'after');
  });

  test('retire refuses later steps and lets the queued one run', () async {
    final lane = FifoLifecycleLane();
    final gate = Completer<void>();
    final queued = lane.run(() async {
      await gate.future;
      return 'queued';
    });
    lane.retire();
    final late = expectLater(
      lane.run(() async => 'late'),
      throwsA(isA<StateError>()),
    );

    gate.complete();
    expect(await queued, 'queued');
    await late;
  });

  test('ServiceRegistry.reset retires its lane and the next registry has a '
      'new one', () async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
    final old = ServiceRegistry.instance.lifecycleLane;
    expect(await old.run(() async => 1), 1);

    ServiceRegistry.reset();
    await expectLater(
      old.run(() async => 2),
      throwsA(
        isA<StateError>().having((e) => '$e', 'message', contains('reset')),
      ),
    );

    await ServiceRegistry.initialize();
    final fresh = ServiceRegistry.instance.lifecycleLane;
    expect(identical(fresh, old), isFalse);
    expect(await fresh.run(() async => 3), 3);
    ServiceRegistry.reset();
  });
}
