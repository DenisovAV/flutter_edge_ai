import 'dart:async';

/// One FIFO of lifecycle steps (design 8, B125), one per `InstallStorage`;
/// the registry retires the old storage on reset (`InstallStorage.retire`),
/// so in an app one lane writes at a time.
///
/// A step runs alone: the next starts when the previous has ended. The lane
/// orders steps and holds no I/O of its own; a step must not wait for
/// external code (a transfer, a model close), since every other lifecycle
/// call waits behind it.
///
/// A lifecycle call made from inside a step (in its zone) would wait for
/// itself, so [run] throws a [StateError] instead, in release builds too.
///
/// In 2.9.0's first PR the lane runs migration, reconciliation and the
/// manifest bookkeeping after each mutation; the mutations themselves join it
/// in PR 2.
final class LifecycleLane {
  LifecycleLane();

  final Object _zoneToken = Object();
  // The step queued last, or null when the lane is idle. Steps are chained
  // through sync completers, and an idle lane starts a step at once: no step
  // ever waits on a future made in another caller's zone, which may have
  // stopped scheduling (a widget test's fake-async zone once it ends).
  Future<void>? _tail;
  int _pending = 0;

  /// Whether the caller runs inside a step of this lane.
  bool get inStep => Zone.current[_zoneToken] == true;

  /// Steps queued or running.
  int get pending => _pending;

  /// Completes when every step queued so far has ended (at once when the
  /// lane is idle). Never fails.
  Future<void> get drained => _tail ?? Future<void>.value();

  /// Runs [step] after every step queued before it. Throws [StateError] when
  /// called from inside a step.
  Future<T> run<T>(String name, Future<T> Function() step) {
    if (inStep) {
      return Future.error(
        StateError(
          'Lifecycle call "$name" made from inside a lifecycle step; it '
          'would wait for itself.',
        ),
      );
    }
    final previous = _tail;
    final done = Completer<void>.sync();
    _tail = done.future;
    _pending++;
    Future<T> body() => runZoned(step, zoneValues: {_zoneToken: true});
    // Future.sync: a step that throws before its first await is a failed
    // step, never a throw out of run() that leaves the lane's tail open.
    final result = previous == null
        ? Future.sync(body)
        : previous.then((_) => body());
    return result.whenComplete(() {
      _pending--;
      if (identical(_tail, done.future)) _tail = null;
      done.complete();
    });
  }
}
