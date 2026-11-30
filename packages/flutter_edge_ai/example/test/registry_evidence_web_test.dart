import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtEmbedders, LiteRtLmModels;
import 'package:flutter_test/flutter_test.dart';

import '../integration_test/registry_evidence_web.dart';

void main() {
  final variant = LiteRtEmbedders.embeddinggemma2Text270m.generic;
  final pinned = variant.files.single;

  EmbeddingModelSpec installedFrom(ModelSource source) => EmbeddingModelSpec(
    name: 'eg2',
    modelSource: source,
    modelFilename: pinned.installFilename,
  );

  test('a model installed from its pinned catalog URL is evidence', () {
    expect(
      webEvidenceProblem(
        variant,
        installedFrom(NetworkSource(pinned.url)),
        PreferredBackend.cpu,
      ),
      isNull,
    );
  });

  test('another URL of the same file name is not: main serves what the '
      'repository holds today', () {
    final main = pinned.url.replaceFirst(pinned.revision, 'main');
    expect(
      webEvidenceProblem(
        variant,
        installedFrom(NetworkSource(main)),
        PreferredBackend.cpu,
      ),
      contains('not installed from the pinned catalog URLs'),
    );
  });

  test('a withheld variant is not, even from its pinned URL', () {
    final withheld = LiteRtLmModels.gemma4E2bIt.web;
    expect(withheld.backendsHere, isEmpty);
    expect(
      webEvidenceProblem(
        withheld,
        InferenceModelSpec(
          name: 'g4',
          modelSource: NetworkSource(withheld.files.first.url),
          modelType: ModelType.gemma4,
          fileType: ModelFileType.litertlm,
        ),
        PreferredBackend.gpu,
      ),
      contains('withheld or refused'),
    );
  });

  test('a local server copy, no model, or no backend is not', () {
    expect(
      webEvidenceProblem(
        variant,
        installedFrom(NetworkSource('http://localhost:8000/eg2.litertlm')),
        PreferredBackend.cpu,
      ),
      contains('not installed from the pinned catalog URLs'),
    );
    expect(
      webEvidenceProblem(variant, null, PreferredBackend.cpu),
      'no active model',
    );
    expect(
      webEvidenceProblem(
        variant,
        installedFrom(NetworkSource(pinned.url)),
        null,
      ),
      'the model reports no backend',
    );
  });
}
