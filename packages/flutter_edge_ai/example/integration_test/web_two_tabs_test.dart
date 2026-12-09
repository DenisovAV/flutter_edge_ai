/// Web: another tab of the app storing a model's bytes keeps them (PR W).
/// The second tab is a same-origin iframe: it shares the page's
/// localStorage, Cache API and Web Locks and holds locks as a client of its
/// own, as another tab does. Both tests fail on core before PR W: its
/// uninstall deletes the entry another tab is storing, and it has no start
/// clean-up.
///
/// Records are not shared safely between tabs (localStorage reaches another
/// tab late; install and uninstall from one tab at a time): these tests are
/// about bytes.
///
/// The "models" are the example's own icons, served by the drive's web
/// server, so the run needs no network and no engine. Nothing in CI runs
/// this file; run it by hand:
///   chromedriver --port=4444 &
///   cd example
///   flutter drive \
///     --driver=test_driver/integration_test.dart \
///     --target=integration_test/web_two_tabs_test.dart \
///     -d web-server
///
/// No `setUp` (AGENTS.md Rule 6b); every step is in a test body. To see that
/// a green run is real, add `--dart-define=PLANT_FAILURE=true`: the run must
/// then fail.
@TestOn('chrome')
library;

import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _plantFailure = bool.fromEnvironment('PLANT_FAILURE');

@JS('eval')
external JSAny? _eval(JSString source);

@JS('__twoTabs.cacheHas')
external JSPromise<JSBoolean> _cacheHasJs(JSString key);

@JS('__twoTabs.cachePut')
external JSPromise<JSAny?> _cachePutJs(JSString key);

@JS('localStorage.setItem')
external void _setItem(JSString key, JSString value);

@JS('__twoTabs.holdEntry')
external JSPromise<JSAny?> _holdEntryJs(JSString url);

@JS('__twoTabs.releaseEntry')
external JSPromise<JSAny?> _releaseEntryJs(JSString url);

const _helpers = r'''
window.__twoTabs = window.__twoTabs || (() => {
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
  // The lock an install holds on a cache entry: core's webStoreLockName.
  const lockOf = (url) =>
      'fea_store:cache:' + new URL(url, document.baseURI).href;
  return {
    async cacheHas(key) {
      const cache = await caches.open('flutter_gemma_models');
      return (await cache.match(key)) !== undefined;
    },
    async cachePut(key) {
      const cache = await caches.open('flutter_gemma_models');
      await cache.put(key, new Response('x'));
    },
    // The other tab is installing [url]: it holds the entry's lock.
    holdEntry(url) {
      const name = lockOf(url);
      return new Promise((granted) => {
        tab().navigator.locks.request(name, {mode: 'shared'}, () => {
          granted();
          return new Promise((release) => holds.set(name, release));
        });
      });
    },
    // Releases it and waits until the browser has freed it.
    async releaseEntry(url) {
      const name = lockOf(url);
      const r = holds.get(name);
      if (r) { holds.delete(name); r(); }
      for (;;) {
        const {held} = await navigator.locks.query();
        if (!held.some((l) => l.name === name)) return;
        await new Promise((t) => setTimeout(t, 10));
      }
    },
  };
})();
''';

Future<bool> _cacheHas(String key) async =>
    (await _cacheHasJs(key.toJS).toDart).toDart;

/// Metadata for [url]'s entry, written two hours ago, as core's cache
/// writes it: older than anything the start clean-up keeps as fresh.
void _oldMetadata(String url) => _setItem(
  'flutter.web_cache_${url.hashCode.abs()}'.toJS,
  jsonEncode(
    jsonEncode({
      'url': url,
      'sizeInBytes': 1,
      'timestamp': DateTime.now()
          .subtract(const Duration(hours: 2))
          .toIso8601String(),
      'cacheKey': url,
    }),
  ).toJS,
);

Future<void> _start() async {
  await FlutterEdgeAi.dispose();
  await FlutterEdgeAi.initialize(webStorageMode: WebStorageMode.cacheApi);
}

Future<void> _install(String url, String name) => FlutterEdgeAi.installModel(
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm,
).fromNetwork(url, filename: name).install();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final url = Uri.base.resolve('icons/Icon-192.png').toString();
  final stray = Uri.base.resolve('icons/fea_two_tabs_stray.png').toString();

  testWidgets('an uninstall leaves the entry another tab is storing', (
    _,
  ) async {
    _eval(_helpers.toJS);
    const name = 'fea_two_tabs_uninstall.png';
    await _start();
    await _install(url, name);
    expect(await _cacheHas(url), isTrue, reason: 'the premise');
    // The other tab is installing the same URL under another name.
    await _holdEntryJs(url.toJS).toDart;
    addTearDown(() => _releaseEntryJs(url.toJS).toDart);

    await FlutterEdgeAi.uninstallModel(name);

    expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    expect(await _cacheHas(url), isTrue);
    expect(_plantFailure, isFalse, reason: 'PLANT_FAILURE');
  });

  testWidgets('the start clean-up leaves what another tab is storing, and '
      'deletes it once nothing keeps it', (_) async {
    _eval(_helpers.toJS);
    // An entry no record names: another tab is storing it.
    await _cachePutJs(stray.toJS).toDart;
    _oldMetadata(stray);
    await _holdEntryJs(stray.toJS).toDart;
    addTearDown(() => _releaseEntryJs(stray.toJS).toDart);

    await _start();
    expect(await _cacheHas(stray), isTrue, reason: 'being stored');

    await _releaseEntryJs(stray.toJS).toDart;
    await _start();
    expect(await _cacheHas(stray), isFalse, reason: 'nothing keeps it');
  });
}
