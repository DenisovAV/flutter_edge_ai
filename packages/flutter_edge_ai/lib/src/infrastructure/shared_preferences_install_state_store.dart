import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_edge_ai/src/lifecycle/zone_safe_tail.dart';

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
///
/// An app that calls `SharedPreferences.setPrefix` with an allow list must
/// let `fea_v2_` keys through, or this store reads and writes nothing.
///
/// Writes run one at a time across every instance in the isolate, as they
/// all share the one SharedPreferences cache. A read made while a write the
/// platform refuses is running can return the refused value: the cache
/// holds it until the reload after the failure (C6).
final class SharedPreferencesInstallStateStore implements InstallStateStore {
  SharedPreferences? _prefs;

  /// The last write queued by any instance: writes run one at a time, so
  /// the reload after a failed one cannot replace the shared cache while
  /// another write is in it.
  static final _writes = ZoneSafeTail();

  Future<SharedPreferences> get _store async =>
      _prefs ??= await SharedPreferences.getInstance();

  static String _full(String key) => '$installStateNamespace$key';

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
  Future<void> put(String key, String value) => _serial(() async {
    final prefs = await _store;
    await _checked(
      prefs,
      key,
      'not stored',
      () => prefs.setString(_full(key), value),
    );
  });

  @override
  Future<void> remove(String key) => _serial(() async {
    final prefs = await _store;
    // Always to the platform: another tab or writer may hold the key where
    // this engine's cache does not.
    await _checked(prefs, key, 'not removed', () => prefs.remove(_full(key)));
  });

  static Future<void> _serial(Future<void> Function() write) {
    final (previous, ended) = _writes.push();
    final done = previous.then((_) => write());
    done.then<void>((_) => ended.complete(), onError: (_) => ended.complete());
    return done;
  }

  /// C6. The legacy API answers `false` for a write the platform did not
  /// store, and has already changed its Dart cache by then: that cache is
  /// reloaded from the platform's view, and the failure thrown, never
  /// returned quietly. The platform's view is not necessarily the disk:
  /// Android keeps a refused value in memory, so the reload may bring it
  /// back, and the key stays indeterminate until its next completed write.
  /// On the web a write can throw instead (`QuotaExceededError`, or a
  /// `SecurityError` where site data is blocked).
  ///
  /// The reload replaces the cache of the app-wide SharedPreferences
  /// singleton with what the platform holds: a 2.8 key other code has put
  /// in that cache but whose platform write has not landed yet can drop
  /// from the cache (never from the platform).
  static Future<void> _checked(
    SharedPreferences prefs,
    String key,
    String message,
    Future<bool> Function() write,
  ) async {
    Object? cause;
    StackTrace? causeTrace;
    try {
      if (await write()) return;
    } catch (e, st) {
      cause = e;
      causeTrace = st;
    }
    Object? reloadError;
    StackTrace? reloadStackTrace;
    try {
      await prefs.reload();
    } catch (e, st) {
      reloadError = e;
      reloadStackTrace = st;
    }
    final failure = InstallStateWriteException(
      key,
      '$message'
      '${cause == null ? ' (the platform answered false)' : ''}'
      '${reloadError == null ? '' : '; cache not reloaded'}',
      cause: cause,
      reloadError: reloadError,
      reloadStackTrace: reloadStackTrace,
    );
    // A platform error keeps its own stack trace.
    if (causeTrace != null) Error.throwWithStackTrace(failure, causeTrace);
    throw failure;
  }
}
