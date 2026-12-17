// Core's image generation role is experimental; its use draws the
// experimental_member_use warning.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_llama/src/image/image_engine.dart';
import 'package:flutter_edge_ai_llama/src/image/image_errors.dart';
import 'package:flutter_edge_ai_llama/src/image/image_host.dart';
import 'package:flutter_edge_ai_llama/src/image/llama_image_generator_provider.dart'
    show createLlamaImageGeneratorProviderForTest;
import 'package:flutter_test/flutter_test.dart';
import 'package:llamadart/llamadart.dart' as llama;

ImageGenModelSpec _spec({
  List<(String, ModelFileRole?)> files = const [
    ('sd.gguf', null),
    ('taesd.safetensors', null),
  ],
}) => ImageGenModelSpec(
  name: 'sd',
  files: [
    for (final (name, role) in files)
      ImageGenModelFile(
        source: ModelSource.network('https://models.test/$name'),
        role: role,
      ),
  ],
);

InstallationFiles _files(ImageGenModelSpec spec) =>
    // ignore: invalid_use_of_internal_member — core builds these for createModel; a test has to.
    InstallationFiles(
      installationId: 'test',
      paths: {for (final f in spec.files) f.filename: '/models/${f.filename}'},
      read: (_) async => Uint8List(0),
    );

RuntimeConfig _config([PreferredBackend? backend]) =>
    RuntimeConfig(maxTokens: 0, modelPath: '', preferredBackend: backend);

final class _FakeTask implements ImageEngineTask {
  final events_ = StreamController<llama.ImageGenerationEvent>();
  final done_ = Completer<llama.ImageGenerationCompletion>();
  var cancels = 0;

  @override
  Stream<llama.ImageGenerationEvent> get events => events_.stream;

  @override
  Future<llama.ImageGenerationCompletion> get done => done_.future;

  @override
  void cancel() {
    cancels++;
    // As llamadart: a cancel ends the task at its next check.
    if (!done_.isCompleted) {
      unawaited(events_.close());
      done_.complete(const llama.ImageGenerationCompletion.cancelled());
    }
  }

  void progress(llama.ImageGenerationPhase phase, int step, int steps) =>
      events_.add(
        llama.ImageGenerationProgressEvent(
          phase: phase,
          step: step,
          steps: steps,
          imageIndex: 0,
          imageCount: 1,
        ),
      );

  void finish(llama.ImageGenerationResult result) {
    unawaited(events_.close());
    done_.complete(llama.ImageGenerationCompletion.completed(result));
  }

  void fail(llama.LlamaException error) {
    unawaited(events_.close());
    done_.complete(llama.ImageGenerationCompletion.failed(error));
  }
}

final class _FakeEngine implements ImageEngine {
  _FakeEngine(this.backendName);

  @override
  final String backendName;

  final requests = <llama.ImageGenerationRequest>[];
  final tasks = <_FakeTask>[];

  /// What the next generate throws before it starts, once.
  Object? refuseNext;

  /// Holds generate's future open until completed.
  Completer<void>? holdGenerate;

  var warmUps = 0;
  var disposals = 0;

  /// Tasks still running when the model was freed: llamadart's dispose
  /// cancels them natively, which aborts a Flutter app on Linux.
  var cancelledByDispose = 0;

  /// What dispose throws, once freed.
  Object? disposeError;

  @override
  Future<ImageEngineTask> generate(llama.ImageGenerationRequest request) async {
    requests.add(request);
    if (holdGenerate case final hold?) await hold.future;
    if (refuseNext case final error?) {
      refuseNext = null;
      throw error;
    }
    final task = _FakeTask();
    tasks.add(task);
    return task;
  }

  @override
  Future<void> warmUp() async => warmUps++;

  @override
  Future<void> dispose() async {
    disposals++;
    for (final task in tasks) {
      if (!task.done_.isCompleted) {
        cancelledByDispose++;
        task.cancel();
      }
    }
    if (disposeError case final error?) throw error;
  }
}

/// A loader that records what it was asked and returns [engine].
final class _Loader {
  _Loader(this.engine);

  final _FakeEngine engine;
  final models = <llama.ImageGenerationModel>[];
  final params = <llama.ImageModelParams>[];
  Object? refuse;

  Future<ImageEngine> call(
    llama.ImageGenerationModel model,
    llama.ImageModelParams p,
  ) async {
    models.add(model);
    params.add(p);
    if (refuse case final error?) throw error;
    return engine;
  }
}

llama.ImageGenerationResult _result({int count = 1, int seed = 42}) =>
    llama.ImageGenerationResult(
      images: [
        for (var i = 0; i < count; i++)
          llama.GeneratedImage(
            width: 2,
            height: 1,
            channels: 3,
            pixels: Uint8List.fromList([i, 0, 0, i, 0, 0]),
          ),
      ],
      seed: seed,
      elapsed: const Duration(milliseconds: 1500),
    );

void main() {
  test('a cancel runs to the end on Linux and Windows only', () {
    expect(
      {
        for (final os in [
          'linux',
          'windows',
          'android',
          'ios',
          'macos',
          'fuchsia',
        ])
          os: cancelRunsToEndOn(os),
      },
      {
        'linux': true,
        'windows': true,
        'android': false,
        'ios': false,
        'macos': false,
        'fuchsia': false,
      },
    );
  });

  group('canHandle', () {
    test('claims GGUF and safetensors image models natively', () {
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: _Loader(_FakeEngine('CPU')).call,
        host: ImageGenHost.linuxX64,
      );
      expect(provider.canHandle(_spec()), isTrue);
      expect(
        provider.canHandle(_spec(files: [('model.SAFETENSORS', null)])),
        isTrue,
      );
      expect(provider.canHandle(_spec(files: [('model.task', null)])), isFalse);
    });

    test('claims nothing on the web, so core refuses the install', () {
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: _Loader(_FakeEngine('CPU')).call,
        host: ImageGenHost.web,
      );
      expect(provider.canHandle(_spec()), isFalse);
    });
  });

  group('backends', () {
    Future<(_Loader, Object?)> load(
      ImageGenHost host,
      PreferredBackend? backend, {
      String loaded = 'CPU',
    }) async {
      final loader = _Loader(_FakeEngine(loaded));
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: loader.call,
        host: host,
        threads: 4,
      );
      try {
        await provider.createModel(_spec(), _files(_spec()), _config(backend));
        return (loader, null);
      } catch (e) {
        return (loader, e);
      }
    }

    test('unset is llamadart\'s choice on Linux x64 only', () async {
      final (linux, _) = await load(ImageGenHost.linuxX64, null);
      expect(linux.params.single.device, llama.ComputeDevice.auto);
      expect(linux.params.single.threads, 4);
      expect(linux.params.single.checkMemory, isTrue);
      for (final host in [
        ImageGenHost.android,
        ImageGenHost.macos,
        ImageGenHost.windows,
        ImageGenHost.ios,
        ImageGenHost.other,
      ]) {
        final (loader, error) = await load(host, null);
        expect(error, isNull);
        expect(loader.params.single.device, llama.ComputeDevice.cpu);
      }
    });

    test('cpu and gpu are asked for as such', () async {
      final (cpu, _) = await load(ImageGenHost.macos, PreferredBackend.cpu);
      expect(cpu.params.single.device, llama.ComputeDevice.cpu);
      final (gpu, error) = await load(
        ImageGenHost.linuxX64,
        PreferredBackend.gpu,
        loaded: 'Vulkan0',
      );
      expect(error, isNull);
      expect(gpu.params.single.device, llama.ComputeDevice.gpu);
    });

    test('npu, and gpu where it has not run, are refused by name before the '
        'load', () async {
      final cases = [
        (ImageGenHost.linuxX64, PreferredBackend.npu, 'not an NPU'),
        (ImageGenHost.android, PreferredBackend.gpu, 'not run on Android'),
        (ImageGenHost.ios, PreferredBackend.gpu, 'not run on iOS'),
        (ImageGenHost.macos, PreferredBackend.gpu, 'not run on macOS'),
        (ImageGenHost.windows, PreferredBackend.gpu, 'not run on Windows'),
        (ImageGenHost.other, PreferredBackend.gpu, 'not run on this platform'),
      ];
      for (final (host, backend, text) in cases) {
        final (loader, error) = await load(host, backend);
        expect(
          error,
          isA<ImageGenUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains(text),
          ),
          reason: '$host $backend',
        );
        expect(loader.models, isEmpty, reason: '$host $backend');
      }
    });

    test('a GPU request llamadart loads on the CPU is refused and the model '
        'freed, never run there', () async {
      final (loader, error) = await load(
        ImageGenHost.linuxX64,
        PreferredBackend.gpu,
      );
      expect(
        error,
        isA<ImageGenUnsupportedException>().having(
          (e) => e.message,
          'message',
          contains('gpu was asked for, and llamadart loaded it on CPU'),
        ),
      );
      expect(loader.engine.disposals, 1);
    });

    test('llamadart\'s CPU name is matched in any case', () async {
      final (_, error) = await load(
        ImageGenHost.android,
        PreferredBackend.cpu,
        loaded: 'cpu',
      );
      expect(error, isNull);
    });

    test('a negative thread count is refused before the load', () async {
      final loader = _Loader(_FakeEngine('CPU'));
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: loader.call,
        host: ImageGenHost.linuxX64,
        threads: -1,
      );
      await expectLater(
        provider.createModel(_spec(), _files(_spec()), _config()),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'threads')),
      );
      expect(loader.models, isEmpty);
    });

    test('the backend refusal stands when freeing the model throws, and '
        'the failure is said in release builds', () async {
      final engine = _FakeEngine('CPU')..disposeError = StateError('busy');
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: _Loader(engine).call,
        host: ImageGenHost.linuxX64,
      );
      final printed = <String>[];
      await runZoned(
        () => expectLater(
          provider.createModel(
            _spec(),
            _files(_spec()),
            _config(PreferredBackend.gpu),
          ),
          throwsA(isA<ImageGenUnsupportedException>()),
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(engine.disposals, 1);
      expect(printed, [allOf(contains('WARNING'), contains('busy'))]);
    });

    test('a load failure keeps llamadart\'s stack', () async {
      final loader = _Loader(_FakeEngine('CPU'))
        ..refuse = llama.LlamaModelException('not an image model');
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: loader.call,
        host: ImageGenHost.linuxX64,
      );
      try {
        await provider.createModel(_spec(), _files(_spec()), _config());
        fail('the load should fail');
      } on ImageGenException catch (_, st) {
        expect(st.toString(), contains('_Loader.call'));
      }
    });

    test('reports where it runs', () async {
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: _Loader(_FakeEngine('Vulkan0')).call,
        host: ImageGenHost.linuxX64,
      );
      final generator = await provider.createModel(
        _spec(),
        _files(_spec()),
        _config(),
      );
      expect(generator.activeBackend, PreferredBackend.gpu);
      expect(generator.activeDevice, 'Vulkan0');
      await generator.close();
    });
  });

  group('files', () {
    Future<llama.ImageGenerationModel> modelOf(ImageGenModelSpec spec) async {
      final loader = _Loader(_FakeEngine('CPU'));
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: loader.call,
        host: ImageGenHost.linuxX64,
      );
      await provider.createModel(spec, _files(spec), _config());
      return loader.models.single;
    }

    test('the first file is the model, the others its components, roles '
        'read from the files when none is recorded', () async {
      final model = await modelOf(_spec());
      expect(model.source.path, '/models/sd.gguf');
      expect(model.role, isNull);
      expect(model.components.single.source.path, '/models/taesd.safetensors');
      expect(model.components.single.role, isNull);
    });

    test('a recorded role is passed as llamadart\'s', () async {
      final model = await modelOf(
        _spec(
          files: [
            ('sd.gguf', const ModelFileRole('checkpoint')),
            ('taesd.safetensors', const ModelFileRole('taesd')),
          ],
        ),
      );
      expect(model.role, llama.ImageModelRole.checkpoint);
      expect(model.components.single.role, llama.ImageModelRole.taesd);
    });

    test('a role llamadart does not know is refused by name', () async {
      final loader = _Loader(_FakeEngine('CPU'));
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: loader.call,
        host: ImageGenHost.linuxX64,
      );
      final spec = _spec(files: [('sd.gguf', const ModelFileRole('model'))]);
      await expectLater(
        provider.createModel(spec, _files(spec), _config()),
        throwsA(
          isA<ImageGenUnsupportedException>().having(
            (e) => e.message,
            'message',
            allOf(contains('no role "model"'), contains('taesd')),
          ),
        ),
      );
      expect(loader.models, isEmpty);
    });
  });

  group('generation', () {
    late _FakeEngine engine;
    late ImageGenerator generator;

    setUp(() async {
      engine = _FakeEngine('CPU');
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: _Loader(engine).call,
        host: ImageGenHost.linuxX64,
      );
      generator = await provider.createModel(
        _spec(),
        _files(_spec()),
        _config(),
      );
    });

    tearDown(() => generator.close());

    Future<_FakeTask> started(int index) async {
      while (engine.tasks.length <= index) {
        await Future<void>.delayed(Duration.zero);
      }
      return engine.tasks[index];
    }

    test('passes the request, reports progress and returns the images, '
        'image i made with seed + i', () async {
      final task = generator.generate(
        TextToImageRequest(
          prompt: 'a red fox',
          width: 64,
          height: 64,
          steps: 2,
          guidanceScale: 1.5,
          seed: 42,
          count: 2,
        ),
      );
      final progress = <ImageGenerationProgress>[];
      task.progress.listen(progress.add);
      final running = await started(0);
      final request = engine.requests.single;
      expect(request.prompt, 'a red fox');
      expect(request.negativePrompt, '');
      expect(
        (
          request.width,
          request.height,
          request.steps,
          request.guidanceScale,
          request.seed,
          request.count,
        ),
        (64, 64, 2, 1.5, 42, 2),
      );
      running
        ..progress(llama.ImageGenerationPhase.loading, 0, 0)
        ..progress(llama.ImageGenerationPhase.encodingPrompt, 0, 0)
        ..progress(llama.ImageGenerationPhase.sampling, 1, 2)
        ..progress(llama.ImageGenerationPhase.decoding, 0, 0)
        ..finish(_result(count: 2, seed: 42));
      final images = await task.result;
      expect(
        [for (final p in progress) '${p.phase.name} ${p.step}/${p.steps}'],
        ['encodingPrompt 0/0', 'sampling 1/2', 'decoding 0/0'],
      );
      expect([for (final i in images) i.seed], [42, 43]);
      expect(images.first.format, ImagePixelFormat.rgb8);
      expect(images.first.backend, PreferredBackend.cpu);
      expect(images.first.elapsed, const Duration(milliseconds: 1500));
      expect(images[1].pixels.first, 1);
    });

    test('cancelling a generation stops it, and the next one runs on the '
        'same generator', () async {
      final first = generator.generate(TextToImageRequest(prompt: 'one'));
      final running = await started(0);
      await first.cancel();
      expect(running.cancels, 1);
      await expectLater(
        first.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
      final second = generator.generate(TextToImageRequest(prompt: 'two'));
      (await started(1)).finish(_result());
      expect(await second.result, hasLength(1));
      expect(engine.requests.map((r) => r.prompt), ['one', 'two']);
    });

    test('a cancel before llamadart has started the task reaches it once it '
        'has', () async {
      engine.holdGenerate = Completer<void>();
      final task = generator.generate(TextToImageRequest(prompt: 'early'));
      while (engine.requests.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      final cancelled = task.cancel();
      engine.holdGenerate!.complete();
      await cancelled;
      expect(engine.tasks.single.cancels, 1);
      await expectLater(
        task.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
    });

    test('a request out of llamadart\'s bounds is an ArgumentError, a failed '
        'run an ImageGenException with its cause', () async {
      engine.refuseNext = llama.LlamaImageGenerationException(
        'width must be a multiple of 8',
      );
      final refused = generator.generate(
        TextToImageRequest(prompt: 'x', width: 65),
      );
      await expectLater(
        refused.result,
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('multiple of 8'),
          ),
        ),
      );
      final failing = generator.generate(TextToImageRequest(prompt: 'y'));
      final cause = llama.LlamaInferenceException('out of memory');
      (await started(0)).fail(cause);
      await expectLater(
        failing.result,
        throwsA(
          isA<ImageGenException>()
              .having((e) => e.cause, 'cause', same(cause))
              .having((e) => e, 'type', isNot(isA<ImageGenMemoryException>())),
        ),
      );
    });

    test('warmUp reaches llamadart; close frees the model once', () async {
      await generator.warmUp();
      expect(engine.warmUps, 1);
      await generator.close();
      await generator.close();
      expect(engine.disposals, 1);
    });
  });

  group('a cancel in a Flutter app on Linux', () {
    late _FakeEngine engine;
    late ImageGenerator generator;

    setUp(() async {
      engine = _FakeEngine('Vulkan0');
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: _Loader(engine).call,
        host: ImageGenHost.linuxX64,
        cancelRunsToEnd: true,
      );
      generator = await provider.createModel(
        _spec(),
        _files(_spec()),
        _config(),
      );
    });

    tearDown(() async {
      for (final task in engine.tasks) {
        if (!task.done_.isCompleted) task.finish(_result());
      }
      await generator.close();
      expect(
        engine.cancelledByDispose,
        0,
        reason: 'the model was freed under a running image',
      );
    });

    Future<_FakeTask> started(int index) async {
      while (engine.tasks.length <= index) {
        await Future<void>.delayed(Duration.zero);
      }
      return engine.tasks[index];
    }

    test('lets the image finish, discards it and ends the task cancelled; '
        'the next one runs', () async {
      final first = generator.generate(TextToImageRequest(prompt: 'one'));
      final progress = <ImageGenerationPhase>[];
      first.progress.listen((p) => progress.add(p.phase), onError: (_) {});
      final running = await started(0);
      running.progress(llama.ImageGenerationPhase.sampling, 0, 1);
      await Future<void>.delayed(Duration.zero);
      var cancelReturned = false;
      final cancel = first.cancel().then((_) => cancelReturned = true);
      await Future<void>.delayed(Duration.zero);
      running.progress(llama.ImageGenerationPhase.decoding, 0, 1);
      await Future<void>.delayed(Duration.zero);
      expect(running.cancels, 0, reason: 'llamadart is never stopped');
      expect(cancelReturned, isFalse, reason: 'the image is still running');
      running.finish(_result());
      await cancel;
      await expectLater(
        first.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
      expect(progress, [ImageGenerationPhase.sampling]);
      final second = generator.generate(TextToImageRequest(prompt: 'two'));
      (await started(1)).finish(_result());
      expect(await second.result, hasLength(1));
    });

    test('a cancel before llamadart has started the task does not stop it '
        'either', () async {
      engine.holdGenerate = Completer<void>();
      final task = generator.generate(TextToImageRequest(prompt: 'early'));
      while (engine.requests.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      final cancelled = task.cancel();
      engine.holdGenerate!.complete();
      final running = await started(0);
      running.finish(_result());
      await cancelled;
      expect(running.cancels, 0);
      await expectLater(
        task.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
    });

    test('a close during an image frees the model only after the image '
        'ends, without stopping llamadart', () async {
      final task = generator.generate(TextToImageRequest(prompt: 'x'));
      unawaited(task.result.then((_) {}, onError: (_) {}));
      final running = await started(0);
      final closed = generator.close();
      await Future<void>.delayed(Duration.zero);
      expect(engine.disposals, 0);
      running.finish(_result());
      await closed;
      expect((running.cancels, engine.disposals), (0, 1));
      expect(engine.cancelledByDispose, 0);
    });

    test('a run that fails after the cancel still ends cancelled, and says '
        'so in release builds', () async {
      final printed = <String>[];
      final task = runZoned(
        () => generator.generate(TextToImageRequest(prompt: 'x')),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      final running = await started(0);
      final cancelled = task.cancel();
      running.fail(llama.LlamaInferenceException('boom'));
      await cancelled;
      expect(printed, [
        allOf(contains('WARNING'), contains('cancelled'), contains('boom')),
      ]);
      await expectLater(
        task.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
    });
  });

  group('errors', () {
    test('the memory refusal carries both figures', () {
      final refusal = llama.LlamaImageMemoryException(
        'The image model needs about 2.86 GiB',
        requiredBytes: 3070000000,
        availableBytes: 2800000000,
        weightBytes: 2023745376,
        source: 'MemAvailable',
      );
      expect(
        imageGenError(refusal),
        isA<ImageGenMemoryException>()
            .having((e) => e.requiredBytes, 'requiredBytes', 3070000000)
            .having((e) => e.availableBytes, 'availableBytes', 2800000000)
            .having((e) => e.cause, 'cause', same(refusal)),
      );
    });

    test('another load or generation running is an ImageGenException, not a '
        'cancel', () {
      final error = imageGenError(
        llama.LlamaStateException('Another image generation is running.'),
      );
      expect(error, isA<ImageGenException>());
      expect(error, isNot(isA<ImageGenCancelledException>()));
    });

    test('another model error is not a memory refusal', () {
      final error = imageGenError(
        llama.LlamaModelException('The main file is not an image model.'),
      );
      expect(error, isA<ImageGenException>());
      expect(error, isNot(isA<ImageGenMemoryException>()));
    });

    test('what does not run here is unsupported, from the load too', () async {
      final loader = _Loader(_FakeEngine('CPU'))
        ..refuse = llama.LlamaUnsupportedException(
          'stable_diffusion runtime on android-arm64 requires Armv8.2 '
          'dot-product and fp16 (asimddp, fphp, asimdhp), which this CPU '
          'does not report on every core in /proc/cpuinfo.',
        );
      final provider = createLlamaImageGeneratorProviderForTest(
        loader: loader.call,
        host: ImageGenHost.android,
      );
      await expectLater(
        provider.createModel(_spec(), _files(_spec()), _config()),
        throwsA(
          isA<ImageGenUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains('Armv8.2'),
          ),
        ),
      );
    });
  });
}
