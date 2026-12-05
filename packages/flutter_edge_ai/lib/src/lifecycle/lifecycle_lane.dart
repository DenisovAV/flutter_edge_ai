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
/// The interface keeps [retire] from the lane's users: only the registry
/// that owns the lane retires it.
///
/// `ServiceRegistry.reset()` (and so `FlutterEdgeAi.dispose()`) retires it:
/// the step running then ends as it would, and every step that has not
/// started fails with a [StateError]. `FlutterEdgeAi.dispose()` waits for
/// that running step ([idle]), so after it returns no step of the old lane
/// runs beside the next registry's.
final class FifoLifecycleLane implements LifecycleLane {
  /// Zone key of a running step: its value is the step's `ended` completer,
  /// so a callback the step left behind (a timer, a listener) is not taken
  /// for a call from inside it once the step has ended.
  static final Object _stepZone = Object();

  Future<void> _tail = Future<void>.value();
  bool _retired = false;

  /// Refuses every step that has not started.
  void retire() => _retired = true;

  /// Completes once the running step, if any, and every step queued before
  /// this call have ended.
  Future<void> get idle => _tail;

  @override
  Future<T> run<T>(Future<T> Function() step) {
    final running = Zone.current[_stepZone];
    if (running is Completer<void> && !running.isCompleted) {
      return Future<T>.error(
        StateError(
          'A model install, activation or uninstall was called from inside '
          'another one; call it after that one ends.',
        ),
      );
    }
    final ended = Completer<void>();
    final previous = _tail;
    _tail = ended.future;
    return previous
        .then((_) {
          if (_retired) {
            throw StateError(
              'FlutterEdgeAi was reset or disposed while this operation ran; '
              'call it again.',
            );
          }
          return runZoned(
            () => Future<T>.sync(step),
            zoneValues: {_stepZone: ended},
          );
        })
        .whenComplete(ended.complete);
  }
}
