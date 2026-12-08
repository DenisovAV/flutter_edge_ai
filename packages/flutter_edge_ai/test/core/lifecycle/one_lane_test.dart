// One lane instead of four serializers (decision 2026-12-06): the copy
// journal and the active-embedding identity writes run in the registry's
// LifecycleLane, the model manager's initialization is forgotten on
// FlutterEdgeAi.dispose(), and the embedder cache's own lane resumes in a new
// zone.
//
// Each test runs the same thing in two fake-async zones, as two widget tests
// do: Dart runs the listeners of a future in the zone it was created in, so a
// chain left in the first zone never resumes in the second.
//
// Run: flutter test test/core/lifecycle/one_lane_test.dart

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/embedding/embedder_cache.dart';
import 'package:flutter_edge_ai/src/mobile/flutter_edge_ai_mobile.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show releasePendingCopies;

import '../../support/temp_path_provider.dart';

/// Runs [body] in a fake-async zone of its own, then leaves that zone, as a
/// widget test's body ends.
void inZone(void Function(FakeAsync async) body) => FakeAsync().run(body);

/// Whether [future] completed with a value once the zone's microtasks ran;
/// an error fails the test.
bool settles(FakeAsync async, Future<Object?> future) {
  var done = false;
  Object? error;
  future.then(
    (_) => done = true,
    onError: (Object e) {
      error = e;
      return false;
    },
  );
  async.flushMicrotasks();
  if (error != null) fail('completed with an error: $error');
  return done;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await useTempPathProvider();
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
  });

  tearDown(ServiceRegistry.reset);

  test('the copy journal: a release in one zone does not keep a release in '
      'the next from running', () {
    inZone((async) {
      expect(settles(async, ServiceRegistry.initialize()), isTrue);
      expect(settles(async, releasePendingCopies()), isTrue);
    });
    inZone((async) {
      expect(settles(async, releasePendingCopies()), isTrue);
    });
  });

  test('the copy journal runs in the lane: it waits for a step that is '
      'running, and joins the step it is called from', () {
    inZone((async) {
      expect(settles(async, ServiceRegistry.initialize()), isTrue);
      final lane = ServiceRegistry.instance.lifecycleLane;
      final gate = Completer<void>();
      lane.run(() => gate.future);
      final release = releasePendingCopies();
      expect(settles(async, release), isFalse, reason: 'waits for the step');
      gate.complete();
      expect(settles(async, release), isTrue);

      expect(
        settles(async, lane.run(() => releasePendingCopies())),
        isTrue,
        reason: 'from inside a step it runs as part of it',
      );
    });
  });

  group('the active-embedding identity', () {
    final record = ActiveEmbeddingIdentityRecord.fromSpec(
      EmbeddingModelSpec(
        name: 'emb',
        modelSource: ModelSource.network('https://example.com/emb.tflite'),
        tokenizerSource: ModelSource.network('https://example.com/t.model'),
      ),
    );

    test('a write in one zone does not keep a read in the next from '
        'running', () {
      final coordinator = ActiveEmbeddingIdentityCoordinator(_Persistence());
      inZone((async) {
        expect(settles(async, ServiceRegistry.initialize()), isTrue);
        expect(settles(async, coordinator.replace(record)), isTrue);
      });
      inZone((async) {
        expect(settles(async, coordinator.readLease()), isTrue);
      });
    });

    test('a write runs in the lane: it waits for a step that is running, and '
        'joins the step it is enqueued from', () {
      final coordinator = ActiveEmbeddingIdentityCoordinator(_Persistence());
      inZone((async) {
        expect(settles(async, ServiceRegistry.initialize()), isTrue);
        final lane = ServiceRegistry.instance.lifecycleLane;
        final gate = Completer<void>();
        lane.run(() => gate.future);
        final write = coordinator.replace(record);
        expect(settles(async, write), isFalse, reason: 'waits for the step');
        gate.complete();
        expect(settles(async, write), isTrue);

        expect(
          settles(async, lane.run(() => coordinator.replace(record))),
          isTrue,
          reason: 'enqueued from inside a step it runs as part of it',
        );
      });
    });
  });

  test('a read of the active-embedding identity waits for the writes '
      'enqueued before it', () {
    final persistence = _Persistence();
    final coordinator = ActiveEmbeddingIdentityCoordinator(persistence);
    final record = ActiveEmbeddingIdentityRecord.fromSpec(
      EmbeddingModelSpec(
        name: 'emb',
        modelSource: ModelSource.network('https://example.com/emb.tflite'),
        tokenizerSource: ModelSource.network('https://example.com/t.model'),
      ),
    );
    inZone((async) {
      expect(settles(async, ServiceRegistry.initialize()), isTrue);
      final gate = Completer<void>();
      ServiceRegistry.instance.lifecycleLane.run(() => gate.future);
      coordinator.replace(record);
      String? read;
      coordinator.readLease().then((lease) => read = lease.encodedRecord);
      async.flushMicrotasks();
      expect(read, isNull, reason: 'the write has not run yet');
      gate.complete();
      async.flushMicrotasks();
      expect(read, record.encode());
    });
  });

  test('FlutterEdgeAi.dispose forgets the model manager\'s initialization, '
      'so the next initialize runs it again', () {
    final previous = FlutterEdgeAiPlugin.instance;
    addTearDown(() => FlutterEdgeAiPlugin.instance = previous);
    inZone((async) {
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiMobile();
      expect(settles(async, FlutterEdgeAi.initialize()), isTrue);
      expect(settles(async, FlutterEdgeAi.dispose()), isTrue);
    });
    inZone((async) {
      expect(settles(async, FlutterEdgeAi.initialize()), isTrue);
      expect(
        settles(
          async,
          FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized(),
        ),
        isTrue,
      );
    });
  });

  test('the embedder cache\'s lane resumes in a new zone', () {
    final cache = EmbedderCache();
    inZone((async) {
      expect(settles(async, cache.serialize(() async => 1)), isTrue);
    });
    inZone((async) {
      expect(settles(async, cache.serialize(() async => 2)), isTrue);
    });
  });
}

final class _Persistence implements ActiveEmbeddingIdentityPersistence {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<bool> write(String encodedRecord) async {
    value = encodedRecord;
    return true;
  }

  @override
  Future<void> reload() async {}
}
