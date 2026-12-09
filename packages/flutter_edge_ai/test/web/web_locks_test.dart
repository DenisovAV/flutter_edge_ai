// Web install storage across tabs (PR W): every lane step of every tab of
// the origin runs under one Web Lock and starts from the stored
// preferences; an install holds a Web Lock on where it stores bytes until
// its record is written, so no uninstall, replacement or start clean-up, in
// this tab or another, deletes them; the clean-up deletes core's cache
// entries nothing keeps; and a browser without Web Locks keeps main's
// behaviour.
//
// The second tab is a same-origin iframe: it shares this page's
// localStorage, Cache API, OPFS and Web Locks, and holds locks as a client
// of its own, as another tab does. The suite runs the real web
// SharedPreferences plugin over localStorage (as
// install_state_store_web_test.dart does), so what the iframe writes is what
// another tab writes, and evaluates web_page_script_stand_ins.js for the
// page scripts core calls.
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
    show WebModelBody;
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/model_management/managers/web_model_manager.dart'
    show WebModelManager;
import 'package:flutter_edge_ai/src/lifecycle/web_locks.dart';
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
external void _stall(JSString url);

@JS('__locksTest.unstall')
external void _unstall(JSString url);

@JS('__locksTest.cacheHas')
external JSPromise<JSBoolean> _cacheHasJs(JSString key);

@JS('__locksTest.cachePut')
external JSPromise<JSAny?> _cachePutJs(JSString key);

@JS('__locksTest.opfsWrite')
external JSPromise<JSAny?> _opfsWriteJs(JSString name);

@JS('__locksTest.opfsHas')
external JSPromise<JSBoolean> _opfsHasJs(JSString name);

@JS('__locksTest.tabHold')
external JSPromise<JSAny?> _tabHold(JSString name, JSString mode);

@JS('__locksTest.tabRelease')
external void _tabRelease(JSString name);

@JS('__locksTest.tabSet')
external void _tabSetJs(JSString key, JSString value);

/// The other tab stores [value] under the preference [key].
void _tabSet(String key, String value) => _tabSetJs(key.toJS, value.toJS);

@JS('__locksTest.failNextCachePut')
external void _failNextCachePut();

@JS('__locksTest.hideLocks')
external void _hideLocks();

@JS('__locksTest.showLocks')
external void _showLocks();

@JS('__locksTest.reset')
external JSPromise<JSAny?> _reset(JSString cache, JSString mark);

const _helpers = r'''
const served = new Map();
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
const stalled = new Map();
const unstallers = new Map();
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
  // The other tab writes a stored preference (the plugin's prefix).
  tabSet(key, value) { tab().localStorage.setItem('flutter.' + key, value); },
  // The next Cache.put rejects as a full quota does.
  failNextCachePut() {
    const real = Cache.prototype.put;
    Cache.prototype.put = function () {
      Cache.prototype.put = real;
      return Promise.reject(new DOMException('quota', 'QuotaExceededError'));
    };
  },
  hideLocks() {
    Object.defineProperty(navigator, 'locks', {value: undefined, configurable: true});
  },
  showLocks() { delete navigator.locks; },
  async reset(cache, mark) {
    const c = await caches.open(cache);
    for (const request of await c.keys()) {
      if (request.url.includes(mark)) await c.delete(request);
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

Future<bool> _cached(String key) async =>
    (await _cacheHasJs(UrlUtils.normalizeUrl(key).toJS).toDart).toDart;

Future<bool> _inOpfs(String name) async =>
    (await _opfsHasJs(name.toJS).toDart).toDart;

/// The other tab's lock on where an install stores [location].
String _storeLock(WebLocation location) => switch (location) {
  WebCacheLocation(:final key) => 'fea_store:cache:${Uri.base.resolve(key)}',
  WebOpfsLocation(:final name) => 'fea_store:opfs:$name',
  WebNoLocation() => throw ArgumentError('no lock'),
};

Future<void> _installLlm(String url, String filename) =>
    FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromNetwork(url, filename: filename).install();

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
  Future<void> start(WebStorageMode mode) async {
    await _reset(_cacheName.toJS, _mark.toJS).toDart;
    SharedPreferencesStorePlatform.instance = SharedPreferencesPlugin();
    await SharedPreferencesStorePlatform.instance.clear();
    SharedPreferences.resetStatic();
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

  group('the lane across tabs', () {
    test('a step waits while another tab runs one', () async {
      await start(WebStorageMode.cacheApi);
      await _tabHold('fea_lane'.toJS, 'exclusive'.toJS).toDart;
      var ran = false;
      final step = ServiceRegistry.instance.lifecycleLane.run(
        () async => ran = true,
      );

      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(ran, isFalse, reason: 'the other tab holds the lane');
      _tabRelease('fea_lane'.toJS);
      await step;
      expect(ran, isTrue);
    });

    test('a step reads what another tab stored', () async {
      await start(WebStorageMode.cacheApi);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('${_mark}_probe'), isNull, reason: 'the premise');
      _tabSet('${_mark}_probe', jsonEncode('from the other tab'));

      final seen = await ServiceRegistry.instance.lifecycleLane.run(
        () async =>
            (await SharedPreferences.getInstance()).getString('${_mark}_probe'),
      );

      expect(seen, 'from the other tab');
    });

    test(
      'an install keeps the record another tab installed meanwhile',
      () async {
        await start(WebStorageMode.cacheApi);
        // Both tabs read the stored records at start, before either install.
        await SharedPreferences.getInstance();
        const other = '${_mark}_other.litertlm';
        _tabSet(
          'model_$other',
          jsonEncode(
            jsonEncode({
              'id': other,
              'source': {'type': 'network', 'url': 'https://models.test/o'},
              'installedAt': DateTime.utc(2026, 12, 9).toIso8601String(),
              'sizeBytes': -1,
              'type': 'ModelType.inference',
              'hasLoraWeights': false,
              'location': 'none',
            }),
          ),
        );
        _tabSet('model_index', jsonEncode(jsonEncode([other])));

        const name = '${_mark}_mine.litertlm';
        await _installLlm(_url([1, 2]), name);

        final ids = [
          for (final r
              in await ServiceRegistry.instance.modelRepository.listInstalled())
            r.id,
        ];
        expect(ids, containsAll([name, other]));
      },
    );
  });

  group('bytes an install stores now', () {
    test(
      'another tab storing a cache entry keeps it from an uninstall',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([3, 4]);
        const name = '${_mark}_held.litertlm';
        await _installLlm(url, name);
        final lock = _storeLock(
          WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(url)),
        );
        await _tabHold(lock.toJS, 'shared'.toJS).toDart;
        addTearDown(() => _tabRelease(lock.toJS));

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
      final lock = _storeLock(
        WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(older)),
      );
      await _tabHold(lock.toJS, 'shared'.toJS).toDart;
      addTearDown(() => _tabRelease(lock.toJS));

      await _installLlm(_url([7, 8]), name);

      expect(await _cached(older), isTrue);
    });

    test('this tab\'s own install in flight keeps the replaced entry '
        '(#971\'s race)', () async {
      await start(WebStorageMode.cacheApi);
      final shared = _url([9, 10]);
      const name = '${_mark}_y.litertlm';
      await _installLlm(shared, name);
      // An install of another name from the same URL has stored the entry
      // and not yet written its record: it holds the entry's lock.
      final hold = await acquireWebLock(
        _storeLock(WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(shared))),
        shared: true,
      );
      addTearDown(() => hold?.release());

      await _installLlm(_url([11, 12]), name);

      expect(await _cached(shared), isTrue);
    });

    test(
      'an install holds where it stores until its record is written',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([21, 22]);
        _stall(url.toJS);
        final lock = _storeLock(
          WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(url)),
        );
        final install = _installLlm(url, '${_mark}_storing.litertlm');

        var held = false;
        for (var i = 0; i < 50 && !held; i++) {
          final probe = await acquireWebLock(lock, ifAvailable: true);
          if (probe == null) {
            held = true;
          } else {
            await probe.release();
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
        expect(held, isTrue, reason: 'held while the download runs');
        _unstall(url.toJS);
        await install;

        final after = await acquireWebLock(lock, ifAvailable: true);
        expect(after, isNotNull, reason: 'released once recorded');
        await after!.release();
      },
    );

    test(
      'another tab writing the OPFS file refuses this install of it',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_contended.litertlm';
        final lock = _storeLock(WebOpfsLocation(name));
        await _tabHold(lock.toJS, 'exclusive'.toJS).toDart;
        addTearDown(() => _tabRelease(lock.toJS));

        await expectLater(
          _installLlm(_url([13, 14]), name),
          throwsA(isA<StateError>()),
        );
        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      },
    );
  });

  group('the start clean-up', () {
    test('deletes an entry nothing keeps, and only that', () async {
      await start(WebStorageMode.cacheApi);
      final recorded = _url([15, 16]);
      await _installLlm(recorded, '${_mark}_recorded.litertlm');
      final stray = 'https://models.test/${_mark}_stray.litertlm';
      await _cachePutJs(stray.toJS).toDart;
      await _opfsWriteJs('${_mark}_root_file'.toJS).toDart;

      await sweepWebStoredBytes();

      expect(await _cached(stray), isFalse);
      expect(await _cached(recorded), isTrue);
      expect(await _inOpfs('${_mark}_root_file'), isTrue);
    });

    for (final (spelling, url) in [
      ('a default port', 'https://models.test:443/${_mark}_port.litertlm'),
      ('an upper-case host', 'https://Models.TEST/${_mark}_case.litertlm'),
      ('a host outside ASCII', 'https://modèles.test/${_mark}_idn.litertlm'),
      ('a dot segment', 'https://models.test/a/../${_mark}_dots.litertlm'),
    ]) {
      test('keeps the entry of a URL with $spelling', () async {
        await start(WebStorageMode.cacheApi);
        _serve(url.toJS, Uint8List.fromList([25, 26]).toJS);
        await _installLlm(url, '${_mark}_spelled.litertlm');

        await sweepWebStoredBytes();

        expect(
          await ServiceRegistry.instance.modelRepository.isInstalled(
            '${_mark}_spelled.litertlm',
          ),
          isTrue,
        );
        expect(await _cached(url), isTrue);
      });
    }

    test('keeps the entry of a record without a location (2.8\'s)', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([17, 18]);
      const name = '${_mark}_28.litertlm';
      await _installLlm(url, name);
      final prefs = await SharedPreferences.getInstance();
      final json =
          jsonDecode(prefs.getString('model_$name')!) as Map<String, dynamic>;
      await prefs.setString(
        'model_$name',
        jsonEncode(json..remove('location')),
      );

      await sweepWebStoredBytes();

      expect(await _cached(url), isTrue);
    });

    test('keeps an entry a later release\'s record names', () async {
      await start(WebStorageMode.cacheApi);
      final url = 'https://models.test/${_mark}_later.litertlm';
      await _cachePutJs(url.toJS).toDart;
      final prefs = await SharedPreferences.getInstance();
      const foreign = '${_mark}_later.litertlm';
      await prefs.setString(
        'model_$foreign',
        jsonEncode({
          'id': foreign,
          'source': {'type': 'network', 'url': url},
          'installedAt': DateTime.utc(2026, 12, 9).toIso8601String(),
          'sizeBytes': -1,
          'type': 'ModelType.later',
          'hasLoraWeights': false,
        }),
      );
      await prefs.setString('model_index', jsonEncode([foreign]));

      await sweepWebStoredBytes();

      expect(await _cached(url), isTrue);
    });

    test('keeps an entry another tab is storing', () async {
      await start(WebStorageMode.cacheApi);
      final stray = 'https://models.test/${_mark}_storing.litertlm';
      await _cachePutJs(stray.toJS).toDart;
      final lock = _storeLock(WebCacheLocation(_cacheName, stray));
      await _tabHold(lock.toJS, 'shared'.toJS).toDart;
      addTearDown(() => _tabRelease(lock.toJS));

      await sweepWebStoredBytes();

      expect(await _cached(stray), isTrue);
    });

    test('deletes nothing on a page that stores nothing', () async {
      await start(WebStorageMode.none);
      final stray = 'https://models.test/${_mark}_none.litertlm';
      await _cachePutJs(stray.toJS).toDart;

      await sweepWebStoredBytes();

      expect(await _cached(stray), isTrue);
    });
  });

  group('the cache\'s own eviction', () {
    test('on a full quota keeps an old entry a record names, and deletes an '
        'old one nothing keeps', () async {
      await start(WebStorageMode.cacheApi);
      final recorded = _url([23, 24]);
      await _installLlm(recorded, '${_mark}_old_recorded.litertlm');
      final stray = 'https://models.test/${_mark}_old_stray.litertlm';
      await _cachePutJs(stray.toJS).toDart;
      // Both entries' metadata says they are 40 days old.
      final prefs = await SharedPreferences.getInstance();
      final old = DateTime.now().subtract(const Duration(days: 40));
      for (final url in [UrlUtils.normalizeUrl(recorded), stray]) {
        await prefs.setString(
          'web_cache_${url.hashCode.abs()}',
          jsonEncode({
            'url': url,
            'sizeInBytes': 1,
            'timestamp': old.toIso8601String(),
            'cacheKey': url,
          }),
        );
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
      expect(await _cached(stray), isFalse);
    });

    test('keeps an entry a record names', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([19, 20]);
      await _installLlm(url, '${_mark}_evict_kept.litertlm');
      var deleted = false;

      final ran = await deleteCacheEntryUnlessKept(
        UrlUtils.normalizeUrl(url),
        () async => deleted = true,
      );

      expect((ran, deleted), (false, false));
    });

    test('deletes an entry nothing keeps', () async {
      await start(WebStorageMode.cacheApi);
      var deleted = false;

      final ran = await deleteCacheEntryUnlessKept(
        'https://models.test/${_mark}_evict_stray.litertlm',
        () async => deleted = true,
      );

      expect((ran, deleted), (true, true));
    });
  });

  group('a browser without Web Locks', () {
    test('is told, once at start, to keep the app in one tab', () async {
      await start(WebStorageMode.cacheApi);
      _hideLocks();
      addTearDown(_showLocksAgain);
      final warnings = <String>[];
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;

      manager.forgetInitialization();
      await runZoned(
        manager.ensureInitialized,
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) {
            if (line.startsWith('[flutter_edge_ai] WARNING:')) {
              warnings.add(line);
            }
            parent.print(zone, line);
          },
        ),
      );

      expect(warnings, hasLength(1));
    });

    test('runs steps, and the start clean-up deletes nothing', () async {
      await start(WebStorageMode.cacheApi);
      _hideLocks();
      addTearDown(_showLocksAgain);
      expect(webLocksAvailable, isFalse);
      final stray = 'https://models.test/${_mark}_no_locks.litertlm';
      await _cachePutJs(stray.toJS).toDart;

      final ran = await ServiceRegistry.instance.lifecycleLane.run(
        () async => true,
      );
      await sweepWebStoredBytes();

      expect(ran, isTrue);
      expect(await _cached(stray), isTrue);
    });
  });
}

void _showLocksAgain() => _showLocks();
