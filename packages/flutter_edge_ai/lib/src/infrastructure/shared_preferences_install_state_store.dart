import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/infrastructure/checked_prefs_writes.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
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

  /// A value of another type is said, as by [readPrefix], and read as
  /// absent; the marker key included.
  @override
  Future<String?> read(String key) async => _string(await _store, _full(key));

  @override
  Future<Map<String, String>> readPrefix(String prefix) async {
    final prefs = await _store;
    final full = _full(prefix);
    return {
      for (final key in prefs.getKeys())
        if (key.startsWith(full))
          key.substring(installStateNamespace.length): ?_string(prefs, key),
    };
  }

  /// Keys already reported by [_string].
  final Set<String> _reported = {};

  /// The value of the full [key]; null when it is absent, or for a value of
  /// another type: C7
  /// makes the namespace this store's, so such a value was not written by
  /// it. It is said once per key (release builds too) and left as it is;
  /// every other key reads on, so one stray value costs no start.
  String? _string(SharedPreferences prefs, String key) {
    final value = prefs.get(key);
    if (value == null || value is String) return value as String?;
    if (_reported.add(key)) {
      restoreNotice(
        'install storage: SharedPreferences key $key, in the '
        '$installStateNamespace namespace, holds a ${value.runtimeType}, not '
        'a String; it is left as it is and read as absent',
      );
    }
    return null;
  }

  /// C8 counts what the backend stores. localStorage (web) keeps each value
  /// JSON-encoded under the plugin's `flutter.` prefix; natively the key and
  /// the value.
  static int _stored(String fullKey, String value) => kIsWeb
      ? 'flutter.'.length + fullKey.length + jsonEncode(value).length
      : fullKey.length + value.length;

  @override
  Future<void> put(String key, String value) async {
    final prefs = await _store;
    var others = 0;
    for (final k in prefs.getKeys()) {
      if (!k.startsWith(installStateNamespace) || k == _full(key)) continue;
      // A value of another type takes room too: its text measures it.
      others += _stored(k, _string(prefs, k) ?? '${prefs.get(k)}');
    }
    final overhead = installStateNamespace.length + key.length;
    // checkInstallStateBudget counts namespace + key + value; give it this
    // backend's measure of the value, and of the one it replaces.
    final previous = prefs.get(_full(key));
    checkInstallStateBudget(
      key,
      value,
      others,
      storedLength: _stored(_full(key), value) - overhead,
      previousLength: previous is String
          ? _stored(_full(key), previous) - overhead
          : null,
    );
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
