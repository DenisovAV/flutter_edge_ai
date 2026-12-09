/// Web Locks (`navigator.locks`) for install storage on the web (PR W): the
/// lane's lock across tabs ([acrossTabs]) and the locks named by where an
/// install stores bytes ([acquireWebLock]). The browser releases the locks
/// of a tab that closes, so none outlives its holder.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:shared_preferences/shared_preferences.dart';

/// The lock every lane step of every tab of the origin takes.
const laneLockName = 'fea_lane';

@JS('navigator.locks')
external _LockManager? get _locks;

extension type _LockManager._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(
    JSString name,
    JSObject options,
    JSFunction callback,
  );
}

/// Whether the page has `navigator.locks` (Chrome 69, Firefox 96,
/// Safari 15.4 and later).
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

/// Requests the Web Lock [name], exclusive unless [shared], and returns
/// once it is held. With [ifAvailable], returns null at once when another
/// holder (another tab, or this one: locks are not re-entrant) has it.
/// Without `navigator.locks` it returns a hold at once ([webLocksAvailable]
/// tells; core says so once at start). A refused request throws.
Future<WebLockHold?> acquireWebLock(
  String name, {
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
      if (!granted.isCompleted) granted.completeError(e);
    },
  );
  if (!await granted.future) return null;
  return WebLockHold._(released, ended);
}

/// Runs a lane [step] holding [laneLockName], so the steps of every tab of
/// the origin run one at a time, after reloading the stored preferences,
/// which another tab may have written since this one read them.
Future<T> acrossTabs<T>(Future<T> Function() step) async {
  final hold = await acquireWebLock(laneLockName);
  try {
    await (await SharedPreferences.getInstance()).reload();
    return await step();
  } finally {
    await hold!.release();
  }
}
