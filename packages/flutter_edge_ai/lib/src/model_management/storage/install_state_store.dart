/// The key-value store behind install storage v2: manifests, the store
/// marker and, from PR 2a, the operation journal.
///
/// Durability target: the death of the app process (design Q15 A). The
/// contracts every implementation runs (`test/core/storage/`):
/// - C1 commit, C2 order, C3 atomic per call: a completed write survives a
///   kill of the app process. Asserted on Android and on Linux/Windows; on
///   iOS/macOS (`UserDefaults`) and the web (localStorage) the write is
///   asynchronous and a kill can lose it (known limits R1, R1w).
/// - C4: no multi-key transaction and no compare-and-set; a read-check-write
///   is atomic only inside the lifecycle lane.
/// - C5: [readPrefix] returns exactly the keys whose last completed write was
///   a [put].
/// - C6: a failed write throws [InstallStateWriteException], never returns
///   quietly. The key is then indeterminate.
/// - C7: every key is stored under [installStateNamespace].
/// - C8: at most [maxValueLength] UTF-16 code units per value and
///   [maxNamespaceLength] for the whole namespace (keys and values).
///
/// Keys passed in are relative to the namespace.
library;

import 'package:meta/meta.dart';

/// The prefix of every key the store writes (C7). 2.8 never reads or deletes
/// a key under it.
const String installStateNamespace = 'fea_v2_';

/// C8: the largest value, in UTF-16 code units (localStorage counts those).
const int maxValueLength = 256 * 1024;

/// C8: the whole namespace, keys and values, in UTF-16 code units.
const int maxNamespaceLength = 2 * 1024 * 1024;

/// See the library documentation.
abstract interface class InstallStateStore {
  /// Loads the store. Called once, before any other member.
  Future<void> open();

  /// The value of [key], or null when none is stored.
  Future<String?> read(String key);

  /// Every stored key starting with [prefix], with its value (C5).
  Future<Map<String, String>> readPrefix(String prefix);

  /// Stores [value] under [key]: the whole old value or the whole new one
  /// survives a kill (C3). Throws [InstallStateWriteException] (C6, C8).
  Future<void> put(String key, String value);

  /// Removes [key]; removing an absent key succeeds. Throws
  /// [InstallStateWriteException] (C6).
  Future<void> remove(String key);

  /// Orders every completed write before the next one durably. A no-op under
  /// Q15 A; a power-safe drop-in syncs here.
  Future<void> barrier();
}

/// A write the store could not complete (C6), or one C8 refuses. The key is
/// indeterminate afterwards: it may hold the old value or the new one.
final class InstallStateWriteException implements Exception {
  InstallStateWriteException(this.key, this.message, {this.cause});

  /// The key, relative to [installStateNamespace].
  final String key;

  /// What failed.
  final String message;

  /// The platform error, when there was one.
  final Object? cause;

  @override
  String toString() =>
      'InstallStateWriteException($key): $message'
      '${cause == null ? '' : ' ($cause)'}';
}

/// Checks C8 for a write of [value] under [key] into a namespace whose other
/// keys and values take [othersLength] code units. Throws
/// [InstallStateWriteException]. A write no longer than the value it
/// replaces ([previousLength], measured as [storedLength] is) grows nothing
/// and is never refused: a manifest losing a file must be writable in a
/// namespace already at its limit.
void checkInstallStateBudget(
  String key,
  String value,
  int othersLength, {
  int? storedLength,
  int? previousLength,
}) {
  final stored = storedLength ?? value.length;
  if (previousLength != null && stored <= previousLength) return;
  if (stored > maxValueLength) {
    throw InstallStateWriteException(
      key,
      'value of $stored code units exceeds the per-value limit of '
      '$maxValueLength',
    );
  }
  final total =
      othersLength + installStateNamespace.length + key.length + stored;
  if (total > maxNamespaceLength) {
    throw InstallStateWriteException(
      key,
      'the $installStateNamespace namespace would take $total code units, '
      'over its limit of $maxNamespaceLength',
    );
  }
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
  Future<void> open() async {}

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<Map<String, String>> readPrefix(String prefix) async => {
    for (final MapEntry(:key, :value) in _values.entries)
      if (key.startsWith(prefix)) key: value,
  };

  @override
  Future<void> put(String key, String value) async {
    var others = 0;
    for (final MapEntry(key: k, value: v) in _values.entries) {
      if (k == key) continue;
      others += installStateNamespace.length + k.length + v.length;
    }
    checkInstallStateBudget(
      key,
      value,
      others,
      previousLength: _values[key]?.length,
    );
    _values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    _values.remove(key);
  }

  @override
  Future<void> barrier() async {}
}
