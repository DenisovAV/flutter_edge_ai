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
import 'package:flutter_edge_ai/src/lifecycle/model_close_gate.dart'
    show ModelCloseGate;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:meta/meta.dart'
    show experimental, nonVirtual, protected, visibleForTesting;

/// A loaded image generation model, from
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

  /// Whether [close] has ended.
  @nonVirtual
  bool get isClosed => _closed;

  /// [listener] runs once when the generator has closed; at once when it
  /// has.
  @nonVirtual
  void addCloseListener(VoidCallback listener) {
    if (_closed) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  /// Closes the generator: the waiting generations fail with
  /// [ImageGenCancelledException], the running one is cancelled through
  /// the engine and awaited (a running warm-up is awaited), then the engine's [closeModel] runs once, then
  /// the close listeners. Idempotent: a second call returns the first
  /// one's future. An engine that has to stop on its own calls this too.
  ///
  /// A close that has not ended after 60 seconds (a generation that does
  /// not stop) fails the call with [TimeoutException] and says so in
  /// release builds; the close keeps running and ends when it does.
  @nonVirtual
  Future<void> close() {
    // From the engine's own code (any of its callbacks, which core runs in
    // this generator's zone): the close starts or goes on, and is not
    // awaited, which could wait on the very callback that asked.
    if (_inEngine) {
      _startClose();
      return Future<void>.value();
    }
    final closing = _startClose();
    final limit = debugImageGenCloseLimit ?? ModelCloseGate.defaultLimit;
    return closing.timeout(
      limit,
      onTimeout: () {
        // `print`: release builds are where a model left resident is debugged.
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: the image generator ${spec.name} has '
          'not finished closing after ${limit.inSeconds} s (a generation '
          'that does not stop); its close keeps running.',
        );
        throw TimeoutException(
          'The image generator ${spec.name} has not finished closing; its '
          'close keeps running.',
          limit,
        );
      },
    );
  }

  /// Frees the engine's model. Core calls it once, from [close], after the
  /// running generation has ended.
  @protected
  Future<void> closeModel();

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
  _Job? _running;
  final _listeners = <VoidCallback>[];
  Future<void>? _closeFuture;
  var _closed = false;
  var _closing = false;

  /// The close, started here or already running. Set before it starts:
  /// what it runs synchronously may call close again, which then joins it.
  Future<void> _startClose() {
    if (_closeFuture case final closing?) return closing;
    final done = Completer<void>();
    _closeFuture = done.future;
    done.complete(_closeAll());
    return done.future;
  }

  /// Whether this runs inside one of this generator's engine callbacks.
  bool get _inEngine => identical(Zone.current[_engineKey], this);

  /// Runs an engine callback in this generator's zone: a close it asks for
  /// is joined, never awaited (one rule for every callback).
  T _engine<T>(T Function() callback) =>
      runZoned(callback, zoneValues: {_engineKey: this});

  Future<void> _closeAll() async {
    _closing = true;
    try {
      while (_queue.isNotEmpty) {
        _queue.removeFirst().fail(const ImageGenCancelledException());
      }
      if (_running case final running?) {
        try {
          // The task's own cancel, so the engine hears it once.
          await (running.cancel?.call() ?? Future<void>.value());
        } catch (e) {
          warnInRelease('Cancelling a generation of ${spec.name} failed: $e');
        }
        await running.ended.future;
      }
      await _engine(closeModel);
    } finally {
      _closed = true;
      final listeners = [..._listeners];
      _listeners.clear();
      for (final listener in listeners) {
        try {
          listener();
        } catch (e) {
          warnInRelease('A close listener of ${spec.name} failed: $e');
        }
      }
    }
  }

  /// The defaults core fills a request with (`getActiveImageGenerator`'s).
  ImageGenConfig _defaults = const ImageGenConfig();

  /// Generates [request]. It waits for the generations asked for before it;
  /// cancelling it while it waits takes it out of the queue. Throws
  /// [StateError] for a closed generator and [ImageGenUnsupportedException]
  /// for a request kind it does not take.
  @nonVirtual
  ImageGenerationTask generate(ImageRequest request) {
    if (isClosed || _closing) {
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
        // Ends the task with [error], the progress stream with it too.
        void failWith(Object error, StackTrace st) {
          if (!result.isCompleted) result.completeError(error, st);
          if (!progress.isClosed) {
            progress.addError(error, st);
            // Not awaited: with nobody listening it never ends.
            unawaited(progress.close());
          }
        }

        final ImageGenerationTask task;
        StreamSubscription<ImageGenerationProgress>? forward;
        try {
          task = _engine(() => runGeneration(effective));
          job.engineTask = task;
          // A cancel asked while runGeneration ran (a close it called):
          // applied now that the task exists.
          if (job.cancelBeforeTask) {
            unawaited(_engine(task.cancel).catchError((Object _) {}));
          }
          forward = task.progress.listen((p) {
            if (!progress.isClosed) progress.add(p);
          }, onError: (Object _) {});
          final images = await task.result;
          final expected = switch (effective) {
            TextToImageRequest(:final count) => count ?? 1,
            _ => null,
          };
          if (expected != null && images.length != expected) {
            throw ImageGenException(
              '${spec.name} returned ${images.length} images for a request '
              'of $expected.',
            );
          }
          result.complete(List.unmodifiable(images));
          unawaited(progress.close());
        } catch (e, st) {
          failWith(_asImageGenError(e), st);
        } finally {
          // Not awaited: an engine stream that never ends its cancel must
          // not hold the queue.
          unawaited(forward?.cancel());
        }
      },
      fail: (Object e) {
        if (!result.isCompleted) result.completeError(e);
        if (!progress.isClosed) {
          progress.addError(e);
          unawaited(progress.close());
        }
      },
    );
    final task = ImageGenerationTask(
      progress: progress.stream,
      result: result.future,
      // Once: a second cancel, or one after the task ended, does not reach
      // the engine.
      cancel: () {
        if (result.isCompleted) return Future<void>.value();
        if (job.cancelling case final cancelling?) return cancelling;
        // Set before it starts: the engine's cancel may close the generator,
        // whose close cancels this task again, which then joins this one.
        final done = Completer<void>();
        job.cancelling = done.future;
        done.complete(() async {
          if (_queue.remove(job)) {
            job.fail(const ImageGenCancelledException());
            return;
          }
          if (job.engineTask case final engineTask?) {
            await _engine(engineTask.cancel);
          } else {
            // Running, its task not returned yet: cancelled when it is.
            job.cancelBeforeTask = true;
          }
          await result.future.then((_) {}, onError: (_) {});
        }());
        return done.future;
      },
    );
    job.cancel = task.cancel;
    _enqueue(job);
    return task;
  }

  /// Warms the engine up (compiles what a first generation would), in the
  /// generations' queue; a no-op for an engine with nothing to compile.
  @nonVirtual
  Future<void> warmUp() {
    if (isClosed || _closing) {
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
            await _engine(warmUpEngine);
            done.complete();
          } catch (e, st) {
            done.completeError(_asImageGenError(e), st);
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
    _queue.add(job);
    _next();
  }

  void _next() {
    if (_running != null || _queue.isEmpty) return;
    if (_closing) {
      while (_queue.isNotEmpty) {
        _queue.removeFirst().fail(const ImageGenCancelledException());
      }
      return;
    }
    final job = _queue.removeFirst();
    _running = job;
    job.run().whenComplete(() {
      _running = null;
      job.ended.complete();
      _next();
    });
  }

  /// [error] as the image generation errors document it: one of the
  /// [ImageGenException]s, an [ArgumentError] for a request the engine's
  /// bounds refuse, or else an [ImageGenException] whose `cause` it is.
  Object _asImageGenError(Object error) => switch (error) {
    ImageGenException() || ArgumentError() => error,
    _ => ImageGenException('${spec.name} failed: $error', cause: error),
  };
}

/// Marks the zone an engine callback of a generator runs in with the
/// generator.
final _engineKey = Object();

/// A shorter limit for [ImageGenerator.close], for tests.
@visibleForTesting
Duration? debugImageGenCloseLimit;

final class _Job {
  _Job({required this.run, required this.fail});

  final Future<void> Function() run;
  final void Function(Object error) fail;
  final ended = Completer<void>();
  ImageGenerationTask? engineTask;

  /// The task's cancel, once its task is handed out; null for a warm-up,
  /// which is awaited, not cancelled.
  Future<void> Function()? cancel;

  /// A cancel asked before the engine's task existed.
  var cancelBeforeTask = false;
  Future<void>? cancelling;
}

/// Sets the defaults core fills [generator]'s requests with.
void setImageGeneratorDefaults(
  ImageGenerator generator,
  ImageGenConfig defaults,
) => generator._defaults = defaults;

/// Closes [generator] as core does (a replacement, an uninstall): as
/// [ImageGenerator.close], without its caller's time limit. The cache's
/// close gate bounds its own waiters and stays held until this ends, so no
/// build and no removal of the files runs while the generator still does.
Future<void> closeImageGenerator(ImageGenerator generator) {
  if (generator._inEngine) {
    generator._startClose();
    return Future<void>.value();
  }
  return generator._startClose();
}

/// Whether core or the app has started closing [generator]: its cache does
/// not hand it out again.
bool isImageGeneratorRetired(ImageGenerator generator) =>
    generator._closing || generator._closed;
