// Step 3, flutter_edge_ai 2.8.0 again: the app is downgraded over the state
// 2.9.0 left in step 2. Checks design 10.2's table and what 2.8 does with
// the identities and records 2.9 wrote, uninstalls its active inference
// model (the one role 2.9 left untouched), then installs again two models
// 2.9 holds (one of them the 2.8 model 2.9 took over). Run by
// ../run_downgrade_harness.sh.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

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
    final prefsAtStart = await prefsNow();
    final v2KeysBefore = v2Keys(prefsAtStart);
    expect(v2KeysBefore, seen2['v2Keys'], reason: 'as step 2 left them');

    // --- Every active identity 2.9 wrote, read by 2.8's own decoders, names
    // the 2.9 installation's file; the inference identity is still 2.8's.
    final sharedPrefs = await SharedPreferences.getInstance();
    bool inV2(String name) => v2TreeBefore.keys.any(
      (path) => path.startsWith('i/') && p.basename(path) == name,
    );
    final inference = ActiveIdentityStore.read(
      sharedPrefs,
      ActiveIdentityKind.inference,
    );
    expect(inference?['active_inference_filename'], Pre.inferenceFile);
    expect(inference?['active_installation_id'], isNull);
    final stt = ActiveIdentityStore.read(sharedPrefs, ActiveIdentityKind.stt);
    expect(stt?['active_stt_filename'], New.sttFiles.first);
    expect(stt?['active_stt_tokenizer_filename'], New.sttFiles.last);
    final tts = ActiveIdentityStore.read(sharedPrefs, ActiveIdentityKind.tts);
    expect(tts?['active_tts_name'], 'qwen3');
    expect(tts?['active_tts_model_type'], 'qwen3');
    final embedding = ActiveEmbeddingIdentityRecord.decode(
      sharedPrefs.getString('active_embedding_identity_record'),
    );
    expect(embedding.rejection, isNull, reason: '2.8 reads schema 1');
    expect(embedding.record?.modelFilename, New.embeddingFiles.first);
    expect(embedding.record?.tokenizerFilename, New.embeddingFiles.last);
    for (final name in [
      New.inferenceFile,
      ...New.sttFiles,
      ...New.embeddingFiles,
      'qwen3__talker_int4.tflite',
    ]) {
      expect(inV2(name), isTrue, reason: '$name is a v2 file');
    }
    // A schema-3 identity (an embedder without a tokenizer file, which step
    // 2 made active before the one above) is refused by 2.8 by its version.
    final schema3 = jsonDecode(seen2['schema3EmbeddingIdentity']! as String);
    final refused = ActiveEmbeddingIdentityRecord.decode(schema3 as String);
    expect(refused.record, isNull);
    expect(refused.rejection, contains('schema version 3'));

    // --- The start.
    final printed = <String>[];
    await capturePrints(printed, () => FlutterEdgeAi.initialize());
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final ownRecordKeys = (seen2['ownRecords']! as Map<String, Object?>).keys;
    final ownAfterStart = {
      for (final key in ownRecordKeys)
        if (sharedPrefs.containsKey(key)) key,
    };
    final listed = await FlutterEdgeAi.listInstalledModels();
    final ownAfterList = {
      for (final key in ownRecordKeys)
        if (sharedPrefs.containsKey(key)) key,
    };

    // The role 2.9 left untouched: 2.8 restores its own active model.
    expect(fileNames(manager.activeInferenceModel), [Pre.inferenceFile]);

    // No embedder is active, and not because its identity could not be read.
    expect(manager.activeEmbeddingModel, isNull);
    expect(rejectedActiveEmbeddingIdentity, isNull);
    expect(printed.where((l) => l.contains('could not be read')), isEmpty);

    // Row 1: pre-2.9 installs 2.9 did not uninstall are listed and load
    // as before.
    final kept = [Pre.inferenceFile, ...Pre.embeddingFiles];
    expect(listed, containsAll(kept), reason: '10.2 row 1: listed');
    final preInference = InferenceModelSpec(
      name: 'pre_m',
      modelSource: ModelSource.network(Pre.inference),
      modelType: ModelType.gemmaIt,
    );
    final preEmbedding = EmbeddingModelSpec(
      name: 'pre_e',
      modelSource: ModelSource.network(Pre.embeddingModel),
      tokenizerSource: ModelSource.network(Pre.embeddingTokenizer),
    );
    for (final spec in <ModelSpec>[preInference, preEmbedding]) {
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

    // Row 3: 2.9 installs, every role, are not installed for 2.8; the 2.8
    // speech-to-text model 2.9 took over is one of them.
    final installed2 = (seen2['installed']! as Map<String, Object?>).map(
      (label, files) => MapEntry(label, (files! as List).cast<String>()),
    );
    expect(installed2['sttTakeover'], Pre.sttFiles);
    for (final MapEntry(key: label, value: files) in installed2.entries) {
      for (final name in files) {
        expect(listed, isNot(contains(name)), reason: '10.2 row 3: $label');
        expect(
          await FlutterEdgeAi.isModelInstalled(name),
          isFalse,
          reason: '10.2 row 3: $label $name',
        );
      }
    }
    final preStt = SttModelSpec(
      name: 'pre_s',
      modelSource: ModelSource.network(Pre.sttModel),
      tokenizerSource: ModelSource.network(Pre.sttTokenizer),
      sttModelType: SttModelType.moonshine,
    );
    expect(await manager.isModelInstalled(preStt), isFalse);
    // Row 7: a model activated only under 2.9 is not active under 2.8.
    expect(manager.activeSttModel, isNull, reason: '10.2 row 7');

    // The install records of the roles 2.8 does not have (the app's own
    // decision and custom files, step 2): 2.8 cannot parse their type and
    // deletes each record (and its index entry) the first time it loads it;
    // `listInstalledModels` loads every record in the index. The app's
    // files stay.
    expect(
      ownAfterStart,
      ownRecordKeys.toSet(),
      reason: 'the start loads no record of these names',
    );
    expect(ownAfterList, isEmpty, reason: 'listInstalledModels deleted them');
    final index = (jsonDecode(sharedPrefs.getString('model_index')!) as List)
        .cast<String>();
    for (final key in ownRecordKeys) {
      expect(index, isNot(contains(key.substring('model_'.length))));
    }
    for (final own in (seen2['ownFiles']! as List).cast<String>()) {
      expect(File(own).existsSync(), isTrue, reason: own);
    }

    // 2.8 uninstalls its active inference model: its file, its record and
    // its identity go, and no inference model is active.
    await FlutterEdgeAi.uninstallModel(Pre.inferenceFile);
    expect(manager.activeInferenceModel, isNull);
    expect(File(p.join(legacyRoot(), Pre.inferenceFile)).existsSync(), isFalse);
    final afterUninstall = await prefsNow();
    expect(afterUninstall.keys, isNot(contains('model_${Pre.inferenceFile}')));
    expect(
      afterUninstall.keys.where((k) => k.startsWith('active_inference')),
      isEmpty,
    );

    // Row 3, second half: the app installs 2.9's models again; 2.8
    // downloads them into its legacy root. The inference model is not made
    // active (as in step 2).
    final inferenceBuilder = FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
    );
    await inferenceBuilder.fromNetwork(New.inference).install(activate: false);
    await FlutterEdgeAi.installStt()
        .modelFromNetwork(Pre.sttModel)
        .tokenizerFromNetwork(Pre.sttTokenizer)
        .ofType(SttModelType.moonshine)
        .install();
    expect(downloads.downloads.map((d) => d.$1), [
      New.inference,
      Pre.sttModel,
      Pre.sttTokenizer,
    ]);
    final reinstalled = [for (final (_, target) in downloads.downloads) target];
    expect(reinstalled, [
      p.join(legacyRoot(), New.inferenceFile),
      for (final name in Pre.sttFiles) p.join(legacyRoot(), name),
    ]);
    for (final path in reinstalled) {
      expect(File(path).existsSync(), isTrue, reason: path);
    }
    expect(manager.activeInferenceModel, isNull);
    expect(fileNames(manager.activeSttModel), Pre.sttFiles);
    final prefs = await prefsNow();

    // Rows 5 and 6: 2.8 neither read nor changed nor deleted anything of
    // 2.9's; the identities of the roles 2.8 does not have are untouched.
    expect(tree(v2Root()), v2TreeBefore, reason: '10.2 row 5');
    expect(v2Keys(prefs), v2KeysBefore, reason: '10.2 row 6');
    for (final key in [
      'active_decision_identity',
      'active_image_gen_identity_record',
    ]) {
      expect(prefs[key], prefsAtStart[key], reason: key);
      expect(prefs[key], isNotNull, reason: key);
    }

    writeSeen('3', {
      'legacyTree': tree(legacyRoot()),
      'prefs': prefs,
      'reinstalled': reinstalled,
      'printedAtStart': printed,
    });
    await savePrefs();
  });
}
