// FlutterEdgeAi.initialize and dispose take effect in the order they were
// called, each after the previous one has ended, so overlapping calls leave
// the state the last call asked for.
//
// Run: flutter test test/core/api/initialize_dispose_order_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';

import '../../support/temp_path_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await useTempPathProvider();
    SharedPreferences.setMockInitialValues({});
    await FlutterEdgeAi.dispose();
  });

  tearDown(FlutterEdgeAi.dispose);

  List<String> engines() => [
    for (final engine in EngineRegistry.instance.registered) engine.name,
  ];

  test('initialize, dispose, initialize without awaiting: the second '
      'initialize is what remains', () async {
    final first = FlutterEdgeAi.initialize(inferenceEngines: [_Named('a')]);
    final dispose = FlutterEdgeAi.dispose();
    final second = FlutterEdgeAi.initialize(inferenceEngines: [_Named('b')]);
    await Future.wait([first, dispose, second]);

    expect(engines(), ['b']);
    expect(() => ServiceRegistry.instance, returnsNormally);
  });

  test('initialize, then dispose without awaiting: nothing remains', () async {
    final first = FlutterEdgeAi.initialize(inferenceEngines: [_Named('a')]);
    final dispose = FlutterEdgeAi.dispose();
    await Future.wait([first, dispose]);

    expect(engines(), isEmpty);
    expect(() => ServiceRegistry.instance, throwsStateError);
  });

  test('dispose, initialize, dispose without awaiting: nothing '
      'remains', () async {
    await FlutterEdgeAi.initialize(inferenceEngines: [_Named('a')]);
    final dispose = FlutterEdgeAi.dispose();
    final init = FlutterEdgeAi.initialize(inferenceEngines: [_Named('b')]);
    final last = FlutterEdgeAi.dispose();
    await Future.wait([dispose, init, last]);

    expect(engines(), isEmpty);
    expect(() => ServiceRegistry.instance, throwsStateError);
  });
}

final class _Named extends InferenceEngineProvider {
  _Named(this.name);

  @override
  final String name;

  @override
  bool canHandle(InferenceModelSpec spec) => false;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError();
}
