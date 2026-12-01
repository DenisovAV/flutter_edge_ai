// A v2 root that cannot be opened does not fail startup in PR 1 (nothing is
// written into it before PR M): an app's host widget test calls initialize
// with no native side for path_provider or core's channel. Strict test mode
// still rethrows it.
//
// Run: flutter test test/core/storage/v2_root_startup_test.dart

import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/io_v2_root.dart';
import 'package:flutter_edge_ai/src/infrastructure/legacy_artifact_locator.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/v2_root.dart';
import 'package:flutter_test/flutter_test.dart';

final class _NoBytes implements ArtifactBytes {
  @override
  Future<ArtifactProbe> probe(String key) async => ArtifactProbe.unknown;
  @override
  Future<void> settle(String key) async {}
}

InstallStorage _storage() => InstallStorage(
  store: InMemoryInstallStateStore(),
  records: InMemoryModelRepository(),
  locator: LegacyArtifactLocator.native(bundledResourcesAreCopies: () => false),
  bytes: _NoBytes(),
  v2Root: IoV2Root(
    resolve: () async => throw StateError('no path_provider here'),
    excludeFromBackup: (_) async {},
  ),
  lane: LifecycleLane(),
);

void main() {
  tearDown(() => InstallStorageTestMode.strict = true);

  test('startup goes on, and the root fails its first use', () async {
    InstallStorageTestMode.strict = false;
    final storage = _storage();
    await storage.startUp();
    expect(storage.started, isTrue);
    expect(storage.degraded, isFalse);
    expect(() => storage.v2Root!.path, throwsStateError);
  });

  test('strict test mode rethrows it', () async {
    InstallStorageTestMode.strict = true;
    await expectLater(_storage().startUp(), throwsA(isA<V2RootException>()));
  });
}
