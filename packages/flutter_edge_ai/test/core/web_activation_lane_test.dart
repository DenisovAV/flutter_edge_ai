@TestOn('browser')
library;

// WebModelManager activates in the registry's lifecycle lane, as the mobile
// manager does (test/core/api/lifecycle_lane_race_test.dart): the step
// refuses a model whose file an uninstall removed meanwhile, which is how
// an activation queued behind that uninstall ends (B125).
//
// Run: flutter test --platform chrome test/core/web_activation_lane_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/managers/web_model_manager.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';

import '../support/installed_records.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(webStorageMode: WebStorageMode.none);
  });

  tearDown(ServiceRegistry.reset);

  EmbeddingModelSpec spec() => EmbeddingModelSpec(
    name: 'emb',
    modelSource: NetworkSource('https://a.example/m/emb.tflite'),
    tokenizerSource: NetworkSource('https://a.example/m/tok.json'),
  );

  test('an embedder whose file has no record is not made active', () async {
    final manager = WebModelManager();
    await manager.ensureInitialized();

    await expectLater(
      manager.activateInstalledModel(spec()),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains(
            'emb.tflite has no install record, so emb was not made active. Install emb again.',
          ),
        ),
      ),
    );
    expect(manager.activeEmbeddingModel, isNull);
  });

  test('an embedder whose files are recorded is made active, in the '
      'lane', () async {
    final manager = WebModelManager();
    await manager.ensureInitialized();
    await recordFilesOf(spec());

    final lane = ServiceRegistry.instance.lifecycleLane;
    var activated = false;
    final activation = manager
        .activateInstalledModel(spec())
        .then((_) => activated = true);
    // A step queued after the activation runs once it has ended.
    expect(await lane.run(() async => activated), isTrue);
    await activation;
    expect(manager.activeEmbeddingModel?.name, 'emb');
  });
}
