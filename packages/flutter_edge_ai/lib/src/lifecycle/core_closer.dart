// The close core owns for every role's object (a model, a session, a
// recognizer, a synthesizer, a decision model, an image generator): one
// implementation, which each role's class owns and delegates to.

import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/src/lifecycle/model_close_gate.dart'
    show ModelCloseGate;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:meta/meta.dart' show internal, visibleForTesting;

/// A shorter limit for an app's wait on a close, for tests.
@visibleForTesting
Duration? debugCoreCloseLimit;

/// The close of one object whose engine core calls.
///
/// - [close] sets its future before any work starts, so a close that the
///   work itself asks for joins it.
/// - Called from engine code (any callback core ran through [runInEngine])
///   of this object or of one that its close closes (a session of a model), it
///   starts or joins the close and returns at once: awaiting it there could
///   wait on the very callback that asked.
///   The close itself runs outside every engine zone, so it awaits its
///   children's closes.
/// - Otherwise the caller waits at most [ModelCloseGate.defaultLimit], then
///   gets a [TimeoutException], said in release builds; the close keeps
///   running.
/// - The steps: retired (no new work), the children core made from it
///   ([track]), [beforeEngine] (the role's own parts; each error said in
///   release builds), then the engine's close
///   once, then closed and the close listeners, in a `finally`: they run
///   even when the engine's close throws, whose error the close then
///   carries.
@internal
final class CoreCloser {
  CoreCloser({
    required String Function() label,
    required Future<void> Function() engineClose,
    Future<void> Function()? beforeEngine,
    Iterable<Object> Function()? parts,
  }) : _label = label,
       _engineClose = engineClose,
       _beforeEngine = beforeEngine,
       _parts = parts;

  final String Function() _label;
  final Future<void> Function() _engineClose;
  final Future<void> Function()? _beforeEngine;

  /// The objects [beforeEngine] closes (a model's sessions), beside the
  /// tracked children: whose engine code a close of this object must not
  /// wait for.
  final Iterable<Object> Function()? _parts;

  final _listeners = <VoidCallback>[];
  final _opening = <Future<void>>{};
  final _tracked = Map<Object, Future<void> Function()>.identity();
  Future<void>? _closeFuture;
  var _retired = false;
  var _closed = false;

  /// The closer of [owner]: the object a role's constructor attached.
  static CoreCloser of(Object owner) =>
      _closers[owner] ??
      (throw StateError('${owner.runtimeType} has no core close attached.'));

  /// Attaches [closer] to [owner] (a role's constructor does).
  static void attach(Object owner, CoreCloser closer) =>
      _closers[owner] = closer;

  /// Whether the close has ended.
  bool get isClosed => _closed;

  /// Whether the close has started: no new work, and no cache hands the
  /// object out again.
  bool get isRetired => _retired || _closed;

  /// Throws [StateError] once the close has started.
  void checkOpen() {
    if (isRetired) throw StateError('${_label()} is closed.');
  }

  /// [listener] runs once, when the close has ended; at once when it has.
  void addCloseListener(VoidCallback listener) {
    if (_closed) {
      try {
        listener();
      } catch (e, st) {
        warnInRelease('A close listener of ${_label()} failed: $e\n$st');
      }
    } else {
      _listeners.add(listener);
    }
  }

  /// The app's close: see the class note.
  Future<void> close() {
    if (_inEngine) {
      _startUnawaited();
      return Future<void>.value();
    }
    final closing = _start();
    final limit = debugCoreCloseLimit ?? ModelCloseGate.defaultLimit;
    return closing.timeout(
      limit,
      onTimeout: () {
        // `print`: release builds are where an object left open is debugged.
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: ${_label()} has not finished closing '
          'after ${limit.inSeconds} s; its close keeps running.',
        );
        throw TimeoutException(
          '${_label()} has not finished closing; its close keeps running.',
          limit,
        );
      },
    );
  }

  /// Core's own close (a cache's, a parent's): as [close], without the
  /// caller's time limit; whoever awaits it bounds its own wait.
  Future<void> closeUntimed() {
    if (_inEngine) {
      _startUnawaited();
      return Future<void>.value();
    }
    return _start();
  }

  /// Runs [callback], an engine's code, in this object's engine zone: a
  /// close it asks for is joined, never awaited.
  T runInEngine<T>(T Function() callback) =>
      runZoned(callback, zoneValues: {_engineKey: this});

  /// The stream [open] returns (an engine's turn), created and listened to
  /// in this object's engine zone, with its pause, resume and cancel there
  /// too: the engine's code that runs as the stream is consumed is engine
  /// code, so a close it asks for joins.
  Stream<T> streamInEngine<T>(Stream<T> Function() open) {
    late final StreamController<T> out;
    StreamSubscription<T>? sub;
    out = StreamController<T>(
      onListen: () => runInEngine(() {
        sub = open().listen(out.add, onError: out.addError, onDone: out.close);
      }),
      onPause: () => runInEngine(() => sub?.pause()),
      onResume: () => runInEngine(() => sub?.resume()),
      onCancel: () => runInEngine(() => sub?.cancel()),
    );
    return out.stream;
  }

  /// Runs [open] (core opening a child through the engine, and whatever it
  /// does with the child once opened) so that a close starting meanwhile
  /// waits for it before the engine's close: an open that finds the close
  /// started closes its child itself. Fails with [StateError] when the close
  /// has started already.
  Future<T> opening<T>(Future<T> Function() open) {
    if (isRetired) {
      return Future<T>.error(StateError('${_label()} is closed.'));
    }
    final future = open();
    final settled = future.then<void>((_) {}, onError: (Object _) {});
    _opening.add(settled);
    settled.whenComplete(() => _opening.remove(settled));
    return future;
  }

  /// For an open the close overtook: closes [child] with [close], says an
  /// error of that close in release builds, and fails with [StateError]:
  /// the caller asked a closed object, whatever its child's close did.
  Future<Never> refuseOpened(Future<void> Function() close) async {
    try {
      await close();
    } catch (e, st) {
      warnInRelease(
        'Closing what an open of ${_label()} made after its close started '
        'failed: $e\n$st',
      );
    }
    throw StateError('${_label()} is closed.');
  }

  /// Tracks [child], which core made from this object (a session, a
  /// decider), until the returned function is called: the close closes it
  /// first, with [close]. Throws [StateError] when the close has started
  /// already.
  void Function() track(Object child, Future<void> Function() close) {
    checkOpen();
    _tracked[child] = close;
    return () => _tracked.remove(child);
  }

  /// Closes the children [current] lists, together, until none is left that
  /// was not closed yet: one a close adds meanwhile is closed too. Each
  /// error is said in release builds, never thrown. It does not wait for an
  /// open in flight ([opening]): one may be waiting for one of these
  /// children to close (a lock a running turn holds).
  Future<void> closeChildren(
    Iterable<Object> Function() current,
    Future<void> Function(Object child) closeOne,
  ) async {
    final done = Set<Object>.identity();
    while (true) {
      final pending = [
        for (final child in current())
          if (!done.contains(child)) child,
      ];
      if (pending.isEmpty) return;
      done.addAll(pending);
      await Future.wait([
        for (final child in pending)
          Future<void>.sync(() => closeOne(child)).catchError(
            (Object e, StackTrace st) =>
                warnInRelease('Closing a part of ${_label()} failed: $e\n$st'),
          ),
      ]);
    }
  }

  /// Inside the engine code of this object or of one that its close closes: a
  /// session's callback that awaited its model's close would wait for the
  /// model's close of that session, which waits for the callback. A close
  /// asked from other engine code (a parent's close hook closing a child) is
  /// awaited.
  bool get _inEngine {
    final caller = Zone.current[_engineKey];
    return caller is CoreCloser && _closes(caller, Set.identity());
  }

  /// Whether this close closes [target]'s object: it is this one, or a child
  /// or part of it, at any depth.
  bool _closes(CoreCloser target, Set<CoreCloser> seen) {
    if (identical(this, target)) return true;
    if (!seen.add(this)) return false;
    var parts = const <Object>[];
    try {
      parts = [...?_parts?.call()];
    } catch (_) {
      // An engine getter that fails lists nothing: that close is then
      // awaited, and a close never throws synchronously for it.
    }
    for (final child in [..._tracked.keys, ...parts]) {
      if (_closers[child]?._closes(target, seen) ?? false) return true;
    }
    return false;
  }

  /// Starts the close for a caller that does not await it: its error is said
  /// in release builds, with its stack.
  void _startUnawaited() {
    _start().catchError((Object e, StackTrace st) {
      warnInRelease('Closing ${_label()} failed: $e\n$st');
    });
  }

  Future<void> _start() {
    if (_closeFuture case final closing?) return closing;
    final done = Completer<void>();
    _closeFuture = done.future;
    // A close nobody awaits (one asked from the engine's code) must not be
    // reported as uncaught; whoever awaits it still gets its error.
    done.future.ignore();
    // Outside any object's engine zone: the close of a child is awaited,
    // even when this close was started from that child's engine code.
    done.complete(runZoned(_run, zoneValues: {_engineKey: null}));
    return done.future;
  }

  Future<void> _run() async {
    _retired = true;
    try {
      // The children present first (what core made from this object, then
      // the role's own parts); an open in flight only after them, since it
      // may wait for one of them; then again, for what that open left.
      while (true) {
        await closeChildren(() => [..._tracked.keys], (child) async {
          try {
            await _tracked[child]?.call();
          } finally {
            _tracked.remove(child);
          }
        });
        if (_beforeEngine case final before?) {
          try {
            await before();
          } catch (e, st) {
            warnInRelease('Closing the parts of ${_label()} failed: $e\n$st');
          }
        }
        if (_opening.isEmpty) break;
        await Future.wait([..._opening]);
      }
      await runInEngine(_engineClose);
    } finally {
      _closed = true;
      final listeners = [..._listeners];
      _listeners.clear();
      for (final listener in listeners) {
        try {
          listener();
        } catch (e, st) {
          warnInRelease('A close listener of ${_label()} failed: $e\n$st');
        }
      }
    }
  }
}

final _closers = Expando<CoreCloser>('core closer');

/// Marks the zone an engine callback runs in with its object's closer.
final _engineKey = Object();

/// Whether the close of [owner] (an object of a role core closes) has
/// started: its cache does not hand it out again.
bool isRetiredOf(Object owner) => CoreCloser.of(owner).isRetired;

/// Closes [owner] as core does: without the app's time limit.
Future<void> closeUntimedOf(Object owner) =>
    CoreCloser.of(owner).closeUntimed();
