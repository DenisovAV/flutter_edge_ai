// Step 0: the published 2.8.0 installs a model of each of the four roles,
// a `fromFile` one among them, and leaves the state an app upgrading to
// 2.9.0 has.
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('2.8.0 installs every role', () async {
    useCompatPlatform();
    await ServiceRegistry.initialize(downloadService: CompatDownloads());
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    await manager.ensureInitialized();
    for (final spec in [
      ownSpec(),
      inferenceA,
      embedder,
      stt,
      tts,
      inferenceB,
    ]) {
      await manager.ensureModelReadyFromSpec(spec);
    }
    expect(feaV2Keys(), isEmpty);
  });
}
