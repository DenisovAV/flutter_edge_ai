// ImageGenerator.generate and its types (install storage v2, PR 11; design
// 12.3; #866, approved by Sasha 2026-12-10).
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator.dart'
    show setImageGeneratorDefaults;
import 'package:flutter_edge_ai/src/image_gen/zlib_compress_web.dart' as stored;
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
      ]) {
        expect(make, throwsArgumentError);
      }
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

    test('cancel reaches the engine once, and not after the task ended '
        '(codex on PR 11)', () async {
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
    });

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
  var _closed = false;
  final _listeners = <VoidCallback>[];

  @override
  PreferredBackend get activeBackend => PreferredBackend.cpu;

  @override
  bool get isClosed => _closed;

  @override
  void addCloseListener(VoidCallback listener) => _listeners.add(listener);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final c in _pending) {
      if (!c.isCompleted) c.completeError(const ImageGenCancelledException());
    }
    for (final l in _listeners) {
      l();
    }
  }

  @override
  bool supports(ImageRequest request) => takes;

  @override
  Future<void> warmUpEngine() async => warmed++;

  @override
  ImageGenerationTask runGeneration(ImageRequest request) {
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
