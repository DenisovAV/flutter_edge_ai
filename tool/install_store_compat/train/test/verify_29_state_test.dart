// Step 3: 2.9.0 again, after 2.8.0 ran over its state and uninstalled
// inference model a: reconciliation drops a's manifest (its record and bytes
// are gone), keeps every other one, and finds nothing more to repair.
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

  test('2.9.0 reconciles what 2.8.0 did', () async {
    useCompatPlatform();
    debugExcludeFromBackup = (_) async {};
    await ServiceRegistry.initialize(downloadService: CompatDownloads());
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    await manager.ensureInitialized();
    final storage = ServiceRegistry.instance.installStorage;
    final own = [
      for (final m in await storage.manifests.readAll())
        if (m case OwnManifest(:final manifest)) manifest,
    ];
    final paths = {for (final m in own) ...m.files.map((f) => f.path)};
    expect(paths, isNot(contains('a.task')));
    expect(paths, isNot(contains('a__lora.bin')));
    expect(paths, containsAll(['b.task', 'w.tflite', 'e.tflite']));
    expect(own.map((m) => m.role).toList()..sort(), [
      'embedding',
      'inference',
      'stt',
      'tts',
    ]);
    InstallStorageTestMode.strict = true;
    expect(await storage.check(), isEmpty);
    final v2 = File('${compatDir().path}/v2_root.txt').readAsStringSync();
    expect(
      File('$v2/installs/decision:0123456789abcdef/l.task').existsSync(),
      isTrue,
    );
  });
}
