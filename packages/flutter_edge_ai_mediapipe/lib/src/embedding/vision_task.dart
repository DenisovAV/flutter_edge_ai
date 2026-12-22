// What the embedding pass needs from Google's Image Embedder, as a seam: the
// pass is tested over a fake of it, and the real one (`openVisionTask`) is
// the only code that touches `package:mediapipe_vision`.

import 'package:mediapipe_vision/mediapipe_vision.dart'
    show
        Delegate,
        ImageEmbedder,
        ImageEmbedderOptions,
        TaskException,
        VisionImage;

import 'platform_io.dart'
    if (dart.library.js_interop) 'platform_web.dart'
    as platform;

/// A failure Google's runtime reported while creating or running a task. The
/// task is sticky-failed after one: the pass closes and recreates it.
final class VisionTaskFailure implements Exception {
  const VisionTaskFailure(this.message, {this.statusCode, this.cause});

  final String message;
  final int? statusCode;
  final Object? cause;

  @override
  String toString() => 'VisionTaskFailure: $message';
}

/// An open Google Image Embedder.
abstract interface class VisionEmbedTask {
  /// One float vector per model head of the image at [location] (a file path
  /// natively, a URL on the web), L2-normalised.
  Future<List<List<double>>> embedFile(String location);

  /// Frees Google's task. Idempotent.
  Future<void> dispose();
}

/// Opens a task over the model at [modelPath].
typedef VisionTaskFactory = Future<VisionEmbedTask> Function(String modelPath);

/// The real task: Google's `ImageEmbedder` on the CPU. A `gpu` request is
/// refused in `describe()`, so no delegate is ever chosen here.
Future<VisionEmbedTask> openVisionTask(String modelPath) async {
  final location = await platform.resolveModelLocation(modelPath);
  try {
    final task = await ImageEmbedder.create(
      ImageEmbedderOptions(
        modelPath: location,
        delegate: Delegate.cpu,
        l2Normalize: true,
      ),
    );
    return _GoogleVisionTask(
      task,
      () => platform.releaseModelLocation(modelPath, location),
    );
  } on TaskException catch (e) {
    platform.releaseModelLocation(modelPath, location);
    throw VisionTaskFailure(e.message, statusCode: e.statusCode, cause: e);
  } catch (_) {
    platform.releaseModelLocation(modelPath, location);
    rethrow;
  }
}

final class _GoogleVisionTask implements VisionEmbedTask {
  _GoogleVisionTask(this._task, this._release);

  final ImageEmbedder _task;
  final void Function() _release;
  Future<void>? _disposed;

  @override
  Future<List<List<double>>> embedFile(String location) async {
    try {
      final result = await _task.embed(VisionImage.fromFile(location));
      return [
        for (final head in result.embeddings)
          if (head.floatEmbedding case final v?)
            List<double>.of(v)
          else
            throw const VisionTaskFailure(
              'the Image Embedder returned a quantized vector',
            ),
      ];
    } on TaskException catch (e) {
      throw VisionTaskFailure(e.message, statusCode: e.statusCode, cause: e);
    }
  }

  @override
  Future<void> dispose() =>
      _disposed ??= _task.dispose().whenComplete(_release);
}

/// The probe image every load embeds once: a 16 x 16 PNG gradient.
const probeImageBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAABlklEQVR4nBXRURVEIQhFUSMYgQhGMAIRiGCEE8EIRiACEYhABCLMG7/ZrMt1jMEcyGAN9kAHNjgDBnfwBj6IQQ5q0IMxJnMikzXZE53Y5EyY3Mmb+CQmOalJzw8IUxBhCVtQwYQjIFzhCS6EkEIJLR9YzIUs1mIvdGGLs2BxF2/hi1jkoha9PrCZG9mszd7oxjZnw+Zu3sY3sclNbXp/QJmKKEvZiiqmHAXlKk9xJZRUSmn9gDENMZaxDTXMOAbGNZ7hRhhplNH2gcM8yGEd9kEPdjgHDvfwDn6IQx7q0OcD/wK/Sr4jv9hfkG/1N/x/Fx44BCQU9Pc94zIvclmXfdGLXc79j9/Lu/glLnmpS98PPOZDHuuxH/qwx3n/5ffxHv6IRz7q0e8DznTEWc521DHn+D/KdZ7jTjjplNP+gWAGEqxgBxpYcOIf/AYv8CCCDCro+EAyE0lWshNNLDn5P/MmL/Ekkkwq6fxAMQspVrELLaw49S/lFq/wIoosquj6QDMbaVazG22sOf2v8Dav8SaabKrp5geIAnAQEbP2+wAAAABJRU5ErkJggg==';
