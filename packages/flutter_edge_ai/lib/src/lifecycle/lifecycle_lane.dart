import 'dart:async';

/// Runs the steps that change what is installed or active one at a time.
///
/// An activation and the deleting step of an uninstall are lane steps, so an
/// activation never completes between an uninstall's last check and its last
/// write (B125). A step never waits on a model's close: an uninstall closes
/// first, outside the lane, and takes the lane only for its checks and
/// writes (lock order: the cache's gate, then the lane).
abstract interface class LifecycleLane {
  /// Runs [step] once every step queued before it has ended, and completes
  /// with what [step] completes with.
  ///
  /// Called from inside a step it fails at once with a [StateError]: the
  /// call would wait for the step it runs in.
  Future<T> run<T>(Future<T> Function() step);
}

/// The lane of one `ServiceRegistry`: a FIFO in this isolate.
///
/// `ServiceRegistry.reset()` (and so `FlutterEdgeAi.dispose()`) retires it:
/// a step already queued still runs, a later one fails with a [StateError].
/// An operation that began before the reset therefore never runs a step
/// beside the next registry's lane.
final class FifoLifecycleLane implements LifecycleLane {
  /// Marks the zone of a running step, of any lane.
  static final Object _stepZone = Object();

  Future<void> _tail = Future<void>.value();
  bool _retired = false;

  /// Refuses every step not yet queued.
  void retire() => _retired = true;

  @override
  Future<T> run<T>(Future<T> Function() step) {
    if (Zone.current[_stepZone] == true) {
      return Future<T>.error(
        StateError(
          'A model install, activation or uninstall was called from inside '
          'another one; call it after that one ends.',
        ),
      );
    }
    if (_retired) {
      return Future<T>.error(
        StateError(
          'FlutterEdgeAi was reset or disposed while this operation ran; '
          'call it again.',
        ),
      );
    }
    final ended = Completer<void>();
    final previous = _tail;
    _tail = ended.future;
    return previous.then((_) {
      return runZoned(
        () => Future<T>.sync(step),
        zoneValues: {_stepZone: true},
      ).whenComplete(ended.complete);
    });
  }
}
