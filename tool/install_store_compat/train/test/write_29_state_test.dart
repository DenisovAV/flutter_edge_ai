// Step 1: a 2.9.0 app installs a model of each of the four roles (two
// inference models, one with LoRA) and leaves a directory in the v2 root, as
// a later PR's install would. Records the fea_v2_ keys for step 2.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/io_v2_root.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('2.9.0 installs every role', () async {
    useCompatPlatform();
    debugExcludeFromBackup = (_) async {};
    InstallStorageTestMode.strict = true;
    await ServiceRegistry.initialize(downloadService: CompatDownloads());
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    await manager.ensureInitialized();
    for (final spec in [inferenceA, inferenceB, embedder, stt, tts]) {
      await manager.ensureModelReadyFromSpec(spec);
    }
    final storage = ServiceRegistry.instance.installStorage;
    expect(await storage.check(), isEmpty);
    final own = [
      for (final m in await storage.manifests.readAll())
        if (m case OwnManifest(:final manifest)) manifest,
    ];
    expect(own.map((m) => m.role).toList()..sort(), [
      'embedding',
      'inference',
      'inference',
      'stt',
      'tts',
    ]);

    final v2 = storage.v2Root!.path;
    File('$v2/installs/decision:0123456789abcdef/l.task')
      ..createSync(recursive: true)
      ..writeAsBytesSync(modelBytes);
    File('${compatDir().path}/v2_root.txt').writeAsStringSync(v2);
    File(
      '${compatDir().path}/fea_v2_written.json',
    ).writeAsStringSync(jsonEncode(feaV2Keys()));
  });
}
