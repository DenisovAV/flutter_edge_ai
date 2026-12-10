// The imageGen role's runtime (design 12.3; #866, approved by Sasha
// 2026-12-10): an ImageGenerator a provider builds from an image generation
// model's files. Core queues its generations; the engine runs one at a time.

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/image_gen/image_generation.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show ImageGenModelSpec;
import 'package:meta/meta.dart' show experimental, nonVirtual, protected;

/// A loaded image generation model (design 12.3), from
/// `FlutterEdgeAi.getActiveImageGenerator`. Its generations run one at a
/// time, in the order they were asked for.
@experimental
abstract base class ImageGenerator {
  ImageGenerator();

  /// The model's spec.
  ImageGenModelSpec get spec;

  /// Where it runs.
  PreferredBackend get activeBackend;

  /// The engine's own name for its backend and device (e.g.
  /// `Vulkan0: NVIDIA GeForce RTX 3050`), or null when it gives none.
  String? get activeDevice => null;

  bool get isClosed;

  /// [listener] runs once when the generator closes.
  void addCloseListener(VoidCallback listener);

  /// Closes the generator: the engine stops its running generation and
  /// waits until it has stopped; the waiting ones fail with
  /// [ImageGenCancelledException]. Idempotent.
  Future<void> close();

  /// Whether it takes [request]'s kind. [TextToImageRequest] by default.
  bool supports(ImageRequest request) => request is TextToImageRequest;

  /// The engine's generation of [request], the defaults already applied.
  /// Core calls it for one request at a time. Its task's `result` fails with
  /// [ImageGenCancelledException] once its `cancel` has stopped it, and with
  /// the other [ImageGenException]s (or [ArgumentError] for a request the
  /// engine's bounds refuse) otherwise.
  @protected
  ImageGenerationTask runGeneration(ImageRequest request);

  /// The engine's warm-up (compiling GPU programs); none by default.
  @protected
  Future<void> warmUpEngine() async {}

  final _queue = Queue<_Job>();
  var _running = false;
  var _listening = false;

  /// The defaults core fills a request with (`getActiveImageGenerator`'s).
  ImageGenConfig _defaults = const ImageGenConfig();

  /// Generates [request]. It waits for the generations asked for before it;
  /// cancelling it while it waits takes it out of the queue. Throws
  /// [StateError] for a closed generator and [ImageGenUnsupportedException]
  /// for a request kind it does not take.
  @nonVirtual
  ImageGenerationTask generate(ImageRequest request) {
    if (isClosed) {
      throw StateError('The image generator ${spec.name} is closed.');
    }
    if (!supports(request)) {
      throw ImageGenUnsupportedException(
        '${spec.name} does not take a ${request.runtimeType}.',
      );
    }
    final effective = switch (request) {
      TextToImageRequest() => request.withDefaults(_defaults),
      _ => request,
    };
    final progress = StreamController<ImageGenerationProgress>();
    final result = Completer<List<GeneratedImage>>();
    // A task cancelled or closed before anyone awaits its result fails
    // quietly; whoever awaits it still gets the error.
    result.future.ignore();
    late final _Job job;
    job = _Job(
      run: () async {
        final ImageGenerationTask task;
        try {
          task = runGeneration(effective);
        } catch (e, st) {
          result.completeError(e, st);
          // Not awaited: with nobody listening it never ends.
          unawaited(progress.close());
          return;
        }
        job.engineTask = task;
        final forward = task.progress.listen((p) {
          if (!progress.isClosed) progress.add(p);
        }, onError: (Object _) {});
        try {
          result.complete(await task.result);
        } catch (e, st) {
          result.completeError(e, st);
        } finally {
          await forward.cancel();
          // Not awaited: with nobody listening it never ends.
          unawaited(progress.close());
        }
      },
      fail: (Object e) {
        if (!result.isCompleted) result.completeError(e);
        unawaited(progress.close());
      },
    );
    _enqueue(job);
    return ImageGenerationTask(
      progress: progress.stream,
      result: result.future,
      // Once: a second cancel, or one after the task ended, does not reach
      // the engine (codex on PR 11).
      cancel: () {
        if (result.isCompleted) return Future<void>.value();
        return job.cancelling ??= () async {
          if (_queue.remove(job)) {
            job.fail(const ImageGenCancelledException());
            return;
          }
          await job.engineTask?.cancel();
          await result.future.then((_) {}, onError: (_) {});
        }();
      },
    );
  }

  /// Warms the engine up (compiles what a first generation would), in the
  /// generations' queue; a no-op for an engine with nothing to compile.
  @nonVirtual
  Future<void> warmUp() {
    if (isClosed) {
      return Future.error(
        StateError('The image generator ${spec.name} is closed.'),
      );
    }
    final done = Completer<void>();
    done.future.ignore();
    _enqueue(
      _Job(
        run: () async {
          try {
            await warmUpEngine();
            done.complete();
          } catch (e, st) {
            done.completeError(e, st);
          }
        },
        fail: (Object e) {
          if (!done.isCompleted) done.completeError(e);
        },
      ),
    );
    return done.future;
  }

  void _enqueue(_Job job) {
    if (!_listening) {
      _listening = true;
      addCloseListener(() {
        while (_queue.isNotEmpty) {
          _queue.removeFirst().fail(const ImageGenCancelledException());
        }
      });
    }
    _queue.add(job);
    _next();
  }

  void _next() {
    if (_running || _queue.isEmpty) return;
    final job = _queue.removeFirst();
    _running = true;
    job.run().whenComplete(() {
      _running = false;
      _next();
    });
  }
}

final class _Job {
  _Job({required this.run, required this.fail});

  final Future<void> Function() run;
  final void Function(Object error) fail;
  ImageGenerationTask? engineTask;
  Future<void>? cancelling;
}

/// Sets the defaults core fills [generator]'s requests with.
void setImageGeneratorDefaults(
  ImageGenerator generator,
  ImageGenConfig defaults,
) => generator._defaults = defaults;
