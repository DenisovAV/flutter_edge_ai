/// Web Locks (`navigator.locks`) for install storage on the web (PR W): the
/// locks an install holds on where it stores bytes, and the probes that
/// keep a delete away from them. The browser releases the locks of a tab
/// that closes, so none outlives its holder.
///
/// They order code, not storage: localStorage reaches another tab's renderer
/// asynchronously, so a Web Lock does not make two tabs' records consistent
/// (measured in Chrome 158: two tabs incrementing one localStorage counter
/// 500 times each under one exclusive lock ended at 815 to 989, one tab
/// alone at 1000). The records stay one tab's at a time; these locks keep
/// bytes safe, which they guard without reading localStorage.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

@JS('navigator.locks')
external _LockManager? get _locks;

extension type _LockManager._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(
    JSString name,
    JSObject options,
    JSFunction callback,
  );
}

/// Whether the page has `navigator.locks`: Chrome 69, Firefox 96 and
/// Safari 15.4 and later, on a page served over HTTPS (or localhost).
bool get webLocksAvailable {
  final locks = _locks;
  return locks != null && locks.has('request');
}

/// A held Web Lock; [release] gives it back (once; later calls do nothing).
final class WebLockHold {
  WebLockHold._(this._released, this._ended);

  final Completer<void> _released;

  /// The browser's request, which settles once the lock is free again.
  final Future<void> _ended;

  /// Gives the lock back and completes once the browser has freed it, so a
  /// request right after it (this tab's next install) finds it free.
  Future<void> release() {
    if (!_released.isCompleted) _released.complete();
    return _ended;
  }
}

/// Takes the Web Lock [name], exclusive unless [shared], and returns once it
/// is held. Without `navigator.locks` it returns at once (nothing can be
/// held then). A refused request throws [StateError] naming [name] and
/// [what] it was for.
Future<WebLockHold> acquireWebLock(
  String name, {
  required String what,
  bool shared = false,
}) async => (await _request(name, what: what, shared: shared))!;

/// Takes the Web Lock [name] exclusively if no one holds it, else returns
/// null at once: another tab, or this one (Web Locks are not re-entrant).
/// Without `navigator.locks` nothing can tell, and it returns a hold (read
/// as free). A refused request throws [StateError] naming [name] and
/// [what].
Future<WebLockHold?> tryAcquireWebLock(String name, {required String what}) =>
    _request(name, what: what, ifAvailable: true);

Future<WebLockHold?> _request(
  String name, {
  required String what,
  bool shared = false,
  bool ifAvailable = false,
}) async {
  final locks = _locks;
  if (locks == null || !locks.has('request')) {
    return WebLockHold._(Completer<void>(), Future<void>.value());
  }
  final granted = Completer<bool>();
  final released = Completer<void>();
  final options = JSObject()
    ..setProperty('mode'.toJS, (shared ? 'shared' : 'exclusive').toJS)
    ..setProperty('ifAvailable'.toJS, ifAvailable.toJS);
  final requested = locks
      .request(
        name.toJS,
        options,
        ((JSAny? lock) {
          if (lock == null) {
            granted.complete(false);
            return null;
          }
          granted.complete(true);
          // Held until this promise settles.
          return released.future.then<JSAny?>((_) => null).toJS;
        }).toJS,
      )
      .toDart;
  final ended = requested.then<void>(
    (_) {},
    onError: (Object e) {
      if (!granted.isCompleted) {
        granted.completeError(
          StateError('The Web Lock $name for $what was refused: $e'),
        );
      }
    },
  );
  if (!await granted.future) return null;
  return WebLockHold._(released, ended);
}
