import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import 'runtime_errors.dart';

/// Returns the model one of the plugin's roles runs, before each request of
/// that role and on a warm-up.
///
/// The default for each role is core's cached model
/// (`FlutterEdgeAi.getActiveModel()`, `getActiveEmbedder()`, …); an app
/// passes its own to load with other settings
/// (`() => FlutterEdgeAi.getActiveModel(maxTokens: 4096)`) or to hand over a
/// model it opened and owns. The plugin never closes what a loader returns.
/// Pass the arguments the app's other `getActive*` calls pass: other ones
/// make core rebuild the role's model.
typedef ModelLoader<T> = Future<T> Function();

/// How long a role stays held for a native call the caller already gave up
/// on (a dropped transcription or synthesis, a speech stream's cancel):
/// core's own close limit (`ModelCloseGate.defaultLimit`, 60 s). Past it the
/// role is released with a warning.
@visibleForTesting
Duration roleHoldLimit = const Duration(seconds: 60);

/// The FIFO of one role: core holds one active model per role, so a single
/// request reaches it at a time, in the order requests arrived.
class RoleQueue {
  Future<void> _queue = Future.value();

  /// Takes the next place in the queue. The caller starts its turn with
  /// [RoleTurn.start] and must call [RoleTurn.end] whatever happens.
  RoleTurn enqueue() {
    final turn = RoleTurn._(_queue);
    _queue = turn._done.future;
    return turn;
  }

  /// Runs [body] in a turn of its own, started with [cancel].
  Future<T> run<T>(CancellationToken? cancel, Future<T> Function() body) async {
    final turn = enqueue();
    try {
      await turn.start(cancel);
      return await body();
    } finally {
      turn.end();
    }
  }
}

/// One request's place in a [RoleQueue].
class RoleTurn {
  RoleTurn._(this._ahead);

  final Future<void> _ahead;
  final Completer<void> _done = Completer<void>();

  /// Waits until the turn ahead has ended.
  ///
  /// A cancel while waiting throws at once. The place is still held until the
  /// turn ahead ends, so nothing behind it overtakes the generation in
  /// progress.
  Future<void> start(CancellationToken? cancel) async {
    if (cancel == null) return _ahead;
    // onCancel, not whenCancelled: a token reused for a whole chat would
    // keep one listener per call on a future that can never be detached.
    final ready = Completer<void>();
    final detach = cancel.onCancel(() {
      if (!ready.isCompleted) ready.complete();
    });
    unawaited(
      _ahead.then((_) {
        if (!ready.isCompleted) ready.complete();
      }),
    );
    await ready.future;
    detach();
    cancel.throwIfCancelled();
  }

  /// Ends this turn: at once if it has started, otherwise when the turn ahead
  /// ends. Calling it again does nothing.
  void end() {
    unawaited(
      _ahead.whenComplete(() {
        if (!_done.isCompleted) _done.complete();
      }),
    );
  }
}

/// Calls [loader], with its errors mapped ([withRuntimeErrors]).
Future<M> loadModel<M>(
  ModelLoader<M> loader,
  String what, {
  CancellationToken? cancel,
}) async {
  cancel?.throwIfCancelled();
  final model = await withRuntimeErrors(what, loader, cancel: cancel);
  cancel?.throwIfCancelled();
  return model;
}

/// Whether [error] says that the model it came from was closed under the
/// call (closed or replaced while the request waited), which a model the
/// loader returns next can answer: a `StateError` other than "no active
/// model", or `EmbedderClosedException`.
///
/// TODO(core 2.9.1): "no active model" is `NoActiveModelError` for every role
/// from core 2.9.1; until then [isNoActiveModel] also matches the plain
/// `StateError`s of the speech, image generation and decision roles.
bool isClosedModelError(Object error) =>
    (error is StateError && !isNoActiveModel(error)) ||
    error is gemma.EmbedderClosedException;

/// Loads the role's model and runs [run] on it. When [run] fails with
/// [isClosedModelError] before it gave anything to the caller ([sentOutput]
/// false), [loader] is
/// asked once more and, when it returns another model, [run] runs on that
/// one; the same model again gives the first error. Errors of [run] are not
/// mapped here.
Future<R> runOnLoaded<M extends Object, R>(
  ModelLoader<M> loader,
  String loadWhat,
  Future<R> Function(M model) run, {
  CancellationToken? cancel,
  bool Function()? sentOutput,
}) async {
  final first = await loadModel(loader, loadWhat, cancel: cancel);
  try {
    return await run(first);
  } catch (error) {
    // Once output reached the caller (a speech chunk, a progress report),
    // running again would repeat it from the start, on another model.
    if (!isClosedModelError(error) || (sentOutput?.call() ?? false)) rethrow;
    // A request cancelled meanwhile loads nothing more.
    cancel?.throwIfCancelled();
    final second = await loadModel(loader, loadWhat, cancel: cancel);
    if (identical(second, first)) rethrow;
    return run(second);
  }
}

/// Runs [body] in a turn of [queue] that is held until every native call
/// [body] passed to its `hold` has ended, even when a Genkit cancel already
/// gave the caller its `CancelledException`: a transcription or synthesis
/// core cannot stop must not overlap the next request on the same model.
Future<T> runHoldingRole<T>(
  RoleQueue queue,
  CancellationToken? cancel,
  Future<T> Function(Future<R> Function<R>(Future<R> native) hold) body,
) async {
  final turn = queue.enqueue();
  final held = <Future<void>>[];
  Future<R> hold<R>(Future<R> native) {
    held.add(native.then<void>((_) {}, onError: (Object _) {}));
    return native;
  }

  try {
    await turn.start(cancel);
    return await body(hold);
  } finally {
    unawaited(
      withinRoleHoldLimit(
        Future.wait(held),
        'a native call the request gave up on is still running',
      ).whenComplete(turn.end),
    );
  }
}

/// [native], or nothing once [roleHoldLimit] has passed, with a warning
/// naming [what]: the role is released then, and the next request may
/// overlap a native call that never ended.
Future<void> withinRoleHoldLimit(Future<Object?> native, String what) => native
    .then<void>((_) {})
    .timeout(
      roleHoldLimit,
      onTimeout: () {
        // ignore: avoid_print
        print(
          '[genkit_flutter_edge_ai] WARNING: $what after '
          '${roleHoldLimit.inSeconds} s; releasing the role, so the next '
          'request may overlap it.',
        );
      },
    );
