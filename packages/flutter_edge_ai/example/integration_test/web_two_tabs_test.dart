/// Web: two tabs of the app share one install storage (PR W). The second
/// tab is a same-origin iframe: it shares the page's localStorage, Cache API
/// and Web Locks and holds locks as a client of its own, as another tab
/// does. Both tests fail on core before PR W: its uninstall deletes the
/// entry another tab is storing, and its install does not wait for another
/// tab's step.
///
/// The "model" is the example's own icon, served by the drive's web server,
/// so the run needs no network and no engine. Nothing in CI runs this file;
/// run it by hand:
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

import 'dart:js_interop';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _plantFailure = bool.fromEnvironment('PLANT_FAILURE');

@JS('eval')
external JSAny? _eval(JSString source);

@JS('__twoTabs.cacheHas')
external JSPromise<JSBoolean> _cacheHasJs(JSString key);

@JS('__twoTabs.hold')
external JSPromise<JSAny?> _holdJs(JSString name, JSString mode);

@JS('__twoTabs.release')
external void _releaseJs(JSString name);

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
  return {
    async cacheHas(key) {
      const cache = await caches.open('flutter_gemma_models');
      return (await cache.match(key)) !== undefined;
    },
    hold(name, mode) {
      return new Promise((granted) => {
        tab().navigator.locks.request(name, {mode}, () => {
          granted();
          return new Promise((release) => holds.set(name, release));
        });
      });
    },
    release(name) {
      const r = holds.get(name);
      if (r) { holds.delete(name); r(); }
    },
  };
})();
''';

Future<bool> _cacheHas(String key) async =>
    (await _cacheHasJs(key.toJS).toDart).toDart;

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
  final other = Uri.base.resolve('icons/Icon-512.png').toString();

  testWidgets('an uninstall leaves the entry another tab is storing', (
    _,
  ) async {
    _eval(_helpers.toJS);
    const name = 'fea_two_tabs_uninstall.png';
    await _start();
    await _install(url, name);
    expect(await _cacheHas(url), isTrue, reason: 'the premise');
    // The other tab is installing the same URL under another name: it holds
    // the entry's lock until its record is written.
    final lock = 'fea_store:cache:$url';
    await _holdJs(lock.toJS, 'shared'.toJS).toDart;
    addTearDown(() => _releaseJs(lock.toJS));

    await FlutterEdgeAi.uninstallModel(name);

    expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    expect(await _cacheHas(url), isTrue);
    expect(_plantFailure, isFalse, reason: 'PLANT_FAILURE');
  });

  testWidgets('an install waits for another tab\'s step, then completes', (
    _,
  ) async {
    _eval(_helpers.toJS);
    const name = 'fea_two_tabs_waits.png';
    await _start();
    await _holdJs('fea_lane'.toJS, 'exclusive'.toJS).toDart;
    var done = false;
    final install = _install(other, name).then((_) => done = true);

    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(done, isFalse, reason: 'the other tab holds the lane');
    _releaseJs('fea_lane'.toJS);
    await install;

    expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);
    await FlutterEdgeAi.uninstallModel(name);
  });
}
