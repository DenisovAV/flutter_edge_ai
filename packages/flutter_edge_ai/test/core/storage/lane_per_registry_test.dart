// The lifecycle lane belongs to its registry's install storage, not to the
// process: a step that never ends in one registry (an app's widget test
// that ends with an install in flight, inside its fake-async zone) must not
// block every later registry's startup. Found by the builtin-AI codelab's
// widget tests on #919.
//
// Run: flutter test test/core/storage/lane_per_registry_test.dart

import 'dart:async';

import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/legacy_artifact_locator.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_test/flutter_test.dart';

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
}
