// Install storage v2, PR 2: what a spec installs as (InstallationDraft) and
// the spec its manifest gives back.
//
// Run: flutter test test/core/storage/installation_draft_test.dart

import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';

/// The draft's manifest, with every file one byte, read back as a spec.
ModelSpec roundTrip(ModelSpec spec) {
  final draft = InstallationDraft.of(spec);
  final manifest = draft.manifest(
    sizes: {for (final f in draft.files) f.path: 1},
    installedAt: DateTime.utc(2026, 12, 6),
  );
  return specOfManifest(manifest);
}

List<(String, ModelSource)> filesOf(ModelSpec spec) => [
  for (final f in spec.files) (f.filename, f.source),
];

void main() {
  const host = 'https://example.com/m';

  group('InstallationDraft.of', () {
    test('an inference model: its id is idv1 of role, family, file type and '
        'files', () {
      final spec = InferenceModelSpec(
        name: 'gemma',
        modelSource: ModelSource.network('$host/gemma.task'),
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      );
      final draft = InstallationDraft.of(spec);

      expect(draft.role, 'inference');
      expect(draft.displayName, 'gemma');
      expect(
        draft.installationId,
        installationIdV1(
          role: 'inference',
          family: 'gemmaIt',
          fileType: 'task',
          files: [
            IdentityFile(
              'gemma.task',
              canonicalSource(ModelSource.network('$host/gemma.task')),
            ),
          ],
        ),
      );
      expect(draft.files.single.path, 'gemma.task');
      expect(draft.files.single.role, 'model');
      expect(draft.files.single.required, isTrue);
      expect(draft.identity, {
        'family': 'gemmaIt',
        'fileType': 'task',
        'model': 'gemma.task',
      });
    });

    test('a source that is not native network or asset is refused by '
        'name', () {
      for (final source in [
        ModelSource.file('/data/gemma.task'),
        ModelSource.bundled('gemma.task'),
      ]) {
        expect(
          () => InstallationDraft.of(
            InferenceModelSpec(
              name: 'gemma',
              modelSource: source,
              modelType: ModelType.gemmaIt,
            ),
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => '$e',
              'message',
              contains('gemma.task'),
            ),
          ),
        );
      }
    });

    test('a built-in OS model, which installs no file, is refused', () {
      expect(
        () => InstallationDraft.of(
          InferenceModelSpec(
            name: 'gemini-nano',
            // A network carrier: refused for being built-in, not for its
            // source.
            modelSource: ModelSource.network('$host/gemini-nano'),
            modelType: ModelType.general,
            fileType: ModelFileType.builtIn,
          ),
        ),
        throwsArgumentError,
      );
    });

    test('two sources of one file are two installations', () {
      InstallationDraft draftFrom(String url) => InstallationDraft.of(
        InferenceModelSpec(
          name: 'gemma',
          modelSource: ModelSource.network(url),
          modelType: ModelType.gemmaIt,
        ),
      );
      expect(
        draftFrom('$host/gemma.task').installationId,
        isNot(draftFrom('https://other.example/gemma.task').installationId),
      );
    });
  });

  group('specOfManifest gives back the spec, with the same id', () {
    final specs = <String, ModelSpec>{
      'inference': InferenceModelSpec(
        name: 'gemma',
        modelSource: ModelSource.network('$host/gemma.task'),
        modelType: ModelType.gemmaIt,
      ),
      'inference with LoRA': InferenceModelSpec(
        name: 'gemma',
        modelSource: ModelSource.network('$host/gemma.task'),
        loraSource: ModelSource.network('$host/adapter.bin'),
        modelType: ModelType.gemmaIt,
      ),
      'inference under an explicit name': InferenceModelSpec(
        name: 'mine',
        modelSource: ModelSource.network('$host/gemma.task'),
        modelType: ModelType.gemmaIt,
        filename: 'mine.task',
      ),
      'inference from an asset': InferenceModelSpec(
        name: 'gemma',
        modelSource: ModelSource.asset('assets/models/gemma.task'),
        modelType: ModelType.gemmaIt,
      ),
      'a directory model': InferenceModelSpec(
        name: 'org__repo',
        modelSource: ModelSource.network('$host/genai_config.json'),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
        directoryFiles: [
          for (final bare in ['genai_config.json', 'model.onnx', 'tok.json'])
            DirectoryBundleFile.member(
              modelId: 'org__repo',
              bareName: bare,
              primaryName: 'genai_config.json',
              source: ModelSource.network('$host/$bare'),
            ),
        ],
      ),
      'an embedder': EmbeddingModelSpec(
        name: 'emb',
        modelSource: ModelSource.network('$host/emb.tflite'),
        tokenizerSource: ModelSource.network('$host/tokenizer.model'),
      ),
      'an embedder under explicit names': EmbeddingModelSpec(
        name: 'emb',
        modelSource: ModelSource.network('$host/emb.tflite'),
        tokenizerSource: ModelSource.network('$host/tokenizer.model'),
        modelFilename: 'mine.tflite',
        tokenizerFilename: 'mine_tok.model',
      ),
      'a self-contained embedder': EmbeddingModelSpec(
        name: 'eg2',
        modelSource: ModelSource.network('$host/eg2.litertlm'),
      ),
      'an embedder its backend says needs no tokenizer file':
          embeddingSpecWithoutTokenizerFile(
            name: 'minilm',
            modelSource: ModelSource.network('$host/minilm.onnx'),
          ),
      'a speech recognizer': SttModelSpec(
        name: 'moonshine',
        modelSource: ModelSource.network('$host/moonshine.tflite'),
        tokenizerSource: ModelSource.network('$host/tokenizer.json'),
        sttModelType: SttModelType.moonshine,
      ),
      'a synthesizer bundle': TtsModelSpec.fromManifest(
        name: 'matcha',
        ttsModelType: TtsModelType.matcha,
        sourceFor: (f) => ModelSource.network('$host/matcha/$f'),
      ),
    };

    for (final MapEntry(key: label, value: spec) in specs.entries) {
      test(label, () {
        final back = roundTrip(spec);

        expect(back.runtimeType, spec.runtimeType);
        expect(back.type, spec.type);
        expect(back.name, spec.name);
        expect(filesOf(back), filesOf(spec));
        expect(
          InstallationDraft.of(back).installationId,
          InstallationDraft.of(spec).installationId,
        );
        expect(
          [for (final f in back.files) f.prefsKey],
          [for (final f in spec.files) f.prefsKey],
          reason: 'the restore and the engines read files by key',
        );
      });
    }

    test('an inference model keeps its family and file type', () {
      final back =
          roundTrip(
                InferenceModelSpec(
                  name: 'qwen',
                  modelSource: ModelSource.network('$host/qwen.litertlm'),
                  modelType: ModelType.qwen,
                  fileType: ModelFileType.litertlm,
                ),
              )
              as InferenceModelSpec;
      expect(back.modelType, ModelType.qwen);
      expect(back.fileType, ModelFileType.litertlm);
    });

    test('a synthesizer is rebuilt from the manifest\'s files, not from its '
        'type\'s list', () {
      final spec = TtsModelSpec(
        name: 'matcha',
        ttsModelType: TtsModelType.matcha,
        sources: [ModelSource.network('$host/matcha/only.tflite')],
      );
      final back = roundTrip(spec) as TtsModelSpec;
      expect(back.ttsModelType, TtsModelType.matcha);
      expect(back.sources, spec.sources);
    });
  });

  test('the manifest names every file under the installation, as written', () {
    final draft = InstallationDraft.of(
      EmbeddingModelSpec(
        name: 'emb',
        modelSource: ModelSource.network('$host/emb.tflite'),
        tokenizerSource: ModelSource.network('$host/tokenizer.model'),
      ),
    );
    final manifest = draft.manifest(
      sizes: {draft.files[0].path: 10, draft.files[1].path: 20},
      installedAt: DateTime.utc(2026, 12, 6),
    );
    final hex = draft.installationId.split(':').last;

    expect(manifest.installationId, draft.installationId);
    expect(manifest.role, 'embedding');
    expect(manifest.state, InstallationState.installed);
    expect(
      [for (final f in manifest.files) f.artifact],
      ['v2:$hex/${draft.files[0].path}', 'v2:$hex/${draft.files[1].path}'],
    );
    expect([for (final f in manifest.files) f.sizeBytes], [10, 20]);
    expect([for (final f in manifest.files) f.role], ['model', 'tokenizer']);
    expect(
      classifyManifest(manifest.installationId, manifest.encode()),
      isA<OwnManifest>(),
    );
  });

  test('the identity is role-typed and source-free', () {
    Map<String, Object?> identityOf(ModelSpec spec) =>
        InstallationDraft.of(spec).identity;
    expect(
      identityOf(
        InferenceModelSpec(
          name: 'gemma',
          modelSource: ModelSource.network('$host/gemma.task'),
          loraSource: ModelSource.network('$host/adapter.bin'),
          modelType: ModelType.gemmaIt,
        ),
      ),
      {
        'family': 'gemmaIt',
        'fileType': 'task',
        'model': 'gemma.task',
        'lora': 'gemma__adapter.bin',
      },
    );
    expect(
      identityOf(
        EmbeddingModelSpec(
          name: 'emb',
          modelSource: ModelSource.network('$host/emb.tflite'),
          tokenizerSource: ModelSource.network('$host/t.model'),
          tokenizerFilename: 'mine.model',
        ),
      ),
      {
        'model': 'emb.tflite',
        'tokenizer': 'mine.model',
        'explicitModel': false,
        'explicitTokenizer': true,
      },
    );
    expect(
      identityOf(
        SttModelSpec(
          name: 'moonshine',
          modelSource: ModelSource.network('$host/moonshine.tflite'),
          tokenizerSource: ModelSource.network('$host/tokenizer.json'),
          sttModelType: SttModelType.moonshine,
        ),
      ),
      {
        'family': 'moonshine',
        'model': 'moonshine.tflite',
        'tokenizer': 'moonshine__tokenizer.json',
      },
    );
    expect(
      identityOf(
        TtsModelSpec.fromManifest(
          name: 'matcha',
          ttsModelType: TtsModelType.matcha,
          sourceFor: (f) => ModelSource.network('$host/matcha/$f'),
        ),
      ),
      {'family': 'matcha', 'name': 'matcha'},
    );
  });
}
