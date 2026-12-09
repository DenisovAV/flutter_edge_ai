/// Native: one process holds the store, and there are no browser tabs to
/// order (the web implementation is `web_locks.dart`).
library;

/// A held Web Lock; [release] gives it back.
final class WebLockHold {
  const WebLockHold._();

  Future<void> release() async {}
}

/// Whether the page has `navigator.locks`; there is none natively.
bool get webLocksAvailable => false;

/// Natively a lock is always free: returns a hold at once.
Future<WebLockHold?> acquireWebLock(
  String name, {
  bool shared = false,
  bool ifAvailable = false,
}) async => const WebLockHold._();

/// Natively a lane step needs no lock across tabs.
Future<T> acrossTabs<T>(Future<T> Function() step) => step();
