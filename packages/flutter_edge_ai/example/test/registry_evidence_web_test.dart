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
        downloadedThisRun: true,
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
        downloadedThisRun: true,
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
        downloadedThisRun: true,
      ),
      contains('withheld or refused'),
    );
  });

  test('bytes this run did not download are not, though the spec names the '
      'pinned URL: the page may hold a file an earlier install left under the '
      'same name', () {
    expect(
      webEvidenceProblem(
        variant,
        installedFrom(NetworkSource(pinned.url)),
        PreferredBackend.cpu,
        downloadedThisRun: false,
      ),
      contains('this run did not download'),
    );
  });

  test('a local server copy, no model, or no backend is not', () {
    expect(
      webEvidenceProblem(
        variant,
        installedFrom(NetworkSource('http://localhost:8000/eg2.litertlm')),
        PreferredBackend.cpu,
        downloadedThisRun: true,
      ),
      contains('not installed from the pinned catalog URLs'),
    );
    expect(
      webEvidenceProblem(
        variant,
        null,
        PreferredBackend.cpu,
        downloadedThisRun: true,
      ),
      'no active model',
    );
    expect(
      webEvidenceProblem(
        variant,
        installedFrom(NetworkSource(pinned.url)),
        null,
        downloadedThisRun: true,
      ),
      'the model reports no backend',
    );
  });
}
