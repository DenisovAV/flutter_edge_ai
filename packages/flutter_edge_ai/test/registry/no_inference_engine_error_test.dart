import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/interface.dart' show InferenceModel;
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/inference_engine_provider.dart';
import 'package:flutter_edge_ai/src/registry/multi_model_engine.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeEngine implements InferenceEngineProvider {
  _FakeEngine(this.name);
  @override
  final String name;
  @override
  int get priority => 0;
  @override
  bool canHandle(InferenceModelSpec spec) => false;
  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError();
}

void main() {
  setUp(() => EngineRegistry.instance.reset());
  tearDown(() {
    EngineRegistry.instance.reset();
    debugDefaultTargetPlatformOverride = null;
  });

  String messageFor(ModelFileType fileType, {String path = '/models/m.task'}) =>
      noInferenceEngineError(
        InferenceModelSpec(
          name: 'model',
          modelSource: FileSource(path),
          modelType: ModelType.gemmaIt,
          fileType: fileType,
        ),
      ).message;

  const removed =
      ' MediaPipe `.task` inference was removed in '
      'flutter_edge_ai_mediapipe 2.0.0. Install a `.litertlm` build '
      '(installModelFromCatalog)';

  test('a .task or .bin file names the removal of the MediaPipe engine', () {
    for (final (fileType, path) in [
      (ModelFileType.task, '/models/m.task'),
      (ModelFileType.binary, '/models/m.bin'),
    ]) {
      final message = messageFor(fileType, path: path);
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
          '$removed or keep flutter_edge_ai_mediapipe ^1.4.0 (core 2.9.x).',
        ),
      );
    }
  });

  test('Android and iOS keep the 1.x advice; macOS, Linux and Windows '
      'do not', () {
    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(
        messageFor(ModelFileType.task),
        endsWith('or keep flutter_edge_ai_mediapipe ^1.4.0 (core 2.9.x).'),
        reason: platform.name,
      );
    }
    for (final platform in [
      TargetPlatform.macOS,
      TargetPlatform.linux,
      TargetPlatform.windows,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      final message = messageFor(ModelFileType.task);
      expect(message, endsWith('$removed.'), reason: platform.name);
      expect(message, isNot(contains('^1.4.0')), reason: platform.name);
    }
  });

  test('a .litertlm file declared as task is told its fileType', () {
    for (final (fileType, path) in [
      (ModelFileType.task, '/models/gemma.litertlm'),
      (ModelFileType.binary, '/models/GEMMA.LiteRtLm'),
    ]) {
      final message = messageFor(fileType, path: path);
      final filename = path.split('/').last;
      expect(
        message,
        endsWith(
          ' The model file $filename is a `.litertlm` file: install it with '
          'fileType: ModelFileType.litertlm (installModel defaults to '
          'ModelFileType.task).',
        ),
      );
      expect(message, isNot(contains('MediaPipe')));
    }
  });

  test('another file type gets no hint', () {
    for (final fileType in ModelFileType.values.where(
      (t) => t != ModelFileType.task && t != ModelFileType.binary,
    )) {
      final message = messageFor(fileType, path: '/models/m.litertlm');
      expect(message, isNot(contains('MediaPipe')));
      expect(message, isNot(contains('is a `.litertlm` file')));
    }
  });

  test('no registered engine is said as such', () {
    final message = messageFor(ModelFileType.litertlm);
    expect(message, endsWith(' No engines are registered.'));
    expect(message, isNot(contains('Registered engines')));
  });

  test('registered engines are listed', () {
    EngineRegistry.instance.registerAll([_FakeEngine('A'), _FakeEngine('B')]);
    expect(
      messageFor(ModelFileType.litertlm),
      endsWith(' Registered engines: A, B.'),
    );
  });
}
