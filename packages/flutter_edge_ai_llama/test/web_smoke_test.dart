@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

// Core storage fixtures avoid downloads while exercising the real Web facade.
// ignore: implementation_imports — seeds core storage for the real Web facade without downloads.
import 'package:flutter_edge_ai/src/di/service_registry.dart';
// ignore: implementation_imports — registers a deterministic URL in the Web facade fixture.
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
// ignore: implementation_imports — activates and clears the Web facade storage fixture.
import 'package:flutter_edge_ai/src/model_management/managers/web_model_manager.dart';
import 'package:flutter_edge_ai/engine.dart';
// ignore: implementation_imports — constructs installed metadata for the Web facade fixture.
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    as repository;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
// ignore: implementation_imports — registers the real Web platform shell for browser tests.
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_edge_ai_llama/src/llama_engine_provider.dart'
    show createLlamaProviderForTest;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_edge_ai_llama/src/runtime_error.dart';
import 'package:llamadart/llamadart.dart' as llama;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web/web.dart' as web;

const _modelUrl = String.fromEnvironment('GGUF_WEB_MODEL_URL');
const _storageHelperUrl = String.fromEnvironment('GGUF_WEB_STORAGE_HELPER_URL');
// Also runs the discriminating structured output check on WebGPU.
const _structuredGpu = bool.fromEnvironment('GGUF_WEB_STRUCTURED_GPU');
const _bridgeRoot = String.fromEnvironment(
  'GGUF_WEB_BRIDGE_ROOT',
  defaultValue: '/webgpu_bridge/',
);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'Web provider selects the supplied real spec and rejects other formats',
    () async {
      final sentinel = llama.LlamaStateException('Loader reached');
      final provider = createLlamaProviderForTest(
        loader: (location, params) async {
          expect(location, 'https://example.test/model.gguf');
          throw sentinel;
        },
      );
      for (final type in edge.ModelFileType.values) {
        final spec = edge.InferenceModelSpec(
          name: 'model',
          modelSource: edge.NetworkSource('https://example.test/model.gguf'),
          modelType: edge.ModelType.general,
          fileType: type,
        );
        expect(provider.canHandle(spec), type == edge.ModelFileType.gguf);
        await expectLater(
          provider.createModel(
            spec,
            const RuntimeConfig(
              modelPath: 'https://example.test/model.gguf',
              maxTokens: 512,
            ),
          ),
          type == edge.ModelFileType.gguf
              ? throwsA(
                  isA<RuntimeStateError>().having(
                    (e) => e.cause,
                    'SDK cause',
                    same(sentinel),
                  ),
                )
              : throwsA(isA<UnsupportedError>()),
        );
      }
    },
  );

  for (final adapterInstalled in [true, false]) {
    test(
      'Web GGUF identity restores only with its adapter ($adapterInstalled)',
      () async {
        SharedPreferences.setMockInitialValues({});
        ServiceRegistry.reset();
        addTearDown(ServiceRegistry.reset);
        await ServiceRegistry.initialize();
        final spec = edge.InferenceModelSpec(
          name: 'model',
          modelSource: edge.NetworkSource('https://example.test/model.gguf'),
          loraSource: edge.NetworkSource('https://example.test/adapter.gguf'),
          modelType: edge.ModelType.general,
          fileType: edge.ModelFileType.gguf,
        );
        for (final file in spec.files) {
          await ServiceRegistry.instance.modelRepository.saveModel(
            repository.ModelInfo(
              id: file.filename,
              source: file.source,
              installedAt: DateTime(2026),
              sizeBytes: 2048,
              type: repository.ModelType.inference,
              hasLoraWeights: false,
            ),
          );
        }
        await WebModelManager().activateInstalledModel(spec);
        if (!adapterInstalled) {
          // Uninstalled after the activation, which refuses a file with no
          // record.
          await ServiceRegistry.instance.modelRepository.deleteModel(
            spec.files[1].filename,
          );
        }
        final restarted = WebModelManager();
        await restarted.ensureInitialized();
        final restored =
            restarted.activeInferenceModel as edge.InferenceModelSpec?;
        if (!adapterInstalled) {
          expect(restored, isNull);
          return;
        }
        expect(restored, isNotNull);
        expect(restored!.fileType, edge.ModelFileType.gguf);
        expect(restored.loraSource, spec.loraSource);
        expect(restored.files[1].filename, 'model__adapter.gguf');
        final provider = createLlamaProviderForTest(
          loader: (_, _) async => fail('Web LoRA must be rejected before load'),
        );
        await expectLater(
          provider.createModel(
            restored,
            const RuntimeConfig(
              modelPath: 'https://example.test/model.gguf',
              maxTokens: 512,
            ),
          ),
          throwsA(isA<UnsupportedError>()),
        );
      },
    );
  }

  test(
    'Web facade rejects the installed adapter resolved outside the supplied spec',
    () async {
      SharedPreferences.setMockInitialValues({});
      ServiceRegistry.reset();
      edge.FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
      final provider = createLlamaProviderForTest(
        loader: (_, _) async => fail('Adapter must be rejected before loading'),
      );
      await edge.FlutterEdgeAi.initialize(
        inferenceEngines: [provider],
        webStorageMode: edge.WebStorageMode.none,
      );
      final manager =
          edge.FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
      addTearDown(() async {
        await manager.clearActiveInferenceIdentity();
        await edge.FlutterEdgeAi.dispose();
        ServiceRegistry.reset();
      });
      final spec = edge.InferenceModelSpec(
        name: 'model',
        modelSource: edge.NetworkSource('https://example.test/model.gguf'),
        loraSource: edge.NetworkSource('https://example.test/adapter.gguf'),
        modelType: edge.ModelType.general,
        fileType: edge.ModelFileType.gguf,
      );
      for (final file in spec.files) {
        await ServiceRegistry.instance.modelRepository.saveModel(
          repository.ModelInfo(
            id: file.filename,
            source: file.source,
            installedAt: DateTime(2026),
            sizeBytes: 2048,
            type: repository.ModelType.inference,
            hasLoraWeights: false,
          ),
        );
        (ServiceRegistry.instance.fileSystemService as WebFileSystemService)
            .registerUrl(
              file.filename,
              (file.source as edge.NetworkSource).url,
            );
      }
      await manager.activateInstalledModel(spec);
      await expectLater(
        edge.FlutterEdgeAi.getActiveModel(maxTokens: 512),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            contains('connector'),
          ),
        ),
      );
    },
  );

  test(
    'Web facade reuses a model and waits for app-initiated close before reload',
    () async {
      SharedPreferences.setMockInitialValues({});
      edge.FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
      final engines = <_WebEngine>[];
      final gate = Completer<void>();
      final provider = createLlamaProviderForTest(
        loader: (location, params) async {
          expect(location, 'https://example.test/model.gguf');
          final engine = _WebEngine();
          if (engines.isEmpty) engine.disposeGate = gate;
          engines.add(engine);
          return engine;
        },
      );
      await edge.FlutterEdgeAi.initialize(
        inferenceEngines: [provider],
        webStorageMode: edge.WebStorageMode.none,
      );
      final manager =
          edge.FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await edge.FlutterEdgeAiPlugin.instance.initializedModel?.close();
        await manager.clearActiveInferenceIdentity();
        await edge.FlutterEdgeAi.dispose();
      });
      final spec = edge.InferenceModelSpec(
        name: 'model.gguf',
        modelSource: edge.NetworkSource('https://example.test/model.gguf'),
        modelType: edge.ModelType.general,
        fileType: edge.ModelFileType.gguf,
      );
      final services = ServiceRegistry.instance;
      await services.modelRepository.saveModel(
        repository.ModelInfo(
          id: spec.files.first.filename,
          source: spec.modelSource,
          installedAt: DateTime.now(),
          sizeBytes: 1,
          type: repository.ModelType.inference,
          hasLoraWeights: false,
        ),
      );
      (services.fileSystemService as WebFileSystemService).registerUrl(
        spec.files.first.filename,
        'https://example.test/model.gguf',
      );
      await manager.activateInstalledModel(spec);
      final first = await edge.FlutterEdgeAi.getActiveModel(maxTokens: 512);
      expect(
        await edge.FlutterEdgeAi.getActiveModel(maxTokens: 512),
        same(first),
      );
      expect(engines, hasLength(1));
      final closing = first.close();
      expect(first.isClosed, isFalse, reason: 'the close has only started');
      await engines.first.disposeStarted.future.timeout(
        const Duration(seconds: 2),
      );
      var replaced = false;
      final pending = edge.FlutterEdgeAi.getActiveModel(maxTokens: 512).then((
        model,
      ) {
        replaced = true;
        return model;
      });
      await Future<void>.delayed(Duration.zero);
      expect(replaced, isFalse);
      expect(engines, hasLength(1));
      gate.complete();
      await closing;
      expect(first.isClosed, isTrue);
      final replacement = await pending.timeout(const Duration(seconds: 2));
      expect(replacement, isNot(same(first)));
      expect(replacement.isClosed, isFalse);
      expect(engines, hasLength(2));
      expect(engines.first.disposals, 1);
    },
  );
  test(
    'real browser facade installs a URL and runs GGUF generation',
    () async {
      Object? failure;
      final completed = await binding.runAsync<bool>(() async {
        try {
          // ignore: avoid_print
          print('WEB_SMOKE: initializing bridge');
          if (!web.window.crossOriginIsolated) {
            throw StateError('Run this smoke with --cross-origin-isolation.');
          }
          final storageReady = Completer<void>();
          final storageHelper = web.HTMLScriptElement()
            ..src = _storageHelperUrl.isEmpty
                ? Uri.parse(_modelUrl).resolve('cache_api.js').toString()
                : _storageHelperUrl;
          storageHelper.onload = ((web.Event _) {
            storageReady.complete();
          }).toJS;
          storageHelper.onerror = ((web.Event _) {
            storageReady.completeError(
              StateError('Core storage helper failed to load.'),
            );
          }).toJS;
          web.document.head!.appendChild(storageHelper);
          await storageReady.future.timeout(const Duration(seconds: 20));
          final ready = Completer<void>();
          final listener = ((web.Event _) {
            if (!ready.isCompleted) ready.complete();
          }).toJS;
          web.window.addEventListener('llama-test-ready', listener);
          addTearDown(
            () => web.window.removeEventListener('llama-test-ready', listener),
          );
          final script = web.HTMLScriptElement()..type = 'module';
          script.textContent =
              '''
      const root = new URL('$_bridgeRoot', document.baseURI);
      const manifestResponse = await fetch(new URL('manifest.json', root).href, {
        cache: 'no-store',
      });
      if (!manifestResponse.ok) {
        throw new Error('Could not load webgpu_bridge/manifest.json (' + manifestResponse.status + ').');
      }
      const manifest = await manifestResponse.json();
      const tag = typeof manifest?.release_tag === 'string' && manifest.release_tag.trim()
        ? manifest.release_tag.trim()
        : (typeof manifest?.bridge_assets_tag === 'string' && manifest.bridge_assets_tag.trim()
          ? manifest.bridge_assets_tag.trim()
          : '');
      if (!tag) {
        throw new Error('webgpu_bridge/manifest.json is missing release_tag.');
      }
      const asset = (name) => {
        const url = new URL(name, root);
        url.searchParams.set('v', tag);
        return url.href;
      };
      const module = await import(asset('llama_webgpu_bridge.js'));
      window.LlamaWebGpuBridge = module.LlamaWebGpuBridge;
      window.__llamadartBridgeModuleUrl = asset('llama_webgpu_bridge.js');
      window.__llamadartBridgeCoreModuleUrl = asset('llama_webgpu_core.js');
      window.__llamadartBridgeWasmUrl = asset('llama_webgpu_core.wasm');
      window.__llamadartBridgeCoreModuleUrlMem64 = asset('llama_webgpu_core_mem64.js');
      window.__llamadartBridgeWasmUrlMem64 = asset('llama_webgpu_core_mem64.wasm');
      window.__llamadartBridgeWorkerUrl = asset('llama_webgpu_bridge_worker.js');
      window.__llamadartBridgeAssetSource = 'local';
      window.__llamadartBridgeThreadPoolSize = Math.max(1, Math.min(4, navigator.hardwareConcurrency || 1));
      window.dispatchEvent(new Event('llama-test-ready'));
    ''';
          web.document.head!.appendChild(script);
          await ready.future.timeout(const Duration(seconds: 45));
          // ignore: avoid_print
          print('WEB_SMOKE: bridge loaded');
          SharedPreferences.setMockInitialValues({});
          edge.FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
          edge.FlutterEdgeAi.logLevel = edge.EdgeAiLogLevel.none;
          await edge.FlutterEdgeAi.initialize(
            inferenceEngines: [
              createLlamaProviderForTest(
                loader: (location, params) async {
                  // ignore: avoid_print
                  print('WEB_SMOKE: loading engine');
                  final engine = await llama.LlamaEngine.load(
                    llama.LlamaModel(
                      llama.ModelSource.path(
                        location,
                        format: llama.ModelFormat.gguf,
                      ),
                    ),
                    params: params,
                  );
                  // ignore: avoid_print
                  print('WEB_SMOKE: engine loaded');
                  return engine;
                },
              ),
            ],
            webStorageMode: edge.WebStorageMode.none,
          );
          await edge.FlutterEdgeAi.installModel(
            modelType: edge.ModelType.general,
            fileType: edge.ModelFileType.gguf,
          ).fromNetwork(_modelUrl).install();
          // ignore: avoid_print
          print('WEB_SMOKE: installed model URL');
          llama.LlamaLogging.configure(level: llama.LlamaLogLevel.error);
          final model = await edge.FlutterEdgeAi.getActiveModel(
            maxTokens: 2048,
            preferredBackend: edge.PreferredBackend.cpu,
          );
          expect(model.activeBackend, edge.PreferredBackend.cpu);
          // ignore: avoid_print
          print('WEB_SMOKE: model loaded on ${model.activeBackend}');
          addTearDown(model.close);
          final chat = await model.openChat(
            temperature: 0,
            maxOutputTokens: 16,
          );
          await chat.addQuery(
            edge.Message.text(text: 'Say hello.', isUser: true),
          );
          final response =
              await chat.generateChatResponse() as edge.TextResponse;
          expect(response.token.trim(), isNotEmpty);
          // ignore: avoid_print
          print(
            'WEB_SMOKE: generated a nonempty reply (${response.token.length} characters)',
          );
          await _turnReports(model);
          final interruptible = await model.openChat(
            temperature: 0,
            maxOutputTokens: 256,
          );
          await interruptible.addQuery(
            edge.Message.text(
              text: 'Write a very long story about a journey across the ocean.',
              isUser: true,
            ),
          );
          final firstToken = Completer<void>();
          final stopped = Completer<void>();
          final done = Completer<void>();
          final errors = <Object>[];
          interruptible.generateChatResponseAsync().listen(
            (response) {
              if (response is edge.TextResponse && !firstToken.isCompleted) {
                firstToken.complete();
                interruptible.stopGeneration().then(
                  (_) => stopped.complete(),
                  onError: stopped.completeError,
                );
              }
            },
            onError: errors.add,
            onDone: done.complete,
          );
          await firstToken.future.timeout(const Duration(seconds: 30));
          await stopped.future.timeout(const Duration(seconds: 30));
          await done.future.timeout(const Duration(seconds: 30));
          expect(errors, isEmpty);
          expect(interruptible.fullHistory, isEmpty);
          await interruptible.addQuery(
            edge.Message.text(text: 'Say hello again.', isUser: true),
          );
          final retried =
              await interruptible.generateChatResponse() as edge.TextResponse;
          expect(retried.token.trim(), isNotEmpty);
          // ignore: avoid_print
          print(
            'WEB_SMOKE: cancellation rolled back and immediate retry completed',
          );
          if (_structuredGpu) await _structuredOnWebGpu(model);
          return true;
        } catch (error, stack) {
          failure = "$error\n$stack";
          return false;
        }
      });
      expect(
        completed,
        isTrue,
        reason:
            'Model loading, generation, cancellation and retry must finish. $failure',
      );
    },
    skip: _modelUrl.isEmpty,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

/// What the bridge's own numbers become: a reply cut by its cap, then one the
/// model ended.
Future<void> _turnReports(edge.InferenceModel model) async {
  for (final (cap, end) in [
    (4, edge.TurnEnd.outputLimit),
    (256, edge.TurnEnd.endOfSequence),
  ]) {
    final chat = await model.openChat(temperature: 0, maxOutputTokens: cap);
    expect(await chat.contextTokens(), isNull);
    await chat.addQuery(edge.Message.text(text: 'Say hello.', isUser: true));
    final watch = Stopwatch()..start();
    await chat.generateChatResponse();
    watch.stop();
    final metrics = chat.lastTurnMetrics!;
    // ignore: avoid_print
    print(
      'WEB_SMOKE: turn of at most $cap tokens on ${model.activeBackend}: '
      '${chat.lastTurnEnd}, $metrics, context ${await chat.contextTokens()}',
    );
    expect(chat.lastTurnEnd, end);
    final output = metrics.outputTokens!;
    expect(output, cap == 4 ? 4 : inExclusiveRange(1, cap));
    expect(metrics.inputTokens, greaterThan(0));
    expect(metrics.timeToFirstToken, greaterThan(Duration.zero));
    expect(metrics.timeToFirstToken, lessThan(watch.elapsed));
    // The tokens after the first cannot take longer than the whole turn.
    expect(
      metrics.tokensPerSecond,
      greaterThan((output - 1) * 1000000 / watch.elapsedMicroseconds),
    );
    expect(
      await chat.contextTokens(),
      greaterThanOrEqualTo(metrics.inputTokens! + output),
    );
    await chat.close();
  }
}

/// The discriminating run that enables a response format on WebGPU: an
/// enum the model would not produce unprompted, checked unconstrained first.
Future<void> _structuredOnWebGpu(edge.InferenceModel cpuModel) async {
  await cpuModel.close();
  final model = await edge.FlutterEdgeAi.getActiveModel(
    maxTokens: 2048,
    preferredBackend: edge.PreferredBackend.gpu,
  );
  addTearDown(model.close);
  expect(model.activeBackend, edge.PreferredBackend.gpu);
  expect(
    model.structuredOutputSupport.isSupported,
    isTrue,
    reason: '${model.structuredOutputSupport}',
  );
  const codes = ['QX-7731-ZETA', 'WV-0042-OMICRON'];
  final format = edge.ResponseFormat.jsonSchema({
    'type': 'object',
    'properties': {
      'code': {'type': 'string', 'enum': codes},
      'count': {'type': 'integer', 'minimum': 3, 'maximum': 9},
      'note': {'type': 'string', 'maxLength': 24},
    },
    'required': ['code', 'count', 'note'],
    'additionalProperties': false,
  }, name: 'fruit_order');
  const prompt = 'Name a fruit and say how many of them you would eat.';
  bool conforms(String text) {
    try {
      final value = jsonDecode(text.trim());
      return value is Map &&
          codes.contains(value['code']) &&
          value['count'] is int &&
          (value['count'] as int) >= 3 &&
          (value['count'] as int) <= 9 &&
          value['note'] is String &&
          (value['note'] as String).runes.length <= 24 &&
          value.length == 3;
    } on FormatException {
      return false;
    }
  }

  await _turnReports(model);
  final control = await model.openSession(temperature: 0, maxOutputTokens: 96);
  await control.addQueryChunk(edge.Message.text(text: prompt, isUser: true));
  final unconstrained = await control.getResponse();
  await control.close();
  expect(conforms(unconstrained), isFalse, reason: unconstrained);
  final chat = await model.openChat(
    temperature: 0,
    maxOutputTokens: 96,
    responseFormat: format,
  );
  final replies = <String>[];
  for (final turn in [prompt, 'And another fruit?']) {
    await chat.addQuery(edge.Message.text(text: turn, isUser: true));
    // Core's guard throws if the reply does not conform.
    final reply = await chat.generateChatResponse() as edge.TextResponse;
    expect(conforms(reply.token), isTrue, reason: reply.token);
    replies.add(reply.token);
  }
  await chat.close();
  // ignore: avoid_print
  print(
    'WEB_SMOKE: structured output on WebGPU conforms: '
    'unconstrained "$unconstrained", constrained $replies',
  );
}

class _WebBackend implements llama.LlamaBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WebEngine extends llama.LlamaEngine {
  _WebEngine() : super(_WebBackend());

  Completer<void>? disposeGate;
  final Completer<void> disposeStarted = Completer<void>();
  int disposals = 0;

  @override
  llama.LlamaRuntime get runtime => llama.LlamaRuntime.llamaCpp;

  @override
  Future<int> getContextSize() async => 512;

  @override
  Future<int?> getResolvedGpuLayers() async => 0;
  @override
  Future<String> getBackendName() async => 'CPU';

  @override
  Future<void> dispose() async {
    if (!disposeStarted.isCompleted) disposeStarted.complete();
    await disposeGate?.future;
    disposals++;
  }
}
