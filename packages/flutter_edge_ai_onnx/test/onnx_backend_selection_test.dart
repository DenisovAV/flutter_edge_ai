// Backend selection of `OnnxEngine` (#945): which execution providers each
// load attempt asks for, the fallback order, the release-visible warnings,
// core's `BackendInitException`, and `activeBackend` read from the device the
// model got — never echoed from the request.
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_runtime_notes.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_execution_providers.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';
import 'fakes/fake_gen_ai_worker.dart';

InferenceModelSpec _spec() => InferenceModelSpec(
  name: 'test-onnx',
  modelSource: FileSource('/tmp/model-onnx'),
  modelType: ModelType.qwen,
  fileType: ModelFileType.onnx,
);

/// A client per backend core tries, in order; [failures] says which loads
/// fail and [deviceTypes] what each load reports, both by load (a client of a
/// skipped backend is created and released without loading).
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
  int _loads = 0;

  /// Every load and shutdown of every client, in order: `load#<i>`,
  /// `shutdown#<i>`, by client.
  final List<String> events = [];

  GenAiClient call() {
    final client = _LoggingClient(created.length, events, this);
    created.add(client);
    return client;
  }

  /// The clients that loaded (or tried to), in order.
  List<_LoggingClient> get loaded => [
    for (final c in created)
      if (c.loadCalls > 0) c,
  ];
}

class _LoggingClient extends FakeGenAiClient {
  _LoggingClient(this.index, this.events, this._owner);

  final int index;
  final List<String> events;
  final _Clients _owner;
  String? _device = 'CPU';

  @override
  String? get deviceType => loaded ? _device : null;

  @override
  Future<void> loadWithProviders(
    String modelDir, {
    int contextWindow = 1024,
    required List<String>? providers,
  }) {
    events.add('load#$index');
    final load = _owner._loads++;
    loadError = _owner.failures[load];
    _device = _owner.deviceTypes.containsKey(load)
        ? _owner.deviceTypes[load]
        : 'CPU';
    shutdownError = _owner.shutdownFailures[load];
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
    test('unset, a config that declares nothing: gpu, then cpu, as a '
        'generic .litertlm', () {
      final plan = planOnnxLoad(null, platform: 'macos', fallback: true);
      expect(plan.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
      expect(plan.attempts.map((a) => a.providers), [
        [onnxWebGpuProvider],
        isEmpty,
      ]);
      expect(plan.skipped, isEmpty);
    });

    test('unset: what the config declares first, then gpu, then cpu', () {
      final cpuFirst = planOnnxLoad(
        null,
        platform: 'macos',
        fallback: true,
        declared: PreferredBackend.cpu,
      );
      expect(cpuFirst.attempts.map((a) => a.backend), [
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      ]);
      final npuFirst = planOnnxLoad(
        null,
        platform: 'macos',
        fallback: true,
        declared: PreferredBackend.npu,
      );
      // Unset asked for nothing: what cannot run here is left out, not
      // skipped with a notice.
      expect(npuFirst.skipped, isEmpty);
      expect(npuFirst.backends, [PreferredBackend.gpu, PreferredBackend.cpu]);
      expect(npuFirst.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
      final gpuFirst = planOnnxLoad(
        null,
        platform: 'macos',
        fallback: true,
        declared: PreferredBackend.gpu,
      );
      expect(gpuFirst.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
    });

    test('unset on a host with no GPU provider: what runs here only, '
        'nothing skipped', () {
      for (final platform in ['linux', 'windows', 'ios']) {
        final plan = planOnnxLoad(null, platform: platform, fallback: true);
        expect(plan.backends, [PreferredBackend.cpu], reason: platform);
        expect(plan.skipped, isEmpty, reason: platform);
        final declaredGpu = planOnnxLoad(
          null,
          platform: platform,
          fallback: true,
          declared: PreferredBackend.gpu,
        );
        expect(declaredGpu.backends, [PreferredBackend.cpu], reason: platform);
        expect(declaredGpu.skipped, isEmpty, reason: platform);
      }
    });

    test('unset without the fallback: the first of that order only', () {
      final linux = planOnnxLoad(null, platform: 'linux', fallback: false);
      expect(linux.attempts.single.backend, PreferredBackend.cpu);
      expect(linux.skipped, isEmpty);
      final mac = planOnnxLoad(null, platform: 'macos', fallback: false);
      expect(mac.attempts.single.backend, PreferredBackend.gpu);
      final declaredCpu = planOnnxLoad(
        null,
        platform: 'linux',
        fallback: false,
        declared: PreferredBackend.cpu,
      );
      expect(declaredCpu.attempts.single.backend, PreferredBackend.cpu);
    });

    test('an explicit request ignores what the config declares', () {
      final plan = planOnnxLoad(
        PreferredBackend.cpu,
        platform: 'macos',
        fallback: true,
        declared: PreferredBackend.gpu,
      );
      expect(plan.attempts.single.backend, PreferredBackend.cpu);
    });
  });

  group('onnxDeclaredBackend', () {
    Map<String, Object?> config(List<Object?> providers) => {
      'model': {
        'decoder': {
          'session_options': {'provider_options': providers},
        },
      },
    };

    test('the first provider of the decoder names the backend', () {
      expect(
        onnxDeclaredBackend(
          config([
            {'webgpu': <String, Object?>{}},
          ]),
        ),
        PreferredBackend.gpu,
      );
      expect(
        onnxDeclaredBackend(
          config([
            {'cuda': <String, Object?>{}},
            {'webgpu': <String, Object?>{}},
          ]),
        ),
        PreferredBackend.gpu,
      );
      expect(
        onnxDeclaredBackend(
          config([
            {'dml': <String, Object?>{}},
          ]),
        ),
        PreferredBackend.gpu,
      );
      expect(
        onnxDeclaredBackend(
          config([
            {'QNN': <String, Object?>{}},
          ]),
        ),
        PreferredBackend.npu,
      );
      expect(
        onnxDeclaredBackend(
          config([
            {'cpu': <String, Object?>{}},
          ]),
        ),
        PreferredBackend.cpu,
      );
    });

    test(
      'none, or one whose device is a provider option, declares nothing',
      () {
        expect(onnxDeclaredBackend(<String, Object?>{}), isNull);
        expect(onnxDeclaredBackend(config([])), isNull);
        expect(
          onnxDeclaredBackend(
            config([
              {'OpenVINO': <String, Object?>{}},
            ]),
          ),
          isNull,
        );
        expect(onnxDeclaredBackend('not a map'), isNull);
      },
    );

    test('cpu clears the providers', () {
      final plan = planOnnxLoad(
        PreferredBackend.cpu,
        platform: 'linux',
        fallback: true,
      );
      expect(plan.attempts.single.backend, PreferredBackend.cpu);
      expect(plan.attempts.single.providers, isEmpty);
    });

    for (final platform in ['macos']) {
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
        platform: 'macos',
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

  group('Android WebGPU is off until a GPU is measured (DDP 2026-12-09)', () {
    test('onnxWebGpuOffReason: macOS runs it; Android names why it is off; '
        'other hosts have none', () {
      expect(onnxWebGpuMeasuredAndroid, isEmpty);
      expect(onnxWebGpuOffReason('macos'), isNull);
      for (final family in [null, 'adreno', 'mali']) {
        expect(
          onnxWebGpuOffReason('android', androidGpuFamily: family),
          allOf(
            contains('WebGPU on Android is not enabled'),
            contains('Adreno 750'),
            contains('Mali-G715'),
          ),
          reason: '$family',
        );
      }
      expect(
        onnxWebGpuOffReason('linux'),
        contains('no GPU execution provider'),
      );
    });

    test('a measured Android GPU family turns it on, that family only', () {
      expect(
        onnxWebGpuOffReason(
          'android',
          androidGpuFamily: 'mali',
          measuredAndroid: {'mali'},
        ),
        isNull,
      );
      expect(
        onnxWebGpuOffReason(
          'android',
          androidGpuFamily: 'adreno',
          measuredAndroid: {'mali'},
        ),
        isNotNull,
      );
      final plan = planOnnxLoad(
        PreferredBackend.gpu,
        platform: 'android',
        fallback: true,
        androidGpuFamily: 'mali',
        measuredAndroid: {'mali'},
      );
      expect(plan.attempts.first.providers, [onnxWebGpuProvider]);
    });

    test('explicit gpu on Android: skipped with the reason, then the CPU', () {
      final plan = planOnnxLoad(
        PreferredBackend.gpu,
        platform: 'android',
        fallback: true,
        androidGpuFamily: 'adreno',
      );
      expect(plan.attempts.single.backend, PreferredBackend.cpu);
      expect(
        plan.skipped[PreferredBackend.gpu],
        contains('WebGPU on Android is not enabled'),
      );
      final strict = planOnnxLoad(
        PreferredBackend.gpu,
        platform: 'android',
        fallback: false,
      );
      expect(strict.attempts, isEmpty);
      expect(strict.skipped.keys, [PreferredBackend.gpu]);
    });

    test('unset on Android: the CPU, nothing skipped, a declared webgpu '
        'left out', () {
      for (final declared in [null, PreferredBackend.gpu]) {
        for (final fallback in [true, false]) {
          final plan = planOnnxLoad(
            null,
            platform: 'android',
            fallback: fallback,
            declared: declared,
          );
          expect(plan.backends, [PreferredBackend.cpu], reason: '$declared');
          expect(plan.skipped, isEmpty);
        }
      }
    });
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
      // Through core's skip path: the skipped gpu loads nothing.
      expect(clients.loaded.single.loadedProviders, isEmpty);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(
        run.printed.single,
        allOf(
          startsWith('[flutter_edge_ai] WARNING: [OnnxEngine] '),
          contains('gpu was requested'),
          contains('no GPU execution provider'),
          contains('trying cpu instead'),
          contains('activeBackend'),
        ),
      );
    });

    test('npu on macOS: a warning, then WebGPU', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(deviceTypes: {0: 'WebGPU'});
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.npu,
        ),
      );
      final model = _model(run);
      expect(clients.loaded.single.loadedProviders, [onnxWebGpuProvider]);
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(
        run.printed.single,
        allOf(
          contains('npu was requested'),
          contains('no NPU'),
          contains('trying gpu -> cpu instead'),
        ),
      );
    });

    test('npu on Linux: the request named once, the skipped fallback step '
        'named as such, then the CPU', () async {
      OnnxEngine.debugPlatform = 'linux';
      final clients = _Clients();
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.npu,
        ),
      );
      expect(_model(run).activeBackend, PreferredBackend.cpu);
      expect(run.printed, hasLength(2));
      expect(
        run.printed.first,
        allOf(contains('npu was requested'), contains('trying gpu -> cpu')),
      );
      expect(
        run.printed.last,
        allOf(
          contains('gpu was requested, but'),
          contains('trying cpu instead'),
          contains('activeBackend'),
        ),
      );
    });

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

    test('a GPU load that cannot run (its probe fails) falls back to the CPU '
        'through the real client, with a warning', () async {
      OnnxEngine.debugPlatform = 'macos';
      File(
        '${tempDir.path}/fake_config.json',
      ).writeAsStringSync('{"deviceType": "WebGPU", "failProbe": true}');
      final run = await _capture(
        () => create(
          OnnxEngine(
            clientFactory: () =>
                GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
          ),
          PreferredBackend.gpu,
        ),
      );
      final model = _model(run);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(
        run.printed.single,
        allOf(
          contains(
            '[OnnxEngine] gpu backend failed, trying the next candidate',
          ),
          contains('GatherBlockQuantized'),
        ),
      );
      await model.close();
    });

    test('a probe prompt no turn could render is fatal at load: no "gpu '
        'backend failed", no CPU attempt', () async {
      OnnxEngine.debugPlatform = 'macos';
      File('${tempDir.path}/fake_config.json').writeAsStringSync(
        '{"deviceType": "WebGPU", "failRenderEverywhere": true}',
      );
      var created = 0;
      final run = await _capture(
        () => create(
          OnnxEngine(
            clientFactory: () {
              created++;
              return GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
            },
          ),
          PreferredBackend.gpu,
        ),
      );
      expect(run.error, isA<UnsupportedError>());
      expect('${run.error}', contains('Empty chat template'));
      expect(created, 1);
      expect(run.printed.where((l) => l.contains('backend failed')), isEmpty);
    });

    test('maxTokens above the config\'s context_length is refused before any '
        'load', () async {
      OnnxEngine.debugPlatform = 'macos';
      File(modelPath).writeAsStringSync('{"model": {"context_length": 512}}');
      final clients = _Clients();
      final run = await _capture(
        () => create(OnnxEngine(clientFactory: clients.call), null),
      );
      expect(
        run.error,
        isA<ArgumentError>().having(
          (e) => '${e.message}',
          'message',
          contains('context_length (512'),
        ),
      );
      expect(clients.loaded, isEmpty);
    });

    test('the CPU fallback after a failed GPU probe runs no probe', () async {
      OnnxEngine.debugPlatform = 'macos';
      // A probe that fails on every device: only the GPU attempt runs it.
      File('${tempDir.path}/fake_config.json').writeAsStringSync(
        '{"deviceType": "WebGPU", "failProbeEverywhere": true}',
      );
      final run = await _capture(
        () => create(
          OnnxEngine(
            clientFactory: () =>
                GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
          ),
          PreferredBackend.gpu,
        ),
      );
      final model = _model(run);
      expect(model.activeBackend, PreferredBackend.cpu);
      expect(
        run.printed.single,
        contains('[OnnxEngine] gpu backend failed, trying the next candidate'),
      );
      await model.close();
    });

    test('with backendFallback: false a GPU load that cannot run is a '
        'BackendInitException', () async {
      OnnxEngine.debugPlatform = 'macos';
      File(
        '${tempDir.path}/fake_config.json',
      ).writeAsStringSync('{"deviceType": "WebGPU", "failProbe": true}');
      final run = await _capture(
        () => create(
          OnnxEngine(
            clientFactory: () =>
                GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
            backendFallback: false,
          ),
          PreferredBackend.gpu,
        ),
      );
      final error = run.error! as BackendInitException;
      expect(error.attempts.single.backend, PreferredBackend.gpu);
      expect(
        '${error.attempts.single.error}',
        contains('GatherBlockQuantized'),
      );
    });

    test(
      'a skipped backend is not one of the attempts, as in litertlm',
      () async {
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
          PreferredBackend.gpu,
          PreferredBackend.cpu,
        ]);
      },
    );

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
          expect(clients.created.every((c) => c.loadCalls == 0), isTrue);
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
        expect(error.attempts.single.error, isA<UnsupportedError>());
        expect(clients.created.every((c) => c.loadCalls == 0), isTrue);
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

    void declare(String provider) => File(modelPath).writeAsStringSync('''
{"model": {"decoder": {"session_options": {"provider_options": [
  {"$provider": {}}
]}}}}''');

    test('unset, a CPU export (no provider declared), on macOS: WebGPU, as '
        'gpu', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(deviceTypes: {0: 'WebGPU'});
      final run = await _capture(
        () => create(OnnxEngine(clientFactory: clients.call), null),
      );
      final model = _model(run);
      expect(clients.loaded.single.loadedProviders, [onnxWebGpuProvider]);
      expect(model.activeBackend, PreferredBackend.gpu);
      expect(run.printed, isEmpty);
    });

    test('unset, a config declaring cpu: the CPU first', () async {
      OnnxEngine.debugPlatform = 'macos';
      declare('cpu');
      final clients = _Clients();
      final run = await _capture(
        () => create(OnnxEngine(clientFactory: clients.call), null),
      );
      expect(_model(run).activeBackend, PreferredBackend.cpu);
      expect(clients.loaded.single.loadedProviders, isEmpty);
      expect(run.printed, isEmpty);
    });

    test('unset, a config declaring QNN: npu is left out without a notice, '
        'then WebGPU', () async {
      OnnxEngine.debugPlatform = 'macos';
      declare('qnn');
      final clients = _Clients(deviceTypes: {0: 'WebGPU'});
      final run = await _capture(
        () => create(OnnxEngine(clientFactory: clients.call), null),
      );
      expect(_model(run).activeBackend, PreferredBackend.gpu);
      expect(run.printed, isEmpty);
    });

    test('Android: explicit gpu says why WebGPU is off and runs on the CPU; '
        'strict refuses it; unset is the CPU in silence', () async {
      OnnxEngine.debugPlatform = 'android';
      declare('webgpu');
      final clients = _Clients();
      final gpu = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      expect(_model(gpu).activeBackend, PreferredBackend.cpu);
      expect(
        gpu.printed.single,
        allOf(
          contains('gpu was requested, but'),
          contains('WebGPU on Android is not enabled'),
          contains('trying cpu instead'),
        ),
      );
      expect(clients.loaded.single.loadedProviders, isEmpty);

      final strict = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call, backendFallback: false),
          PreferredBackend.gpu,
        ),
      );
      final error = strict.error! as BackendInitException;
      expect(error.attempts.single.backend, PreferredBackend.gpu);
      expect(
        '${error.attempts.single.error}',
        contains('WebGPU on Android is not enabled'),
      );
      expect(clients.loaded, hasLength(1));

      final unset = await _capture(
        () => create(OnnxEngine(clientFactory: clients.call), null),
      );
      expect(_model(unset).activeBackend, PreferredBackend.cpu);
      expect(unset.printed, isEmpty);
      expect(clients.loaded.last.loadedProviders, isEmpty);
    });

    test(
      'unset on Linux: the CPU, no notice (nothing was requested)',
      () async {
        OnnxEngine.debugPlatform = 'linux';
        declare('webgpu');
        final clients = _Clients();
        final run = await _capture(
          () => create(OnnxEngine(clientFactory: clients.call), null),
        );
        expect(_model(run).activeBackend, PreferredBackend.cpu);
        expect(clients.loaded.single.loadedProviders, isEmpty);
        expect(run.printed, isEmpty);
      },
    );

    test('explicit gpu on Linux keeps the notice, then the CPU', () async {
      OnnxEngine.debugPlatform = 'linux';
      final clients = _Clients();
      final run = await _capture(
        () => create(
          OnnxEngine(clientFactory: clients.call),
          PreferredBackend.gpu,
        ),
      );
      expect(_model(run).activeBackend, PreferredBackend.cpu);
      expect(run.printed.single, contains('gpu was requested, but'));
    });

    test('unset, WebGPU failing: the CPU with one warning', () async {
      OnnxEngine.debugPlatform = 'macos';
      final clients = _Clients(failures: {0: StateError('webgpu broke')});
      final run = await _capture(
        () => create(OnnxEngine(clientFactory: clients.call), null),
      );
      expect(_model(run).activeBackend, PreferredBackend.cpu);
      expect(clients.loaded.map((c) => c.loadedProviders), [
        [onnxWebGpuProvider],
        isEmpty,
      ]);
      expect(
        run.printed.single,
        allOf(contains('gpu backend failed'), contains('webgpu broke')),
      );
    });

    test(
      'unset with backendFallback: false on Linux loads on the CPU',
      () async {
        OnnxEngine.debugPlatform = 'linux';
        final clients = _Clients();
        final run = await _capture(
          () => create(
            OnnxEngine(clientFactory: clients.call, backendFallback: false),
            null,
          ),
        );
        expect(_model(run).activeBackend, PreferredBackend.cpu);
        expect(clients.loaded.single.loadedProviders, isEmpty);
        expect(run.printed, isEmpty);
      },
    );

    test(
      'unset with backendFallback: false on macOS is one WebGPU attempt',
      () async {
        OnnxEngine.debugPlatform = 'macos';
        final clients = _Clients(failures: {0: StateError('webgpu broke')});
        final run = await _capture(
          () => create(
            OnnxEngine(clientFactory: clients.call, backendFallback: false),
            null,
          ),
        );
        final error = run.error! as BackendInitException;
        expect(error.attempts.single.backend, PreferredBackend.gpu);
        expect(clients.loaded, hasLength(1));
      },
    );

    test(
      'activationDataType has no effect: said once, release-visible',
      () async {
        OnnxEngine.debugPlatform = 'macos';
        debugResetOnnxRuntimeNotes();
        final clients = _Clients();
        Future<Object?> load() =>
            OnnxEngine(clientFactory: clients.call).createModel(
              _spec(),
              RuntimeConfig(
                maxTokens: 1024,
                modelPath: modelPath,
                preferredBackend: PreferredBackend.cpu,
                activationDataType: ActivationDataType.float16,
              ),
            );
        final first = await _capture(load);
        final second = await _capture(load);
        expect(first.error, isNull);
        expect(
          first.printed.single,
          allOf(
            startsWith('[flutter_edge_ai] WARNING: [OnnxEngine] '),
            contains('activationDataType (float16) has no effect'),
          ),
        );
        expect(second.printed, isEmpty);
      },
    );

    test(
      'unset, every backend failing: BackendInitException naming each',
      () async {
        OnnxEngine.debugPlatform = 'macos';
        final clients = _Clients(
          failures: {0: StateError('webgpu broke'), 1: StateError('cpu broke')},
        );
        final run = await _capture(
          () => create(OnnxEngine(clientFactory: clients.call), null),
        );
        final error = run.error! as BackendInitException;
        expect(error.attempts.map((a) => a.backend), [
          PreferredBackend.gpu,
          PreferredBackend.cpu,
        ]);
        expect(clients.loaded.every((c) => c.shutdownCalls == 1), isTrue);
      },
    );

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
  });
}
