// ImageGenerator.generate and its types (design
// 12.3; #866, approved by Sasha 2026-12-10).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator.dart'
    show setImageGeneratorDefaults;
import 'package:flutter_edge_ai/src/image_gen/zlib_compress_web.dart' as stored;
import 'package:flutter_edge_ai/src/lifecycle/core_closer.dart'
    show debugCoreCloseLimit;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final spec = ImageGenModelSpec(
    name: 'sd',
    files: [
      ImageGenModelFile(source: ModelSource.network('https://h/sd.gguf')),
    ],
  );

  group('TextToImageRequest', () {
    test('refuses an empty prompt and impossible numbers', () {
      for (final make in <void Function()>[
        () => TextToImageRequest(prompt: ' '),
        () => TextToImageRequest(prompt: 'a', width: 0),
        () => TextToImageRequest(prompt: 'a', steps: 0),
        () => TextToImageRequest(prompt: 'a', count: 0),
        () => TextToImageRequest(prompt: 'a', guidanceScale: -1),
        () => TextToImageRequest(prompt: 'a', guidanceScale: double.infinity),
        () => TextToImageRequest(prompt: 'a', guidanceScale: double.nan),
      ]) {
        expect(make, throwsArgumentError);
      }
    });

    test('defaults with impossible numbers are refused', () {
      // The constructor's asserts in debug builds; check() in every build.
      for (final make in <ImageGenConfig Function()>[
        () => ImageGenConfig(width: 0),
        () => ImageGenConfig(steps: 0),
        () => ImageGenConfig(guidanceScale: double.infinity),
        () => ImageGenConfig(guidanceScale: -1),
      ]) {
        expect(
          () => make().check(),
          throwsA(anyOf(isA<ArgumentError>(), isA<AssertionError>())),
        );
      }
      const ImageGenConfig(width: 8, steps: 1, guidanceScale: 0).check();
    });

    test('defaults fill only what the request leaves null', () {
      final r = TextToImageRequest(prompt: 'a cat', width: 256, seed: 7)
          .withDefaults(
            const ImageGenConfig(
              width: 512,
              height: 512,
              steps: 1,
              guidanceScale: 1,
            ),
          );
      expect(
        (r.width, r.height, r.steps, r.guidanceScale, r.seed),
        (256, 512, 1, 1.0, 7),
      );
    });
  });

  group('GeneratedImage', () {
    test('refuses pixels of another size', () {
      expect(
        () => _image(2, 2, ImagePixelFormat.rgb8, length: 11),
        throwsArgumentError,
      );
    });

    for (final format in ImagePixelFormat.values) {
      test('toPng writes a PNG of its pixels (${format.name})', () {
        final image = _image(3, 2, format);
        final png = image.toPng();
        expect(png.sublist(0, 8), [137, 80, 78, 71, 13, 10, 26, 10]);
        final header = ByteData.sublistView(png, 16, 29);
        expect((header.getUint32(0), header.getUint32(4)), (3, 2));
        expect(header.getUint8(9), format == ImagePixelFormat.rgba8 ? 6 : 2);
        // IDAT's zlib stream holds each row after a 0 filter byte.
        final idat = _chunk(png, 'IDAT');
        final raw = ZLibDecoder().convert(idat);
        final stride = 3 * format.bytesPerPixel;
        expect(raw, [
          0,
          ...image.pixels.sublist(0, stride),
          0,
          ...image.pixels.sublist(stride),
        ]);
      });
    }

    test('every chunk carries its CRC-32', () {
      final png = _image(5, 3, ImagePixelFormat.rgba8).toPng();
      final data = ByteData.sublistView(png);
      var at = 8;
      final seen = <String>[];
      while (at < png.length) {
        final length = data.getUint32(at);
        final typeAndData = png.sublist(at + 4, at + 8 + length);
        seen.add(String.fromCharCodes(typeAndData.sublist(0, 4)));
        expect(data.getUint32(at + 8 + length), _crc32(typeAndData));
        at += 12 + length;
      }
      expect(seen, ['IHDR', 'IDAT', 'IEND']);
      // IEND's CRC is a constant of the format.
      expect(png.sublist(png.length - 4), [0xAE, 0x42, 0x60, 0x82]);
    });

    test('the web\'s stored-block zlib stream inflates to its input', () {
      for (final length in [0, 1, 70000, 140001]) {
        final data = Uint8List.fromList([
          for (var i = 0; i < length; i++) i * 7 & 0xFF,
        ]);
        expect(ZLibDecoder().convert(stored.zlibCompress(data)), data);
      }
    });
  });

  group('ImageGenerator.generate', () {
    test('runs one generation at a time, in order, with progress', () async {
      final g = _FakeGenerator(spec);
      final first = g.generate(TextToImageRequest(prompt: 'one'));
      final second = g.generate(TextToImageRequest(prompt: 'two'));
      final progress = <ImageGenerationPhase>[];
      first.progress.listen((p) => progress.add(p.phase));
      await pumpEventQueue();
      expect(g.started, ['one']);

      g.finishNext();
      expect((await first.result).single.seed, 0);
      await pumpEventQueue();
      expect(g.started, ['one', 'two']);
      g.finishNext();
      await second.result;
      expect(progress, [ImageGenerationPhase.sampling]);
    });

    test('a waiting task cancelled is taken out of the queue', () async {
      final g = _FakeGenerator(spec);
      final first = g.generate(TextToImageRequest(prompt: 'one'));
      final second = g.generate(TextToImageRequest(prompt: 'two'));
      await second.cancel();
      await expectLater(
        second.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
      g.finishNext();
      await first.result;
      await pumpEventQueue();
      expect(g.started, ['one']);
    });

    test('the running task cancelled is stopped by the engine', () async {
      final g = _FakeGenerator(spec);
      final task = g.generate(TextToImageRequest(prompt: 'one'));
      await pumpEventQueue();
      await task.cancel();
      expect(g.cancelled, 1);
      await expectLater(
        task.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
    });

    test(
      'cancel reaches the engine once, and not after the task ended',
      () async {
        final g = _FakeGenerator(spec);
        final done = g.generate(TextToImageRequest(prompt: 'one'));
        await pumpEventQueue();
        g.finishNext();
        await done.result;
        await done.cancel();
        expect(g.cancelled, 0);

        final running = g.generate(TextToImageRequest(prompt: 'two'));
        await pumpEventQueue();
        await Future.wait([running.cancel(), running.cancel()]);
        await running.cancel();
        expect(g.cancelled, 1);
      },
    );

    test('cancelling the progress subscription does not stop it', () async {
      final g = _FakeGenerator(spec);
      final task = g.generate(TextToImageRequest(prompt: 'one'));
      final sub = task.progress.listen((_) {});
      await pumpEventQueue();
      await sub.cancel();
      g.finishNext();
      expect(await task.result, hasLength(1));
      expect(g.cancelled, 0);
    });

    test(
      'a close fails the waiting tasks; a closed generator refuses',
      () async {
        final g = _FakeGenerator(spec);
        g.generate(TextToImageRequest(prompt: 'one'));
        final waiting = g.generate(TextToImageRequest(prompt: 'two'));
        await g.close();
        await expectLater(
          waiting.result,
          throwsA(isA<ImageGenCancelledException>()),
        );
        expect(
          () => g.generate(TextToImageRequest(prompt: 'x')),
          throwsStateError,
        );
        await expectLater(g.warmUp(), throwsStateError);
      },
    );

    test('a kind it does not take is refused by name', () {
      final g = _FakeGenerator(spec, takes: false);
      expect(
        () => g.generate(TextToImageRequest(prompt: 'x')),
        throwsA(isA<ImageGenUnsupportedException>()),
      );
    });

    test(
      'the engine gets the request with the generator\'s defaults',
      () async {
        final g = _FakeGenerator(spec);
        setImageGeneratorDefaults(g, const ImageGenConfig(steps: 4, width: 64));
        final task = g.generate(TextToImageRequest(prompt: 'one', width: 32));
        await pumpEventQueue();
        final got = g.requests.single as TextToImageRequest;
        expect((got.steps, got.width), (4, 32));
        g.finishNext();
        await task.result;
      },
    );

    test('warmUp runs in the queue, after what was asked before', () async {
      final g = _FakeGenerator(spec);
      final task = g.generate(TextToImageRequest(prompt: 'one'));
      final warm = g.warmUp();
      await pumpEventQueue();
      expect(g.warmed, 0);
      g.finishNext();
      await task.result;
      await warm;
      expect(g.warmed, 1);
    });

    test('close cancels the running generation and waits for it, fails '
        'the waiting ones, then closes the engine once', () async {
      final g = _FakeGenerator(spec);
      final running = g.generate(TextToImageRequest(prompt: 'one'));
      final waiting = g.generate(TextToImageRequest(prompt: 'two'));
      await pumpEventQueue();
      final heard = <String>[];
      g.addCloseListener(() => heard.add('closed'));

      final first = g.close();
      final second = g.close();
      await Future.wait([first, second]);

      await expectLater(
        running.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
      await expectLater(
        waiting.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
      expect((g.cancelled, g.closeModelCalls), (1, 1));
      expect(g.doneAtCloseModel, isTrue);
      expect(g.isClosed, isTrue);
      expect(heard, ['closed']);
      expect(g.started, ['one'], reason: 'the waiting one never ran');
    });

    test(
      'a close after the app cancelled the running task cancels the '
      'engine once; a waiting task\'s progress ends with the cancel',
      () async {
        final g = _FakeGenerator(spec);
        final stuck = Completer<void>();
        g.cancelGate = stuck.future;
        final running = g.generate(TextToImageRequest(prompt: 'one'));
        final waiting = g.generate(TextToImageRequest(prompt: 'two'));
        final waitingProgress = expectLater(
          waiting.progress.toList(),
          throwsA(isA<ImageGenCancelledException>()),
        );
        await pumpEventQueue();

        final cancelling = running.cancel();
        final closing = g.close();
        stuck.complete();
        await Future.wait([cancelling, closing]);

        expect(g.cancelled, 1);
        await waitingProgress;
      },
    );

    test('a generation that closes its own generator does not wait on '
        'itself', () async {
      debugCoreCloseLimit = const Duration(seconds: 2);
      addTearDown(() => debugCoreCloseLimit = null);
      final g = _FakeGenerator(spec)..closeWhileRunning = StateError('fatal');
      final clock = Stopwatch()..start();

      await expectLater(
        g.generate(TextToImageRequest(prompt: 'x')).result,
        throwsA(
          isA<ImageGenException>().having(
            (e) => e.cause,
            'cause',
            isA<StateError>(),
          ),
        ),
      );
      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      // The engine's close is joined, not awaited: it ends right after.
      await pumpEventQueue();
      expect((g.isClosed, g.closeModelCalls), (true, 1));
    });

    test('an engine whose cancel closes its generator joins the close, '
        'never waiting on itself', () async {
      debugCoreCloseLimit = const Duration(seconds: 2);
      addTearDown(() => debugCoreCloseLimit = null);
      final g = _FakeGenerator(spec)..closeOnCancel = true;
      g.generate(TextToImageRequest(prompt: 'one')).result.ignore();
      await pumpEventQueue();
      final clock = Stopwatch()..start();

      await g.close();

      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      expect((g.isClosed, g.closeModelCalls, g.cancelled), (true, 1, 1));
    });

    test(
      'an engine whose closeModel closes its generator joins the close',
      () async {
        final g = _FakeGenerator(spec)..closeInCloseModel = true;
        final clock = Stopwatch()..start();

        await g.close();

        expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
        expect((g.isClosed, g.closeModelCalls), (true, 1));
      },
    );

    test('the app\'s cancel reaching an engine cancel that closes its '
        'generator joins that close', () async {
      final g = _FakeGenerator(spec)..closeOnCancel = true;
      final task = g.generate(TextToImageRequest(prompt: 'one'));
      task.result.ignore();
      await pumpEventQueue();
      final clock = Stopwatch()..start();

      await task.cancel();
      await pumpEventQueue();

      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      expect((g.isClosed, g.closeModelCalls, g.cancelled), (true, 1, 1));
    });

    test('a close a generation asks for before its task exists cancels '
        'that task once it does', () async {
      debugCoreCloseLimit = const Duration(seconds: 2);
      addTearDown(() => debugCoreCloseLimit = null);
      final g = _FakeGenerator(spec)..closeBeforeTask = true;
      final task = g.generate(TextToImageRequest(prompt: 'one'));
      final clock = Stopwatch()..start();

      await expectLater(
        task.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
      await pumpEventQueue();

      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      expect((g.isClosed, g.closeModelCalls, g.cancelled), (true, 1, 1));
    });

    test('a close stuck on a generation that does not stop fails the call '
        'after the limit, and ends when it does', () async {
      debugCoreCloseLimit = const Duration(milliseconds: 50);
      addTearDown(() => debugCoreCloseLimit = null);
      final g = _FakeGenerator(spec);
      final stuck = Completer<void>();
      g.cancelGate = stuck.future;
      g.generate(TextToImageRequest(prompt: 'one')).result.ignore();
      final waiting = g.generate(TextToImageRequest(prompt: 'two'));
      await pumpEventQueue();

      await expectLater(g.close(), throwsA(isA<TimeoutException>()));
      // Failed at once, not when the running one stops.
      await expectLater(
        waiting.result,
        throwsA(isA<ImageGenCancelledException>()),
      );
      expect(g.closeModelCalls, 0);
      stuck.complete();
      await g.close();
      expect(g.closeModelCalls, 1);
    });

    test('an engine\'s own error is an ImageGenException with its cause; '
        'the progress stream ends with it', () async {
      final g = _FakeGenerator(spec)..throwOnRun = StateError('worker died');
      final task = g.generate(TextToImageRequest(prompt: 'x'));
      final progressError = task.progress.toList();

      await expectLater(
        task.result,
        throwsA(
          isA<ImageGenException>().having(
            (e) => e.cause,
            'cause',
            isA<StateError>(),
          ),
        ),
      );
      await expectLater(progressError, throwsA(isA<ImageGenException>()));

      g.throwOnRun = null;
      g.throwOnWarmUp = const FormatException('no shaders');
      await expectLater(
        g.warmUp(),
        throwsA(
          isA<ImageGenException>().having(
            (e) => e.cause,
            'cause',
            isA<FormatException>(),
          ),
        ),
      );
      // A request the engine's bounds refuse stays an ArgumentError.
      g.throwOnWarmUp = null;
      g.throwOnRun = ArgumentError('too wide');
      await expectLater(
        g.generate(TextToImageRequest(prompt: 'x')).result,
        throwsArgumentError,
      );
    });

    test(
      'a result of another count is refused; the images are unmodifiable',
      () async {
        final g = _FakeGenerator(spec);
        final two = g.generate(TextToImageRequest(prompt: 'x', count: 2));
        await pumpEventQueue();
        g.finishNext();
        await expectLater(two.result, throwsA(isA<ImageGenException>()));

        final one = g.generate(TextToImageRequest(prompt: 'y'));
        await pumpEventQueue();
        g.finishNext();
        final images = await one.result;
        expect(() => images.add(images.first), throwsUnsupportedError);
      },
    );

    test('an engine error reaches the task\'s result', () async {
      final g = _FakeGenerator(spec);
      final task = g.generate(TextToImageRequest(prompt: 'one'));
      await pumpEventQueue();
      g.failNext(const ImageGenMemoryException('too big', requiredBytes: 9));
      await expectLater(
        task.result,
        throwsA(
          isA<ImageGenMemoryException>().having(
            (e) => e.requiredBytes,
            'requiredBytes',
            9,
          ),
        ),
      );
    });
  });
}

GeneratedImage _image(
  int width,
  int height,
  ImagePixelFormat format, {
  int? length,
}) => GeneratedImage(
  width: width,
  height: height,
  format: format,
  pixels: Uint8List.fromList([
    for (var i = 0; i < (length ?? width * height * format.bytesPerPixel); i++)
      i,
  ]),
  seed: 0,
  elapsed: Duration.zero,
  backend: PreferredBackend.cpu,
);

Uint8List _chunk(Uint8List png, String type) {
  final data = ByteData.sublistView(png);
  var at = 8;
  while (at < png.length) {
    final length = data.getUint32(at);
    final name = String.fromCharCodes(png.sublist(at + 4, at + 8));
    if (name == type) return png.sublist(at + 8, at + 8 + length);
    at += 12 + length;
  }
  throw StateError('no $type');
}

final class _FakeGenerator extends ImageGenerator {
  _FakeGenerator(this.spec, {this.takes = true});

  @override
  final ImageGenModelSpec spec;
  final bool takes;

  final started = <String>[];
  final requests = <ImageRequest>[];
  final _pending = <Completer<List<GeneratedImage>>>[];
  var cancelled = 0;
  var warmed = 0;
  var closeModelCalls = 0;

  /// Thrown by [runGeneration] itself, when set.
  Object? throwOnRun;

  /// Thrown by [warmUpEngine], when set.
  Object? throwOnWarmUp;

  /// When set, a generation closes its generator and fails, as an engine
  /// that gives up on its model does.
  Object? closeWhileRunning;

  /// What the engine's cancel waits for, when set.
  Future<void>? cancelGate;

  /// Whether the engine's cancel closes its generator, as one that gives up
  /// on its model does.
  var closeOnCancel = false;

  /// Whether the engine's closeModel closes its generator again.
  var closeInCloseModel = false;

  /// Whether runGeneration closes its generator before it returns its task.
  var closeBeforeTask = false;

  /// Whether every generation had ended when [closeModel] ran.
  bool? doneAtCloseModel;

  @override
  PreferredBackend get activeBackend => PreferredBackend.cpu;

  @override
  Future<void> closeModel() async {
    if (closeInCloseModel) await close();
    closeModelCalls++;
    doneAtCloseModel = _pending.every((c) => c.isCompleted);
  }

  @override
  bool supports(ImageRequest request) => takes;

  @override
  Future<void> warmUpEngine() async {
    if (throwOnWarmUp case final e?) throw e;
    warmed++;
  }

  @override
  ImageGenerationTask runGeneration(ImageRequest request) {
    if (throwOnRun case final e?) throw e;
    if (closeBeforeTask) unawaited(close());
    if (closeWhileRunning case final fatal?) {
      return ImageGenerationTask(
        progress: const Stream.empty(),
        result: () async {
          await close();
          throw fatal;
        }(),
        cancel: () async {},
      );
    }
    requests.add(request);
    started.add((request as TextToImageRequest).prompt);
    final done = Completer<List<GeneratedImage>>();
    _pending.add(done);
    final progress = StreamController<ImageGenerationProgress>()
      ..add(const ImageGenerationProgress(ImageGenerationPhase.sampling));
    unawaited(
      done.future.then((_) {}, onError: (_) {}).whenComplete(progress.close),
    );
    return ImageGenerationTask(
      progress: progress.stream,
      result: done.future,
      cancel: () async {
        cancelled++;
        if (closeOnCancel) await close();
        await cancelGate;
        if (!done.isCompleted) {
          done.completeError(const ImageGenCancelledException());
        }
      },
    );
  }

  void finishNext() => _pending.firstWhere((c) => !c.isCompleted).complete([
    _image(1, 1, ImagePixelFormat.rgb8),
  ]);

  void failNext(Object error) =>
      _pending.firstWhere((c) => !c.isCompleted).completeError(error);
}

/// CRC-32 as PNG defines it, bit by bit: independent of the encoder's table.
int _crc32(List<int> bytes) {
  var c = 0xFFFFFFFF;
  for (final b in bytes) {
    c ^= b;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1;
    }
  }
  return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
