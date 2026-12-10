// Web install storage and other tabs (PR W): an install holds a Web Lock on
// where it stores bytes until its record is written, so no uninstall,
// replacement, start clean-up or cache eviction, in this tab or another,
// deletes them; the start clean-up deletes core's cache entries nothing
// keeps; and a page without Web Locks is told to keep to one tab.
//
// Records are not kept consistent across tabs: localStorage reaches another
// tab late (measured, see web_locks.dart), so installs and uninstalls are
// one tab's at a time. These tests are about bytes.
//
// The second tab is a same-origin iframe: it shares this page's
// localStorage, Cache API, OPFS and Web Locks, and holds locks as a client
// of its own, as another tab does. The suite runs the real web
// SharedPreferences plugin over localStorage (as
// install_state_store_web_test.dart does) and evaluates
// web_page_script_stand_ins.js for the page scripts core calls.
//
// tool/test_all.sh runs it under dart2js and dart2wasm; by hand:
//   flutter test --platform chrome test/web/web_locks_test.dart
//   flutter test --platform chrome --wasm test/web/web_locks_test.dart
@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_interop_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_cache_interop.dart'
    show WebCacheInterop, WebModelBody;
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/lifecycle/web_locks.dart';
import 'package:flutter_edge_ai/src/model_management/managers/web_model_manager.dart';
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
import 'package:flutter_edge_ai/src/model_management/web_stored_bytes.dart';
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_web/shared_preferences_web.dart';

const _cacheName = 'flutter_gemma_models';
const _mark = 'locks_test';

@JS('eval')
external JSAny? _eval(JSString source);

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external JSPromise<JSString> text();
}

@JS('__locksTest.serve')
external void _serve(JSString url, JSUint8Array bytes);

@JS('__locksTest.stall')
external void _stallJs(JSString url);

@JS('__locksTest.unstall')
external void _unstallJs(JSString url);

@JS('__locksTest.cacheHas')
external JSPromise<JSBoolean> _cacheHasJs(JSString key);

@JS('__locksTest.cachePut')
external JSPromise<JSAny?> _cachePutJs(JSString key);

@JS('__locksTest.header')
external JSPromise<JSString?> _headerJs(JSString key, JSString name);

@JS('__locksTest.cachePutAt')
external JSPromise<JSAny?> _cachePutAtJs(
  JSString key,
  JSString header,
  JSString value,
);

@JS('__locksTest.opfsWrite')
external JSPromise<JSAny?> _opfsWriteJs(JSString name);

@JS('__locksTest.opfsHas')
external JSPromise<JSBoolean> _opfsHasJs(JSString name);

@JS('__locksTest.tabHold')
external JSPromise<JSAny?> _tabHoldJs(JSString name, JSString mode);

@JS('__locksTest.tabRelease')
external void _tabReleaseJs(JSString name);

@JS('__locksTest.failNextCachePut')
external void _failNextCachePut();

@JS('__locksTest.failNextCachesOpen')
external void _failNextCachesOpen();

@JS('__locksTest.hideLocks')
external void _hideLocks();

@JS('__locksTest.showLocks')
external void _showLocks();

@JS('__locksTest.tabSet')
external void _tabSetJs(JSString key, JSString value, JSString prefix);

/// The other tab stores [value] under the preference [key], as the web
/// SharedPreferences plugin writes it under [prefix].
void _tabSet(String key, String value, {String prefix = 'flutter.'}) =>
    _tabSetJs(key.toJS, jsonEncode(value).toJS, prefix.toJS);

@JS('__locksTest.reset')
external JSPromise<JSAny?> _reset(JSString cache, JSString mark);

const _helpers = r'''
const served = new Map();
const stalled = new Map();
const unstallers = new Map();
const realFetch = window.fetch.bind(window);
window.fetch = (input, init) => {
  const url = typeof input === 'string' ? input : input.url;
  const bytes = served.get(url);
  if (bytes === undefined) return realFetch(input, init);
  const respond = () => new Response(bytes, {
    status: 200, headers: {'Content-Length': String(bytes.length)},
  });
  const gate = stalled.get(url);
  return gate ? gate.then(respond) : Promise.resolve(respond());
};
let frame = null;
const tab = () => {
  if (!frame) {
    frame = document.createElement('iframe');
    frame.src = 'about:blank';
    document.body.appendChild(frame);
  }
  return frame.contentWindow;
};
const holds = new Map();
window.__locksTest = {
  serve(url, bytes) { served.set(url, bytes); },
  // The download of [url] waits until unstall.
  stall(url) { stalled.set(url, new Promise((r) => unstallers.set(url, r))); },
  unstall(url) { const r = unstallers.get(url); if (r) r(); },
  async cacheHas(key) {
    return (await (await caches.open('flutter_gemma_models')).match(key)) !== undefined;
  },
  async cachePut(key) {
    await (await caches.open('flutter_gemma_models')).put(key, new Response('x'));
  },
  async header(key, name) {
    const hit = await (await caches.open('flutter_gemma_models')).match(key);
    return hit ? hit.headers.get(name) : null;
  },
  async cachePutAt(key, header, value) {
    await (await caches.open('flutter_gemma_models'))
        .put(key, new Response('x', {headers: {[header]: value}}));
  },
  async opfsWrite(name) {
    const dir = await navigator.storage.getDirectory();
    const w = await (await dir.getFileHandle(name, {create: true})).createWritable();
    await w.write(new Uint8Array([1]));
    await w.close();
  },
  async opfsHas(name) {
    const dir = await navigator.storage.getDirectory();
    try { await dir.getFileHandle(name); return true; } catch (_) { return false; }
  },
  // The other tab takes [name] and keeps it until tabRelease.
  tabHold(name, mode) {
    return new Promise((granted) => {
      tab().navigator.locks.request(name, {mode}, () => {
        granted();
        return new Promise((release) => holds.set(name, release));
      });
    });
  },
  tabRelease(name) { const r = holds.get(name); if (r) { holds.delete(name); r(); } },
  tabSet(key, value, prefix) {
    tab().localStorage.setItem((prefix || 'flutter.') + key, value);
  },
  // The next Cache.put rejects as a full quota does.
  failNextCachePut() {
    const real = Cache.prototype.put;
    Cache.prototype.put = function () {
      Cache.prototype.put = real;
      return Promise.reject(new DOMException('quota', 'QuotaExceededError'));
    };
  },
  // The next caches.open rejects.
  failNextCachesOpen() {
    const real = CacheStorage.prototype.open;
    CacheStorage.prototype.open = function () {
      CacheStorage.prototype.open = real;
      return Promise.reject(new DOMException('refused', 'SecurityError'));
    };
  },
  hideLocks() {
    Object.defineProperty(navigator, 'locks', {value: undefined, configurable: true});
  },
  showLocks() { delete navigator.locks; },
  async reset(cache, mark) {
    for (const name of [cache, cache + '_stored']) {
      const c = await caches.open(name);
      for (const request of await c.keys()) {
        if (decodeURIComponent(request.url).includes(mark)) await c.delete(request);
      }
    }
    const dir = await navigator.storage.getDirectory();
    for await (const name of dir.keys()) {
      if (name.includes(mark)) await dir.removeEntry(name);
    }
  },
};
''';

var _served = 0;

String _url(List<int> bytes) {
  final url = 'https://models.test/${_mark}_f${_served++}.litertlm';
  _serve(url.toJS, Uint8List.fromList(bytes).toJS);
  return url;
}

/// Whether the cache has [key], stored as the handlers store it.
Future<bool> _cached(String key) async =>
    (await _cacheHasJs(UrlUtils.normalizeUrl(key).toJS).toDart).toDart;

/// Puts an entry under [key], as the handlers store it, with no metadata.
Future<void> _putBare(String key) =>
    _cachePutJs(UrlUtils.normalizeUrl(key).toJS).toDart;

/// Puts an entry under [key] whose own time says it was stored [age] ago, as
/// core's cache writes it now, with no metadata.
Future<void> _putStamped(String key, Duration age) => _cachePutAtJs(
  UrlUtils.normalizeUrl(key).toJS,
  WebCacheInterop.storedAtHeader.toJS,
  '${DateTime.now().subtract(age).millisecondsSinceEpoch}'.toJS,
).toDart;

/// Old metadata for [key] this tab sees, written [age] ago.
Future<void> _oldMetadata(String key, Duration age) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
    'web_cache_${key.hashCode.abs()}',
    jsonEncode({
      'url': key,
      'sizeInBytes': 1,
      'timestamp': DateTime.now().subtract(age).toIso8601String(),
      'cacheKey': UrlUtils.normalizeUrl(key),
    }),
  );
}

/// Puts an entry under [key] with metadata this tab sees, written [age] ago
/// (two hours: older than anything the clean-up keeps as fresh).
Future<void> _put(String key, {Duration age = const Duration(hours: 2)}) async {
  await _putBare(key);
  await _oldMetadata(key, age);
}

Future<bool> _inOpfs(String name) async =>
    (await _opfsHasJs(name.toJS).toDart).toDart;

Future<void> _tabHold(String name, String mode) =>
    _tabHoldJs(name.toJS, mode.toJS).toDart;

void _tabRelease(String name) => _tabReleaseJs(name.toJS);

String _cacheLock(String key) =>
    webStoreLockName(WebCacheLocation(_cacheName, key));

Future<void> _installLlm(String url, String filename) =>
    FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromNetwork(url, filename: filename).install();

/// A stored record of [id] from [url], as [fields] change it; [indexed]
/// false leaves it out of the record index.
Future<void> _storeRecord(
  String id,
  String url, {
  Map<String, Object?> fields = const {},
  bool indexed = true,
}) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
    'model_$id',
    jsonEncode({
      'id': id,
      'source': {'type': 'network', 'url': url},
      'installedAt': DateTime.utc(2026, 12, 9).toIso8601String(),
      'sizeBytes': -1,
      'type': 'ModelType.inference',
      'hasLoraWeights': false,
      ...fields,
    }),
  );
  if (indexed) {
    final index = prefs.getString('model_index');
    await prefs.setString(
      'model_index',
      jsonEncode([
        ...(index == null ? const [] : jsonDecode(index) as List),
        id,
      ]),
    );
  }
}

@JS('localStorage.getItem')
external JSString? _getItem(JSString key);

bool _storageHasKey(String key) => _getItem(key.toJS) != null;

/// [body] with release warnings collected.
Future<List<String>> _warningsOf(Future<void> Function() body) async {
  final warnings = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        if (line.startsWith('[flutter_edge_ai] WARNING:')) warnings.add(line);
        parent.print(zone, line);
      },
    ),
  );
  return warnings;
}

/// Whether the lock [name] becomes taken within a second (an install
/// holding it).
Future<bool> _becomesHeld(String name) async {
  for (var i = 0; i < 50; i++) {
    final probe = await tryAcquireWebLock(name, what: 'the test');
    if (probe == null) return true;
    await probe.release();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalPlatform = SharedPreferencesStorePlatform.instance;

  setUpAll(() async {
    _eval(_helpers.toJS);
    final standIns = await _fetch('web_page_script_stand_ins.js'.toJS).toDart;
    expect(standIns.ok, isTrue, reason: 'web_page_script_stand_ins.js');
    _eval(await standIns.text().toDart);
  });

  /// A page start in [mode] over the real web preferences (localStorage),
  /// emptied, as a first visit.
  Future<void> start(WebStorageMode mode, {String? prefix}) async {
    await _reset(_cacheName.toJS, _mark.toJS).toDart;
    SharedPreferencesStorePlatform.instance = SharedPreferencesPlugin();
    await SharedPreferencesStorePlatform.instance.clear();
    SharedPreferences.resetStatic();
    if (prefix != null) SharedPreferences.setPrefix(prefix);
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(webStorageMode: mode);
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
  }

  tearDown(() async {
    ServiceRegistry.reset();
    await _reset(_cacheName.toJS, _mark.toJS).toDart;
    SharedPreferencesStorePlatform.instance = originalPlatform;
    SharedPreferences.resetStatic();
  });

  group('lock names', () {
    test('are fixed: two releases in two tabs must agree on them', () {
      expect(
        webStoreLockName(WebOpfsLocation('m.litertlm')),
        'fea_store:opfs:m.litertlm',
      );
      expect(
        webStoreLockName(
          WebCacheLocation(_cacheName, 'https://models.test/m.litertlm?x=1'),
        ),
        'fea_store:cache:https://models.test/m.litertlm',
      );
      expect(
        webStoreLockName(WebCacheLocation(_cacheName, 'assets/m.litertlm')),
        'fea_store:cache:${Uri.base.resolve('assets/m.litertlm')}',
      );
      expect(
        () => webStoreLockName(const WebNoLocation()),
        throwsArgumentError,
      );
    });

    test('a refused request names the lock and what it was for', () async {
      // Web Locks refuse names starting with '-'.
      await expectLater(
        tryAcquireWebLock('-bad', what: 'the test'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('-bad'), contains('the test')),
          ),
        ),
      );
    });

    test('a released lock is free at once', () async {
      final hold = await acquireWebLock('${_mark}_release', what: 'the test');
      await hold.release();

      final again = await tryAcquireWebLock('${_mark}_release', what: 'test');
      expect(again, isNotNull);
      await again!.release();
    });
  });

  group('bytes an install stores now', () {
    test(
      'an install holds where it stores until its record is written',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([21, 22]);
        _stallJs(url.toJS);
        final install = _installLlm(url, '${_mark}_storing.litertlm');

        final held = await _becomesHeld(_cacheLock(url));
        _unstallJs(url.toJS);
        await install;

        expect(held, isTrue, reason: 'held while the download runs');
        final after = await tryAcquireWebLock(_cacheLock(url), what: 'test');
        expect(after, isNotNull, reason: 'released once recorded');
        await after!.release();
      },
    );

    test('a bundled install holds its entry too', () async {
      await start(WebStorageMode.cacheApi);
      const name = '${_mark}_bundled.litertlm';
      _serve('/$name'.toJS, Uint8List.fromList([1, 2]).toJS);
      _stallJs('/$name'.toJS);
      final install = FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromBundled(name).install();

      final held = await _becomesHeld(_cacheLock(name));
      _unstallJs('/$name'.toJS);
      await install;

      expect(held, isTrue);
    });

    test('two installs of one URL share its entry\'s lock', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([23, 24]);
      await _tabHold(_cacheLock(url), 'shared');
      addTearDown(() => _tabRelease(_cacheLock(url)));

      // The other tab stores the same URL: this install does not wait.
      await _installLlm(
        url,
        '${_mark}_shared.litertlm',
      ).timeout(const Duration(seconds: 10));
      expect(await _cached(url), isTrue);
    });

    test(
      'another tab storing a cache entry keeps it from an uninstall',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([3, 4]);
        const name = '${_mark}_held.litertlm';
        await _installLlm(url, name);
        await _tabHold(_cacheLock(url), 'shared');
        addTearDown(() => _tabRelease(_cacheLock(url)));

        await FlutterEdgeAi.uninstallModel(name);

        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
        expect(await _cached(url), isTrue, reason: 'the other tab stores it');
      },
    );

    test('another tab storing the replaced entry keeps it', () async {
      await start(WebStorageMode.cacheApi);
      final older = _url([5, 6]);
      const name = '${_mark}_replaced.litertlm';
      await _installLlm(older, name);
      await _tabHold(_cacheLock(older), 'shared');
      addTearDown(() => _tabRelease(_cacheLock(older)));

      await _installLlm(_url([7, 8]), name);

      expect(await _cached(older), isTrue);
    });

    test('this tab\'s own install in flight keeps a replaced entry '
        '(#971\'s race)', () async {
      await start(WebStorageMode.cacheApi);
      final shared = _url([9, 10]);
      const name = '${_mark}_y.litertlm';
      await _installLlm(shared, name);
      // An install of another name from the same URL has stored the entry
      // and not yet written its record: it holds the entry's lock.
      final hold = await acquireWebLock(
        _cacheLock(shared),
        what: 'the test',
        shared: true,
      );
      addTearDown(hold.release);

      await _installLlm(_url([11, 12]), name);

      expect(await _cached(shared), isTrue);
    });

    test(
      'another tab writing an OPFS file refuses this install of it',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_contended.litertlm';
        final lock = webStoreLockName(WebOpfsLocation(name));
        await _tabHold(lock, 'exclusive');
        addTearDown(() => _tabRelease(lock));

        await expectLater(
          _installLlm(_url([13, 14]), name),
          throwsA(isA<StateError>()),
        );
        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      },
    );

    test(
      'an uninstall that keeps an OPFS file another tab writes says so',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_opfs_kept.litertlm';
        await _installLlm(_url([15, 16]), name);
        final lock = webStoreLockName(WebOpfsLocation(name));
        await _tabHold(lock, 'exclusive');
        addTearDown(() => _tabRelease(lock));

        final warnings = await _warningsOf(
          () => FlutterEdgeAi.uninstallModel(name),
        );

        expect(await _inOpfs(name), isTrue);
        expect(warnings, hasLength(1));
      },
    );
  });

  group('the start clean-up', () {
    test('runs at initialize, and deletes an entry nothing keeps, and only '
        'that', () async {
      await start(WebStorageMode.cacheApi);
      final recorded = _url([17, 18]);
      await _installLlm(recorded, '${_mark}_recorded.litertlm');
      final stray = 'https://models.test/${_mark}_stray.litertlm';
      await _put(stray);
      await _opfsWriteJs('${_mark}_root_file'.toJS).toDart;

      await FlutterEdgeAi.initialize(webStorageMode: WebStorageMode.cacheApi);

      expect(await _cached(stray), isFalse);
      expect(await _cached(recorded), isTrue);
      expect(await _inOpfs('${_mark}_root_file'), isTrue);
    });

    test('is not part of the restore, which a lane step may wait for (an '
        'uninstall that started during the page start)', () async {
      // Inside the restore, the clean-up's lane step would queue behind
      // such an uninstall step, which waits for the restore: neither ends.
      // The window is microtasks wide, so this holds the rule itself: the
      // restore alone deletes nothing.
      await start(WebStorageMode.cacheApi);
      final stray = 'https://models.test/${_mark}_not_in_restore.litertlm';
      await _put(stray);
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;

      manager.forgetInitialization();
      await manager.initialize();

      expect(await _cached(stray), isTrue);
      await startWebStoredBytes();
      expect(await _cached(stray), isFalse, reason: 'the premise');
    });

    test('keeps an asset\'s and a bundled file\'s entries, whatever their '
        'names', () async {
      await start(WebStorageMode.cacheApi);
      const path = 'models/${_mark}_[a]|b.litertlm';
      final asset = ModelSource.asset(path) as AssetSource;
      await _put(asset.normalizedPath);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromAsset(path).install();
      const bundled = '${_mark}_b|c.litertlm';
      await _put(bundled);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromBundled(bundled).install();

      await sweepWebStoredBytes();

      expect(await _cached(asset.normalizedPath), isTrue);
      expect(await _cached(bundled), isTrue);
    });

    test('keeps the entry of a record without a location (2.8\'s)', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([19, 20]);
      await _put(url);
      await _storeRecord('${_mark}_28.litertlm', url);

      await sweepWebStoredBytes();

      expect(await _cached(url), isTrue);
    });

    test('keeps the entry of a record the index lost', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([25, 26]);
      await _put(url);
      await _storeRecord('${_mark}_unindexed.litertlm', url, indexed: false);

      await sweepWebStoredBytes();

      expect(await _cached(url), isTrue);
    });

    for (final byLocation in [false, true]) {
      test(
        'keeps an entry a later release\'s record names '
        '${byLocation ? 'by its location alone' : 'by its source'}',
        () async {
          await start(WebStorageMode.cacheApi);
          final url = 'https://models.test/${_mark}_later.litertlm?v=2';
          await _put(url);
          await _storeRecord(
            '${_mark}_later.litertlm',
            byLocation ? 'https://models.test/other' : url,
            fields: {
              'type': 'ModelType.later',
              if (byLocation)
                'location': WebCacheLocation(
                  _cacheName,
                  UrlUtils.normalizeUrl(url),
                ).encode(),
            },
          );

          await sweepWebStoredBytes();

          expect(await _cached(url), isTrue);
        },
      );
    }

    test('keeps everything while a record\'s location cannot be read, and '
        'says which', () async {
      await start(WebStorageMode.cacheApi);
      final stray = 'https://models.test/${_mark}_stray_unread.litertlm';
      await _put(stray);
      await _storeRecord(
        '${_mark}_unread.litertlm',
        'https://models.test/x',
        fields: {'location': 'idb:later'},
      );

      final warnings = await _warningsOf(sweepWebStoredBytes);

      expect(await _cached(stray), isTrue);
      expect(warnings.single, contains('${_mark}_unread.litertlm'));
    });

    test('keeps an entry an active model reads', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([27, 28]);
      const name = '${_mark}_active.litertlm';
      await _installLlm(url, name);
      // The active model's record is gone; its bytes are not.
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('model_$name');
      await prefs.setString('model_index', jsonEncode(<String>[]));

      await sweepWebStoredBytes();

      expect(await _cached(url), isTrue);
    });

    test('keeps an entry another tab is storing', () async {
      await start(WebStorageMode.cacheApi);
      final stray = 'https://models.test/${_mark}_storing.litertlm';
      await _put(stray);
      await _tabHold(_cacheLock(stray), 'shared');
      addTearDown(() => _tabRelease(_cacheLock(stray)));

      await sweepWebStoredBytes();

      expect(await _cached(stray), isTrue);
    });

    test('decides by the time on the entry itself when it has one: keeps '
        'one stored again within the hour whose old metadata is all this tab '
        'sees, and deletes an old one with no metadata', () async {
      await start(WebStorageMode.cacheApi);
      // Another tab stored the URL again; its new metadata and record have
      // not reached this tab, the old metadata has.
      final again = 'https://models.test/${_mark}_again.litertlm';
      await _putStamped(again, const Duration(minutes: 1));
      await _oldMetadata(again, const Duration(days: 2));
      final old = 'https://models.test/${_mark}_stamped_old.litertlm';
      await _putStamped(old, const Duration(hours: 2));

      await sweepWebStoredBytes();

      expect(await _cached(again), isTrue);
      expect(await _cached(old), isFalse);
    });

    test('the time an install writes on the entry is in a fixed format: '
        'tabs of two releases must agree on it', () async {
      await start(WebStorageMode.cacheApi);
      expect(WebCacheInterop.storedAtHeader, 'x-flutter-edge-ai-stored-at');
      final cache =
          (ServiceRegistry.instance.downloadService as WebDownloadService)
              .cacheService;
      final url = 'https://models.test/${_mark}_header.litertlm';
      final before = DateTime.now().millisecondsSinceEpoch;
      await cache.cacheModel(url, WebModelBody.ofBytes(Uint8List(1)));
      final stamped = int.parse(
        (await _headerJs(
          UrlUtils.normalizeUrl(url).toJS,
          WebCacheInterop.storedAtHeader.toJS,
        ).toDart)!.toDart,
      );
      expect(
        stamped,
        inInclusiveRange(before, DateTime.now().millisecondsSinceEpoch),
      );
    });

    test('keeps an entry whose metadata this tab cannot see (another tab '
        'may be storing it, its metadata not here yet)', () async {
      await start(WebStorageMode.cacheApi);
      final unseen = 'https://models.test/${_mark}_unseen.litertlm';
      await _putBare(unseen);

      await sweepWebStoredBytes();

      expect(await _cached(unseen), isTrue);
    });

    test('keeps an entry whose metadata is fresh, and deletes an old one '
        'with its metadata', () async {
      await start(WebStorageMode.cacheApi);
      // Cached for URLs with a query: the metadata is stored under that
      // URL, not under the entry's key.
      final fresh = 'https://models.test/${_mark}_fresh.litertlm?v=1';
      final old = 'https://models.test/${_mark}_old.litertlm?v=1';
      await _put(fresh, age: const Duration(minutes: 5));
      await _put(old);
      final prefs = await SharedPreferences.getInstance();

      await sweepWebStoredBytes();

      expect(await _cached(fresh), isTrue);
      expect(await _cached(old), isFalse);
      expect(
        prefs.getString('web_cache_${old.hashCode.abs()}'),
        isNull,
        reason: 'its metadata too',
      );
    });

    test('an uninstall under an app prefix that holds "model_" frees its '
        'entry', () async {
      addTearDown(() {
        SharedPreferences.resetStatic();
        SharedPreferences.setPrefix('flutter.');
      });
      await start(WebStorageMode.cacheApi, prefix: 'my_model_app.');
      expect(
        _storageHasKey('my_model_app.model_index'),
        isFalse,
        reason: 'the premise: nothing stored yet',
      );
      final url = _url([33, 34]);
      const name = '${_mark}_model_prefix.litertlm';
      await _installLlm(url, name);

      expect(
        _storageHasKey('my_model_app.model_$name'),
        isTrue,
        reason: 'the premise: stored under the app prefix',
      );

      await FlutterEdgeAi.uninstallModel(name);

      expect(await _cached(url), isFalse);
    });

    test('reads another tab\'s records under the app\'s own preferences '
        'prefix, indexed or not', () async {
      addTearDown(() {
        SharedPreferences.resetStatic();
        SharedPreferences.setPrefix('flutter.');
      });
      await start(WebStorageMode.cacheApi, prefix: 'app_$_mark.');
      final url = 'https://models.test/${_mark}_prefixed.litertlm';
      await _put(url);
      const id = '${_mark}_prefixed.litertlm';
      const prefix = 'app_$_mark.';
      // No record index: saveModel writes the record first, and an index
      // can be lost.
      _tabSet(
        'model_$id',
        jsonEncode({
          'id': id,
          'source': {'type': 'network', 'url': url},
          'installedAt': DateTime.utc(2026, 12, 9).toIso8601String(),
          'sizeBytes': -1,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
          'location': WebCacheLocation(_cacheName, url).encode(),
        }),
        prefix: prefix,
      );

      await sweepWebStoredBytes();

      expect(await _cached(url), isTrue);
    });

    test('keeps the entry of a record another tab wrote after this tab read '
        'its preferences', () async {
      await start(WebStorageMode.cacheApi);
      await SharedPreferences.getInstance();
      final url = 'https://models.test/${_mark}_other_tab.litertlm';
      await _put(url);
      const id = '${_mark}_other_tab.litertlm';
      _tabSet(
        'model_$id',
        jsonEncode({
          'id': id,
          'source': {'type': 'network', 'url': url},
          'installedAt': DateTime.utc(2026, 12, 9).toIso8601String(),
          'sizeBytes': -1,
          'type': 'ModelType.inference',
          'hasLoraWeights': false,
          'location': WebCacheLocation(_cacheName, url).encode(),
        }),
      );

      await sweepWebStoredBytes();

      expect(await _cached(url), isTrue);
    });

    test('waits for this tab\'s running step', () async {
      await start(WebStorageMode.cacheApi);
      final stray = 'https://models.test/${_mark}_after_step.litertlm';
      await _put(stray);
      final step = Completer<void>();
      final running = ServiceRegistry.instance.lifecycleLane.run(
        () => step.future,
      );
      var swept = false;
      final sweep = sweepWebStoredBytes().then((_) => swept = true);

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(swept, isFalse);
      step.complete();
      await running;
      await sweep;
      expect(await _cached(stray), isFalse);
    });

    test('an install clearing an OPFS file no record names waits for this '
        'tab\'s running step too', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_opfs_after_step.litertlm';
      await _opfsWriteJs(name.toJS).toDart;
      final step = Completer<void>();
      final running = ServiceRegistry.instance.lifecycleLane.run(
        () => step.future,
      );
      var cleared = false;
      final clear = clearReplacedWebOpfsFile(
        name,
        ModelSource.network('https://models.test/$name') as NetworkSource,
      ).then((_) => cleared = true);

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(cleared, isFalse);
      expect(await _inOpfs(name), isTrue);
      step.complete();
      await running;
      await clear;
      expect(await _inOpfs(name), isFalse, reason: 'the premise: it clears');
    });

    test('a cache that cannot be listed is said in release builds', () async {
      await start(WebStorageMode.cacheApi);

      _failNextCachesOpen();
      final warnings = await _warningsOf(startWebStoredBytes);

      expect(warnings.single, contains('clean-up'));
    });

    test('deletes nothing on a page that stores nothing', () async {
      await start(WebStorageMode.none);
      final stray = 'https://models.test/${_mark}_none.litertlm';
      await _put(stray);

      await sweepWebStoredBytes();

      expect(await _cached(stray), isTrue);
    });
  });

  group('the cache\'s own eviction', () {
    test('on a full quota keeps old entries records name, whatever their '
        'names, and deletes an old one nothing keeps', () async {
      await start(WebStorageMode.cacheApi);
      final recorded = _url([29, 30]);
      await _installLlm(recorded, '${_mark}_old_recorded.litertlm');
      const path = 'models/${_mark}_[e]|v.litertlm';
      final asset = ModelSource.asset(path) as AssetSource;
      await _putBare(asset.normalizedPath);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromAsset(path).install();
      final stray = 'https://models.test/${_mark}_old_stray.litertlm';
      // Every entry's metadata says it is 40 days old.
      for (final key in [recorded, asset.normalizedPath, stray]) {
        await _put(key, age: const Duration(days: 40));
      }
      final cache =
          (ServiceRegistry.instance.downloadService as WebDownloadService)
              .cacheService;

      _failNextCachePut();
      await cache.cacheModel(
        'https://models.test/${_mark}_new.litertlm',
        WebModelBody.ofBytes(Uint8List.fromList([1])),
      );

      expect(await _cached(recorded), isTrue);
      expect(await _cached(asset.normalizedPath), isTrue);
      expect(await _cached(stray), isFalse);
    });

    test('on a full quota keeps an entry stored again within the hour, '
        'whatever its metadata says', () async {
      await start(WebStorageMode.cacheApi);
      final again = 'https://models.test/${_mark}_evict_again.litertlm';
      await _putStamped(again, const Duration(minutes: 1));
      await _oldMetadata(again, const Duration(days: 40));
      final cache =
          (ServiceRegistry.instance.downloadService as WebDownloadService)
              .cacheService;

      _failNextCachePut();
      await cache.cacheModel(
        'https://models.test/${_mark}_new2.litertlm',
        WebModelBody.ofBytes(Uint8List.fromList([1])),
      );

      expect(await _cached(again), isTrue);
    });

    test(
      'keeps everything while a record\'s location cannot be read',
      () async {
        await start(WebStorageMode.cacheApi);
        await _storeRecord(
          '${_mark}_unread_evict.litertlm',
          'https://models.test/x',
          fields: {'location': 'idb:later'},
        );
        var deleted = false;

        final ran = await deleteCacheEntryUnlessKept(
          'https://models.test/${_mark}_evict_stray.litertlm',
          () async => deleted = true,
        );

        expect((ran, deleted), (false, false));
      },
    );
  });

  group('a page without Web Locks', () {
    test(
      'is told at start to keep to one tab, and the clean-up is off',
      () async {
        await start(WebStorageMode.cacheApi);
        _hideLocks();
        addTearDown(_showLocksAgain);
        expect(webLocksAvailable, isFalse);
        final stray = 'https://models.test/${_mark}_no_locks.litertlm';
        await _put(stray);

        final warnings = await _warningsOf(startWebStoredBytes);

        expect(warnings.single, contains('one tab at a time'));
        expect(await _cached(stray), isTrue);
      },
    );

    test(
      'installs and uninstalls as before: an OPFS install is not refused',
      () async {
        await start(WebStorageMode.streaming);
        _hideLocks();
        addTearDown(_showLocksAgain);
        const name = '${_mark}_no_locks.litertlm';

        await _installLlm(_url([31, 32]), name);
        expect(await _inOpfs(name), isTrue);
        await FlutterEdgeAi.uninstallModel(name);
        expect(await _inOpfs(name), isFalse);
      },
    );
  });
}

void _showLocksAgain() => _showLocks();
