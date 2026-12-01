import 'dart:async';

import 'package:meta/meta.dart';

/// One FIFO of lifecycle steps per isolate (design 8, B125).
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
  /// A lane of its own, for tests; core uses [instance].
  @visibleForTesting
  LifecycleLane();

  /// The lane of this isolate.
  static final LifecycleLane instance = LifecycleLane();

  final Object _zoneToken = Object();
  Future<void> _tail = Future<void>.value();
  int _pending = 0;

  /// Whether the caller runs inside a step of this lane.
  bool get inStep => Zone.current[_zoneToken] == true;

  /// Steps queued or running.
  int get pending => _pending;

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
    final done = Completer<void>();
    _tail = done.future;
    _pending++;
    return previous
        .then((_) {
          return runZoned(step, zoneValues: {_zoneToken: true});
        })
        .whenComplete(() {
          _pending--;
          done.complete();
        });
  }
}
