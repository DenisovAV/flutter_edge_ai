/// Web: an uninstall deletes what its install stored, where the record says
/// it is (B124), whatever storage mode the app starts in later.
///
/// The "model" is the example's own `favicon.png`, served by the drive's web
/// server, so the run needs no network and no engine. Nothing in CI runs
/// this file; run it by hand:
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
  async opfsHas(name) {
    const dir = await navigator.storage.getDirectory();
    try { await dir.getFileHandle(name); return true; } catch (_) { return false; }
  },
};
''';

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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final url = Uri.base.resolve('favicon.png').toString();

  testWidgets('a streaming install, uninstalled after a cacheApi start, '
      'deletes its OPFS file', (_) async {
    _eval(_helpers.toJS);
    const name = 'fea_recorded_location_streaming.png';
    await _start(WebStorageMode.streaming);
    await _install(url, name);
    expect(await _opfsHas(name), isTrue, reason: 'the premise');

    await _start(WebStorageMode.cacheApi);
    await FlutterEdgeAi.uninstallModel(name);

    expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    expect(await _opfsHas(name), isFalse);
    expect(_plantFailure, isFalse, reason: 'PLANT_FAILURE');
  });

  testWidgets('a cacheApi install, uninstalled after a streaming start, '
      'deletes its cache entry and opens no OPFS file', (_) async {
    _eval(_helpers.toJS);
    const name = 'fea_recorded_location_cache.png';
    await _start(WebStorageMode.cacheApi);
    await _install(url, name);
    expect(await _cacheHas(url), isTrue, reason: 'the premise');
    expect(await _opfsHas(name), isFalse, reason: 'the premise');

    await _start(WebStorageMode.streaming);
    await FlutterEdgeAi.uninstallModel(name);

    expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    expect(await _cacheHas(url), isFalse);
  });
}
