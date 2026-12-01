import 'package:flutter_edge_ai/src/infrastructure/checked_prefs_writes.dart';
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
    var others = 0;
    for (final k in prefs.getKeys()) {
      if (!k.startsWith(installStateNamespace) || k == _full(key)) continue;
      if (prefs.get(k) case final String v) others += k.length + v.length;
    }
    checkInstallStateBudget(key, value, others);
    try {
      await checkedSetString(prefs, _full(key), value);
    } on PrefsWriteException catch (e) {
      throw InstallStateWriteException(key, 'not stored', cause: e);
    }
  }

  @override
  Future<void> remove(String key) async {
    final prefs = await _store;
    if (!prefs.containsKey(_full(key))) return;
    try {
      await checkedRemove(prefs, _full(key));
    } on PrefsWriteException catch (e) {
      throw InstallStateWriteException(key, 'not removed', cause: e);
    }
  }

  @override
  Future<void> barrier() async {}
}
