// On the web, uninstalling a model frees the bytes its install stored: the
// Cache API entry (WebStorageMode.cacheApi) or the OPFS file
// (WebStorageMode.streaming). Bytes another installed file still uses stay,
// and WebStorageMode.none, which stores nothing, touches neither.
//
// The test page loads neither of the plugin's page scripts, so the test
// installs stand-ins: the `cache_api.js` functions core calls, copied, and
// the `window.flutterGemmaOPFS` calls of `opfs_helper.js`, over the page's
// real OPFS with the helper's semantics. Model URLs are answered by a
// wrapped `fetch`. The assertions read the Cache API and OPFS themselves.
//
// Runs in a browser; `tool/test_all.sh` (VM only) does not pick it up:
//   flutter test --platform chrome test/web/web_uninstall_storage_test.dart
//   flutter test --platform chrome --wasm test/web/web_uninstall_storage_test.dart
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _cacheName = 'flutter_gemma_models';

@JS('eval')
external JSAny? _eval(JSString source);

@JS('__uninstallTest.serve')
external void _serve(JSString url, JSUint8Array bytes);

@JS('__uninstallTest.cacheHas')
external JSPromise<JSBoolean> _cacheHas(JSString cache, JSString key);

@JS('__uninstallTest.cachePut')
external JSPromise<JSAny?> _cachePut(
  JSString cache,
  JSString key,
  JSUint8Array bytes,
);

@JS('__uninstallTest.opfsHas')
external JSPromise<JSBoolean> _opfsHas(JSString name);

@JS('__uninstallTest.reset')
external JSPromise<JSAny?> _reset(JSString cache);

/// Test helpers, and the OPFS stand-in: the calls core makes on
/// `window.flutterGemmaOPFS` in an install and an uninstall, over the page's
/// OPFS, with `web/opfs_helper.js`'s semantics (a delete of a missing file
/// throws).
const _helpers = r'''
const served = new Map();
const realFetch = window.fetch.bind(window);
window.fetch = (input, init) => {
  const url = typeof input === 'string' ? input : input.url;
  const bytes = served.get(url);
  if (bytes === undefined) return realFetch(input, init);
  return Promise.resolve(new Response(bytes, {
    status: 200,
    headers: {'Content-Length': String(bytes.length)},
  }));
};
window.__uninstallTest = {
  serve(url, bytes) { served.set(url, bytes); },
  async cacheHas(cache, key) {
    const c = await caches.open(cache);
    return (await c.match(key)) !== undefined;
  },
  async cachePut(cache, key, bytes) {
    await (await caches.open(cache)).put(key, new Response(bytes));
  },
  async opfsHas(name) {
    const dir = await navigator.storage.getDirectory();
    try { await dir.getFileHandle(name); return true; } catch (_) { return false; }
  },
  async reset(cache) {
    await caches.delete(cache);
    const dir = await navigator.storage.getDirectory();
    for await (const name of dir.keys()) await dir.removeEntry(name);
  },
};
// cache_api.js, the calls core makes (the app page loads the real file).
window.cacheHas = async (cacheName, url) =>
  !!(await (await caches.open(cacheName)).match(url));
window.cacheGetBlobUrl = async (cacheName, url) => {
  const response = await (await caches.open(cacheName)).match(url);
  if (!response) return null;
  const blob = new Blob([await response.arrayBuffer()],
    {type: 'application/octet-stream'});
  return URL.createObjectURL(blob);
};
window.cacheDelete = async (cacheName, url) =>
  (await caches.open(cacheName)).delete(url);
window.cacheDeleteCache = async (cacheName) => caches.delete(cacheName);
window.cacheGetAllKeys = async (cacheName) =>
  (await (await caches.open(cacheName)).keys()).map((r) => r.url);
window.blobUrlRevoke = (url) => URL.revokeObjectURL(url);
window.flutterGemmaOPFS = {
  async isModelCached(filename) { return window.__uninstallTest.opfsHas(filename); },
  async getCachedModelSize(filename) {
    const dir = await navigator.storage.getDirectory();
    try { return (await (await dir.getFileHandle(filename)).getFile()).size; } catch (_) { return null; }
  },
  async downloadToOPFS(url, filename, authToken, onProgress, abortSignal) {
    const body = await (await fetch(url)).arrayBuffer();
    const dir = await navigator.storage.getDirectory();
    const w = await (await dir.getFileHandle(filename, {create: true})).createWritable();
    await w.write(body);
    await w.close();
    onProgress(100);
    return true;
  },
  async deleteModel(filename) {
    const dir = await navigator.storage.getDirectory();
    await dir.removeEntry(filename);
  },
};
''';

var _served = 0;

/// A URL the page's `fetch` answers with [bytes].
String _url(List<int> bytes, {String extension = 'litertlm'}) {
  final url = 'https://models.test/f${_served++}.$extension';
  _serve(url.toJS, Uint8List.fromList(bytes).toJS);
  return url;
}

Future<bool> _cached(String url) async => (await _cacheHas(
  _cacheName.toJS,
  UrlUtils.normalizeUrl(url).toJS,
).toDart).toDart;

Future<bool> _inOpfs(String name) async =>
    (await _opfsHas(name.toJS).toDart).toDart;

Future<void> _installLlm(String url, String filename) =>
    FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromNetwork(url, filename: filename).install();

final class _Backend extends EmbeddingBackendProvider {
  const _Backend();

  @override
  String get name => 'Test backend';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) => Future.error(UnsupportedError('these tests load nothing'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _eval(_helpers.toJS);

  Future<void> start(WebStorageMode mode) async {
    await _reset(_cacheName.toJS).toDart;
    SharedPreferences.setMockInitialValues({});
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(webStorageMode: mode);
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
  }

  tearDown(() async {
    EmbeddingRegistry.instance.reset();
    ServiceRegistry.reset();
    await _reset(_cacheName.toJS).toDart;
  });

  group('WebStorageMode.cacheApi', () {
    setUp(() => start(WebStorageMode.cacheApi));

    test('uninstallModel deletes the cache entry, and only its own', () async {
      final a = _url([1, 2, 3]);
      final b = _url([4, 5, 6]);
      await _installLlm(a, 'a.litertlm');
      await _installLlm(b, 'b.litertlm');
      expect(await _cached(a), isTrue);
      expect(await _cached(b), isTrue);

      await FlutterEdgeAi.uninstallModel('a.litertlm');

      expect(await _cached(a), isFalse, reason: 'a is uninstalled');
      expect(await _cached(b), isTrue, reason: 'b is still installed');
    });

    test(
      'an entry two installed files share stays until the last goes',
      () async {
        final url = _url([7, 8, 9]);
        await _installLlm(url, 'first.litertlm');
        await _installLlm(url, 'second.litertlm');

        // second.litertlm, installed last, is the active model: the one
        // left, first.litertlm, is only installed.
        await FlutterEdgeAi.uninstallModel('second.litertlm');
        expect(await _cached(url), isTrue, reason: 'first.litertlm uses it');

        await FlutterEdgeAi.uninstallModel('first.litertlm');
        expect(await _cached(url), isFalse);
      },
    );

    test('uninstallEmbedder deletes the model and tokenizer entries', () async {
      EmbeddingRegistry.instance.registerAll([const _Backend()]);
      final model = _url([10, 11], extension: 'tflite');
      final tokenizer = _url([12, 13], extension: 'model');
      final other = _url([14, 15]);
      await _installLlm(other, 'other.litertlm');
      await FlutterEdgeAi.installEmbedder()
          .modelFromNetwork(model)
          .tokenizerFromNetwork(tokenizer)
          .install();
      expect(await _cached(model), isTrue);
      expect(await _cached(tokenizer), isTrue);

      await FlutterEdgeAi.uninstallEmbedder();

      expect(await _cached(model), isFalse);
      expect(await _cached(tokenizer), isFalse);
      expect(await _cached(other), isTrue, reason: 'another model\'s entry');
    });
  });

  group('WebStorageMode.cacheApi, other roles', () {
    setUp(() => start(WebStorageMode.cacheApi));

    test('uninstallStt deletes its entries', () async {
      final model = _url([20, 21], extension: 'tflite');
      final tokenizer = _url([22, 23], extension: 'json');
      await FlutterEdgeAi.installStt()
          .modelFromNetwork(model)
          .tokenizerFromNetwork(tokenizer)
          .ofType(SttModelType.moonshine)
          .install();
      expect(await _cached(model), isTrue);

      await FlutterEdgeAi.uninstallStt();

      expect(await _cached(model), isFalse);
      expect(await _cached(tokenizer), isFalse);
    });

    test('bytes an active model of another kind reads stay', () async {
      EmbeddingRegistry.instance.registerAll([const _Backend()]);
      final url = _url([40, 41]);
      final name = Uri.parse(url).pathSegments.last;
      await _installLlm(url, name);
      // The same file, now also the active embedder's.
      await FlutterEdgeAi.installEmbedder().modelFromNetwork(url).install();

      await FlutterEdgeAi.uninstallModel(name);

      expect(
        await _cached(url),
        isTrue,
        reason: 'the active embedder reads it',
      );
    });
  });

  group('WebStorageMode.streaming', () {
    setUp(() => start(WebStorageMode.streaming));

    test('uninstallModel deletes the OPFS file, and only its own', () async {
      await _installLlm(_url([1, 2, 3]), 'a.litertlm');
      await _installLlm(_url([4, 5, 6]), 'b.litertlm');
      expect(await _inOpfs('a.litertlm'), isTrue);
      expect(await _inOpfs('b.litertlm'), isTrue);

      await FlutterEdgeAi.uninstallModel('a.litertlm');

      expect(await _inOpfs('a.litertlm'), isFalse, reason: 'a is uninstalled');
      expect(await _inOpfs('b.litertlm'), isTrue, reason: 'b is installed');
    });
  });

  group('WebStorageMode.none', () {
    setUp(() => start(WebStorageMode.none));

    test('stores nothing, and its uninstall deletes nothing', () async {
      final url = _url([1, 2, 3]);
      await _installLlm(url, 'a.litertlm');
      expect(await _cached(url), isFalse);

      await FlutterEdgeAi.uninstallModel('a.litertlm');
      expect(await FlutterEdgeAi.isModelInstalled('a.litertlm'), isFalse);
    });

    test('an entry another mode stored stays', () async {
      // Stored by a page in WebStorageMode.cacheApi, whose record this page
      // (in-memory records) cannot see; the install here reads it.
      final url = _url([4, 5, 6]);
      await _cachePut(
        _cacheName.toJS,
        UrlUtils.normalizeUrl(url).toJS,
        Uint8List.fromList([4, 5, 6]).toJS,
      ).toDart;
      await _installLlm(url, 'b.litertlm');

      await FlutterEdgeAi.uninstallModel('b.litertlm');

      expect(await _cached(url), isTrue);
    });
  });
}
