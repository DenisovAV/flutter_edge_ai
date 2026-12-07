// Install storage v2, C9: an installation over another of its role from
// another source (design 7.5, Q3 = B, new first between v2 installs).
//
// Run: flutter test test/core/storage/v2_replacement_test.dart

import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show DirectoryBundleFile;
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/replacement.dart';

InstallationDraft _llm(String url, {String? lora}) => InstallationDraft.of(
  InferenceModelSpec(
    name: 'm',
    modelSource: ModelSource.network(url),
    loraSource: lora == null ? null : ModelSource.network(lora),
    modelType: ModelType.gemmaIt,
  ),
);

InstallationDraft _emb(String model, String tokenizer, {String? tokName}) =>
    InstallationDraft.of(
      EmbeddingModelSpec(
        name: 'e',
        modelSource: ModelSource.network(model),
        tokenizerSource: ModelSource.network(tokenizer),
        tokenizerFilename: tokName,
      ),
    );

InstallationDraft _tts(TtsModelType type, String base) => InstallationDraft.of(
  TtsModelSpec.fromManifest(
    name: type.name,
    ttsModelType: type,
    sourceFor: (f) => ModelSource.network('$base$f'),
  ),
);

InstallationManifest _installed(InstallationDraft d) => d.manifest(
  sizes: {for (final f in d.files) f.path: 1},
  installedAt: DateTime.utc(2026),
);

void main() {
  test('the installations of the role whose main file is the new one\'s, '
      'from another source, are replaced', () {
    final old = _llm('https://a.example/m.task');
    final other = _llm('https://a.example/other.task');
    final next = _llm('https://b.example/m.task');
    expect(
      replacedInstallations(next, [
        _installed(old),
        _installed(other),
        _installed(next),
      ]),
      [old.installationId],
    );
  });

  test('another role\'s installation of the same file name is not', () {
    final llm = _llm('https://a.example/m.task');
    final emb = _emb('https://e.example/m.task', 'https://e.example/t.json');
    expect(replacedInstallations(emb, [_installed(llm)]), isEmpty);
  });

  test('a voice replaces the installation of its own type only', () {
    final matcha = _tts(TtsModelType.matcha, 'https://a.example/matcha/');
    final qwen3 = _tts(TtsModelType.qwen3, 'https://a.example/qwen3/');
    final next = _tts(TtsModelType.matcha, 'https://b.example/matcha/');
    expect(
      replacedInstallations(next, [_installed(matcha), _installed(qwen3)]),
      [matcha.installationId],
    );
  });

  test('a directory model replaces the installation of its directory', () {
    InstallationDraft dir(String rev) => InstallationDraft.of(
      InferenceModelSpec(
        name: 'phi',
        modelSource: ModelSource.network('https://h.example/$rev/model.onnx'),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
        directoryFiles: [
          DirectoryBundleFile.member(
            modelId: 'phi',
            bareName: 'model.onnx',
            primaryName: 'model.onnx',
            source: ModelSource.network('https://h.example/$rev/model.onnx'),
          ),
        ],
      ),
    );
    expect(replacedInstallations(dir('rev2'), [_installed(dir('rev1'))]), [
      dir('rev1').installationId,
    ]);
  });

  test('only a companion colliding (a pinned tokenizer name of another '
      'model of the role) is the clash 7.5 refuses', () {
    final a = _emb(
      'https://a.example/a.tflite',
      'https://a.example/tok.json',
      tokName: 'shared_tok.json',
    );
    final b = _emb(
      'https://b.example/b.tflite',
      'https://b.example/tok.json',
      tokName: 'shared_tok.json',
    );
    expect(companionClash(b, [_installed(a)]), (
      path: 'shared_tok.json',
      displayName: 'e',
    ));
    // The same companion from the same source is a share, not a clash
    // (7.5): each installation keeps its own copy.
    final c = _emb(
      'https://c.example/c.tflite',
      'https://a.example/tok.json',
      tokName: 'shared_tok.json',
    );
    expect(companionClash(c, [_installed(a)]), isNull);
    // Its own replacement is not a clash.
    final a2 = _emb(
      'https://a2.example/a.tflite',
      'https://a.example/tok.json',
      tokName: 'shared_tok.json',
    );
    expect(companionClash(a2, [_installed(a)]), isNull);
    expect(companionClash(a, [_installed(a)]), isNull);
  });
}
