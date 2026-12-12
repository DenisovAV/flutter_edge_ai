// Step 1, flutter_edge_ai 2.8.0: an app that has not upgraded installs one
// model per role 2.8 has (inference, embedding, speech-to-text,
// text-to-speech) from the network; each install makes its model active.
// Records what it sees for the later steps. Run by
// ../run_downgrade_harness.sh.

import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../shared/harness.dart';
import '../../shared/models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('2.8.0 installs and activates one model per role', () async {
    expect(
      File(p.join(stateDir(), 'prefs.json')).existsSync(),
      isFalse,
      reason: 'step 1 starts from a fresh app',
    );
    final downloads = await startApp();
    await FlutterEdgeAi.initialize();
    final manager = FlutterEdgeAiPlugin.instance.modelManager;

    final inference = FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt);
    await inference.fromNetwork(Pre.inference).install();
    await FlutterEdgeAi.installEmbedder()
        .modelFromNetwork(Pre.embeddingModel)
        .tokenizerFromNetwork(Pre.embeddingTokenizer)
        .install();
    await FlutterEdgeAi.installStt()
        .modelFromNetwork(Pre.sttModel)
        .tokenizerFromNetwork(Pre.sttTokenizer)
        .ofType(SttModelType.moonshine)
        .install();
    await FlutterEdgeAi.installTts()
        .fromNetwork(Pre.ttsBase)
        .ofType(TtsModelType.matcha)
        .install();

    // Every download went into 2.8's own directory.
    expect(downloads.downloads, isNotEmpty);
    for (final (url, target) in downloads.downloads) {
      expect(p.isWithin(legacyRoot(), target), isTrue, reason: url);
    }

    final active = <String, ModelSpec?>{
      'inference': manager.activeInferenceModel,
      'embedding': manager.activeEmbeddingModel,
      'stt': manager.activeSttModel,
      'tts': manager.activeTtsModel,
    };
    final files = <String, Map<String, String>>{};
    for (final MapEntry(key: role, value: spec) in active.entries) {
      expect(spec, isNotNull, reason: '$role active');
      final paths = await manager.getModelFilePaths(spec!);
      expect(paths, isNotNull, reason: role);
      for (final path in paths!.values) {
        expect(File(path).existsSync(), isTrue, reason: path);
        expect(p.isWithin(legacyRoot(), path), isTrue, reason: path);
      }
      files[role] = paths;
    }
    expect(active['inference']!.files.single.filename, Pre.inferenceFile);
    expect(
      active['embedding']!.files.map((f) => f.filename),
      Pre.embeddingFiles,
    );
    expect(active['stt']!.files.map((f) => f.filename), Pre.sttFiles);

    final listed = await FlutterEdgeAi.listInstalledModels();
    expect(
      listed,
      containsAll([Pre.inferenceFile, ...Pre.embeddingFiles, ...Pre.sttFiles]),
    );
    final prefs = await prefsNow();
    expect(v2Keys(prefs), isEmpty, reason: '2.8 writes no fea_v2_ key');
    expect(tree(v2Root()), isEmpty, reason: '2.8 writes no v2 root');

    writeSeen('1', {
      'activeNames': {
        for (final MapEntry(:key, :value) in active.entries) key: value!.name,
      },
      'activeFileNames': {
        for (final MapEntry(:key, :value) in active.entries)
          key: fileNames(value),
      },
      'activeFiles': files,
      'listed': listed,
      'legacyTree': tree(legacyRoot()),
    });
    await savePrefs();
  });
}
