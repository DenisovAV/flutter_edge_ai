// Where an EmbeddingEngineConfig runs: the bundle's own NPU stamp decides,
// and nothing moves to another backend on its own.
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:litertlm_dart/src/ffi/native_asset_dir.dart'
    show liteRtLmOutsideFlutter;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

/// The host [abi], for the NPU placements: its NPU stack is in the build and
/// the device reaches it unless [stackMissing] or [unreachableBecause] says
/// otherwise.
class _Host extends EngineHost implements LiteRtLmNpuHost {
  const _Host(
    this.abiName, {
    this.stackMissing = false,
    this.unreachableBecause,
  });
  final String abiName;

  final bool stackMissing;
  final String? unreachableBecause;

  @override
  String get abi => abiName;

  @override
  String get operatingSystem => abiName.split('_').first;

  @override
  LiteRtLmNpuHost npuHost(NpuPlatform? platform) => this;

  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async => stackMissing
      ? const NpuStackCheck.missing('the build does not bundle it')
      : const NpuStackCheck.bundled();

  @override
  String? unreachable(NpuStack vendor) => unreachableBecause;

  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async =>
      '/prepared/${vendor.name}';
}

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('eg2_config');
    debugEngineHost = const EngineHost();
  });
  tearDown(() {
    debugEngineHost = null;
    dir.deleteSync(recursive: true);
  });

  String write(String name, Uint8List bytes) =>
      (File('${dir.path}/$name')..writeAsBytesSync(bytes)).path;

  // A dispatch directory that holds Apple's Core AI dispatch, as a prepared
  // one must (the placement checks the file is there).
  String coreAiDispatchDir() {
    final d = Directory('${dir.path}/coreai')..createSync(recursive: true);
    File('${d.path}/libLiteRtDispatch_AppleCoreAI.dylib').writeAsBytesSync([0]);
    return d.path;
  }

  EmbeddingEngineConfig config(
    String path, {
    Backend? backend,
    Backend? vision,
    Backend? audio,
  }) => EmbeddingEngineConfig(
    modelPath: path,
    cacheDir: dir.path,
    backend: backend,
    visionBackend: vision,
    audioBackend: audio,
  );

  test('natively a config without a cacheDir is an ArgumentError naming '
      'cacheDir', () async {
    final path = write('g.litertlm', eg2Container());

    await expectLater(
      embedderConfigFor(EmbeddingEngineConfig(modelPath: path)),
      throwsA(
        isA<ArgumentError>()
            .having((e) => e.name, 'name', 'cacheDir')
            .having((e) => e.message, 'message', contains('required natively')),
      ),
    );
  });

  test(
    'the generic bundle runs on the CPU; on the NPU it is refused',
    () async {
      final path = write('g.litertlm', eg2Container(vision: true, audio: true));
      final placed = await embedderConfigFor(
        config(path, vision: const Backend.cpu(), audio: const Backend.cpu()),
      );
      expect(placed.npuTarget, isNull);
      expect(placed.gpu, isFalse);
      expect(placed.declaredMedia, {
        EmbedderModality.image,
        EmbedderModality.audio,
      });
      // Beside a CPU text tower every tower is on the CPU already.
      expect(placed.audioTowerOnCpu, isFalse);
      expect(
        placed.visionTowerOnCpu,
        isFalse,
        reason: 'beside a CPU text tower',
      );
      await expectLater(
        embedderConfigFor(config(path, backend: Backend.npu())),
        throwsA(isA<EmbedderLoadException>()),
      );
    },
  );

  test('the GPU: taken for a bundle measured on this host, refused for any '
      'other and off the measured hosts; never moved to the CPU', () async {
    final abi = '${Abi.current()}';
    final measured = liteRtLmEmbeddingGpuMeasured[abi] ?? const {};
    for (final (bundle, bytes) in [
      (LiteRtLmEg2Bundle.text270m, eg2Container()),
      (LiteRtLmEg2Bundle.textVision440m, eg2Container(vision: true)),
      (
        LiteRtLmEg2Bundle.textVisionAudio740m,
        eg2Container(vision: true, audio: true),
      ),
    ]) {
      final path = write('${bundle.name}.litertlm', bytes);
      final placing = embedderConfigFor(
        config(path, backend: const Backend.gpu()),
      );
      if (liteRtLmEmbeddingGpuAbis.contains(abi) &&
          !liteRtLmEmbeddingGpuRefusedAbis.contains(abi) &&
          measured.contains(bundle)) {
        final placed = await placing;
        expect(placed.gpu, isTrue, reason: bundle.label);
        expect(placed.visionTowerOnCpu, bundle != LiteRtLmEg2Bundle.text270m);
      } else {
        await expectLater(
          placing,
          throwsA(isA<EmbedderLoadException>()),
          reason: '${bundle.label} on $abi',
        );
      }
    }
  });

  test('activationDataType: int16 and int8 refused on the GPU (they ran as '
      'float16), floats taken; off the GPU every type is said to have no '
      'effect and passes', () async {
    final path = write('g.litertlm', eg2Container());
    for (final type in ActivationDataType.values) {
      final placing = embedderConfigFor(
        EmbeddingEngineConfig(
          modelPath: path,
          cacheDir: dir.path,
          backend: const Backend.gpu(),
          activationDataType: type,
        ),
      );
      if (type == ActivationDataType.int16 || type == ActivationDataType.int8) {
        await expectLater(
          placing,
          throwsA(
            isA<ArgumentError>().having(
              (e) => '${e.message}',
              'message',
              contains('runs it at float16'),
            ),
          ),
          reason: type.name,
        );
      } else {
        expect((await placing).activationDataType, isNotNull);
      }
      final cpu = await embedderConfigFor(
        EmbeddingEngineConfig(
          modelPath: path,
          cacheDir: dir.path,
          activationDataType: type,
        ),
      );
      expect(cpu.gpu, isFalse);
    }
  }, skip: '${Abi.current()}' == 'macos_arm64' ? null : 'measured on Metal');

  test(
    'images on a bundle without a vision tower are refused on the GPU',
    () async {
      final abi = '${Abi.current()}';
      if (!(liteRtLmEmbeddingGpuMeasured[abi] ?? const {}).contains(
        LiteRtLmEg2Bundle.text270m,
      )) {
        return;
      }
      final path = write('t.litertlm', eg2Container());
      await expectLater(
        embedderConfigFor(
          config(
            path,
            backend: const Backend.gpu(),
            vision: const Backend.cpu(),
          ),
        ),
        throwsA(isA<EmbedderLoadException>()),
      );
    },
  );

  test('an unreadable file is a load failure', () async {
    final path = write('junk.litertlm', Uint8List.fromList([1, 2, 3]));
    await expectLater(
      embedderConfigFor(config(path)),
      throwsA(isA<EmbedderLoadException>()),
    );
  });

  test('an NPU bundle of a vendor this host does not run is refused, a '
      'prepared directory notwithstanding', () async {
    final path = write(
      'intel.litertlm',
      eg2Container(textStamp: ('IntelOpenVINO', 'PTL')),
    );
    debugEngineHost = const _Host('android_arm64');
    await expectLater(
      embedderConfigFor(config(path, backend: Backend.npu(dispatchDir: '/x'))),
      throwsA(isA<EmbedderLoadException>()),
    );
  });

  test('an NVIDIA TensorRT-RTX EmbeddingGemma 2 bundle is refused as '
      'unmeasured on the host that runs that vendor; an Apple Core AI one is '
      'not', () async {
    final nvidia = write(
      'NVIDIA.litertlm',
      eg2Container(textStamp: ('NVIDIA', 'tensorrt-rtx')),
    );
    debugEngineHost = const _Host('windows_x64');
    await expectLater(
      embedderConfigFor(
        config(nvidia, backend: Backend.npu(dispatchDir: '/ready')),
      ),
      throwsA(
        isA<EmbedderLoadException>().having(
          (e) => '$e',
          'message',
          contains(
            'EmbeddingGemma 2 on the NVIDIA TensorRT-RTX NPU has not been run',
          ),
        ),
      ),
    );
    final apple = write(
      'Apple.litertlm',
      eg2Container(textStamp: ('Apple', 'APPLE_SILICON')),
    );
    debugEngineHost = const _Host('macos_arm64');
    final placed = await embedderConfigFor(
      config(apple, backend: Backend.npu(dispatchDir: coreAiDispatchDir())),
    );
    expect(placed.npuTarget, isNotNull);
  });

  test('the Apple Core AI 740m: its vision and audio towers, declared for the '
      'NPU alone, run on the NPU with the text tower (never named cpu); a CPU '
      'tower is refused', () async {
    debugEngineHost = const _Host('macos_arm64');
    final path = write(
      'coreai.litertlm',
      eg2Container(
        textStamp: ('Apple', 'APPLE_SILICON'),
        vision: true,
        visionStamp: ('Apple', 'APPLE_SILICON'),
        visionConstraint: 'npu',
        audio: true,
        audioStamp: ('Apple', 'APPLE_SILICON'),
        audioConstraint: 'npu',
      ),
    );
    final placed = await embedderConfigFor(
      config(
        path,
        backend: Backend.npu(dispatchDir: coreAiDispatchDir()),
        vision: Backend.npu(),
        audio: Backend.npu(),
      ),
    );
    expect(placed.audioTowerOnCpu, isFalse);
    expect(placed.audioTowerOnNpu, isTrue);
    expect(placed.visionTowerOnCpu, isFalse);
    expect(placed.declaredMedia, {
      EmbedderModality.image,
      EmbedderModality.audio,
    });
    // Undeclared audio stays on the NPU too: a cpu name fails create.
    final textOnly = await embedderConfigFor(
      config(path, backend: Backend.npu(dispatchDir: coreAiDispatchDir())),
    );
    expect(textOnly.audioTowerOnNpu, isTrue);
    expect(textOnly.audioTowerOnCpu, isFalse);
    await expectLater(
      embedderConfigFor(
        config(
          path,
          backend: Backend.npu(dispatchDir: coreAiDispatchDir()),
          audio: const Backend.cpu(),
        ),
      ),
      throwsA(
        isA<EmbedderLoadException>().having(
          (e) => e.message,
          'message',
          contains('audio tower runs on the NPU only'),
        ),
      ),
    );
  });

  test('an audio tower that allows the CPU stays on the CPU beside an NPU '
      'text tower, whatever its stamp: only a declared npu-alone constraint '
      'keeps it on the NPU', () async {
    debugEngineHost = const _Host('macos_arm64');
    for (final constraint in [null, 'cpu', 'cpu,npu', 'cpu,gpu']) {
      final path = write(
        'a$constraint.litertlm',
        eg2Container(
          textStamp: ('Apple', 'APPLE_SILICON'),
          audio: true,
          audioConstraint: constraint,
        ),
      );
      final placed = await embedderConfigFor(
        config(path, backend: Backend.npu(dispatchDir: coreAiDispatchDir())),
      );
      expect(placed.audioTowerOnCpu, isTrue, reason: '$constraint');
      expect(placed.audioTowerOnNpu, isFalse, reason: '$constraint');
      await expectLater(
        embedderConfigFor(
          config(
            path,
            backend: Backend.npu(dispatchDir: coreAiDispatchDir()),
            audio: Backend.npu(),
          ),
        ),
        throwsA(
          isA<EmbedderLoadException>().having(
            (e) => e.message,
            'message',
            contains('audio tower runs on the CPU only'),
          ),
        ),
        reason: '$constraint',
      );
    }
  });

  test(
    'the vision tower on the GPU beside a GPU text tower: taken on macOS '
    'arm64, where it ran; refused on the other GPU hosts, naming them',
    () async {
      final path = write(
        '740m.litertlm',
        eg2Container(vision: true, audio: true),
      );
      debugEngineHost = const _Host('macos_arm64');
      final placed = await embedderConfigFor(
        config(path, backend: const Backend.gpu(), vision: const Backend.gpu()),
      );
      expect(placed.gpu, isTrue);
      expect(placed.visionTowerOnCpu, isFalse);
      expect(placed.audioTowerOnCpu, isTrue);
      // Asked on the CPU, it stays there.
      final onCpu = await embedderConfigFor(
        config(path, backend: const Backend.gpu(), vision: const Backend.cpu()),
      );
      expect(onCpu.visionTowerOnCpu, isTrue);
      debugEngineHost = const _Host('linux_x64');
      await expectLater(
        embedderConfigFor(
          config(
            path,
            backend: const Backend.gpu(),
            vision: const Backend.gpu(),
          ),
        ),
        throwsA(
          isA<EmbedderLoadException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('vision tower runs on the CPU beside a GPU text tower'),
              contains('macos_arm64 only, and this is linux_x64'),
            ),
          ),
        ),
      );
    },
  );

  test(
    'a prepared directory does not skip the stack and device checks',
    () async {
      final path = write(
        'q.litertlm',
        eg2Container(textStamp: ('Qualcomm', 'SM8650')),
      );
      for (final host in [
        const _Host('android_arm64', stackMissing: true),
        const _Host('android_arm64', unreachableBecause: 'no FastRPC here'),
      ]) {
        debugEngineHost = host;
        await expectLater(
          embedderConfigFor(
            config(path, backend: Backend.npu(dispatchDir: '/ready')),
          ),
          throwsA(isA<EmbedderLoadException>()),
          reason: '${host.stackMissing} ${host.unreachableBecause}',
        );
      }
    },
  );

  test('the request: nothing to embed, or images or audio the engine was not '
      'loaded for, are ArgumentErrors', () {
    void check({bool text = false, bool images = false, bool audio = false}) =>
        checkEmbeddingRequest(
          const [],
          modalities: {EmbedderModality.text},
          hasText: text,
          hasImages: images,
          hasAudio: audio,
        );
    check(text: true);
    expect(() => check(), throwsArgumentError);
    expect(() => check(text: true, images: true), throwsArgumentError);
    expect(() => check(text: true, audio: true), throwsArgumentError);
  });

  test('a per-SoC bundle runs on its NPU only, with a prepared directory '
      'used as it is', () async {
    debugEngineHost = const _Host('android_arm64');
    final path = write(
      'q.litertlm',
      eg2Container(textStamp: ('Qualcomm', 'SM8650')),
    );
    await expectLater(
      embedderConfigFor(config(path)),
      throwsA(isA<EmbedderLoadException>()),
    );
    final placed = await embedderConfigFor(
      config(path, backend: Backend.npu(dispatchDir: '/ready')),
    );
    expect(placed.npuTarget?.soc, 'SM8650');
    expect(placed.npuDispatchDir, '/ready');
    expect(placed.declaredMedia, isEmpty);
  });

  test('a CPU thread count reaches the embedder', () async {
    final path = write('g.litertlm', eg2Container());
    final placed = await embedderConfigFor(
      config(path, backend: const Backend.cpu(threadCount: 2)),
    );
    expect(placed.numThreads, 2);
  });

  test('a CPU thread count below 1 is an ArgumentError', () async {
    final path = write('g.litertlm', eg2Container());
    for (final count in [0, -1]) {
      await expectLater(
        embedderConfigFor(
          config(path, backend: Backend.cpu(threadCount: count)),
        ),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'threadCount'),
        ),
      );
    }
  });

  test('beside an NPU text tower the audio tower is named cpu; the vision '
      'tower runs with the text', () async {
    debugEngineHost = const _Host('android_arm64');
    final path = write(
      'q.litertlm',
      eg2Container(
        textStamp: ('Qualcomm', 'SM8850'),
        vision: true,
        visionStamp: ('Qualcomm', 'SM8850'),
        audio: true,
      ),
    );
    final placed = await embedderConfigFor(
      config(
        path,
        backend: Backend.npu(dispatchDir: '/ready'),
        vision: Backend.npu(),
        audio: const Backend.cpu(),
      ),
    );
    expect(placed.audioTowerOnCpu, isTrue);
    expect(placed.visionTowerOnCpu, isFalse);
  });

  test('a tower asked onto a backend it does not run on is refused, not '
      'moved: audio on the CPU only, vision with an NPU text tower or on the '
      'CPU', () async {
    final generic = write(
      'g.litertlm',
      eg2Container(vision: true, audio: true),
    );
    for (final (vision, audio, what) in [
      (null, const Backend.gpu(), 'audio tower runs on the CPU only'),
      (null, Backend.npu(), 'audio tower runs on the CPU only'),
      (const Backend.gpu(), null, 'vision tower runs on the CPU beside a CPU'),
      (Backend.npu(), null, 'vision tower runs on the CPU beside a CPU'),
    ]) {
      await expectLater(
        embedderConfigFor(config(generic, vision: vision, audio: audio)),
        throwsA(
          isA<EmbedderLoadException>().having(
            (e) => e.message,
            'message',
            contains(what),
          ),
        ),
        reason: 'vision $vision, audio $audio',
      );
    }
    debugEngineHost = const _Host('android_arm64');
    final npu = write(
      'q.litertlm',
      eg2Container(
        textStamp: ('Qualcomm', 'SM8850'),
        vision: true,
        visionStamp: ('Qualcomm', 'SM8850'),
      ),
    );
    await expectLater(
      embedderConfigFor(
        config(
          npu,
          backend: Backend.npu(dispatchDir: '/ready'),
          vision: const Backend.cpu(),
        ),
      ),
      throwsA(
        isA<EmbedderLoadException>().having(
          (e) => e.message,
          'message',
          contains('vision tower runs on the NPU beside a NPU'),
        ),
      ),
    );
  });

  test(
    'the GPU off the measured hosts is refused, not run on the CPU',
    () async {
      debugEngineHost = const _Host('android_arm64');
      final path = write('t.litertlm', eg2Container());
      await expectLater(
        embedderConfigFor(config(path, backend: const Backend.gpu())),
        throwsA(
          isA<EmbedderLoadException>().having(
            (e) => e.message,
            'message',
            contains('and this is android_arm64'),
          ),
        ),
      );
    },
  );

  test('dart test is a plain Dart program, and there EmbeddingGemma 2 is '
      'placed on the GPU and on the NPU of a per-SoC bundle: a re-added '
      'plain-Dart refusal fails here', () async {
    expect(liteRtLmOutsideFlutter, isTrue);
    final generic = write('g.litertlm', eg2Container());
    final npu = write(
      'n.litertlm',
      eg2Container(textStamp: ('Qualcomm', 'SM8650')),
    );
    for (final abi in ['macos_arm64', 'linux_x64', 'windows_x64']) {
      debugEngineHost = _Host(abi);
      final c = await embedderConfigFor(
        config(generic, backend: const Backend.gpu()),
      );
      expect(c.gpu, isTrue, reason: abi);
    }
    debugEngineHost = const _Host('linux_arm64');
    final c = await embedderConfigFor(config(npu, backend: Backend.npu()));
    expect(c.npuDispatchDir, '/prepared/qualcomm');
  });

  test('minVisionTokensPerImage: not negative, not above the budget or the '
      'largest one, and the config hands it on', () async {
    expect(
      () => EmbeddingEngineConfig(
        modelPath: '/m.litertlm',
        minVisionTokensPerImage: -1,
      ),
      throwsArgumentError,
    );
    expect(
      EmbeddingEngineConfig(
        modelPath: '/m.litertlm',
        minVisionTokensPerImage: 0,
      ).minVisionTokensPerImage,
      0,
    );
    expect(
      () => EmbeddingEngineConfig(
        modelPath: '/m.litertlm',
        visionTokensPerImage: 70,
        minVisionTokensPerImage: 140,
      ),
      throwsArgumentError,
    );
    expect(
      () => EmbeddingEngineConfig(
        modelPath: '/m.litertlm',
        minVisionTokensPerImage: 200,
      ),
      throwsArgumentError,
    );
    final cfg = await embedderConfigFor(
      EmbeddingEngineConfig(
        modelPath: write('eg2.litertlm', litertlmContainer(const [])),
        cacheDir: dir.path,
        visionTokensPerImage: 140,
        minVisionTokensPerImage: 70,
      ),
    );
    expect(cfg.npuTarget, isNull);
    expect(cfg.gpu, isFalse);
    expect(cfg.minVisionTokensPerImage, 70);
  });
}
