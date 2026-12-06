import 'dart:async';

/// Runs the steps that change what is installed or active one at a time:
/// the lane of one `ServiceRegistry`, a FIFO in this isolate. The order holds
/// within this app process: another running instance of the app (two
/// windows of a desktop app share its stored state) is not ordered with it.
///
/// An activation and the deleting step of an uninstall are lane steps, so an
/// activation never completes between an uninstall's last check and its last
/// write (B125). A step never waits on a model's close: an uninstall closes
/// first, outside the lane, and takes the lane only for its checks and
/// writes (lock order: the cache's gate, then the lane).
///
/// Only the registry that owns the lane retires it: `ServiceRegistry.reset()`
/// and `FlutterEdgeAi.dispose()`. The step running then ends as it would,
/// and every step that has not started fails with a [StateError].
/// `dispose()` waits for that running step ([idle]) before it resets the
/// registry, so the step keeps its registry and no step of the old lane runs
/// beside the next registry's.
final class LifecycleLane {
  /// Zone key of a running step: its value is the step's `ended` completer,
  /// so a callback the step left behind (a timer, a listener) is not taken
  /// for a call from inside it once the step has ended.
  static final Object _stepZone = Object();

  /// Ends when the last step queued has ended. Read only through [_after]:
  /// see there.
  Completer<void> _tail = Completer<void>()..complete();
  bool _retired = false;

  /// What a call waits for before its step starts: the last queued step's
  /// end, or, when that step has already ended, a future of the caller's own
  /// zone. Dart runs the listeners of a completed future in the zone the
  /// future was created in, so waiting on [_tail]'s future after it completed
  /// in a zone that runs no more microtasks would never resume. Each
  /// `testWidgets` body has such a zone: with the tail awaited directly, the
  /// first widget test that activated a model left a tail in its zone, and
  /// every later test's activation hung (2026-12-06).
  Future<void> _after(Completer<void> previous) =>
      previous.isCompleted ? Future<void>.value() : previous.future;

  /// Refuses every step that has not started.
  void retire() => _retired = true;

  /// Whether the calling code runs inside a step of any lane that has not
  /// ended: waiting there for a lane to be [idle] would wait for itself.
  static bool get inStep {
    final running = Zone.current[_stepZone];
    return running is Completer<void> && !running.isCompleted;
  }

  /// Completes once the running step, if any, and every step queued before
  /// this call have ended.
  Future<void> get idle => _after(_tail);

  /// Runs [step] once every step queued before it has ended, and completes
  /// with what [step] completes with.
  ///
  /// Called from inside a step it fails at once with a [StateError]: the
  /// call would wait for the step it runs in.
  Future<T> run<T>(Future<T> Function() step) {
    if (inStep) {
      return Future<T>.error(
        StateError(
          'A model install, activation or uninstall was called from inside '
          'another one; call it after that one ends.',
        ),
      );
    }
    if (_retired) return Future<T>.error(_retiredError());
    final ended = Completer<void>();
    final previous = _tail;
    _tail = ended;
    return _after(previous)
        .then((_) {
          if (_retired) throw _retiredError();
          return runZoned(
            () => Future<T>.sync(step),
            zoneValues: {_stepZone: ended},
          );
        })
        .whenComplete(ended.complete);
  }

  static StateError _retiredError() => StateError(
    'FlutterEdgeAi was reset or disposed while this operation ran; call '
    'FlutterEdgeAi.initialize(), then call it again.',
  );
}
