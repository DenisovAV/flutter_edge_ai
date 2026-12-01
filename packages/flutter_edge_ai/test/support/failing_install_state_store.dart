import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';

/// An [InstallStateStore] whose [failAtWrite]-th write (1-based, `put` and
/// `remove` alike) throws before it reaches [inner], as a process killed at
/// that point would leave it. Design 18.2: PR 1's stand-in for PR 2a's
/// CrashBudget, over the one port PR 1 writes through.
final class FailingInstallStateStore implements InstallStateStore {
  FailingInstallStateStore(this.inner, {this.failAtWrite});

  final InstallStateStore inner;

  /// Null: never fail.
  int? failAtWrite;

  /// Writes attempted so far, the failed one included.
  int writes = 0;

  void _count(String key) {
    writes++;
    if (writes == failAtWrite) {
      throw InstallStateWriteException(key, 'killed at write $writes');
    }
  }

  @override
  Future<void> open() => inner.open();

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<Map<String, String>> readPrefix(String prefix) =>
      inner.readPrefix(prefix);

  @override
  Future<void> put(String key, String value) async {
    _count(key);
    await inner.put(key, value);
  }

  @override
  Future<void> remove(String key) async {
    _count(key);
    await inner.remove(key);
  }

  @override
  Future<void> barrier() => inner.barrier();
}
