/// Web: an uninstall deletes what its install stored, where the record says
/// it is (B124), whatever storage mode the app starts in later, and an
/// install of a new source frees what the name's record stored. Each test
/// first proves the app switched mode (a probe install lands where that mode
/// stores), and each fails on core before B124: the first because the
/// search deletes the same URL's cache entry, the second because it opens
/// OPFS, the third because the old OPFS file stays.
///
/// The "models" are the example's own `favicon.png` and icons, served by the
/// drive's web server, so the run needs no network and no engine. Nothing in
/// CI runs this file; run it by hand:
///   chromedriver --port=4444 &
///   cd example
///   flutter drive \
///     --driver=test_driver/integration_test.dart \
///     --target=integration_test/web_recorded_location_test.dart \
///     -d web-server
///
/// No `setUp` (AGENTS.md Rule 6b: under `flutter drive` a failing setUp
/// reads as "All tests passed"); every step is in a test body. To see that
/// a green run is real, add `--dart-define=PLANT_FAILURE=true`: the run
/// must then fail.
@TestOn('chrome')
library;

import 'dart:js_interop';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _plantFailure = bool.fromEnvironment('PLANT_FAILURE');

@JS('eval')
external JSAny? _eval(JSString source);

@JS('__recordedLocation.cacheHas')
external JSPromise<JSBoolean> _cacheHasJs(JSString key);

@JS('__recordedLocation.opfsHas')
external JSPromise<JSBoolean> _opfsHasJs(JSString name);

const _helpers = r'''
window.__recordedLocation = {
  async cacheHas(key) {
    const cache = await caches.open('flutter_gemma_models');
    return (await cache.match(key)) !== undefined;
  },
  async cachePut(key) {
    const cache = await caches.open('flutter_gemma_models');
    await cache.put(key, new Response('kept'));
  },
  async opfsHas(name) {
    const dir = await navigator.storage.getDirectory();
    try { await dir.getFileHandle(name); return true; } catch (_) { return false; }
  },
  refuseOpfs() {
    const proto = StorageManager.prototype;
    if (!proto.__real) proto.__real = proto.getDirectory;
    proto.getDirectory = () =>
      Promise.reject(new DOMException('refused by the test', 'InvalidStateError'));
  },
  allowOpfs() {
    const proto = StorageManager.prototype;
    if (proto.__real) proto.getDirectory = proto.__real;
  },
};
''';

@JS('__recordedLocation.cachePut')
external JSPromise<JSAny?> _cachePutJs(JSString key);

@JS('__recordedLocation.refuseOpfs')
external void _refuseOpfs();

@JS('__recordedLocation.allowOpfs')
external void _allowOpfs();

Future<bool> _cacheHas(String key) async =>
    (await _cacheHasJs(key.toJS).toDart).toDart;

Future<bool> _opfsHas(String name) async =>
    (await _opfsHasJs(name.toJS).toDart).toDart;

/// A start of the app in [mode], over what the previous one stored.
Future<void> _start(WebStorageMode mode) async {
  await FlutterEdgeAi.dispose();
  await FlutterEdgeAi.initialize(webStorageMode: mode);
}

Future<void> _install(String url, String name) => FlutterEdgeAi.installModel(
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm,
).fromNetwork(url, filename: name).install();

/// That the app now stores in [mode]: a probe install lands there.
Future<void> _expectMode(WebStorageMode mode, String probeUrl) async {
  const probe = 'fea_recorded_location_probe.png';
  await _install(probeUrl, probe);
  if (mode == WebStorageMode.streaming) {
    expect(await _opfsHas(probe), isTrue, reason: 'the app streams');
  } else {
    expect(await _cacheHas(probeUrl), isTrue, reason: 'the app caches');
    expect(await _opfsHas(probe), isFalse, reason: 'the app caches');
  }
  await FlutterEdgeAi.uninstallModel(probe);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final url = Uri.base.resolve('favicon.png').toString();
  final other = Uri.base.resolve('icons/Icon-192.png').toString();
  final probeUrl = Uri.base.resolve('icons/Icon-512.png').toString();

  testWidgets('a streaming install, uninstalled after a cacheApi start, '
      'deletes its OPFS file and no cache entry of its URL', (_) async {
    _eval(_helpers.toJS);
    const name = 'fea_recorded_location_streaming.png';
    await _start(WebStorageMode.streaming);
    await _install(url, name);
    expect(await _opfsHas(name), isTrue, reason: 'the premise');

    await _start(WebStorageMode.cacheApi);
    await _expectMode(WebStorageMode.cacheApi, probeUrl);
    // An entry of the same URL, which this record never stored.
    await _cachePutJs(url.toJS).toDart;
    await FlutterEdgeAi.uninstallModel(name);

    expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    expect(await _opfsHas(name), isFalse);
    expect(await _cacheHas(url), isTrue);
    expect(_plantFailure, isFalse, reason: 'PLANT_FAILURE');
  });

  testWidgets('a cacheApi install, uninstalled after a streaming start, '
      'deletes its cache entry and opens no OPFS file', (_) async {
    _eval(_helpers.toJS);
    const name = 'fea_recorded_location_cache.png';
    await _start(WebStorageMode.cacheApi);
    await _install(other, name);
    expect(await _cacheHas(other), isTrue, reason: 'the premise');

    await _start(WebStorageMode.streaming);
    await _expectMode(WebStorageMode.streaming, probeUrl);
    _refuseOpfs();
    addTearDown(() => _allowOpfs());
    await FlutterEdgeAi.uninstallModel(name);
    _allowOpfs();

    expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    expect(await _cacheHas(other), isFalse);
  });

  testWidgets('an install of a new source after a mode change frees the old '
      'OPFS file', (_) async {
    _eval(_helpers.toJS);
    const name = 'fea_recorded_location_replaced.png';
    await _start(WebStorageMode.streaming);
    await _install(url, name);
    expect(await _opfsHas(name), isTrue, reason: 'the premise');

    await _start(WebStorageMode.cacheApi);
    await _install(other, name);

    expect(await _opfsHas(name), isFalse);
    await FlutterEdgeAi.uninstallModel(name);
    expect(await _cacheHas(other), isFalse);
  });
}
