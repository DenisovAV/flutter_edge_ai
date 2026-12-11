// Step 2, flutter_edge_ai 2.9.0 (this checkout): the first start over the
// state 2.8.0 left in step 1, then a model of every role 2.9 has, and the
// uninstall of one 2.8 model. Run by ../run_downgrade_harness.sh.
//
// What the app does here:
// - inference, speech-to-text, decision, image generation: the new model is
//   installed and made active (its install's default);
// - embedding: the new model is installed with `activate: false`, so 2.8's
//   embedder stays active (step 3 uninstalls it on 2.8);
// - text-to-speech: the new voice is installed with `activate: false`, 2.8's
//   voice (the active one) is uninstalled, and the new voice is made active
//   by its installation id;
// - custom: installed (no active one).

// The decision, image generation and custom APIs are experimental in
// 2.9.0.
// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../shared/harness.dart';
import '../../shared/models.dart';
import 'fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('2.9.0 starts over 2.8.0\'s state, installs every role, uninstalls '
      'one 2.8 model', () async {
    final seen1 = readSeen('1');
    final legacyBefore = tree(legacyRoot());
    final downloads = await startApp();
    final prefsBefore = await prefsNow();
    await FlutterEdgeAi.initialize(
      decisionModels: [FakeDecisionProvider()],
      imageGenerators: [FakeImageGeneratorProvider()],
    );
    final manager = FlutterEdgeAiPlugin.instance.modelManager;

    // --- The first start (design 10.1): nothing moved, no 2.8 key changed.
    final prefsAtStart = await prefsNow();
    expect(
      {
        for (final e in prefsAtStart.entries)
          if (!e.key.startsWith('fea_v2_')) e.key: e.value,
      },
      prefsBefore,
      reason: '10.1: migration deletes no key (the 2.8 keys stay untouched)',
    );
    expect(
      tree(legacyRoot()),
      legacyBefore,
      reason: '10.1: migration moves no file',
    );
    // 10.1 step 3 / 22: the old roles' active pointer stays the 2.8
    // identity: every 2.8 model is still the active one.
    final active1 = seen1['activeFileNames']! as Map<String, Object?>;
    expect(fileNames(manager.activeInferenceModel), active1['inference']);
    expect(fileNames(manager.activeEmbeddingModel), active1['embedding']);
    expect(fileNames(manager.activeSttModel), active1['stt']);
    expect(fileNames(manager.activeTtsModel), active1['tts']);
    // Listed: in this release a model 2.8 installed has no manifest of its
    // own; it is one legacy entry per installed file.
    final atStart = await FlutterEdgeAi.listInstallations();
    expect(
      {for (final i in atStart) i.displayName},
      {...(seen1['listed']! as List).cast<String>()},
    );
    for (final i in atStart) {
      expect(i.state, InstallationState.legacy, reason: '$i');
    }

    // --- Installs of every role 2.9 has.
    final inference = await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork(New.inference).install();
    final embedding = await FlutterEdgeAi.installEmbedder()
        .modelFromNetwork(New.embeddingModel)
        .tokenizerFromNetwork(New.embeddingTokenizer)
        .install(activate: false);
    final stt = await FlutterEdgeAi.installStt()
        .modelFromNetwork(New.sttModel)
        .tokenizerFromNetwork(New.sttTokenizer)
        .ofType(SttModelType.moonshine)
        .install();
    final tts = await FlutterEdgeAi.installTts()
        .fromNetwork(New.ttsBase)
        .ofType(TtsModelType.qwen3)
        .install(activate: false);
    final decision = await FlutterEdgeAi.installDecisionModel()
        .fromNetwork(New.decision)
        .install();
    final imageGen = await FlutterEdgeAi.installImageGenerator()
        .fromNetwork(New.imageGen, role: const ModelFileRole('checkpoint'))
        .install();
    final custom = await FlutterEdgeAi.installCustomModel(
      name: New.customName,
    ).fromNetwork(New.custom).install();

    for (final (url, target) in downloads.downloads) {
      expect(
        p.isWithin(v2Root(), target),
        isTrue,
        reason: '$url: a 2.9 install goes under the v2 root',
      );
    }

    // --- 2.8's voice uninstalled while active, then the new voice active.
    expect(fileNames(manager.activeTtsModel), active1['tts']);
    final matchaFiles =
        (seen1['activeFiles']! as Map<String, Object?>)['tts']!
            as Map<String, Object?>;
    await FlutterEdgeAi.uninstallTts();
    final prefsAfterTtsUninstall = await prefsNow();
    for (final path in matchaFiles.values.cast<String>()) {
      expect(File(path).existsSync(), isFalse, reason: path);
      expect(
        prefsAfterTtsUninstall.keys,
        isNot(contains('model_${p.basename(path)}')),
        reason:
            '10.1: uninstalling an adopted installation deletes its flat '
            'record',
      );
    }
    expect(
      prefsAfterTtsUninstall.keys.where((k) => k.startsWith('active_tts_')),
      isEmpty,
      reason: '10.1: that uninstall also clears a 2.8 identity that names it',
    );
    expect(manager.activeTtsModel, isNull);
    await FlutterEdgeAi.activateTts(tts.installationId);

    // --- What 2.9 lists now.
    final ids = <String, String>{
      'inference': inference.installationId,
      'embedding': embedding.installationId,
      'stt': stt.installationId,
      'tts': tts.installationId,
      'decision': decision.installationId,
      'imageGen': imageGen.installationId,
      'custom': custom.installationId,
    };
    final listed = await FlutterEdgeAi.listInstallations();
    final byId = {for (final i in listed) i.installationId: i};
    for (final MapEntry(key: role, value: id) in ids.entries) {
      final info = byId[id];
      expect(info, isNotNull, reason: '$role listed');
      expect(info!.state, InstallationState.installed, reason: role);
      expect(info.role.name, role, reason: role);
    }
    expect(
      {
        for (final MapEntry(key: role, value: id) in ids.entries)
          role: byId[id]!.isActive,
      },
      {
        'inference': true,
        'embedding': false,
        'stt': true,
        'tts': true,
        'decision': true,
        'imageGen': true,
        'custom': false,
      },
    );
    expect(fileNames(manager.activeInferenceModel), [New.inferenceFile]);
    expect(fileNames(manager.activeEmbeddingModel), active1['embedding']);
    expect(fileNames(manager.activeSttModel), New.sttFiles);
    expect(manager.activeTtsModel?.name, 'qwen3');
    expect(FlutterEdgeAi.activeDecisionModelSpec?.name, 'new_d');
    expect(FlutterEdgeAi.activeImageGeneratorSpec?.name, 'new_g');
    expect(
      (await FlutterEdgeAi.customInstallation(New.customName)).installationId,
      ids['custom'],
    );

    // The 2.8 models 2.9 did not uninstall: still 2.8's, record and file.
    final legacyNames = {
      for (final i in listed)
        if (i.state == InstallationState.legacy) i.displayName,
    };
    expect(legacyNames, {
      Pre.inferenceFile,
      ...Pre.embeddingFiles,
      ...Pre.sttFiles,
    });
    final prefs = await prefsNow();
    for (final name in legacyNames) {
      expect(prefs.keys, contains('model_$name'));
      expect(File(p.join(legacyRoot(), name)).existsSync(), isTrue);
    }
    // No 2.9 install has a 2.8 record or a file in the legacy root.
    for (final i in listed) {
      if (i.state != InstallationState.installed) continue;
      for (final file in i.files) {
        expect(prefs.keys, isNot(contains('model_$file')), reason: file);
        expect(
          File(p.join(legacyRoot(), file)).existsSync(),
          isFalse,
          reason: file,
        );
      }
    }

    writeSeen('2', {
      'installationIds': ids,
      'installed': {
        for (final MapEntry(key: role, value: id) in ids.entries)
          role: byId[id]!.files,
      },
      'active': {
        for (final MapEntry(key: role, value: id) in ids.entries)
          role: byId[id]!.isActive,
      },
      'legacyNames': legacyNames.toList()..sort(),
      'v2Tree': tree(v2Root()),
      'v2Keys': v2Keys(prefs),
      'prefs': prefs,
    });
    await savePrefs();
  });
}
