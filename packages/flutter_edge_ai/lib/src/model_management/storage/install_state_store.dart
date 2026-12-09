/// The key-value store behind install storage v2: the manifests.
///
/// Durability target: the death of the app process (design Q15 A). The
/// contracts every implementation runs (`test/core/storage/`):
/// - C1 commit, C2 order, C3 atomic per call: a completed write survives a
///   kill of the app process. Measured with a real process kill in the
///   device session before the release, not by these tests; on iOS/macOS
///   (`UserDefaults`) and the web (localStorage) the write is asynchronous
///   and a kill can lose it (known limits R1, R1w).
/// - C4: no multi-key transaction and no compare-and-set.
/// - C5: [readPrefix] returns exactly the keys whose last completed write was
///   a [put]. A read made before iOS protected data is available (before
///   the first unlock after a restart) is not authoritative: the keys may
///   read as absent.
/// - C6: a failed write throws [InstallStateWriteException], never returns
///   quietly. The key is then indeterminate until its next completed [put]
///   or [remove]: Android keeps a refused value in memory and may persist
///   it with a later write. Apple's `UserDefaults` reports only a thrown
///   error, so C6 is best effort there.
/// - C7: every key is stored under [installStateNamespace].
///
/// Reads come from this engine's view: the SharedPreferences implementation
/// reads its in-memory cache, so a write by another tab or engine shows only
/// after a reload. A reload under a Web Lock would not make it consistent on
/// the web: localStorage reaches another tab's renderer late (measured, see
/// `web_locks.dart`), so the web keeps installs to one tab at a time.
///
/// Keys passed in are relative to the namespace.
library;

import 'package:meta/meta.dart';

/// The prefix of every key the store writes (C7). 2.8 never reads or deletes
/// a key under it.
const String installStateNamespace = 'fea_v2_';

/// See the library documentation.
abstract interface class InstallStateStore {
  /// The value of [key], or null when none is stored.
  Future<String?> read(String key);

  /// Every stored key starting with [prefix], with its value (C5).
  Future<Map<String, String>> readPrefix(String prefix);

  /// Stores [value] under [key]: the whole old value or the whole new one
  /// survives a kill (C3). Throws [InstallStateWriteException] (C6).
  Future<void> put(String key, String value);

  /// Removes [key]; removing an absent key succeeds. Throws
  /// [InstallStateWriteException] (C6).
  Future<void> remove(String key);
}

/// A write the store could not complete (C6). The key is
/// indeterminate afterwards: it may hold the old value or the new one.
final class InstallStateWriteException implements Exception {
  InstallStateWriteException(
    this.key,
    this.message, {
    this.cause,
    this.reloadError,
    this.reloadStackTrace,
  });

  /// The key, relative to [installStateNamespace].
  final String key;

  /// What failed.
  final String message;

  /// The platform error, when there was one.
  final Object? cause;

  /// Why the cache could not be reloaded after the failure, when it could
  /// not: the store's reads may then show the refused write.
  final Object? reloadError;

  /// Where [reloadError] was thrown, when it was.
  final StackTrace? reloadStackTrace;

  @override
  String toString() =>
      'InstallStateWriteException($key): $message'
      '${cause == null ? '' : ' ($cause)'}'
      '${reloadError == null ? '' : '; cache not reloaded: $reloadError'}';
}

/// The store of web `none` mode and of tests: a map, lost with the process.
final class InMemoryInstallStateStore implements InstallStateStore {
  InMemoryInstallStateStore([Map<String, String>? initial])
    : _values = {...?initial};

  final Map<String, String> _values;

  /// What is stored, keyed relative to the namespace. For tests.
  @visibleForTesting
  Map<String, String> get snapshot => Map.unmodifiable(_values);

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<Map<String, String>> readPrefix(String prefix) async => {
    for (final MapEntry(:key, :value) in _values.entries)
      if (key.startsWith(prefix)) key: value,
  };

  @override
  Future<void> put(String key, String value) async {
    _values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    _values.remove(key);
  }
}
