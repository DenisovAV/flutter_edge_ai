/// SharedPreferences writes that report failure.
///
/// `setString` and `remove` answer `false` when the platform did not store
/// the change, and the legacy API has already updated its in-memory cache by
/// then. A caller that ignores the `bool` goes on as if the write had landed,
/// and the cache disagrees with the disk until the next start. These helpers
/// throw instead, after [SharedPreferences.reload] has brought the cache back
/// to what the platform holds.
library;

import 'package:shared_preferences/shared_preferences.dart';

/// A SharedPreferences write that did not complete. A [StateError], as the
/// failed writes of 2.8's stores were, so callers that catch those still do.
final class PrefsWriteException extends StateError {
  PrefsWriteException(this.key, this.operation, {this.cause})
    : super('$operation($key) did not complete');

  /// The full key, as passed to SharedPreferences.
  final String key;

  /// `setString` or `remove`.
  final String operation;

  /// The platform error, or null when the platform answered `false`.
  final Object? cause;

  @override
  String toString() =>
      'PrefsWriteException: $operation($key) did not complete'
      '${cause == null ? ' (the platform answered false)' : ': $cause'}';
}

/// Stores [value] under [key]. Throws [PrefsWriteException].
Future<void> checkedSetString(
  SharedPreferences prefs,
  String key,
  String value,
) => _checked(prefs, key, 'setString', () => prefs.setString(key, value));

/// Removes [key]. Throws [PrefsWriteException].
Future<void> checkedRemove(SharedPreferences prefs, String key) =>
    _checked(prefs, key, 'remove', () => prefs.remove(key));

Future<void> _checked(
  SharedPreferences prefs,
  String key,
  String operation,
  Future<bool> Function() write,
) async {
  Object? cause;
  try {
    if (await write()) return;
  } catch (e) {
    // Web: QuotaExceededError, or a SecurityError where site data is blocked.
    cause = e;
  }
  try {
    await prefs.reload();
  } catch (_) {
    // The write's own failure is the one to report.
  }
  throw PrefsWriteException(key, operation, cause: cause);
}
