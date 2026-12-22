import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/registry/multi_model_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String messageFor(ModelFileType fileType) => noInferenceEngineError(
    InferenceModelSpec(
      name: 'model',
      modelSource: FileSource('/models/model'),
      modelType: ModelType.gemmaIt,
      fileType: fileType,
    ),
  ).message;

  test('a .task or .bin model names the removal of the MediaPipe engine', () {
    for (final fileType in [ModelFileType.task, ModelFileType.binary]) {
      final message = messageFor(fileType);
      expect(
        message,
        startsWith(
          'No inference engine can handle this model '
          '(ModelFileType.${fileType.name}).',
        ),
      );
      expect(
        message,
        endsWith(
          ' MediaPipe `.task` inference was removed in '
          'flutter_edge_ai_mediapipe 2.0.0. Install a `.litertlm` build '
          '(installModelFromCatalog) or keep flutter_edge_ai_mediapipe '
          '^1.4.0.',
        ),
      );
    }
  });

  test('another file type gets no MediaPipe hint', () {
    for (final fileType in ModelFileType.values.where(
      (t) => t != ModelFileType.task && t != ModelFileType.binary,
    )) {
      expect(messageFor(fileType), isNot(contains('MediaPipe')));
    }
  });
}
