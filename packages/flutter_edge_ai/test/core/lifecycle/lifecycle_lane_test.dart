// The lifecycle lane: one step at a time, in call order; a call from inside
// a step fails at once, and after a retire every step that has not started
// fails.
//
// Run: flutter test test/core/lifecycle/lifecycle_lane_test.dart

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/lifecycle/activation_step.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('steps run one at a time, in the order they were called', () async {
    final lane = LifecycleLane();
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
    final lane = LifecycleLane();
    final failed = lane.run<void>(() async => throw StateError('step'));
    final next = lane.run(() async => 'next');

    await expectLater(failed, throwsA(isA<StateError>()));
    expect(await next, 'next');
  });

  test('a step that throws synchronously does not stop the lane', () async {
    final lane = LifecycleLane();
    final failed = lane.run<void>(() => throw ArgumentError('sync'));
    await expectLater(failed, throwsArgumentError);
    expect(await lane.run(() async => 'after'), 'after');
  });

  test('a call from inside a step fails at once instead of waiting for '
      'that step', () async {
    final lane = LifecycleLane();
    final other = LifecycleLane();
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

  test('retire lets the running step end and refuses the steps that have '
      'not started', () async {
    final lane = LifecycleLane();
    final gate = Completer<void>();
    final started = Completer<void>();
    final running = lane.run(() async {
      started.complete();
      await gate.future;
      return 'running';
    });
    final queued = expectLater(
      lane.run(() async => 'queued'),
      throwsA(isA<StateError>()),
    );
    await started.future;
    lane.retire();
    final late = expectLater(
      lane.run(() async => 'late'),
      throwsA(isA<StateError>()),
    );

    gate.complete();
    expect(await running, 'running');
    await queued;
    await late;
  });

  test('a callback a step left behind is not taken for a call from inside '
      'it once the step has ended', () async {
    final lane = LifecycleLane();
    final later = Completer<int>();
    await lane.run(() async {
      // Inherits the step's zone, and runs after the step has ended.
      Timer(Duration.zero, () {
        lane
            .run(() async => 1)
            .then(later.complete, onError: later.completeError);
      });
    });
    expect(await later.future, 1);
  });

  // Each testWidgets body runs in its own fake-async zone, and a finished
  // test's zone never runs a microtask again. Dart schedules the listeners of
  // a completed future in the future's own zone, so a lane whose tail was
  // created in the previous test's zone never started the next test's step:
  // every widget test after the first that activated a model hung (the
  // built-in AI codelab, 2026-12-06).
  test('a step queued from another fake-async zone runs once the zone that '
      'ran the previous step is gone', () {
    late LifecycleLane lane;
    FakeAsync().run((async) {
      // Built and used inside the zone, as core's lane is by the first
      // widget test that activates a model.
      lane = LifecycleLane();
      int? first;
      lane.run(() async => 1).then((value) => first = value);
      async.flushMicrotasks();
      expect(first, 1);
    });
    // That zone is abandoned, as at the end of a testWidgets body.
    FakeAsync().run((async) {
      var idle = false;
      lane.idle.then((_) => idle = true);
      async.flushMicrotasks();
      expect(idle, isTrue, reason: 'idle after the other zone is gone');

      int? result;
      lane.run(() async => 2).then((value) => result = value);
      async.flushMicrotasks();
      expect(result, 2);
    });
  });

  test('idle completes once the running step has ended', () async {
    final lane = LifecycleLane();
    final gate = Completer<void>();
    var ended = false;
    unawaited(
      lane.run(() async {
        await gate.future;
        ended = true;
      }),
    );
    final idle = lane.idle.then((_) => ended);
    await pumpEventQueue();
    gate.complete();
    expect(await idle, isTrue);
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
        isA<StateError>().having(
          (e) => '$e',
          'message',
          contains('call FlutterEdgeAi.initialize(), then call it again'),
        ),
      ),
    );

    await ServiceRegistry.initialize();
    final fresh = ServiceRegistry.instance.lifecycleLane;
    expect(identical(fresh, old), isFalse);
    expect(await fresh.run(() async => 3), 3);
    ServiceRegistry.reset();
  });

  test('FlutterEdgeAi.dispose lets the running step end with its registry, '
      'then resets', () async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
    final registry = ServiceRegistry.instance;
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final step = registry.lifecycleLane.run(() async {
      await gate.future;
      // A step reads the registry it began with until it ends.
      return identical(ServiceRegistry.instance, registry);
    });
    await pumpEventQueue();

    var disposed = false;
    final dispose = FlutterEdgeAi.dispose().then((_) => disposed = true);
    await pumpEventQueue();
    expect(disposed, isFalse, reason: 'the step is still running');
    await expectLater(
      registry.lifecycleLane.run(() async => 'late'),
      throwsA(isA<StateError>()),
      reason: 'refused at once, not queued behind the running step',
    );

    gate.complete();
    expect(await step, isTrue);
    await dispose;
    expect(() => ServiceRegistry.instance, throwsStateError);
  });

  test('FlutterEdgeAi.dispose from inside a step fails at once', () async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
    addTearDown(ServiceRegistry.reset);
    final error = await ServiceRegistry.instance.lifecycleLane.run(
      () => FlutterEdgeAi.dispose().then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      ),
    );
    expect(error, isA<StateError>());
    expect('$error', contains('from inside'));
  });

  test('FlutterEdgeAi.initialize during a dispose that waits for a step '
      'initializes after it', () async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
    addTearDown(ServiceRegistry.reset);
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final step = ServiceRegistry.instance.lifecycleLane.run(() => gate.future);
    await pumpEventQueue();

    final dispose = FlutterEdgeAi.dispose();
    final initialize = FlutterEdgeAi.initialize();
    await pumpEventQueue();
    gate.complete();
    await step;
    await dispose;
    await initialize;

    expect(
      () => ServiceRegistry.instance,
      returnsNormally,
      reason: 'the dispose ended before the initialize',
    );
    expect(await ServiceRegistry.instance.lifecycleLane.run(() async => 1), 1);
  });

  test('FlutterEdgeAi.initialize from inside the step a dispose waits for '
      'fails at once', () async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
    addTearDown(ServiceRegistry.reset);
    final gate = Completer<void>();
    final step = ServiceRegistry.instance.lifecycleLane.run(() async {
      await gate.future;
      return FlutterEdgeAi.initialize().then<Object?>(
        (_) => null,
        onError: (Object e) => e,
      );
    });
    await pumpEventQueue();
    final dispose = FlutterEdgeAi.dispose();
    await pumpEventQueue();
    gate.complete();

    final error = await step.timeout(const Duration(seconds: 5));
    expect(error, isA<StateError>());
    expect('$error', contains('while FlutterEdgeAi.dispose waits'));
    await dispose;
  });

  test('an activation without a registry fails its future, not its '
      'call', () async {
    ServiceRegistry.reset();
    late Future<void> activation;
    expect(
      () => activation = runActivationStep(
        EmbeddingModelSpec(
          name: 'emb',
          modelSource: NetworkSource('https://a.example/emb.tflite'),
          tokenizerSource: NetworkSource('https://a.example/t.json'),
        ),
        activate: () async {},
      ),
      returnsNormally,
    );
    await expectLater(activation, throwsStateError);
  });
}
