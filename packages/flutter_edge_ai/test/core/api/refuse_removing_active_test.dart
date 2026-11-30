// refuseRemovingActive, as uninstallModel calls it: with one record's name,
// or with every member of a directory model.
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show refuseRemovingActive;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final embedder = EmbeddingModelSpec(
    name: 'emb',
    modelSource: ModelSource.network('https://example.com/dir/model.onnx'),
    tokenizerSource: ModelSource.network('https://example.com/t.json'),
  );
  final reads = embedder.files.first.filename;

  test('a file another role reads is refused', () {
    expect(
      () => refuseRemovingActive([reads], [embedder]),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains(reads)),
      ),
    );
  });

  test('a directory member another role reads is refused: a decoded %2F '
      'names the file with a slash', () {
    final onMember = EmbeddingModelSpec(
      name: 'emb',
      modelSource: ModelSource.network('https://example.com/m/dir%2Fb.onnx'),
      tokenizerSource: ModelSource.network('https://example.com/t.json'),
    );
    expect(
      () => refuseRemovingActive(['dir/a.bin', 'dir/b.onnx'], [onMember]),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('dir/b.onnx'),
        ),
      ),
    );
  });

  test('files no other role reads pass', () {
    refuseRemovingActive(['other.onnx'], [embedder]);
  });

  test('the active inference model is not refused', () {
    final inference = InferenceModelSpec(
      name: 'gemma',
      modelSource: ModelSource.network('https://example.com/m.litertlm'),
      modelType: ModelType.general,
      fileType: ModelFileType.litertlm,
    );
    refuseRemovingActive(['m.litertlm'], [inference]);
  });
}
