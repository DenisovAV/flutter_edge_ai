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
    final duplicates = (seen3['reinstalled']! as List).cast<String>();
    final duplicateNames = [for (final d in duplicates) p.basename(d)];
    expect(duplicateNames, [New.inferenceFile, ...Pre.sttFiles]);
    await startApp();
    final prefsBefore = await prefsNow();
    for (final path in duplicates) {
      expect(File(path).existsSync(), isTrue, reason: 'step 3 left $path');
      expect(prefsBefore.keys, contains('model_${p.basename(path)}'));
    }
    await FlutterEdgeAi.initialize(
      embeddingBackends: [FakeEmbeddingBackend()],
      decisionModels: [FakeDecisionProvider()],
      imageGenerators: [FakeImageGeneratorProvider()],
    );
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final prefs = await prefsNow();

    // 10.2 "Re-upgrade": the 2.8 record of a name a 2.9 installation holds,
    // from the same source, is a duplicate: 2.8's copy and record go, the
    // v2 copy stays. Both the 2.9 install 2.8 installed again and the 2.8
    // model 2.9 took over (installed again by 2.8 from its URLs).
    for (final path in duplicates) {
      expect(File(path).existsSync(), isFalse, reason: '10.2 re-upgrade');
      expect(
        prefs.keys,
        isNot(contains('model_${p.basename(path)}')),
        reason: '10.2 re-upgrade',
      );
    }

    // Every 2.9 installation intact, as step 2 left it.
    final ids = (seen2['installationIds']! as Map<String, Object?>)
        .cast<String, String>();
    final files2 = seen2['installed']! as Map<String, Object?>;
    final listed = await FlutterEdgeAi.listInstallations();
    final byId = {for (final i in listed) i.installationId: i};
    for (final MapEntry(key: label, value: id) in ids.entries) {
      final info = byId[id];
      expect(info, isNotNull, reason: '$label listed');
      expect(info!.state, InstallationState.installed, reason: label);
      expect(info.files, files2[label], reason: label);
    }
    // `.lock` is the root's lock file, which a start that checks the root
    // opens (step 2's first start had nothing to check).
    expect(
      Map.of(tree(v2Root()))..remove('.lock'),
      seen2['v2Tree'],
      reason: 'no v2 file changed (the duplicates\' v2 copies included)',
    );
    expect(v2Keys(prefs), seen2['v2Keys'], reason: 'no manifest changed');

    // Active: as step 2 left them, but speech-to-text, which 2.8 made
    // active again in step 3 by installing the taken-over model from its
    // URLs: its identity (2.8's, no installation id) now restores the
    // taken-over installation. 2.8's other restores skipped the 2.9
    // identities without clearing them. No 2.9 inference installation was
    // ever active (2.8's model was, until 2.8 uninstalled it in step 3).
    final active2 = Map.of(seen2['active']! as Map<String, Object?>);
    expect(
      {
        for (final MapEntry(key: label, value: id) in ids.entries)
          label: byId[id]!.isActive,
      },
      active2
        ..['stt'] = false
        ..['sttTakeover'] = true,
    );
    // 2.8 uninstalled its active inference model and made none active.
    expect(manager.activeInferenceModel, isNull);
    expect(fileNames(manager.activeSttModel), Pre.sttFiles);
    expect(fileNames(manager.activeEmbeddingModel), New.embeddingFiles);
    expect(manager.activeTtsModel?.name, 'qwen3');
    expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'new_d');
    expect(FlutterEdgeAi.activeImageGeneratorSpec?.name, 'new_g');
    // Which active identities name their installation: every one 2.9
    // wrote; the speech-to-text identity 2.8 wrote in step 3 names none
    // (2.8 writes no installation id), and 2.9 finds the one installation of
    // the role listing its files instead, writing nothing.
    final identities = {
      for (final MapEntry(:key, :value) in prefs.entries)
        if (key.startsWith('active_')) key: value,
    };
    for (final MapEntry(key: label, value: id) in ids.entries) {
      if (!byId[id]!.isActive) continue;
      expect(
        identities.values.any((v) => v.contains(id)),
        label != 'sttTakeover',
        reason: '$label: whether its identity names installation $id',
      );
    }

    // 10.3: the pre-2.9 model 2.8 uninstalled while it was active is gone,
    // not damaged: no entry, no record, no manifest, no file, no identity.
    expect(
      listed.where(
        (i) =>
            i.files.contains(Pre.inferenceFile) ||
            i.displayName == Pre.inferenceFile,
      ),
      isEmpty,
      reason: '10.3: ${Pre.inferenceFile}',
    );
    expect(prefs.keys, isNot(contains('model_${Pre.inferenceFile}')));
    expect(prefs.keys.where((k) => k.startsWith('active_inference')), isEmpty);
    expect(
      v2Keys(prefs).values.where((v) => v.contains(Pre.inferenceFile)),
      isEmpty,
      reason: '10.3: no manifest names ${Pre.inferenceFile}',
    );
    expect(File(p.join(legacyRoot(), Pre.inferenceFile)).existsSync(), isFalse);
    expect(
      listed.where((i) => i.state == InstallationState.damaged),
      isEmpty,
      reason: '10.3: nothing listed as damaged',
    );

    // The pre-2.9 model nobody uninstalled: still 2.8's legacy entries. The
    // app's own decision and custom files are no longer installed: 2.8
    // deleted their records in step 3; the files are the app's and stay.
    expect(
      {
        for (final i in listed)
          if (i.state == InstallationState.legacy) i.displayName,
      },
      {...Pre.embeddingFiles},
    );
    for (final key in (seen2['ownRecords']! as Map<String, Object?>).keys) {
      expect(prefs.keys, isNot(contains(key)));
    }
    for (final own in (seen2['ownFiles']! as List).cast<String>()) {
      expect(File(own).existsSync(), isTrue, reason: own);
    }

    // Nothing else changed: the legacy root is step 3's but for the
    // duplicates; of the 2.8 keys only the duplicates' records (and the
    // record index) went.
    final legacy3 = Map.of(seen3['legacyTree']! as Map<String, Object?>)
      ..removeWhere((name, _) => duplicateNames.contains(name));
    expect(tree(legacyRoot()), legacy3);
    final prefs3 = (seen3['prefs']! as Map<String, Object?>)
        .cast<String, String>();
    final changed = {
      for (final key in {...prefs3.keys, ...prefs.keys})
        if (prefs3[key] != prefs[key]) key,
    };
    expect(changed, {
      for (final name in duplicateNames) 'model_$name',
      'model_index',
    });
    await savePrefs();
  });
}
