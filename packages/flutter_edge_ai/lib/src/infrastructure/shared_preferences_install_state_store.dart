import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// [InstallStateStore] over SharedPreferences, on every platform but web
/// `none` mode (design Q16).
///
/// It uses the legacy `SharedPreferences` API on purpose: on Android its
/// writes go through `commit()`, which is synchronous and old-or-new (C1-C3).
/// `SharedPreferencesAsync` would write through DataStore. A test pins this
/// (R7).
///
/// Known limits: on iOS/macOS `UserDefaults` and on the web localStorage
/// write asynchronously, so a kill right after a write can lose it (R1,
/// R1w); on Linux/Windows the plugin rewrites its whole file, and a kill
/// during that rewrite can lose every key (R3).
final class SharedPreferencesInstallStateStore implements InstallStateStore {
  SharedPreferencesInstallStateStore({
    Future<SharedPreferences> Function()? prefsProvider,
  }) : _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  final Future<SharedPreferences> Function() _prefsProvider;
  SharedPreferences? _prefs;

  Future<SharedPreferences> get _store async =>
      _prefs ??= await _prefsProvider();

  static String _full(String key) => '$installStateNamespace$key';

  @override
  Future<void> open() async {
    await _store;
  }

  /// A value of another type under the namespace was not written by this
  /// store (C7): it reads as absent.
  @override
  Future<String?> read(String key) async {
    final value = (await _store).get(_full(key));
    return value is String ? value : null;
  }

  @override
  Future<Map<String, String>> readPrefix(String prefix) async {
    final prefs = await _store;
    final full = _full(prefix);
    return {
      for (final key in prefs.getKeys())
        if (key.startsWith(full))
          if (prefs.get(key) case final String value)
            key.substring(installStateNamespace.length): value,
    };
  }

  @override
  Future<void> put(String key, String value) async {
    final prefs = await _store;
    await _checked(
      prefs,
      key,
      'not stored',
      () => prefs.setString(_full(key), value),
    );
  }

  @override
  Future<void> remove(String key) async {
    final prefs = await _store;
    if (!prefs.containsKey(_full(key))) return;
    await _checked(prefs, key, 'not removed', () => prefs.remove(_full(key)));
  }

  /// C6. The legacy API answers `false` for a write the platform did not
  /// store, and has already changed its in-memory cache by then: the cache
  /// is reloaded from the platform, and the failure thrown, never returned
  /// quietly. On the web a write can throw instead (`QuotaExceededError`,
  /// or a `SecurityError` where site data is blocked).
  static Future<void> _checked(
    SharedPreferences prefs,
    String key,
    String message,
    Future<bool> Function() write,
  ) async {
    Object? cause;
    try {
      if (await write()) return;
    } catch (e) {
      cause = e;
    }
    try {
      await prefs.reload();
    } catch (_) {
      // The write's own failure is the one to report.
    }
    throw InstallStateWriteException(
      key,
      cause == null ? '$message (the platform answered false)' : message,
      cause: cause,
    );
  }

  @override
  Future<void> barrier() async {}
}
