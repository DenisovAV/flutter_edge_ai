// The lifecycle lane belongs to its registry's install storage, not to the
// process: a step that never ends in one registry (an app's widget test
// that ends with an install in flight, inside its fake-async zone) must not
// block every later registry's startup. Found by the builtin-AI codelab's
// widget tests on #919.
//
// Run: flutter test test/core/storage/lane_per_registry_test.dart

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show FlutterEdgeAi;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/legacy_artifact_locator.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final class _NoBytes implements ArtifactBytes {
  @override
  Future<ArtifactProbe> probe(String key) async => ArtifactProbe.unknown;
  @override
  Future<void> settle(String key) async {}
}

/// A store whose open never ends.
final class _StuckStore implements InstallStateStore {
  @override
  Future<void> open() => Completer<void>().future;
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<Map<String, String>> readPrefix(String prefix) async => {};
  @override
  Future<void> put(String key, String value) async {}
  @override
  Future<void> remove(String key) async {}
  @override
  Future<void> barrier() async {}
}

/// A store whose puts wait at [gate] while it is set, and that counts them.
final class _GatedStore implements InstallStateStore {
  _GatedStore(this.inner);
  final InstallStateStore inner;
  Completer<void>? gate;
  final Completer<void> reached = Completer<void>();
  int puts = 0;

  @override
  Future<void> open() => inner.open();
  @override
  Future<String?> read(String key) => inner.read(key);
  @override
  Future<Map<String, String>> readPrefix(String prefix) =>
      inner.readPrefix(prefix);
  @override
  Future<void> put(String key, String value) async {
    puts++;
    if (gate case final g?) {
      if (!reached.isCompleted) reached.complete();
      await g.future;
    }
    await inner.put(key, value);
  }

  @override
  Future<void> remove(String key) => inner.remove(key);
  @override
  Future<void> barrier() => inner.barrier();
}

repo.ModelInfo _record(String id) => repo.ModelInfo(
  id: id,
  source: NetworkSource('https://h/$id'),
  installedAt: DateTime.utc(2026, 12),
  sizeBytes: 1,
  type: repo.ModelType.inference,
  hasLoraWeights: false,
);

InstallStorage _storage(InstallStateStore store) => InstallStorage(
  store: store,
  records: InMemoryModelRepository(),
  locator: LegacyArtifactLocator.native(bundledResourcesAreCopies: () => false),
  bytes: _NoBytes(),
);

void main() {
  test(
    'a start that never ends in one storage leaves the next one free',
    () async {
      unawaited(_storage(_StuckStore()).startUp());
      await _storage(
        InMemoryInstallStateStore(),
      ).startUp().timeout(const Duration(seconds: 5));
    },
  );

  test('item 33: a reset retires the old storage: a hook queued behind its '
      'running step, and any later one, does nothing; the new storage is '
      'clean', () async {
    SharedPreferences.setMockInitialValues({});
    final gated = _GatedStore(SharedPreferencesInstallStateStore());
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(installStateStore: gated);
    final a = ServiceRegistry.instance.installStorage;
    final records = ServiceRegistry.instance.modelRepository;
    await a.startUp();

    gated.gate = Completer<void>();
    final running = records.saveModel(_record('one.task'));
    await gated.reached.future;
    final queued = records.saveModel(_record('two.task'));
    // The second hook is in the lane, behind the running one.
    while (a.lane.pending < 2) {
      await Future<void>.delayed(Duration.zero);
    }
    final putsBefore = gated.puts;

    ServiceRegistry.reset();
    expect(a.retired, isTrue);
    await ServiceRegistry.initialize();
    final b = ServiceRegistry.instance.installStorage;
    expect(identical(a, b), isFalse);

    // A later hook on the old storage returns at once, without queuing
    // behind its still-running step.
    await a
        .recordSaved(_record('three.task'))
        .timeout(const Duration(seconds: 2));
    await a.recordDeleting('one.task').timeout(const Duration(seconds: 2));
    expect(a.lane.pending, 2);

    gated.gate!.complete();
    gated.gate = null;
    await running;
    await queued;
    // Started after the old steps ended: what the queued one would have
    // written is still missing, and the new storage adopts it.
    await b.startUp();
    expect(gated.puts, putsBefore, reason: 'only the running step wrote');
    expect(await b.check(), isEmpty);
    ServiceRegistry.reset();
  });

  group('item 41', () {
    late List<String> said;
    late DebugPrintCallback print;
    setUp(() {
      said = [];
      print = debugPrint;
      debugPrint = (message, {wrapWidth}) => said.add(message ?? '');
    });
    tearDown(() {
      debugPrint = print;
      FlutterEdgeAi.disposeDrainTimeout = const Duration(seconds: 5);
      ServiceRegistry.reset();
    });

    Future<(_GatedStore, InstallStorage)> runningHook() async {
      SharedPreferences.setMockInitialValues({});
      final gated = _GatedStore(SharedPreferencesInstallStateStore());
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(installStateStore: gated);
      final a = ServiceRegistry.instance.installStorage;
      await a.startUp();
      gated.gate = Completer<void>();
      unawaited(
        ServiceRegistry.instance.modelRepository.saveModel(_record('one.task')),
      );
      await gated.reached.future;
      return (gated, a);
    }

    test('dispose waits for the retired storage\'s running step', () async {
      final (gated, a) = await runningHook();
      var disposed = false;
      final dispose = FlutterEdgeAi.dispose().then((_) => disposed = true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(a.retired, isTrue);
      expect(disposed, isFalse, reason: 'the step still runs');
      gated.gate!.complete();
      await dispose;
      expect(a.lane.pending, 0);
    });

    test('dispose gives up after its bound, says so, and returns', () async {
      final (gated, _) = await runningHook();
      FlutterEdgeAi.disposeDrainTimeout = const Duration(milliseconds: 50);
      await FlutterEdgeAi.dispose().timeout(const Duration(seconds: 2));
      expect(
        said.where((m) => m.startsWith('flutter_edge_ai: dispose:')),
        hasLength(1),
      );
      gated.gate!.complete();
    });

    test('a retired storage whose start never ends: its hooks return at '
        'once, and the skip is said once', () async {
      final a = _storage(_StuckStore());
      unawaited(a.startUp());
      a.retire();
      await a
          .recordSaved(_record('x.task'))
          .timeout(const Duration(seconds: 2));
      await a.recordDeleting('x.task').timeout(const Duration(seconds: 2));
      expect(
        said.where((m) => m.contains('install bookkeeping of a reset')),
        hasLength(1),
      );
    });

    test(
      'a start retired between its items writes no more, nor the marker',
      () async {
        SharedPreferences.setMockInitialValues({});
        final inner = SharedPreferencesInstallStateStore();
        final records = InMemoryModelRepository();
        for (final id in ['a.task', 'b.task', 'c.task']) {
          await records.saveModel(_record(id));
        }
        final gated = _GatedStore(inner)..gate = Completer<void>();
        final a = InstallStorage(
          store: gated,
          records: records,
          locator: LegacyArtifactLocator.native(
            bundledResourcesAreCopies: () => false,
          ),
          bytes: _NoBytes(),
        );
        final start = a.startUp();
        await gated.reached.future;
        a.retire();
        final puts = gated.puts;
        gated.gate!.complete();
        gated.gate = null;
        await start;
        expect(gated.puts, puts, reason: 'only the item already running');
        expect(await inner.read('store'), isNull);
      },
    );
  });
}
