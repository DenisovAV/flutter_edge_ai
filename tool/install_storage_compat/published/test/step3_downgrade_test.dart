// Step 3, flutter_edge_ai 2.8.0 again: the app is downgraded over the state
// 2.9.0 left in step 2. Checks design 10.2's table, then installs again a
// model 2.9 had installed and uninstalls one of the 2.8 models. Run by
// ../run_downgrade_harness.sh.

import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../shared/harness.dart';
import '../../shared/models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('2.8.0 over 2.9.0\'s state: design 10.2', () async {
    final seen1 = readSeen('1');
    final seen2 = readSeen('2');
    final v2TreeBefore = tree(v2Root());
    expect(v2TreeBefore, seen2['v2Tree'], reason: 'as step 2 left it');
    final downloads = await startApp();
    final v2KeysBefore = v2Keys(await prefsNow());
    expect(v2KeysBefore, seen2['v2Keys'], reason: 'as step 2 left them');
    await FlutterEdgeAi.initialize();
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final listed = await FlutterEdgeAi.listInstalledModels();

    // Row 1: pre-2.9 installs 2.9 did not uninstall are listed and load
    // as before.
    final kept = [Pre.inferenceFile, ...Pre.embeddingFiles, ...Pre.sttFiles];
    expect(listed, containsAll(kept), reason: '10.2 row 1: listed');
    final preInference = InferenceModelSpec(
      name: 'pre_m',
      modelSource: ModelSource.network(Pre.inference),
      modelType: ModelType.gemmaIt,
    );
    final preStt = SttModelSpec(
      name: 'pre_s',
      modelSource: ModelSource.network(Pre.sttModel),
      tokenizerSource: ModelSource.network(Pre.sttTokenizer),
      sttModelType: SttModelType.moonshine,
    );
    for (final spec in <ModelSpec>[preInference, preStt]) {
      expect(
        await manager.isModelInstalled(spec),
        isTrue,
        reason: '10.2 row 1: ${spec.name} installed',
      );
      for (final path in (await manager.getModelFilePaths(spec))!.values) {
        expect(p.isWithin(legacyRoot(), path), isTrue, reason: path);
        expect(File(path).existsSync(), isTrue, reason: path);
      }
    }
    // The embedder 2.9 left active is active here, from 2.8's own identity.
    final active1 = seen1['activeFileNames']! as Map<String, Object?>;
    expect(
      fileNames(manager.activeEmbeddingModel),
      active1['embedding'],
      reason: '10.2 row "the active model": 2.8 restores its own identity',
    );
    for (final path in (await manager.getModelFilePaths(
      manager.activeEmbeddingModel!,
    ))!.values) {
      expect(File(path).existsSync(), isTrue, reason: path);
    }

    // Row 2: the pre-2.9 voice 2.9 uninstalled is not installed, and no
    // identity names it.
    final voice =
        ((seen1['activeFiles']! as Map<String, Object?>)['tts']!
                as Map<String, Object?>)
            .values
            .cast<String>()
            .map(p.basename);
    for (final name in voice) {
      expect(listed, isNot(contains(name)), reason: '10.2 row 2: $name');
      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    }
    expect(manager.activeTtsModel, isNull, reason: '10.2 row 2');

    // Row 3: 2.9 installs, every role, are not installed for 2.8.
    final installed2 = (seen2['installed']! as Map<String, Object?>).map(
      (role, files) => MapEntry(role, (files! as List).cast<String>()),
    );
    for (final MapEntry(key: role, value: files) in installed2.entries) {
      for (final name in files) {
        expect(listed, isNot(contains(name)), reason: '10.2 row 3: $role');
        expect(
          await FlutterEdgeAi.isModelInstalled(name),
          isFalse,
          reason: '10.2 row 3: $role $name',
        );
      }
    }
    // Row 6: a model activated only under 2.9 is not active under 2.8.
    expect(manager.activeInferenceModel, isNull, reason: '10.2 row 6');
    expect(manager.activeSttModel, isNull, reason: '10.2 row 6');

    // Row 3, second half: the app installs a 2.9 model again; 2.8
    // downloads it into its legacy root.
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork(New.inference).install();
    expect(downloads.downloads, hasLength(1));
    final (url, target) = downloads.downloads.single;
    expect(url, New.inference);
    expect(target, p.join(legacyRoot(), New.inferenceFile));
    expect(File(target).existsSync(), isTrue);
    expect(fileNames(manager.activeInferenceModel), [New.inferenceFile]);

    // 2.8 uninstalls a pre-2.9 model (its active embedder).
    final embedderPaths = (await manager.getModelFilePaths(
      manager.activeEmbeddingModel!,
    ))!.values.toList();
    await FlutterEdgeAi.uninstallEmbedder();
    expect(manager.activeEmbeddingModel, isNull);
    for (final path in embedderPaths) {
      expect(File(path).existsSync(), isFalse, reason: path);
    }
    final prefs = await prefsNow();
    for (final name in Pre.embeddingFiles) {
      expect(prefs.keys, isNot(contains('model_$name')));
    }

    // Rows 5 and "fea_v2_* keys": 2.8 neither read nor changed nor deleted
    // anything of 2.9's.
    expect(tree(v2Root()), v2TreeBefore, reason: '10.2 row 5');
    expect(v2Keys(prefs), v2KeysBefore, reason: '10.2 row "fea_v2_* keys"');

    writeSeen('3', {
      'legacyTree': tree(legacyRoot()),
      'prefs': prefs,
      'reinstalled': target,
    });
    await savePrefs();
  });
}
