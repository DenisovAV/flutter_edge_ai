// Step 2, flutter_edge_ai 2.9.0 (this checkout): the first start over the
// state 2.8.0 left in step 1, then a model of every role 2.9 has, and the
// uninstall of one 2.8 model. Run by ../run_downgrade_harness.sh.
//
// What the app does here:
// - speech-to-text: 2.8's model is installed again from its own URLs (it
//   takes over its 2.8 copy: no download), then a new model is installed
//   and made active;
// - inference: the new model is installed with `activate: false`, so 2.8's
//   model stays the active one (the role 2.9 leaves untouched);
// - decision, image generation: the new model is installed and made active
//   (its install's default);
// - embedding: an embedder without a tokenizer file is installed and made
//   active (its identity is schema 3), then a new embedder with a tokenizer
//   is installed with `activate: false` and made active by its installation
//   id (its identity is schema 1, naming the installation);
// - text-to-speech: the new voice is installed with `activate: false`, 2.8's
//   voice (the active one) is uninstalled, and the new voice is made active
//   by its installation id;
// - custom: installed (no active one);
// - the app's own files (`fromFile`) for a decision model (not made active)
//   and a custom model: these stay install records of types 2.8 does not
//   know.

// The decision, image generation and custom APIs are experimental in
// 2.9.0.
// ignore_for_file: experimental_member_use

import 'dart:convert';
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
      embeddingBackends: [FakeEmbeddingBackend()],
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

    // --- 2.8's speech-to-text model installed again from its URLs: it
    // takes over its 2.8 copy (moved in, not downloaded) and its records go.
    final sttTakeover = await FlutterEdgeAi.installStt()
        .modelFromNetwork(Pre.sttModel)
        .tokenizerFromNetwork(Pre.sttTokenizer)
        .ofType(SttModelType.moonshine)
        .install();
    expect(downloads.downloads, isEmpty, reason: 'taken over: no download');
    final prefsAfterTakeover = await prefsNow();
    expect(
      prefsAfterTakeover.keys.where((k) => k.startsWith('model_pre_s')),
      isEmpty,
      reason: 'a name is either 2.8\'s or install storage v2\'s',
    );
    for (final name in Pre.sttFiles) {
      expect(File(p.join(legacyRoot(), name)).existsSync(), isFalse);
      final at = await FlutterEdgeAi.getModelPath(name);
      expect(p.isWithin(v2Root(), at), isTrue, reason: at);
      expect(File(at).existsSync(), isTrue, reason: at);
    }

    // --- Installs of every role 2.9 has.
    final inference = await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    ).fromNetwork(New.inference).install(activate: false);
    final embeddingNoTokenizer = await FlutterEdgeAi.installEmbedder()
        .modelFromNetwork(New.embeddingNoTokenizer)
        .install();
    final schema3 = (await prefsNow())['active_embedding_identity_record']!;
    expect(
      (jsonDecode(jsonDecode(schema3) as String)
          as Map<String, Object?>)['schemaVersion'],
      3,
      reason: 'an embedder without a tokenizer file: identity schema 3',
    );
    final embedding = await FlutterEdgeAi.installEmbedder()
        .modelFromNetwork(New.embeddingModel)
        .tokenizerFromNetwork(New.embeddingTokenizer)
        .install(activate: false);
    await FlutterEdgeAi.activateEmbedder(embedding.installationId);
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
    final customBuilder = FlutterEdgeAi.installCustomModel(
      name: New.customName,
    );
    final custom = await customBuilder.fromNetwork(New.custom).install();

    for (final (url, target) in downloads.downloads) {
      expect(
        p.isWithin(v2Root(), target),
        isTrue,
        reason: '$url: a 2.9 install goes under the v2 root',
      );
    }

    // --- The app's own files for the roles 2.8 does not have.
    for (final own in [OwnFiles.decision, OwnFiles.custom]) {
      File(p.join(documentsDir(), own))
        ..createSync(recursive: true)
        ..writeAsBytesSync(modelBytes);
    }
    await FlutterEdgeAi.installDecisionModel()
        .fromFile(p.join(documentsDir(), OwnFiles.decision))
        .install(activate: false);
    final ownCustom = FlutterEdgeAi.installCustomModel(
      name: OwnFiles.customName,
    );
    await ownCustom.fromFile(p.join(documentsDir(), OwnFiles.custom)).install();
    final ownRecords = {
      for (final MapEntry(:key, :value) in (await prefsNow()).entries)
        if (key.startsWith('model_') &&
            key != 'model_index' &&
            !prefsAfterTakeover.containsKey(key))
          key: value,
    };
    expect(
      ownRecords.length,
      2,
      reason: 'each fromFile install is one install record: $ownRecords',
    );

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
      'embeddingNoTokenizer': embeddingNoTokenizer.installationId,
      'stt': stt.installationId,
      'sttTakeover': sttTakeover.installationId,
      'tts': tts.installationId,
      'decision': decision.installationId,
      'imageGen': imageGen.installationId,
      'custom': custom.installationId,
    };
    String roleOf(String label) => switch (label) {
      'embeddingNoTokenizer' => 'embedding',
      'sttTakeover' => 'stt',
      _ => label,
    };
    final listed = await FlutterEdgeAi.listInstallations();
    final byId = {for (final i in listed) i.installationId: i};
    for (final MapEntry(key: label, value: id) in ids.entries) {
      final info = byId[id];
      expect(info, isNotNull, reason: '$label listed');
      expect(info!.state, InstallationState.installed, reason: label);
      expect(info.role.name, roleOf(label), reason: label);
    }
    expect(
      {
        for (final MapEntry(key: label, value: id) in ids.entries)
          label: byId[id]!.isActive,
      },
      {
        'inference': false,
        'embedding': true,
        'embeddingNoTokenizer': false,
        'stt': true,
        'sttTakeover': false,
        'tts': true,
        'decision': true,
        'imageGen': true,
        'custom': false,
      },
    );
    // Inference is the role 2.9 leaves alone: 2.8's model stays active.
    expect(fileNames(manager.activeInferenceModel), active1['inference']);
    expect(fileNames(manager.activeEmbeddingModel), New.embeddingFiles);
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
    final ownNames = {
      for (final key in ownRecords.keys) key.substring('model_'.length),
    };
    expect(legacyNames, {
      Pre.inferenceFile,
      ...Pre.embeddingFiles,
      ...ownNames,
    });
    final prefs = await prefsNow();
    for (final name in legacyNames.difference(ownNames)) {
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
        for (final MapEntry(key: label, value: id) in ids.entries)
          label: byId[id]!.files,
      },
      'active': {
        for (final MapEntry(key: label, value: id) in ids.entries)
          label: byId[id]!.isActive,
      },
      'ownRecords': ownRecords,
      'ownFiles': [
        for (final own in [OwnFiles.decision, OwnFiles.custom])
          p.join(documentsDir(), own),
      ],
      'schema3EmbeddingIdentity': schema3,
      'legacyNames': legacyNames.toList()..sort(),
      'v2Tree': tree(v2Root()),
      'v2Keys': v2Keys(prefs),
      'prefs': prefs,
    });
    await savePrefs();
  });
}
