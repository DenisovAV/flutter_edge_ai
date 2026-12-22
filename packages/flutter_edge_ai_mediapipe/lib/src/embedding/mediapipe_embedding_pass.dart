// The image embedding pass over Google's Image Embedder (E2 rules, design
// B1). Core builds it, hosts it on the calling isolate (Google runs each task
// on its own isolate, and its Android/JNI state lives on the root isolate),
// checks every request against what `load()` reports and closes it.

import 'dart:convert' show base64Decode;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/engine.dart';

import 'image_staging.dart';
import 'platform_io.dart'
    if (dart.library.js_interop) 'platform_web.dart'
    as platform;
import 'vision_task.dart';

/// The engine's name in core's messages and errors.
const mediaPipeEngineTag = 'MediaPipe';

/// What core hands the worker-less pass: the installed model's path.
final class MediaPipeEmbeddingConfig {
  const MediaPipeEmbeddingConfig({required this.modelPath});

  final String modelPath;
}

/// Core's factory: a top-level function, as the descriptor requires.
EmbeddingPass buildMediaPipeEmbeddingPass(MediaPipeEmbeddingConfig config) =>
    MediaPipeEmbeddingPass(modelPath: config.modelPath);

/// Embeds one image per call with Google's preprocessing.
///
/// One call at a time: `_failed`, `_task` and the recreation are unguarded
/// state that rely on core's serialised request pump (`CommonEmbeddingModel`
/// never runs two `embed` calls of one pass at once). A caller that bypassed
/// core would race them.
///
/// - An all-zero, non-finite or wrong-size vector, at the load probe or on any
///   call, is an `EmbeddingEngineException`: it never reaches an index.
/// - After a failure Google's runtime reported, the task is sticky-failed: the
///   original error surfaces on that call, and the task is closed and
///   recreated before the next one. A failed recreation is an
///   `EmbeddingLoadException`.
final class MediaPipeEmbeddingPass extends EmbeddingPass {
  MediaPipeEmbeddingPass({
    required this.modelPath,
    this.openTask = openVisionTask,
    this.staging = const platform.PlatformImageStaging(),
  });

  final String modelPath;
  final VisionTaskFactory openTask;
  final ImageStaging staging;

  VisionEmbedTask? _task;
  int? _dimension;
  bool _failed = false;
  bool _closed = false;

  /// What every pass of this engine reports: images only, JPEG and PNG.
  static final imageFormats = {EncodedMediaFormat.jpeg, EncodedMediaFormat.png};

  @override
  Future<EmbeddingPassInfo> load() async {
    final task = await _open();
    try {
      final heads = await staging.withLocation(
        base64Decode(probeImageBase64),
        'png',
        (location) => _embedFile(task, location),
      );
      _dimension = _checkedVector(heads, expectedDimension: null).length;
    } on VisionTaskFailure catch (e) {
      throw EmbeddingLoadException(
        'the probe image failed: ${e.message}',
        engine: mediaPipeEngineTag,
        nativeCode: e.statusCode,
        cause: e.cause,
      );
    } on EmbeddingEngineException catch (e) {
      throw EmbeddingLoadException(
        'the probe image failed: ${e.message}',
        engine: mediaPipeEngineTag,
        nativeCode: e.nativeCode,
        cause: e.cause,
      );
    }
    return EmbeddingPassInfo(
      dimension: _dimension!,
      modalities: const {EmbeddingModality.image},
      imageFormats: imageFormats,
      activeBackend: PreferredBackend.cpu,
    );
  }

  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) async {
    if (_closed) {
      throw const EmbeddingEngineException(
        'the embedder is closed',
        engine: mediaPipeEngineTag,
      );
    }
    final bytes = input.images.single;
    if (_failed) await _recreate();
    final task = _task!;
    final List<List<double>> heads;
    try {
      heads = await staging.withLocation(
        bytes,
        sniffEncodedMediaFormat(bytes)?.name ?? 'jpeg',
        (location) => _embedFile(task, location),
      );
    } on VisionTaskFailure catch (e) {
      _failed = true;
      throw EmbeddingEngineException(
        e.message,
        engine: mediaPipeEngineTag,
        nativeCode: e.statusCode,
        cause: e.cause,
      );
    }
    return _checkedVector(heads, expectedDimension: _dimension);
  }

  /// The task's call, with anything but Google's own failure made one, so it
  /// marks the task failed; staging errors never pass through here and keep
  /// their own type.
  Future<List<List<double>>> _embedFile(
    VisionEmbedTask task,
    String location,
  ) async {
    try {
      return await task.embedFile(location);
    } on VisionTaskFailure {
      rethrow;
    } on Object catch (e) {
      throw VisionTaskFailure('the Image Embedder failed: $e', cause: e);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final task = _task;
    _task = null;
    await task?.dispose();
  }

  Future<VisionEmbedTask> _open() async {
    try {
      return _task = await openTask(modelPath);
    } on VisionTaskFailure catch (e) {
      throw EmbeddingLoadException(
        e.message,
        engine: mediaPipeEngineTag,
        nativeCode: e.statusCode,
        cause: e.cause,
      );
    }
  }

  Future<void> _recreate() async {
    final old = _task;
    _task = null;
    try {
      await old?.dispose();
    } on Object catch (e) {
      // The failed task is being thrown away; its own close error adds
      // nothing to the call that is about to run on a new one.
      debugPrint('MediaPipe: closing the failed Image Embedder threw: $e');
    }
    final task = await _open();
    if (_closed) {
      // close() ran while the task opened and found none to dispose.
      _task = null;
      await task.dispose();
      throw const EmbeddingEngineException(
        'the embedder is closed',
        engine: mediaPipeEngineTag,
      );
    }
    _failed = false;
  }

  /// The one head's vector, or an `EmbeddingEngineException`.
  List<double> _checkedVector(
    List<List<double>> heads, {
    required int? expectedDimension,
  }) {
    if (heads.length != 1) {
      throw EmbeddingEngineException(
        'expected exactly one embedding head, got ${heads.length}',
        engine: mediaPipeEngineTag,
      );
    }
    final vector = heads.single;
    if (vector.isEmpty ||
        (expectedDimension != null && vector.length != expectedDimension)) {
      throw EmbeddingEngineException(
        'the vector has ${vector.length} values, expected '
        '${expectedDimension ?? 'more than 0'}',
        engine: mediaPipeEngineTag,
      );
    }
    var allZero = true;
    for (final v in vector) {
      if (!v.isFinite) {
        throw const EmbeddingEngineException(
          'the vector has a non-finite value',
          engine: mediaPipeEngineTag,
        );
      }
      if (v != 0) allZero = false;
    }
    if (allZero) {
      throw const EmbeddingEngineException(
        'the vector is all zeros',
        engine: mediaPipeEngineTag,
      );
    }
    return vector;
  }
}
