// Step 1: 2.9.0 starts over 2.8.0's state. Migration adopts it in place:
// exact manifests for the active models, adopted ones for the rest (the
// `fromFile` model's file an `app:` key), nothing left to reconcile. Records
// the fea_v2_ keys for step 2, and leaves a directory in the v2 root as a
// later PR's install would.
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

  test('2.9.0 adopts what 2.8.0 installed', () async {
    useCompatPlatform();
    debugExcludeFromBackup = (_) async {};
    InstallStorageTestMode.strict = true;
    await ServiceRegistry.initialize(downloadService: CompatDownloads());
    await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
    final storage = ServiceRegistry.instance.installStorage;
    expect(await storage.check(), isEmpty);
    final own = [
      for (final m in await storage.manifests.readAll())
        if (m case OwnManifest(:final manifest)) manifest,
    ];
    final byPath = {
      for (final m in own)
        if (m.legacyHolderFor == null)
          for (final f in m.files) f.path: m,
    };
    for (final path in ['b.task', 'e.tflite', 'w.tflite']) {
      expect(byPath[path]!.state, InstallationState.installed, reason: path);
    }
    expect(byPath['a.task']!.state, InstallationState.legacy);
    expect(byPath['own.task']!.files.single.artifact, 'app:${ownFile().path}');
    expect((await storage.manifests.readMarker())!.steps, migrationSteps);

    final v2 = storage.v2Root!.path;
    File('$v2/installs/0123456789abcdef/l.task')
      ..createSync(recursive: true)
      ..writeAsBytesSync(modelBytes);
    File('${compatDir().path}/v2_root.txt').writeAsStringSync(v2);
    File(
      '${compatDir().path}/fea_v2_written.json',
    ).writeAsStringSync(jsonEncode(feaV2Keys()));
  });
}
