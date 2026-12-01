// Step 3: 2.9.0 again, after 2.8.0 installed c, reinstalled b, and
// uninstalled a and the `fromFile` model: reconciliation drops the
// manifests of what 2.8.0 uninstalled (the `fromFile` record is not brought
// back: its file is the app's), adopts c, keeps every other manifest, and
// finds nothing more to repair.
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
    expect(paths, isNot(contains('own.task')));
    expect(await manager.isModelInstalled(ownSpec()), isFalse);
    expect(paths, containsAll(['b.task', 'c.task', 'w.tflite', 'e.tflite']));
    InstallStorageTestMode.strict = true;
    expect(await storage.check(), isEmpty);
    final v2 = File('${compatDir().path}/v2_root.txt').readAsStringSync();
    expect(File('$v2/installs/0123456789abcdef/l.task').existsSync(), isTrue);
  });
}
