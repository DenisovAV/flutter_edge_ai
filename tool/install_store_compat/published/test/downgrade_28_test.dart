// Step 2: the published 2.8.0 over the state 2.9.0 left. Every model is
// listed, installed and restored as active; it installs and activates a new
// model, reinstalls one it has, uninstalls one, uninstalls the `fromFile`
// model and runs the storage cleanup; nothing under the v2 root is deleted,
// and every fea_v2_ key is left byte for byte.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('2.8.0 keeps every model and leaves the v2 state alone', () async {
    useCompatPlatform();
    await ServiceRegistry.initialize(downloadService: CompatDownloads());
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    await manager.ensureInitialized();

    for (final spec in [inferenceA, inferenceB, embedder, stt, tts]) {
      expect(await manager.isModelInstalled(spec), isTrue, reason: spec.name);
    }
    // A restored spec is named after what its identity keeps; its files are
    // the installed ones.
    expect(manager.activeInferenceModel?.files.first.filename, 'b.task');
    expect(manager.activeEmbeddingModel?.files.first.filename, 'e.tflite');
    expect(manager.activeSttModel?.files.first.filename, 'w.tflite');
    expect(
      manager.activeTtsModel?.files.map((f) => f.filename),
      tts.files.map((f) => f.filename),
    );

    // Installs, activates and reinstalls while downgraded.
    await manager.ensureModelReadyFromSpec(inferenceC);
    await manager.ensureModelReadyFromSpec(inferenceB);
    expect(manager.activeInferenceModel?.files.first.filename, 'b.task');

    await FlutterEdgeAi.uninstallModel('a__lora.bin');
    await FlutterEdgeAi.uninstallModel('a.task');
    await FlutterEdgeAi.uninstallModel('own.task');
    expect(await manager.isModelInstalled(inferenceA), isFalse);
    expect(File('${compatDir().path}/own/own.task').existsSync(), isTrue);
    // The orphan cleanup an app can call; performCleanup needs the
    // downloader's native side, which a host test does not have.
    await FlutterEdgeAi.cleanupStorage();

    final v2 = File('${compatDir().path}/v2_root.txt').readAsStringSync();
    expect(File('$v2/installs/0123456789abcdef/l.task').existsSync(), isTrue);
    final written =
        jsonDecode(
              File(
                '${compatDir().path}/fea_v2_written.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    expect(jsonEncode(feaV2Keys()), jsonEncode(written));
  });
}
