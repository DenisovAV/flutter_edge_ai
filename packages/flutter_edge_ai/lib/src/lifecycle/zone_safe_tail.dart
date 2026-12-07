import 'dart:async';

/// The end of the last operation queued on a process-wide chain, waited for
/// so that it resumes in any zone.
///
/// Dart schedules the listeners of a completed future through the zone the
/// future was created in. A chain that keeps the last operation's end future
/// and awaits it later therefore never resumes once that zone runs no more
/// microtasks, and every `testWidgets` body has such a zone: an operation
/// queued in one widget test, and ended there, left the next test's call
/// waiting forever (the built-in AI codelab, 2026-12-06). [push] waits on the
/// previous end only while it has not happened; once it has, on a future of
/// the caller's own zone.
///
/// An operation still running when its zone stops is not covered: its own
/// continuations are queued in that zone, so it never ends, and every later
/// one waits for it.
final class ZoneSafeTail {
  Completer<void> _last = Completer<void>()..complete();

  /// Completes once every operation queued so far has ended.
  Future<void> get idle =>
      _last.isCompleted ? Future<void>.value() : _last.future;

  /// Queues an operation: returns what it waits for before it starts, and
  /// the completer the operation completes when it ends, on every path.
  (Future<void>, Completer<void>) push() {
    final previous = idle;
    final ended = Completer<void>();
    _last = ended;
    return (previous, ended);
  }
}
