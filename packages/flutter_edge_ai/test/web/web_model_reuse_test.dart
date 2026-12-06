// The web shell keeps its model while the active model and the runtime knobs
// stay the same, and builds a new one when either changes.
//
// It used to close and rebuild on every getActiveModel: its spec was a
// synthetic 'web-active', so a reuse check could not have seen the active
// model change. End-to-end through the real FlutterEdgeAi facade; only the
// engine is faked.
//
// FlutterEdgeAiWeb pulls in dart:js_interop, so this runs in a browser:
// `tool/test_all.sh` runs it under Chrome, and again with --wasm. Alone:
//   flutter test test/web/web_model_reuse_test.dart --platform chrome
@TestOn('browser')
library;

import 'dart:async';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/lifecycle/close_notifier.dart';
import 'package:flutter_edge_ai/src/model_management/managers/web_model_manager.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/installed_records.dart';

InferenceModelSpec _spec(
  String name, {
  String host = 'x',
  String? lora,
  ModelType modelType = ModelType.gemmaIt,
}) => InferenceModelSpec(
  name: name,
  modelSource: ModelSource.network('https://$host/$name.litertlm'),
  loraSource: lora == null ? null : ModelSource.network('https://x/$lora'),
  modelType: modelType,
  fileType: ModelFileType.litertlm,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _CountingEngine engine;

  Future<void> activate(
    String name, {
    String host = 'x',
    String? lora,
    ModelType modelType = ModelType.gemmaIt,
  }) async {
    final manager =
        FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
    await manager.ensureInitialized();
    final spec = _spec(name, host: host, lora: lora, modelType: modelType);
    // Activation runs in the registry's lane and needs the files' records.
    await recordFilesOf(spec);
    await manager.activateInstalledModel(spec);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize();
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
    engine = _CountingEngine();
    EngineRegistry.instance
      ..reset()
      ..registerAll([engine]);
    await activate('model-a');
  });

  tearDown(() async {
    await FlutterEdgeAiPlugin.instance.initializedModel?.close();
    EngineRegistry.instance.reset();
    ServiceRegistry.reset();
  });

  test('the same model and knobs are reused, not loaded again', () async {
    final first = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
    final second = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

    expect(engine.builds, 1);
    expect(second, same(first));
    expect((first as _FakeModel).isClosed, isFalse);
  });

  test('an omitted multimodalOrder is the model type\'s own, and spelled out '
      'it reuses the model', () async {
    await activate('gemma-4', modelType: ModelType.gemma4);
    final first = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
    expect(
      (first as _FakeModel).config.multimodalOrder,
      MultimodalOrder.imagesTextAudio,
    );
    final second = await FlutterEdgeAi.getActiveModel(
      maxTokens: 1024,
      multimodalOrder: MultimodalOrder.imagesTextAudio,
    );
    expect(engine.builds, 1);
    expect(second, same(first));
  });

  test('other knobs build a new model and close the old one', () async {
    final first = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
    final second = await FlutterEdgeAi.getActiveModel(maxTokens: 2048);

    expect(engine.builds, 2);
    expect(second, isNot(same(first)));
    expect((first as _FakeModel).isClosed, isTrue);
  });

  test(
    'another active model builds a new model, even with the same knobs',
    () async {
      final first = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      await activate('model-b');
      final second = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

      expect(engine.builds, 2);
      expect(engine.specNames, ['model-a', 'model-b']);
      expect(second, isNot(same(first)));
      expect((first as _FakeModel).isClosed, isTrue);
    },
  );

  test(
    'the same name from another source, or with LoRA, builds a new model',
    () async {
      final first = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      // Re-installed from another URL under the same file name.
      await activate('model-a', host: 'y');
      final second = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      await activate('model-a', host: 'y', lora: 'adapter.bin');
      final third = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

      expect(engine.builds, 3);
      expect((first as _FakeModel).isClosed, isTrue);
      expect((second as _FakeModel).isClosed, isTrue);
      expect(third, isNot(same(second)));
    },
  );

  test(
    'a call while the cached model is closing waits, then builds a new one',
    () async {
      final first = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      final gate = (first as _FakeModel).closeGate = Completer<void>();
      final closing = first.close();

      final pending = FlutterEdgeAi.getActiveModel(maxTokens: 1024);
      await pumpEventQueue();
      expect(engine.builds, 1, reason: 'nothing is built while it closes');

      gate.complete();
      final second = await pending;
      await closing;
      expect(engine.builds, 2);
      expect(second, isNot(same(first)));
      expect((second as _FakeModel).isClosed, isFalse);
      expect(FlutterEdgeAiPlugin.instance.initializedModel, same(second));
    },
  );

  test('a caller racing a build for other knobs gets its own model', () async {
    final results = await Future.wait([
      FlutterEdgeAi.getActiveModel(maxTokens: 1024),
      FlutterEdgeAi.getActiveModel(maxTokens: 2048),
    ]);

    expect(engine.builds, 2);
    expect((results[0] as _FakeModel).config.maxTokens, 1024);
    expect((results[1] as _FakeModel).config.maxTokens, 2048);
  });

  test('a model closed by its owner is built again on the next call', () async {
    final first = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
    await first.close();
    final second = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

    expect(engine.builds, 2);
    expect(second, isNot(same(first)));
  });

  test('uninstalling the file closes the model built from it', () async {
    // The uninstall reads the install record.
    await ServiceRegistry.initialize();
    final model = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
    await ServiceRegistry.instance.modelRepository.saveModel(
      repo.ModelInfo(
        id: 'model-a.litertlm',
        source: ModelSource.network('https://x/model-a.litertlm'),
        installedAt: DateTime.now(),
        sizeBytes: 1,
        type: repo.ModelType.inference,
        hasLoraWeights: false,
      ),
    );

    await FlutterEdgeAi.uninstallModel('model-a.litertlm');

    expect((model as _FakeModel).isClosed, isTrue);
    expect(FlutterEdgeAiPlugin.instance.initializedModel, isNull);
    await expectLater(
      FlutterEdgeAi.getActiveModel(maxTokens: 1024),
      throwsA(isA<NoActiveModelError>()),
    );
  });

  for (final fileType in [ModelFileType.builtIn, ModelFileType.onnx]) {
    test('the active fileless ${fileType.name} model stays open and active '
        'when a record of its carrier name is uninstalled', () async {
      await ServiceRegistry.initialize();
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
      // Another model's file, named as the fileless model's carrier.
      await ServiceRegistry.instance.modelRepository.saveModel(
        repo.ModelInfo(
          id: 'nano.task',
          source: ModelSource.network('https://x/nano.task'),
          installedAt: DateTime.now(),
          sizeBytes: 1,
          type: repo.ModelType.inference,
          hasLoraWeights: false,
        ),
      );
      final fileless = InferenceModelSpec(
        name: 'nano',
        modelSource: ModelSource.network('https://x/nano.task'),
        modelType: ModelType.general,
        fileType: fileType,
      );
      expect(fileless.files.single.filename, 'nano.task');
      await manager.activateInstalledModel(fileless);
      final built = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);

      await FlutterEdgeAi.uninstallModel('nano.task');

      expect((built as _FakeModel).isClosed, isFalse, reason: 'reads no file');
      expect(
        (manager.activeInferenceModel as InferenceModelSpec?)?.fileType,
        fileType,
      );
      expect(
        await ServiceRegistry.instance.modelRepository.loadModel('nano.task'),
        isNull,
      );
    });
  }

  test('uninstallModel refuses a file the active embedder reads', () async {
    await ServiceRegistry.initialize();
    final manager =
        FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
    await ServiceRegistry.instance.modelRepository.saveModel(
      repo.ModelInfo(
        id: 'emb.tflite',
        source: ModelSource.network('https://x/emb.tflite'),
        installedAt: DateTime.now(),
        sizeBytes: 1,
        type: repo.ModelType.embedding,
        hasLoraWeights: false,
      ),
    );
    final embedder = EmbeddingModelSpec(
      name: 'emb',
      modelSource: ModelSource.network('https://x/emb.tflite'),
      tokenizerSource: ModelSource.network('https://x/t.json'),
    );
    await recordFilesOf(embedder);
    await manager.activateInstalledModel(embedder);

    await expectLater(
      FlutterEdgeAi.uninstallModel('emb.tflite'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('FlutterEdgeAi.uninstallEmbedder()'),
        ),
      ),
    );
    expect(
      await ServiceRegistry.instance.modelRepository.loadModel('emb.tflite'),
      isNotNull,
    );
    expect(manager.activeEmbeddingModel, isNotNull);
  });
}

class _CountingEngine implements InferenceEngineProvider {
  int builds = 0;
  final specNames = <String>[];

  @override
  String get name => 'Counting';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => true;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) async {
    builds++;
    specNames.add(spec.name);
    // A real engine takes time to load; the race test needs the build to be
    // in flight when the second caller arrives.
    await Future<void>.delayed(Duration.zero);
    return _FakeModel(config);
  }
}

class _FakeModel with CloseNotifier implements InferenceModel {
  _FakeModel(this.config);

  final RuntimeConfig config;
  bool isClosed = false;

  /// Fires the close listeners after an asynchronous gap, as every real model
  /// does.
  /// When set, the teardown waits for it, so a test can hold the model in
  /// the closing state for as long as it needs.
  Completer<void>? closeGate;

  Future<void>? _closing;

  /// Every caller gets the one teardown, as the real models' `close()` does.
  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    isClosed = true;
    await Future<void>.delayed(Duration.zero);
    await closeGate?.future;
    fireCloseListeners();
  }

  // The shell only calls close() and addCloseListener() on the model it
  // caches; anything else should fail loudly.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
