// Install storage v2, PR 2: what a spec installs as (InstallationDraft).
//
// Run: flutter test test/core/storage/installation_draft_test.dart

import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show DirectoryBundleFile, embeddingSpecWithoutTokenizerFile;
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';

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
            isA<UnsupportedError>().having(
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
        throwsUnsupportedError,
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

  group('InstallationDraft.fileless (PR 5)', () {
    final builtIn = InferenceModelSpec(
      name: 'gemini-nano',
      modelSource: ModelSource.bundled('gemini-nano'),
      modelType: ModelType.general,
      fileType: ModelFileType.builtIn,
    );

    test('a built-in OS model: no file, its file name the carrier, and a '
        'manifest the codec reads back', () {
      final draft = InstallationDraft.fileless(builtIn);
      final manifest = draft.manifest(
        sizes: const {},
        installedAt: DateTime.utc(2026, 12, 10),
      );

      expect(draft.files, isEmpty);
      expect(filelessCarrierOf(manifest), 'gemini-nano');
      final read = classifyManifest(manifest.installationId, manifest.encode());
      expect(read, isA<OwnManifest>());
      expect(filelessCarrierOf((read as OwnManifest).manifest), 'gemini-nano');
    });

    test('any other spec is refused, and InstallationDraft.of still refuses '
        'a built-in one (it stays off the file install route)', () {
      expect(
        () => InstallationDraft.fileless(
          InferenceModelSpec(
            name: 'gemma',
            modelSource: ModelSource.network('$host/gemma.task'),
            modelType: ModelType.gemmaIt,
            fileType: ModelFileType.task,
          ),
        ),
        throwsArgumentError,
      );
      expect(() => InstallationDraft.of(builtIn), throwsUnsupportedError);
    });

    test('only a built-in model\'s fileless identity has a carrier (F7)', () {
      expect(
        filelessCarrierIn({
          'fileless': {'kind': 'builtIn', 'carrier': 'nano'},
        }),
        'nano',
      );
      expect(
        filelessCarrierIn({
          'fileless': {'kind': 'onnxWeb', 'carrier': 'nano'},
        }),
        isNull,
      );
      expect(filelessCarrierIn(null), isNull);
    });

    test('a file installation has no carrier', () {
      final manifest = InstallationDraft.of(
        InferenceModelSpec(
          name: 'gemma',
          modelSource: ModelSource.network('$host/gemma.task'),
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.task,
        ),
      ).manifest(sizes: {'gemma.task': 1}, installedAt: DateTime.utc(2026));
      expect(filelessCarrierOf(manifest), isNull);
    });
  });

  group('specOfManifest (PR 6: activation by id)', () {
    InstallationManifest manifestOf(InstallationDraft draft) => draft.manifest(
      sizes: {for (final f in draft.files) f.path: 1},
      installedAt: DateTime.utc(2026),
    );

    final specs = <String, ModelSpec>{
      'inference': InferenceModelSpec(
        name: 'gemma',
        modelSource: ModelSource.network('$host/gemma.task'),
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ),
      'inference, named by the app, with LoRA': InferenceModelSpec(
        name: 'g',
        modelSource: ModelSource.network('$host/gemma.bin'),
        loraSource: ModelSource.network('$host/lora.bin'),
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.binary,
        filename: 'g.bin',
      ),
      'inference, a directory': InferenceModelSpec(
        name: 'phi',
        modelSource: ModelSource.network('$host/phi/genai_config.json'),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
        directoryFiles: [
          for (final leaf in ['genai_config.json', 'model.onnx'])
            DirectoryBundleFile.member(
              modelId: 'phi',
              bareName: leaf,
              primaryName: 'genai_config.json',
              source: ModelSource.network('$host/phi/$leaf'),
            ),
        ],
      ),
      'embedding, named by the app': EmbeddingModelSpec(
        name: 'e',
        modelSource: ModelSource.network('$host/e.tflite'),
        tokenizerSource: ModelSource.network('$host/tok.model'),
        modelFilename: 'mine.tflite',
      ),
      'embedding, a container': EmbeddingModelSpec(
        name: 'eg2',
        modelSource: ModelSource.network('$host/eg2.litertlm'),
      ),
      // #975 panel F16: the other branches of the rebuild.
      'embedding, no tokenizer file': embeddingSpecWithoutTokenizerFile(
        name: 'minilm',
        modelSource: ModelSource.network('$host/minilm.tflite'),
      ),
      'embedding, its tokenizer named by the app': EmbeddingModelSpec(
        name: 'e2',
        modelSource: ModelSource.network('$host/e2.tflite'),
        tokenizerSource: ModelSource.network('$host/t.model'),
        tokenizerFilename: 'mine.model',
      ),
      'decision': DecisionModelSpec(
        name: 'Laya S256',
        files: [
          DecisionModelFile(
            source: ModelSource.network('$host/laya_s256.task'),
          ),
        ],
      ),
      'imageGen, two files, one role left to the provider': ImageGenModelSpec(
        name: 'SD-Turbo',
        files: [
          ImageGenModelFile(
            source: ModelSource.network('$host/sd_turbo.gguf'),
            role: const ModelFileRole('checkpoint'),
          ),
          ImageGenModelFile(source: ModelSource.network('$host/taesd.gguf')),
        ],
      ),
      'inference, an asset': InferenceModelSpec(
        name: 'asset',
        modelSource: ModelSource.asset('assets/models/asset.task'),
        modelType: ModelType.gemmaIt,
        fileType: ModelFileType.task,
      ),
      'stt': SttModelSpec(
        name: 'moonshine',
        modelSource: ModelSource.network('$host/moonshine.tflite'),
        tokenizerSource: ModelSource.network('$host/tokenizer.json'),
        sttModelType: SttModelType.moonshine,
      ),
      'tts': TtsModelSpec.fromManifest(
        name: 'matcha',
        ttsModelType: TtsModelType.matcha,
        sourceFor: (f) => ModelSource.network('$host/matcha/$f'),
      ),
    };
    for (final MapEntry(key: name, value: spec) in specs.entries) {
      test('rebuilds $name as the same installation', () {
        final draft = InstallationDraft.of(spec);
        final rebuilt = specOfManifest(manifestOf(draft));
        expect(rebuilt.runtimeType, spec.runtimeType);
        expect(
          InstallationDraft.of(rebuilt).installationId,
          draft.installationId,
        );
        expect(
          [for (final f in rebuilt.files) f.filename],
          [for (final f in spec.files) f.filename],
        );
      });
    }

    test('rebuilds an imageGen installation with its files\' roles and '
        'hashes', () {
      final spec = ImageGenModelSpec(
        name: 'SD-Turbo',
        files: [
          ImageGenModelFile(
            source: ModelSource.network('$host/sd_turbo.gguf'),
            role: const ModelFileRole('checkpoint'),
          ),
          ImageGenModelFile(source: ModelSource.network('$host/taesd.gguf')),
        ],
      );
      final draft = InstallationDraft.of(spec);
      expect([for (final f in draft.files) f.role], ['checkpoint', 'auto']);
      final rebuilt =
          specOfManifest(
                draft.manifest(
                  sizes: {for (final f in draft.files) f.path: 1},
                  sha256: {'taesd.gguf': 'cd' * 32},
                  installedAt: DateTime.utc(2026),
                ),
              )
              as ImageGenModelSpec;
      expect(rebuilt.name, 'SD-Turbo');
      expect(
        [for (final f in rebuilt.files) f.role],
        [const ModelFileRole('checkpoint'), null],
      );
      expect([for (final f in rebuilt.files) f.sha256], [null, 'cd' * 32]);
    });

    test('the same imageGen files in other roles are another installation; '
        'the other roles\' ids keep their digest', () {
      ImageGenModelSpec sd(ModelFileRole? role) => ImageGenModelSpec(
        name: 'sd',
        files: [
          ImageGenModelFile(
            source: ModelSource.network('$host/sd.gguf'),
            role: role,
          ),
        ],
      );
      final ids = {
        for (final role in [null, const ModelFileRole('checkpoint')])
          InstallationDraft.of(sd(role)).installationId,
      };
      expect(ids, hasLength(2));
      expect(
        installationIdV1(
          role: 'inference',
          files: [IdentityFile('a.task', 'network:https://h/a.task')],
        ),
        installationIdV1(
          role: 'inference',
          files: [
            IdentityFile('a.task', 'network:https://h/a.task', role: null),
          ],
        ),
      );
    });

    test('rebuilds a built-in OS model\'s installation', () {
      final spec = InferenceModelSpec(
        name: 'gemini-nano',
        modelSource: ModelSource.bundled('gemini-nano'),
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      );
      final draft = InstallationDraft.fileless(spec);
      final rebuilt = specOfManifest(manifestOf(draft)) as InferenceModelSpec;
      expect(rebuilt.fileType, ModelFileType.builtIn);
      expect(filelessCarrier(rebuilt), 'gemini-nano');
    });

    test('a manifest it would rebuild as another installation is refused', () {
      final m = manifestOf(InstallationDraft.of(specs['inference']!));
      final other = InstallationManifest(
        installationId: m.installationId,
        role: m.role,
        displayName: m.displayName,
        state: m.state,
        rev: m.rev,
        identity: {...?m.identity, 'family': 'deepSeek'},
        installedAt: m.installedAt,
        files: m.files,
        catalog: null,
      );
      expect(() => specOfManifest(other), throwsStateError);
    });
  });
}
