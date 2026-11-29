// EmbeddingPassHost: a descriptor that asks for the calling isolate is built,
// loaded and run on the isolate that asked for the embedder; the default stays
// on core's worker isolate.

import 'package:flutter_edge_ai/src/embedding/common_embedding_model.dart';
import 'package:flutter_edge_ai/src/embedding/embedding_exceptions.dart';
import 'package:flutter_edge_ai/src/embedding/embedding_input.dart';
import 'package:flutter_edge_ai/src/embedding/embedding_pass.dart';
import 'package:flutter_edge_ai/src/embedding/task_type.dart';
import 'package:flutter_test/flutter_test.dart';

/// Written by the pass in whichever isolate runs it. The test's isolate sees
/// its own copy only, so an entry here means the pass ran on this isolate.
final _ranHere = <String>[];

EmbeddingPass _buildPass(String config) => _RecordingPass(config);

EmbeddingPass _buildFailingPass(String config) => _FailingPass();

/// A pass whose runtime is gone: every call fails, close still returns.
final class _FailingPass extends EmbeddingPass {
  @override
  Future<EmbeddingPassInfo> load() async =>
      const EmbeddingPassInfo(dimension: 2);

  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) {
    _ranHere.add('failing:embed');
    return Future.error(StateError('runtime gone'));
  }

  @override
  Future<void> close() async {}
}

final class _RecordingPass extends EmbeddingPass {
  _RecordingPass(this.tag);

  final String tag;

  @override
  Future<EmbeddingPassInfo> load() async {
    _ranHere.add('$tag:load');
    return const EmbeddingPassInfo(dimension: 2);
  }

  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) async {
    _ranHere.add('$tag:embed');
    return const [1.0, 0.0];
  }

  @override
  Future<void> close() async {}
}

void main() {
  setUp(_ranHere.clear);

  test('the default host runs the pass on core\'s worker isolate', () async {
    expect(
      const EmbeddingPassDescriptor<String>(
        engineTag: 'fake',
        factory: _buildPass,
        config: 'worker',
        activeBackend: null,
      ).host,
      EmbeddingPassHost.worker,
    );
    final model = await CommonEmbeddingModel.start(
      const EmbeddingPassDescriptor<String>(
        engineTag: 'fake',
        factory: _buildPass,
        config: 'worker',
        activeBackend: null,
      ),
      declaredMedia: const {},
      label: 'fake',
    );
    addTearDown(model.close);
    await model.embed(
      EmbeddingInput.text('a'),
      taskType: TaskType.retrievalQuery,
    );
    expect(_ranHere, isEmpty);
  });

  test('callingIsolate runs the pass on the isolate that asked', () async {
    final model = await CommonEmbeddingModel.start(
      const EmbeddingPassDescriptor<String>(
        engineTag: 'fake',
        factory: _buildPass,
        config: 'inline',
        activeBackend: null,
        host: EmbeddingPassHost.callingIsolate,
      ),
      declaredMedia: const {},
      label: 'fake',
    );
    addTearDown(model.close);
    final vector = await model.embed(
      EmbeddingInput.text('a'),
      taskType: TaskType.retrievalQuery,
    );
    expect(vector, [1.0, 0.0]);
    expect(_ranHere, ['inline:load', 'inline:embed']);
  });

  test('on the calling isolate a failing pass is a typed failure, every '
      'time, and the embedder still closes', () async {
    final model = await CommonEmbeddingModel.start(
      const EmbeddingPassDescriptor<String>(
        engineTag: 'fake',
        factory: _buildFailingPass,
        config: 'inline',
        activeBackend: null,
        host: EmbeddingPassHost.callingIsolate,
      ),
      declaredMedia: const {},
      label: 'fake',
    );
    for (var i = 0; i < 2; i++) {
      await expectLater(
        model.embed(
          EmbeddingInput.text('a'),
          taskType: TaskType.retrievalQuery,
        ),
        throwsA(
          isA<EmbeddingEngineException>().having(
            (e) => e.message,
            'message',
            contains('runtime gone'),
          ),
        ),
      );
    }
    expect(_ranHere, ['failing:embed', 'failing:embed']);
    await model.close().timeout(const Duration(seconds: 5));
  });

  test('the hosts have stable names', () {
    expect(EmbeddingPassHost.worker.name, 'worker');
    expect(EmbeddingPassHost.callingIsolate.name, 'callingIsolate');
    expect(
      EmbeddingPassHost.callingIsolate.toString(),
      'EmbeddingPassHost.callingIsolate',
    );
  });
}
