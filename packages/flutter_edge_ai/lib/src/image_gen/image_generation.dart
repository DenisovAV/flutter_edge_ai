// The request, progress, result and error types of image generation
// (design 12.3; #866, approved by Sasha 2026-12-10).

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/image_gen/png_encoder.dart';
import 'package:meta/meta.dart' show experimental;

/// What an image generator is asked for. Only core defines kinds: a new one
/// (image to image, inpainting, …) is a new subclass, which a generator that
/// does not take it refuses by name (`ImageGenerator.supports`).
@experimental
abstract base class ImageRequest {
  const ImageRequest._();
}

/// An image from a text [prompt]. Every other field is optional: null is
/// the model's default (the generator's `ImageGenConfig`, then the
/// engine's own).
@experimental
final class TextToImageRequest extends ImageRequest {
  /// [ArgumentError] for an empty [prompt], and for a set [width], [height],
  /// [steps] or [count] below 1 or a negative [guidanceScale]. The
  /// provider's own bounds (sizes a multiple of 8, …) are its own refusals.
  TextToImageRequest({
    required this.prompt,
    this.negativePrompt,
    this.width,
    this.height,
    this.steps,
    this.guidanceScale,
    this.seed,
    this.count,
  }) : super._() {
    if (prompt.trim().isEmpty) {
      throw ArgumentError.value(prompt, 'prompt', 'is empty');
    }
    for (final (name, value) in [
      ('width', width),
      ('height', height),
      ('steps', steps),
      ('count', count),
    ]) {
      if (value != null && value < 1) {
        throw ArgumentError.value(value, name, 'must be at least 1');
      }
    }
    if (guidanceScale case final g? when g < 0 || !g.isFinite) {
      throw ArgumentError.value(
        g,
        'guidanceScale',
        'must be finite and at least 0',
      );
    }
  }

  final String prompt;
  final String? negativePrompt;
  final int? width;
  final int? height;
  final int? steps;
  final double? guidanceScale;

  /// The first image's seed; image i of [count] uses `seed + i`. Null lets
  /// the engine choose; `GeneratedImage.seed` reports the one used. On the
  /// web an `int` is exact up to 2^53: a larger seed is not the one sent.
  final int? seed;

  /// How many images; null is one.
  final int? count;

  /// This request with [defaults] where it leaves a field null.
  TextToImageRequest withDefaults(ImageGenConfig defaults) =>
      TextToImageRequest(
        prompt: prompt,
        negativePrompt: negativePrompt,
        width: width ?? defaults.width,
        height: height ?? defaults.height,
        steps: steps ?? defaults.steps,
        guidanceScale: guidanceScale ?? defaults.guidanceScale,
        seed: seed,
        count: count,
      );
}

/// A generator's defaults: applied where a request leaves a field null,
/// before the engine's own. Passed to `getActiveImageGenerator(defaults:)`;
/// a catalog variant (`ImageGenVariant`) carries its model's.
@experimental
final class ImageGenConfig {
  /// A set [width], [height] or [steps] below 1, or a [guidanceScale] that
  /// is negative or not finite, is refused: by an assert here, and with
  /// [ArgumentError] by `getActiveImageGenerator`.
  const ImageGenConfig({
    this.width,
    this.height,
    this.steps,
    this.guidanceScale,
  }) : assert(width == null || width > 0),
       assert(height == null || height > 0),
       assert(steps == null || steps > 0),
       assert(
         guidanceScale == null ||
             (guidanceScale >= 0 && guidanceScale < double.infinity),
       );

  /// Throws [ArgumentError] for a value [ImageGenConfig] refuses.
  void check() {
    for (final (name, value) in [
      ('width', width),
      ('height', height),
      ('steps', steps),
    ]) {
      if (value != null && value < 1) {
        throw ArgumentError.value(value, name, 'must be at least 1');
      }
    }
    if (guidanceScale case final g? when g < 0 || !g.isFinite) {
      throw ArgumentError.value(
        g,
        'guidanceScale',
        'must be finite and at least 0',
      );
    }
  }

  final int? width;
  final int? height;
  final int? steps;
  final double? guidanceScale;

  @override
  bool operator ==(Object other) =>
      other is ImageGenConfig &&
      other.width == width &&
      other.height == height &&
      other.steps == steps &&
      other.guidanceScale == guidanceScale;

  @override
  int get hashCode => Object.hash(width, height, steps, guidanceScale);
}

/// Where a generation is.
@experimental
enum ImageGenerationPhase { encodingPrompt, sampling, decoding }

/// One progress report: [phase], and within it [step] of [steps] (both 0
/// when the phase has no steps).
@experimental
final class ImageGenerationProgress {
  const ImageGenerationProgress(this.phase, {this.step = 0, this.steps = 0});

  final ImageGenerationPhase phase;
  final int step;
  final int steps;

  @override
  String toString() => 'ImageGenerationProgress(${phase.name}, $step/$steps)';
}

/// The layout of [GeneratedImage.pixels].
@experimental
enum ImagePixelFormat {
  /// Three bytes a pixel, row by row.
  rgb8(3),

  /// Four bytes a pixel, row by row.
  rgba8(4);

  const ImagePixelFormat(this.bytesPerPixel);

  final int bytesPerPixel;
}

/// One generated image. The same seed, backend and runtime build give the
/// same pixels on one device; across backends or devices they may differ.
@experimental
final class GeneratedImage {
  /// [ArgumentError] when [pixels] is not `width * height` pixels of
  /// [format].
  GeneratedImage({
    required this.width,
    required this.height,
    required this.format,
    required this.pixels,
    required this.seed,
    required this.elapsed,
    required this.backend,
  }) {
    if (width < 1 || height < 1) {
      throw ArgumentError('An image is at least 1x1, not ${width}x$height.');
    }
    if (pixels.length != width * height * format.bytesPerPixel) {
      throw ArgumentError.value(
        pixels.length,
        'pixels',
        'is not ${width}x$height ${format.name} pixels',
      );
    }
  }

  final int width;
  final int height;
  final ImagePixelFormat format;
  final Uint8List pixels;

  /// The seed it was made with, also when the request left it null.
  final int seed;

  /// How long its generation took.
  final Duration elapsed;

  /// Where it was made.
  final PreferredBackend backend;

  /// The image as a PNG file's bytes. Synchronous, and as long as the image
  /// is large (a 1024 × 1024 RGB image is 3 MB of pixels): for a large one,
  /// call it off the UI isolate (`Isolate.run(image.toPng)`). Natively it is
  /// zlib-compressed; on the web its data is stored uncompressed.
  Uint8List toPng() => encodePng(
    width: width,
    height: height,
    alpha: format == ImagePixelFormat.rgba8,
    pixels: pixels,
  );
}

/// A generation that runs or waits its turn (`ImageGenerator.generate`).
@experimental
final class ImageGenerationTask {
  /// For engines (their `runGeneration`) and core.
  ImageGenerationTask({
    required this.progress,
    required this.result,
    required this._cancel,
  });

  /// Its progress; single-subscription. Cancelling the subscription does
  /// not stop the generation: [cancel] does.
  final Stream<ImageGenerationProgress> progress;

  /// Its images, one per requested `count`. Fails with
  /// [ImageGenCancelledException] after [cancel] or a close of its
  /// generator.
  final Future<List<GeneratedImage>> result;

  final Future<void> Function() _cancel;

  /// Stops it, or takes it out of the queue while it waits; completes when
  /// it has stopped.
  Future<void> cancel() => _cancel();
}

/// What an image generator could not do.
@experimental
class ImageGenException implements Exception {
  const ImageGenException(this.message, {this.cause});

  final String message;

  /// What the engine threw, when that is the reason.
  final Object? cause;

  @override
  String toString() => '$runtimeType: $message';
}

/// A generation stopped by `cancel()` or a close.
@experimental
final class ImageGenCancelledException extends ImageGenException {
  const ImageGenCancelledException([
    super.message = 'The image generation was cancelled.',
  ]);
}

/// The model does not fit in the memory there is. Either figure is null
/// when the engine does not say it.
@experimental
final class ImageGenMemoryException extends ImageGenException {
  const ImageGenMemoryException(
    super.message, {
    this.requiredBytes,
    this.availableBytes,
    super.cause,
  });

  final int? requiredBytes;
  final int? availableBytes;
}

/// What cannot run here: a request kind the generator does not take, a
/// backend it does not run on, a runtime that is not bundled.
@experimental
final class ImageGenUnsupportedException extends ImageGenException {
  const ImageGenUnsupportedException(super.message, {super.cause});
}
