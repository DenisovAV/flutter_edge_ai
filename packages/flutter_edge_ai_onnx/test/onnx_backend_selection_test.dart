// Backend selection of `OnnxEngine` (#945): which execution providers each
// load attempt asks for, the fallback order, the release-visible warnings,
// `OnnxBackendInitException`, and `activeBackend` read from the device the
// model got — never echoed from the request.
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_execution_providers.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_load_errors.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';

InferenceModelSpec _spec() => InferenceModelSpec(
  name: 'test-onnx',
  modelSource: FileSource('/tmp/model-onnx'),
  modelType: ModelType.qwen,
  fileType: ModelFileType.onnx,
);

/// A client per load attempt, in order: [failures] says which attempts fail
/// (by index) and [deviceTypes] what each reports once loaded.
class _Clients {
  _Clients({this.failures = const {}, this.deviceTypes = const {}});

  final Map<int, Object> failures;
  final Map<int, String?> deviceTypes;
  final List<FakeGenAiClient> created = [];

  GenAiClient call() {
    final index = created.length;
    final client = FakeGenAiClient(
      reportedDeviceType: deviceTypes.containsKey(index)
          ? deviceTypes[index]
          : 'CPU',
    )..loadError = failures[index];
    created.add(client);
    return client;
  }
}

/// Runs [body], returning what it printed and its result or error.
Future<({List<String> printed, Object? result, Object? error})> _capture(
  Future<Object?> Function() body,
) async {
  final printed = <String>[];
  Object? result;
  Object? error;
  await runZoned(
    () async {
      try {
        result = await body();
      } catch (e) {
        error = e;
      }
    },
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => printed.add(line),
    ),
  );
  return (printed: printed, result: result, error: error);
}

void main() {
  group('planOnnxLoad', () {
    test('unset keeps the config\'s providers, one attempt', () {
      final plan = planOnnxLoad(null, platform: 'macos', fallback: true);
      expect(plan.attempts.single.backend, isNull);
      expect(plan.attempts.single.providers, isNull);
      expect(plan.skipped, isEmpty);
    });

    test('cpu clears the providers', () {
      final plan = planOnnxLoad(
        PreferredBackend.cpu,
        platform: 'linux',
        fallback: true,
      );
      expect(plan.attempts.single.backend, PreferredBackend.cpu);
      expect(plan.attempts.single.providers, isEmpty);
    });

    for (final platform in ['macos', 'android']) {
      test('gpu on $platform is WebGPU, then the CPU', () {
        final plan = planOnnxLoad(
          PreferredBackend.gpu,
          platform: platform,
          fallback: true,
        );
        expect(plan.attempts.map((a) => a.backend), [
          PreferredBackend.gpu,
          PreferredBackend.cpu,
        ]);
        expect(plan.attempts.first.providers, [onnxWebGpuProvider]);
        expect(plan.attempts.last.providers, isEmpty);
        expect(plan.skipped, isEmpty);
      });
    }

    for (final platform in ['linux', 'windows', 'ios']) {
      test('gpu on $platform is skipped: no GPU provider in that build', () {
        final plan = planOnnxLoad(
          PreferredBackend.gpu,
          platform: platform,
          fallback: true,
        );
        expect(plan.attempts.map((a) => a.backend), [PreferredBackend.cpu]);
        expect(plan.skipped.keys, [PreferredBackend.gpu]);
        expect(plan.skipped[PreferredBackend.gpu], contains(platform));
      });
    }

    test('npu is always skipped, then gpu\'s attempts', () {
      final plan = planOnnxLoad(
        PreferredBackend.npu,
        platform: 'android',
        fallback: true,
      );
      expect(plan.skipped.keys, [PreferredBackend.npu]);
      expect(plan.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
    });

    test('without fallback: the request alone, or nothing', () {
      expect(
        planOnnxLoad(
          PreferredBackend.gpu,
          platform: 'macos',
          fallback: false,
        ).attempts.map((a) => a.backend),
        [PreferredBackend.gpu],
      );
      final linux = planOnnxLoad(
        PreferredBackend.gpu,
        platform: 'linux',
        fallback: false,
      );
      expect(linux.attempts, isEmpty);
      expect(linux.skipped.keys, [PreferredBackend.gpu]);
      final npu = planOnnxLoad(
        PreferredBackend.npu,
        platform: 'macos',
        fallback: false,
      );
      expect(npu.attempts, isEmpty);
      expect(npu.skipped.keys, [PreferredBackend.npu]);
    });
  });

  test('onnxBackendOfDeviceType maps the runtime\'s device names', () {
    expect(onnxBackendOfDeviceType('CPU'), PreferredBackend.cpu);
    for (final gpu in ['WebGPU', 'DML', 'CUDA', 'NvTensorRtRtx']) {
      expect(onnxBackendOfDeviceType(gpu), PreferredBackend.gpu, reason: gpu);
    }
    for (final npu in ['QNN', 'RyzenAI', 'VitisAI']) {
      expect(onnxBackendOfDeviceType(npu), PreferredBackend.npu, reason: npu);
    }
    expect(onnxBackendOfDeviceType('OpenVINO'), isNull);
    expect(onnxBackendOfDeviceType('Unknown'), isNull);
    expect(onnxBackendOfDeviceType(null), isNull);
  });

  test('onnxGpuProviderOn: WebGPU ships in the macOS and Android builds', () {
    expect(onnxGpuProviderOn('macos'), isTrue);
    expect(onnxGpuProviderOn('android'), isTrue);
    for (final p in ['ios', 'linux', 'windows', 'web', 'unknown', null]) {
      expect(onnxGpuProviderOn(p), isFalse, reason: '$p');
    }
  });

  group('OnnxEngine.createModel backend selection', () {
    late Directory tempDir;
    late String modelPath;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('onnx_backend_test_');
      File('${tempDir.path}/genai_config.json').writeAsStringSync('{}');
      modelPath = '${tempDir.path}/genai_config.json';
    });

    tearDown(() {
      OnnxEngine.debugPlatform = null;
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    Future<InferenceModel> create(
      OnnxEngine engine,
      PreferredBackend? backend,
    ) => engine.createModel(
      _spec(),
      RuntimeConfig(
        maxTokens: 1024,
        modelPath: modelPath,
        preferredBackend: backend,
      ),
    );

    test('gpu on macOS loads with WebGPU and reports gpu', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(deviceTypes: {0: 'WebGPU'});
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      final model = run.result! as InferenceModel;
      expect(clients.created.single.loadedProviders, [onnxWebGpuProvider]);
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(run.printed, isEmpty);
    });

    test('a GPU load that fails falls back to the CPU, with a warning, and '
        'reports cpu', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(
        failures: {
          0: StateError(
            'ORT-GenAI OgaCreateModelFromConfig failed: GroupQueryAttention '
            'is not supported',
          ),
        },
      );
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      final model = run.result! as InferenceModel;
      expect(clients.created, hasLength(2));
      expect(clients.created[0].loadedProviders, [onnxWebGpuProvider]);
      expect(clients.created[0].shutdownCalls, 1);
      expect(clients.created[1].loadedProviders, isEmpty);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(
        run.printed.single,
        allOf(
          startsWith('[flutter_edge_ai] WARNING: ONNX'),
          contains('gpu'),
          contains('GroupQueryAttention'),
          contains('cpu'),
          contains('activeBackend'),
        ),
      );
    });

    test('gpu on Linux is not tried: a warning, then the CPU', () async {
      OnnxEngine.debugPlatform = 'linux';
      final clients = _Clients();
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      final model = run.result! as InferenceModel;
      expect(clients.created.single.loadedProviders, isEmpty);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(
        run.printed.single,
        allOf(
          startsWith('[flutter_edge_ai] WARNING: ONNX'),
          contains('gpu was requested'),
          contains('no GPU execution provider'),
          contains('activeBackend'),
        ),
      );
    });

    test('npu on Android: a warning, then WebGPU', () async {
      OnnxEngine.debugPlatform = 'android';
      final clients = _Clients(deviceTypes: {0: 'WebGPU'});
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.npu,
        ),
      );
      final model = run.result! as InferenceModel;
      expect(clients.created.single.loadedProviders, [onnxWebGpuProvider]);
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(
        run.printed.single,
        allOf(contains('npu was requested'), contains('no NPU')),
      );
    });

    test('every attempt failing throws OnnxBackendInitException naming '
        'each', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(
        failures: {0: StateError('webgpu broke'), 1: StateError('cpu broke')},
      );
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      final error = run.error! as OnnxBackendInitException;
      expect(error.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
      expect('${error.lastAttempt.error}', contains('cpu broke'));
      expect(clients.created.every((c) => c.shutdownCalls == 1), isTrue);
    });

    group('backendFallback: false', () {
      test('a failed GPU load is one attempt with the native reason', () async {
        OnnxEngine.debugPlatform = 'macos';
        final clients = _Clients(
          failures: {0: StateError('GroupQueryAttention is not supported')},
        );
        final run = await _capture(
          () => create(
            OnnxEngine(clientFactory: clients.call, backendFallback: false),
            PreferredBackend.gpu,
          ),
        );
        final error = run.error! as OnnxBackendInitException;
        expect(error.attempts.single.backend, PreferredBackend.gpu);
        expect(
          '${error.attempts.single.error}',
          contains('GroupQueryAttention'),
        );
        expect(clients.created, hasLength(1));
        expect(clients.created.single.shutdownCalls, 1);
        expect('$error', contains('did not load on gpu'));
      });

      test(
        'gpu where no GPU provider ships is refused without a load',
        () async {
          OnnxEngine.debugPlatform = 'windows';
          final clients = _Clients();
          final run = await _capture(
            () => create(
              OnnxEngine(clientFactory: clients.call, backendFallback: false),
              PreferredBackend.gpu,
            ),
          );
          final error = run.error! as OnnxBackendInitException;
          expect(error.attempts.single.backend, PreferredBackend.gpu);
          expect(error.attempts.single.error, isA<UnsupportedError>());
          expect('${error.attempts.single.error}', contains('windows'));
          expect(clients.created, isEmpty);
        },
      );

      test('npu is refused without a load', () async {
        OnnxEngine.debugPlatform = 'android';
        final clients = _Clients();
        final run = await _capture(
          () => create(
            OnnxEngine(clientFactory: clients.call, backendFallback: false),
            PreferredBackend.npu,
          ),
        );
        final error = run.error! as OnnxBackendInitException;
        expect(error.attempts.single.backend, PreferredBackend.npu);
        expect(clients.created, isEmpty);
      });

      test(
        'a model that loaded on another device is refused and released',
        () async {
          OnnxEngine.debugPlatform = 'macos';
          final clients = _Clients(deviceTypes: {0: 'CPU'});
          final run = await _capture(
            () => create(
              OnnxEngine(clientFactory: clients.call, backendFallback: false),
              PreferredBackend.gpu,
            ),
          );
          final error = run.error! as OnnxBackendInitException;
          expect('${error.attempts.single.error}', contains('CPU'));
          expect(clients.created.single.shutdownCalls, 1);
        },
      );
    });

    test(
      'gpu asked, the model got the CPU: reported cpu, with a warning',
      () async {
        OnnxEngine.debugPlatform = 'macos';
        final clients = _Clients(deviceTypes: {0: 'CPU'});
        final run = await _capture(
          () => create(
            OnnxEngine(clientFactory: clients.call),
            PreferredBackend.gpu,
          ),
        );
        final model = run.result! as InferenceModel;
        expect(clients.created, hasLength(1));
        expect(model.activeBackend, PreferredBackend.cpu);
        expect(run.printed.single, contains('WARNING'));
      },
    );

    test(
      'unset: the config\'s providers, activeBackend from the device',
      () async {
        OnnxEngine.debugPlatform = 'macos';
        final clients = _Clients(deviceTypes: {0: 'WebGPU'});
        final run = await _capture(
          () => create(OnnxEngine(clientFactory: clients.call), null),
        );
        final model = run.result! as InferenceModel;
        expect(clients.created.single.loadedProviders, isNull);
        expect(model.activeBackend, PreferredBackend.gpu);
        expect(run.printed, isEmpty);
      },
    );

    test('unset load failing keeps its own error', () async {
      OnnxEngine.debugPlatform = 'macos';
      final failure = StateError('bad config');
      final clients = _Clients(failures: {0: failure});
      final run = await _capture(
        () => create(OnnxEngine(clientFactory: clients.call), null),
      );
      expect(run.error, same(failure));
      expect(clients.created.single.shutdownCalls, 1);
    });

    test('cpu clears the providers and reports cpu', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients();
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.cpu,
        ),
      );
      final model = run.result! as InferenceModel;
      expect(clients.created.single.loadedProviders, isEmpty);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(run.printed, isEmpty);
    });

    test('a device type the runtime cannot name is null, never the '
        'request', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(deviceTypes: {0: null});
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      final model = run.result! as InferenceModel;
      expect(model.activeBackend, isNull);
      expect(run.printed.single, contains('WARNING'));
    });

    test('a client that cannot select providers loads once and reports '
        'null', () async {
      OnnxEngine.debugPlatform = 'macos';
      final plain = _PlainClient();
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: () => plain),
          PreferredBackend.gpu,
        ),
      );
      final model = run.result! as InferenceModel;
      expect(plain.loadCalls, 1);
      expect(model.activeBackend, isNull);
      expect(run.printed.single, contains('WARNING'));
    });
  });
}

/// A [GenAiClient] that is not a [GenAiProviderClient]: an app's own.
class _PlainClient implements GenAiClient {
  final _inner = FakeGenAiClient();
  int loadCalls = 0;

  @override
  Future<void> load(String modelDir, {int contextWindow = 1024}) {
    loadCalls++;
    return _inner.load(modelDir, contextWindow: contextWindow);
  }

  @override
  Stream<String> generate(GenAiTurn turn) => _inner.generate(turn);

  @override
  Future<int> countTokens(String text) => _inner.countTokens(text);

  @override
  Future<void> stopGeneration({int? sessionId}) =>
      _inner.stopGeneration(sessionId: sessionId);

  @override
  Future<void> resetSession({int? sessionId}) =>
      _inner.resetSession(sessionId: sessionId);

  @override
  Future<void> shutdown() => _inner.shutdown();

  @override
  GenAiGenerationStats? get lastGenerationStats => _inner.lastGenerationStats;

  @override
  GenAiGenerationStats? generationStatsOf(int? sessionId) =>
      _inner.generationStatsOf(sessionId);
}
