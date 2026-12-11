// Step 4, flutter_edge_ai 2.9.0 again: the re-upgrade over the state 2.8.0
// left in step 3. Run by ../run_downgrade_harness.sh.

// The decision, image generation and custom APIs are experimental in
// 2.9.0.
// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../shared/harness.dart';
import '../../shared/models.dart';
import 'fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('2.9.0 re-upgrade: 10.2 "Re-upgrade" and 10.3', () async {
    final seen2 = readSeen('2');
    final seen3 = readSeen('3');
    final duplicate = seen3['reinstalled']! as String;
    expect(
      File(duplicate).existsSync(),
      isTrue,
      reason: 'step 3 left 2.8\'s copy',
    );
    await startApp();
    final prefsBefore = await prefsNow();
    expect(prefsBefore.keys, contains('model_${New.inferenceFile}'));
    await FlutterEdgeAi.initialize(
      decisionModels: [FakeDecisionProvider()],
      imageGenerators: [FakeImageGeneratorProvider()],
    );
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final prefs = await prefsNow();

    // 10.2 "Re-upgrade": the 2.8 record of a name a 2.9 installation holds,
    // from the same source, is a duplicate: 2.8's copy and record go, the
    // v2 copy stays.
    expect(File(duplicate).existsSync(), isFalse, reason: '10.2 re-upgrade');
    expect(
      prefs.keys,
      isNot(contains('model_${New.inferenceFile}')),
      reason: '10.2 re-upgrade',
    );

    // Every 2.9 installation intact, as step 2 left it.
    final ids = (seen2['installationIds']! as Map<String, Object?>)
        .cast<String, String>();
    final files2 = seen2['installed']! as Map<String, Object?>;
    final listed = await FlutterEdgeAi.listInstallations();
    final byId = {for (final i in listed) i.installationId: i};
    for (final MapEntry(key: role, value: id) in ids.entries) {
      final info = byId[id];
      expect(info, isNotNull, reason: '$role listed');
      expect(info!.state, InstallationState.installed, reason: role);
      expect(info.files, files2[role], reason: role);
    }
    // `.lock` is the root's lock file, which a start that checks the root
    // opens (step 2's first start had nothing to check).
    expect(
      Map.of(tree(v2Root()))..remove('.lock'),
      seen2['v2Tree'],
      reason: 'no v2 file changed (the inference copy included)',
    );
    expect(v2Keys(prefs), seen2['v2Keys'], reason: 'no manifest changed');

    // Active where they were: 2.8's activation of the same model (same
    // source) in step 3 names the 2.9 installation again; 2.8 left the
    // other identities alone; the embedder 2.8 uninstalled is no longer
    // active (2.8 cleared its identity).
    expect({
      for (final MapEntry(key: role, value: id) in ids.entries)
        role: byId[id]!.isActive,
    }, seen2['active']);
    expect(fileNames(manager.activeInferenceModel), [New.inferenceFile]);
    expect(fileNames(manager.activeSttModel), New.sttFiles);
    expect(manager.activeTtsModel?.name, 'qwen3');
    expect(manager.activeEmbeddingModel, isNull);
    expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'new_d');
    expect(FlutterEdgeAi.activeImageGeneratorSpec?.name, 'new_g');
    // Which active identities name their installation: every one 2.9
    // wrote; the inference identity 2.8 wrote in step 3 names none (2.8
    // writes no installation id), and 2.9 finds the one installation of the
    // role listing its file instead, writing nothing.
    final identities = {
      for (final MapEntry(:key, :value) in prefs.entries)
        if (key.startsWith('active_')) key: value,
    };
    for (final MapEntry(key: role, value: id) in ids.entries) {
      if (!byId[id]!.isActive) continue;
      expect(
        identities.values.any((v) => v.contains(id)),
        role != 'inference',
        reason: '$role: whether its identity names installation $id',
      );
    }

    // 10.3: the pre-2.9 model 2.8 uninstalled is gone, not damaged: no
    // entry, no record, no manifest, no file.
    for (final name in Pre.embeddingFiles) {
      expect(
        listed.where((i) => i.files.contains(name) || i.displayName == name),
        isEmpty,
        reason: '10.3: $name',
      );
      expect(prefs.keys, isNot(contains('model_$name')));
      expect(
        v2Keys(prefs).values.where((v) => v.contains(name)),
        isEmpty,
        reason: '10.3: no manifest names $name',
      );
      expect(File(p.join(legacyRoot(), name)).existsSync(), isFalse);
    }
    expect(
      listed.where((i) => i.state == InstallationState.damaged),
      isEmpty,
      reason: '10.3: nothing listed as damaged',
    );

    // The pre-2.9 models nobody uninstalled: still 2.8's legacy entries.
    expect(
      {
        for (final i in listed)
          if (i.state == InstallationState.legacy) i.displayName,
      },
      {Pre.inferenceFile, ...Pre.sttFiles},
    );

    // Nothing else changed: the legacy root is step 3's but for the
    // duplicate; of the 2.8 keys only the duplicate's record (and the
    // record index) went.
    final legacy3 = Map.of(seen3['legacyTree']! as Map<String, Object?>)
      ..remove(New.inferenceFile);
    expect(tree(legacyRoot()), legacy3);
    final prefs3 = (seen3['prefs']! as Map<String, Object?>)
        .cast<String, String>();
    final changed = {
      for (final key in {...prefs3.keys, ...prefs.keys})
        if (prefs3[key] != prefs[key]) key,
    };
    expect(changed, {'model_${New.inferenceFile}', 'model_index'});
    await savePrefs();
  });
}
