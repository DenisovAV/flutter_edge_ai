// Backend selection of `OnnxEngine` (#945): which execution providers each
// load attempt asks for, the fallback order, the release-visible warnings,
// core's `BackendInitException`, and `activeBackend` read from the device the
// model got — never echoed from the request.
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_execution_providers.dart';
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
  _Clients({
    this.failures = const {},
    this.deviceTypes = const {},
    this.shutdownFailures = const {},
  });

  final Map<int, Object> failures;
  final Map<int, String?> deviceTypes;
  final Map<int, Object> shutdownFailures;
  final List<_LoggingClient> created = [];

  /// Every load and shutdown of every client, in order: `load#<i>`,
  /// `shutdown#<i>`.
  final List<String> events = [];

  GenAiClient call() {
    final index = created.length;
    final client =
        _LoggingClient(
            index,
            events,
            reportedDeviceType: deviceTypes.containsKey(index)
                ? deviceTypes[index]
                : 'CPU',
          )
          ..loadError = failures[index]
          ..shutdownError = shutdownFailures[index];
    created.add(client);
    return client;
  }
}

class _LoggingClient extends FakeGenAiClient {
  _LoggingClient(this.index, this.events, {super.reportedDeviceType});

  final int index;
  final List<String> events;

  @override
  Future<void> loadWithProviders(
    String modelDir, {
    int contextWindow = 1024,
    required List<String>? providers,
  }) {
    events.add('load#$index');
    return super.loadWithProviders(
      modelDir,
      contextWindow: contextWindow,
      providers: providers,
    );
  }

  @override
  Future<void> shutdown() {
    events.add('shutdown#$index');
    return super.shutdown();
  }
}

/// A client whose device type cannot be read.
class _ThrowingDeviceClient extends FakeGenAiClient {
  @override
  String? get deviceType => throw StateError('device type broke');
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

/// The model [run] created; fails with its error when it threw instead.
InferenceModel _model(
  ({List<String> printed, Object? result, Object? error}) run,
) {
  if (run.error case final e?) fail('createModel threw: $e');
  return run.result! as InferenceModel;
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

  test('onnxBackendOfDeviceType maps ORT-GenAI 0.20\'s device names', () {
    expect(onnxBackendOfDeviceType('CPU'), PreferredBackend.cpu);
    for (final gpu in [
      'WebGPU',
      'DirectML',
      'CUDA',
      'NvTensorRtRtx',
      'AMDGPU',
    ]) {
      expect(onnxBackendOfDeviceType(gpu), PreferredBackend.gpu, reason: gpu);
    }
    expect(onnxBackendOfDeviceType('RyzenAI'), PreferredBackend.npu);
    // Not names ORT-GenAI 0.20 returns, or ones that do not say which device.
    for (final unknown in [
      'DML',
      'QNN',
      'VitisAI',
      'QnnWithSharedMemory',
      'OpenVINO',
      'Unknown',
      null,
    ]) {
      expect(onnxBackendOfDeviceType(unknown), isNull, reason: '$unknown');
    }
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
      final model = _model(run);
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
      final model = _model(run);
      expect(clients.created, hasLength(2));
      expect(clients.created[0].loadedProviders, [onnxWebGpuProvider]);
      expect(clients.created[0].shutdownCalls, 1);
      expect(clients.created[1].loadedProviders, isEmpty);
      expect(model.activeBackend, PreferredBackend.cpu);
      // Core's fallback line, through initializeWithBackendFallback.
      expect(
        run.printed.single,
        allOf(
          startsWith(
            '[flutter_edge_ai] WARNING: [OnnxEngine] gpu backend failed, '
            'trying the next candidate: ',
          ),
          contains('GroupQueryAttention'),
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
      final model = _model(run);
      expect(clients.created.single.loadedProviders, isEmpty);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(
        run.printed.single,
        allOf(
          startsWith('[flutter_edge_ai] WARNING: [OnnxEngine] '),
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
      final model = _model(run);
      expect(clients.created.single.loadedProviders, [onnxWebGpuProvider]);
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(
        run.printed.single,
        allOf(contains('npu was requested'), contains('no NPU')),
      );
    });

    test(
      'npu on Linux: one warning naming the request, then the CPU',
      () async {
        OnnxEngine.debugPlatform = 'linux';
        final clients = _Clients();
        final run = await _capture(
          () => create(
            OnnxEngine(clientFactory: clients.call),
            PreferredBackend.npu,
          ),
        );
        expect(_model(run).activeBackend, PreferredBackend.cpu);
        expect(
          run.printed.single,
          allOf(
            contains('npu was requested'),
            contains('npu: '),
            contains('gpu: '),
            isNot(contains('gpu was requested')),
            contains('trying cpu instead'),
          ),
        );
      },
    );

    test('a failed attempt is shut down before the next one loads', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(failures: {0: StateError('webgpu broke')});
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      _model(run);
      expect(clients.events, ['load#0', 'shutdown#0', 'load#1']);
    });

    test('a shutdown that throws after a failed attempt is printed and '
        'ends the fallback, keeping the load error', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(
        failures: {0: StateError('webgpu broke')},
        shutdownFailures: {0: StateError('close broke')},
      );
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      final error = run.error! as BackendInitException;
      expect('${error.attempts.single.error}', contains('webgpu broke'));
      expect(run.printed.join('\n'), contains('close broke'));
      expect(clients.created, hasLength(1));
    });

    test('a device type that throws releases the loaded model', () async {
      OnnxEngine.debugPlatform = 'macos';
      final client = _ThrowingDeviceClient();
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: () => client),
          PreferredBackend.gpu,
        ),
      );
      expect('${run.error}', contains('device type broke'));
      expect(client.shutdownCalls, 1);
    });

    test('a factory that turns to a client which cannot select providers '
        'keeps the earlier failures and releases it', () async {
      OnnxEngine.debugPlatform = 'macos';
      final plain = _PlainClient();
      var calls = 0;
      final run = await _capture(
        () => create(
          OnnxEngine(
            clientFactory: () => calls++ == 0
                ? (FakeGenAiClient()..loadError = StateError('webgpu broke'))
                : plain,
          ),
          PreferredBackend.gpu,
        ),
      );
      final error = run.error! as BackendInitException;
      expect('${error.attempts.first.error}', contains('webgpu broke'));
      expect(error.lastAttempt.backend, PreferredBackend.cpu);
      expect(plain.shutdownCalls, 1);
      expect(plain.loadCalls, 0);
    });

    test('a skipped backend\'s error does not repeat its name', () async {
      OnnxEngine.debugPlatform = 'linux';
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: _Clients().call, backendFallback: false),
          PreferredBackend.gpu,
        ),
      );
      final error = run.error! as BackendInitException;
      expect(
        '${error.attempts.single}',
        isNot(startsWith('gpu: Unsupported operation: gpu:')),
      );
    });

    test('a Dart programming error is released and rethrown, not fallen back '
        'from', () async {
      OnnxEngine.debugPlatform = 'macos';
      final bug = ArgumentError('bug');
      final clients = _Clients(failures: {0: bug});
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      expect(run.error, same(bug));
      expect(clients.created, hasLength(1));
      expect(clients.created.single.shutdownCalls, 1);
    });

    test('the exception lists a skipped backend too', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(
        failures: {0: StateError('webgpu broke'), 1: StateError('cpu broke')},
      );
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.npu,
        ),
      );
      final error = run.error! as BackendInitException;
      expect(error.attempts.map((a) => a.backend), [
        PreferredBackend.npu,
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
      expect(error.attempts.first.error, isA<UnsupportedError>());
    });

    test('every attempt failing throws BackendInitException naming '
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
      final error = run.error! as BackendInitException;
      expect(error.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
      expect('${error.lastAttempt.error}', contains('cpu broke'));
      expect(clients.created.every((c) => c.shutdownCalls == 1), isTrue);
      expect(run.printed.last, contains('cpu backend failed, no candidates'));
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
        final error = run.error! as BackendInitException;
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
          final error = run.error! as BackendInitException;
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
        final error = run.error! as BackendInitException;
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
          final error = run.error! as BackendInitException;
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
        final model = _model(run);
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
        final model = _model(run);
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
      final model = _model(run);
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
      final model = _model(run);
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
      final model = _model(run);
      expect(plain.loadCalls, 1);
      expect(model.activeBackend, isNull);
      expect(run.printed.single, contains('WARNING'));
    });

    test('a client that cannot select providers is refused without '
        'fallback, before loading', () async {
      OnnxEngine.debugPlatform = 'macos';
      final plain = _PlainClient();
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: () => plain, backendFallback: false),
          PreferredBackend.gpu,
        ),
      );
      final error = run.error! as BackendInitException;
      expect(error.attempts.single.error, isA<UnsupportedError>());
      expect(plain.loadCalls, 0);
      expect(plain.shutdownCalls, 1);
    });

    test('a client that cannot select providers is released when its load '
        'fails', () async {
      OnnxEngine.debugPlatform = 'macos';
      final plain = _PlainClient(loadError: StateError('plain broke'));
      final run = await _capture(
        () => create(OnnxEngine(clientFactory: () => plain), null),
      );
      expect('${run.error}', contains('plain broke'));
      expect(plain.shutdownCalls, 1);
    });
  });
}

/// A [GenAiClient] that is not a [GenAiProviderClient]: an app's own.
class _PlainClient implements GenAiClient {
  _PlainClient({Object? loadError}) {
    _inner.loadError = loadError;
  }

  final _inner = FakeGenAiClient();
  int loadCalls = 0;
  int get shutdownCalls => _inner.shutdownCalls;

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
