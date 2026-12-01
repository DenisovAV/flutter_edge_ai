// On the web, uninstalling a model frees the bytes its install stored: the
// Cache API entry (WebStorageMode.cacheApi; assets and bundled files too) or
// the OPFS file (WebStorageMode.streaming, found in any mode). Bytes another
// installed file or an active model still uses stay, a delete that fails
// keeps the record so the uninstall can be retried, and WebStorageMode.none,
// which stores nothing, deletes nothing.
//
// A streaming install of a new source under an installed name downloads it
// instead of keeping the old OPFS file, or the empty file a failed download
// left; the same source again keeps the file.
//
// The test page loads neither of the page scripts an app loads, so the suite
// evaluates web_page_script_stand_ins.js (the calls core makes on
// cache_api.js and opfs_helper.js; test/core/web_page_script_stand_ins_test.dart
// holds them to the real files). Model URLs are answered by a wrapped
// `fetch`. The assertions read the Cache API and OPFS themselves, and the
// suite touches only its own entries and files (names with
// `uninstall_test`).
//
// tool/test_all.sh runs it under dart2js and dart2wasm; by hand:
//   flutter test --platform chrome test/web/web_uninstall_storage_test.dart
//   flutter test --platform chrome --wasm test/web/web_uninstall_storage_test.dart
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/model_activation.dart'
    show activateInstalledModel;
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _cacheName = 'flutter_gemma_models';

/// What every name and URL this suite stores carries, so its clean-up
/// leaves the origin's other entries and files alone.
const _mark = 'uninstall_test';

@JS('eval')
external JSAny? _eval(JSString source);

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external JSPromise<JSString> text();
}

@JS('__uninstallTest.serve')
external void _serve(JSString url, JSUint8Array bytes);

@JS('__uninstallTest.serveStatus')
external void _serveStatus(JSString url, int status);

@JS('__uninstallTest.fetchCount')
external int _fetchCount(JSString url);

@JS('__uninstallTest.cacheHas')
external JSPromise<JSBoolean> _cacheHas(JSString cache, JSString key);

@JS('__uninstallTest.cachePut')
external JSPromise<JSAny?> _cachePut(
  JSString cache,
  JSString key,
  JSUint8Array bytes,
);

@JS('__uninstallTest.opfsSize')
external JSPromise<JSNumber?> _opfsSize(JSString name);

@JS('__uninstallTest.opfsWrite')
external JSPromise<JSAny?> _opfsWrite(JSString name, JSUint8Array bytes);

@JS('__uninstallTest.opfsHas')
external JSPromise<JSBoolean> _opfsHas(JSString name);

@JS('__uninstallTest.failNextCacheDelete')
external void _failNextCacheDelete();

@JS('__uninstallTest.failNextCacheMatch')
external void _failNextCacheMatch();

@JS('__uninstallTest.failNextGetDirectory')
external void _failNextGetDirectory(JSString errorName);

@JS('__uninstallTest.refuseGetDirectory')
external void _refuseGetDirectory(JSString errorName);

@JS('__uninstallTest.allowGetDirectory')
external void _allowGetDirectory();

@JS('__uninstallTest.failNextOpfsRemove')
external void _failNextOpfsRemove();

@JS('__uninstallTest.reset')
external JSPromise<JSAny?> _reset(JSString cache, JSString mark);

/// The suite's own helpers: model URLs `fetch` answers, reads of the Cache
/// API and OPFS, one-shot failures, and a clean-up of this suite's entries.
const _helpers = r'''
const served = new Map();
const realFetch = window.fetch.bind(window);
const hits = new Map();
window.fetch = (input, init) => {
  const url = typeof input === 'string' ? input : input.url;
  const bytes = served.get(url);
  if (bytes === undefined) return realFetch(input, init);
  hits.set(url, (hits.get(url) ?? 0) + 1);
  if (typeof bytes === 'number') {
    return Promise.resolve(new Response('', {status: bytes, statusText: 'Not Found'}));
  }
  return Promise.resolve(new Response(bytes, {
    status: 200,
    headers: {'Content-Length': String(bytes.length)},
  }));
};
const failOnce = (proto, name, error) => {
  const real = proto[name];
  proto[name] = function (...args) {
    proto[name] = real;
    return Promise.reject(error());
  };
};
window.__uninstallTest = {
  serve(url, bytes) { served.set(url, bytes); },
  serveStatus(url, status) { served.set(url, status); },
  fetchCount(url) { return hits.get(url) ?? 0; },
  async cacheHas(cache, key) {
    return (await (await caches.open(cache)).match(key)) !== undefined;
  },
  async cachePut(cache, key, bytes) {
    await (await caches.open(cache)).put(key, new Response(bytes));
  },
  async opfsSize(name) {
    const dir = await navigator.storage.getDirectory();
    try { return (await (await dir.getFileHandle(name)).getFile()).size; } catch (_) { return null; }
  },
  async opfsWrite(name, bytes) {
    const dir = await navigator.storage.getDirectory();
    const w = await (await dir.getFileHandle(name, {create: true})).createWritable();
    await w.write(bytes);
    await w.close();
  },
  async opfsHas(name) {
    const dir = await navigator.storage.getDirectory();
    try { await dir.getFileHandle(name); return true; } catch (_) { return false; }
  },
  failNextCacheDelete() {
    failOnce(Cache.prototype, 'delete', () => new Error('cache delete failed'));
  },
  failNextCacheMatch() {
    failOnce(Cache.prototype, 'match', () => new Error('cache match failed'));
  },
  failNextGetDirectory(errorName) {
    failOnce(StorageManager.prototype, 'getDirectory',
      () => new DOMException('getDirectory failed', errorName));
  },
  refuseGetDirectory(errorName) {
    const proto = StorageManager.prototype;
    if (!proto.__realGetDirectory) proto.__realGetDirectory = proto.getDirectory;
    proto.getDirectory = () =>
      Promise.reject(new DOMException('getDirectory refused', errorName));
  },
  allowGetDirectory() {
    const proto = StorageManager.prototype;
    if (proto.__realGetDirectory) proto.getDirectory = proto.__realGetDirectory;
  },
  failNextOpfsRemove() {
    failOnce(FileSystemDirectoryHandle.prototype, 'removeEntry',
      () => new DOMException('removeEntry failed', 'InvalidStateError'));
  },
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

/// A URL the page's `fetch` answers with [bytes].
String _url(List<int> bytes, {String extension = 'litertlm'}) {
  final url = 'https://models.test/${_mark}_f${_served++}.$extension';
  _serve(url.toJS, Uint8List.fromList(bytes).toJS);
  return url;
}

String _nameOf(String url) => Uri.parse(url).pathSegments.last;

Future<bool> _cached(String key) async => (await _cacheHas(
  _cacheName.toJS,
  UrlUtils.normalizeUrl(key).toJS,
).toDart).toDart;

Future<void> _seedCache(String key, List<int> bytes) => _cachePut(
  _cacheName.toJS,
  UrlUtils.normalizeUrl(key).toJS,
  Uint8List.fromList(bytes).toJS,
).toDart;

/// The size of the OPFS file [name], or null when there is none.
Future<int?> _opfsBytes(String name) async =>
    (await _opfsSize(name.toJS).toDart)?.toDartInt;

Future<bool> _inOpfs(String name) async =>
    (await _opfsHas(name.toJS).toDart).toDart;

Future<void> _installLlm(String url, String filename) =>
    FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromNetwork(url, filename: filename).install();

/// Records as core keeps them, except that the next delete fails.
final class _DeleteFailsOnce implements repo.ModelRepository {
  final _records = SharedPreferencesModelRepository();
  var _fail = false;

  void failNextDelete() => _fail = true;

  @override
  Future<void> deleteModel(String id) async {
    if (_fail) {
      _fail = false;
      throw StateError('record delete failed');
    }
    await _records.deleteModel(id);
  }

  @override
  Future<void> saveModel(repo.ModelInfo info) => _records.saveModel(info);

  @override
  Future<repo.ModelInfo?> loadModel(String id) => _records.loadModel(id);

  @override
  Future<List<repo.ModelInfo>> listInstalled() => _records.listInstalled();

  @override
  Future<bool> isInstalled(String id) => _records.isInstalled(id);

  @override
  Future<List<String>> listUnknownRecordFileNames() =>
      _records.listUnknownRecordFileNames();

  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() =>
      _records.listUnknownRecordOwnedFileNames();

  @override
  Future<bool> isUnknownRecord(String id) => _records.isUnknownRecord(id);
}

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

  setUpAll(() async {
    _eval(_helpers.toJS);
    final standIns = await _fetch('web_page_script_stand_ins.js'.toJS).toDart;
    expect(standIns.ok, isTrue, reason: 'web_page_script_stand_ins.js');
    _eval(await standIns.text().toDart);
  });

  /// A page start in [mode]: the services and the plugin, over the records
  /// the previous start left, as after a reload.
  Future<void> restart(WebStorageMode mode) async {
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(webStorageMode: mode);
    FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
  }

  Future<void> start(WebStorageMode mode) async {
    await _reset(_cacheName.toJS, _mark.toJS).toDart;
    SharedPreferences.setMockInitialValues({});
    await restart(mode);
  }

  tearDown(() async {
    EmbeddingRegistry.instance.reset();
    ServiceRegistry.reset();
    await _reset(_cacheName.toJS, _mark.toJS).toDart;
  });

  void sharedEntryAlias(WebStorageMode mode) {
    // Two records of one URL share its cache entry, and the bytes stay
    // while either is installed: uninstalling one removes only its record
    // and is not refused, though the active embedder reads the same bytes
    // under the other name.
    test('a record sharing the cache entry with the active embedder\'s goes '
        'alone: the embedder stays open, the bytes stay ($mode)', () async {
      EmbeddingRegistry.instance.registerAll([const _LoadingBackend()]);
      final model = _url([60, 61], extension: 'tflite');
      final tokenizer = _url([62, 63], extension: 'json');
      Future<EmbeddingModel> install(String name) async {
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork(model, filename: '${_mark}_$name.tflite')
            .tokenizerFromNetwork(tokenizer, filename: '${_mark}_$name.json')
            .install();
        return FlutterEdgeAi.getActiveEmbedder();
      }

      final first = await install('first');
      final second = await install('second');
      // Each record gets a blob URL of its own, so the second is built anew:
      // on the web no embedder opens one path under two names.
      expect(second, isNot(same(first)));

      await FlutterEdgeAi.uninstallModel('${_mark}_first.tflite');

      expect(second.isClosed, isFalse, reason: 'the active embedder');
      if (mode != WebStorageMode.none) {
        expect(await _cached(model), isTrue, reason: 'second still uses it');
      }
      expect(
        await FlutterEdgeAi.isModelInstalled('${_mark}_first.tflite'),
        isFalse,
      );
      await FlutterEdgeAi.uninstallEmbedder();
      expect(await _cached(model), isFalse);
    });
  }

  group('WebStorageMode.cacheApi, a shared entry', () {
    setUp(() => start(WebStorageMode.cacheApi));

    sharedEntryAlias(WebStorageMode.cacheApi);
  });

  group('WebStorageMode.cacheApi', () {
    setUp(() => start(WebStorageMode.cacheApi));

    test('uninstallModel deletes the cache entry, and only its own', () async {
      final a = _url([1, 2, 3]);
      final b = _url([4, 5, 6]);
      await _installLlm(a, '${_mark}_a.litertlm');
      await _installLlm(b, '${_mark}_b.litertlm');
      expect(await _cached(a), isTrue);
      expect(await _cached(b), isTrue);

      await FlutterEdgeAi.uninstallModel('${_mark}_a.litertlm');

      expect(await _cached(a), isFalse, reason: 'a is uninstalled');
      expect(await _cached(b), isTrue, reason: 'b is still installed');
    });

    test(
      'an entry two installed files share stays until the last goes',
      () async {
        final url = _url([7, 8, 9]);
        await _installLlm(url, '${_mark}_first.litertlm');
        await _installLlm(url, '${_mark}_second.litertlm');

        // second, installed last, is the active model: the one left, first,
        // is only installed.
        await FlutterEdgeAi.uninstallModel('${_mark}_second.litertlm');
        expect(await _cached(url), isTrue, reason: 'first uses it');

        await FlutterEdgeAi.uninstallModel('${_mark}_first.litertlm');
        expect(await _cached(url), isFalse);
      },
    );

    test('a LoRA uninstall deletes its entry, not the model\'s', () async {
      final model = _url([50, 51]);
      final lora = _url([52, 53], extension: 'bin');
      final installed =
          await FlutterEdgeAi.installModel(
                modelType: ModelType.gemmaIt,
                fileType: ModelFileType.task,
              )
              .fromNetwork(model, filename: '${_mark}_m.litertlm')
              .withLora(ModelSource.network(lora))
              .install();
      final loraName = installed.spec.files
          .singleWhere((f) => (f.source as NetworkSource).url == lora)
          .filename;
      expect(await _cached(lora), isTrue);

      await FlutterEdgeAi.uninstallModel(loraName);

      expect(await _cached(lora), isFalse);
      expect(await _cached(model), isTrue);
    });

    test('an asset\'s entry, keyed by its asset path, is deleted', () async {
      const path = 'models/${_mark}_asset.litertlm';
      final key = ModelSource.asset(path) as AssetSource;
      // Stored by an earlier install: this one finds it in the cache.
      await _seedCache(key.normalizedPath, [60, 61]);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromAsset(path).install();

      await FlutterEdgeAi.uninstallModel('${_mark}_asset.litertlm');

      expect(await _cached(key.normalizedPath), isFalse);
    });

    test('a bundled file\'s entry, keyed by its name, is deleted', () async {
      const name = '${_mark}_bundled.litertlm';
      await _seedCache(name, [62, 63]);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromBundled(name).install();

      await FlutterEdgeAi.uninstallModel(name);

      expect(await _cached(name), isFalse);
    });

    test(
      'a delete that fails keeps the record, and the retry frees the entry',
      () async {
        final url = _url([64, 65]);
        const name = '${_mark}_fails.litertlm';
        await _installLlm(url, name);

        _failNextCacheDelete();
        await expectLater(
          FlutterEdgeAi.uninstallModel(name),
          throwsA(anything),
        );
        expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);
        expect(await _cached(url), isTrue);

        await FlutterEdgeAi.uninstallModel(name);
        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
        expect(await _cached(url), isFalse);
      },
    );

    test(
      'a cache that cannot be read is no missing entry: the record stays',
      () async {
        final url = _url([66, 67]);
        const name = '${_mark}_unreadable.litertlm';
        await _installLlm(url, name);

        _failNextCacheMatch();
        await expectLater(
          FlutterEdgeAi.uninstallModel(name),
          throwsA(anything),
        );
        expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);

        await FlutterEdgeAi.uninstallModel(name);
        expect(await _cached(url), isFalse);
      },
    );
  });

  group('WebStorageMode.cacheApi, other roles', () {
    setUp(() => start(WebStorageMode.cacheApi));

    test('uninstallEmbedder deletes the model and tokenizer entries', () async {
      EmbeddingRegistry.instance.registerAll([const _Backend()]);
      final model = _url([10, 11], extension: 'tflite');
      final tokenizer = _url([12, 13], extension: 'model');
      final other = _url([14, 15]);
      await _installLlm(other, '${_mark}_other.litertlm');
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

    for (final fileType in [ModelFileType.builtIn, ModelFileType.onnx]) {
      test('a fileless ${fileType.name} model, which reads no file, does not '
          'keep the embedder\'s bytes its carrier name matches', () async {
        EmbeddingRegistry.instance.registerAll([const _Backend()]);
        final url = _url([44, 45]);
        final name = _nameOf(url);
        await FlutterEdgeAi.installEmbedder().modelFromNetwork(url).install();
        await activateInstalledModel(
          FlutterEdgeAiPlugin.instance.modelManager,
          InferenceModelSpec(
            name: 'nano',
            modelSource: NetworkSource(url),
            modelType: ModelType.general,
            fileType: fileType,
          ),
        );
        addTearDown(FlutterEdgeAi.clearActiveInferenceIdentity);

        await FlutterEdgeAi.uninstallEmbedder();

        expect(await _cached(url), isFalse);
        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      });
    }

    test('a file the active embedder reads is refused by uninstallModel, and '
        'its bytes stay', () async {
      EmbeddingRegistry.instance.registerAll([const _Backend()]);
      final url = _url([40, 41]);
      final name = _nameOf(url);
      await _installLlm(url, name);
      // The same file, so the same record: now also the active embedder's.
      await FlutterEdgeAi.installEmbedder().modelFromNetwork(url).install();

      await expectLater(
        FlutterEdgeAi.uninstallModel(name),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('FlutterEdgeAi.uninstallEmbedder()'),
          ),
        ),
      );

      expect(await _cached(url), isTrue, reason: 'the embedder reads it');
      final fileSystem =
          ServiceRegistry.instance.fileSystemService as WebFileSystemService;
      expect(fileSystem.getUrl(name), isNotNull, reason: 'its URL too');

      // The embedder's uninstall leaves the record and the bytes the
      // active LLM reads; the LLM's own uninstall frees them.
      await FlutterEdgeAi.uninstallEmbedder();

      expect(await _cached(url), isTrue, reason: 'the LLM reads it');
      expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);

      await FlutterEdgeAi.uninstallModel(name);

      expect(await _cached(url), isFalse);
      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    });
  });

  group('install storage on the web (PR 1 review, item 21)', () {
    Future<List<InstallationManifest>> manifests() async => [
      for (final stored
          in await ServiceRegistry.instance.installStorage.manifests.readAll())
        if (stored case OwnManifest(:final manifest)) manifest,
    ];

    test('cacheApi: an install gets its manifest, keyed by its Cache API '
        'entry; an uninstall drops it', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([1, 2, 3]);
      final name = _nameOf(url);
      await _installLlm(url, name);
      final m = (await manifests()).single;
      expect(m.state, InstallationState.installed);
      expect(
        m.files.single.artifact,
        'cache:$_cacheName|${Uri.encodeComponent(UrlUtils.normalizeUrl(url))}',
      );
      await FlutterEdgeAi.uninstallModel(name);
      expect(await manifests(), isEmpty);
    });

    test('streaming: the key is the OPFS root file', () async {
      await start(WebStorageMode.streaming);
      final url = _url([4, 5, 6]);
      final name = _nameOf(url);
      await _installLlm(url, name);
      expect((await manifests()).single.files.single.artifact, 'opfs:$name');
      await FlutterEdgeAi.uninstallModel(name);
    });

    test('item 32: a record deletion that fails after its manifest let it '
        'go: the failed uninstall adopts the record, nothing left for '
        'reconciliation', () async {
      await _reset(_cacheName.toJS, _mark.toJS).toDart;
      SharedPreferences.setMockInitialValues({});
      ServiceRegistry.reset();
      final records = _FailingDeletes(SharedPreferencesModelRepository());
      await ServiceRegistry.initialize(
        webStorageMode: WebStorageMode.cacheApi,
        modelRepository: records,
        installStateStore: SharedPreferencesInstallStateStore(),
      );
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
      EmbeddingRegistry.instance.registerAll([const _Backend()]);
      await FlutterEdgeAi.installEmbedder()
          .modelFromNetwork(_url([90, 91], extension: 'tflite'))
          .tokenizerFromNetwork(_url([92, 93], extension: 'model'))
          .install();
      final tokenizer = FlutterEdgeAiPlugin
          .instance
          .modelManager
          .activeEmbeddingModel!
          .files
          .last
          .filename;
      records.failing.add(tokenizer);
      // The web manager reports the removal's own error, as it did in 2.8.
      await expectLater(
        FlutterEdgeAi.uninstallEmbedder(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'delete of '
                '$tokenizer refused',
          ),
        ),
      );
      expect(await records.isInstalled(tokenizer), isTrue);
      expect(
        (await manifests()).where(
          (m) => m.files.any((f) => f.path == tokenizer),
        ),
        isNotEmpty,
      );
      expect(await ServiceRegistry.instance.installStorage.check(), isEmpty);
    });

    test('clearActive* runs the strict check on the web too', () async {
      await start(WebStorageMode.cacheApi);
      await _installLlm(_url([7, 8]), '${_mark}_c.litertlm');
      // A record written past the bookkeeping.
      await (ServiceRegistry.instance.modelRepository as dynamic).inner
          .saveModel(
            repo.ModelInfo(
              id: '${_mark}_sneaky.litertlm',
              source: ModelSource.network('https://models.test/sneaky'),
              installedAt: DateTime(2026),
              sizeBytes: 1,
              type: repo.ModelType.inference,
              hasLoraWeights: false,
            ),
          );
      await expectLater(
        FlutterEdgeAi.clearActiveInferenceIdentity(),
        throwsStateError,
      );
    });
  });

  group('WebStorageMode.streaming', () {
    setUp(() => start(WebStorageMode.streaming));

    test('uninstallModel deletes the OPFS file, and only its own', () async {
      await _installLlm(_url([1, 2, 3]), '${_mark}_a.litertlm');
      await _installLlm(_url([4, 5, 6]), '${_mark}_b.litertlm');
      expect(await _inOpfs('${_mark}_a.litertlm'), isTrue);
      expect(await _inOpfs('${_mark}_b.litertlm'), isTrue);

      await FlutterEdgeAi.uninstallModel('${_mark}_a.litertlm');

      expect(await _inOpfs('${_mark}_a.litertlm'), isFalse);
      expect(await _inOpfs('${_mark}_b.litertlm'), isTrue);
    });

    test(
      'the OPFS file goes after a restart in WebStorageMode.cacheApi',
      () async {
        const name = '${_mark}_moved.litertlm';
        await _installLlm(_url([70, 71]), name);
        expect(await _inOpfs(name), isTrue);

        await restart(WebStorageMode.cacheApi);
        await FlutterEdgeAi.uninstallModel(name);

        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
        expect(await _inOpfs(name), isFalse);
      },
    );

    test(
      'an OPFS delete that fails keeps the record, and the retry frees it',
      () async {
        const name = '${_mark}_opfs_fails.litertlm';
        await _installLlm(_url([72, 73]), name);

        _failNextOpfsRemove();
        await expectLater(
          FlutterEdgeAi.uninstallModel(name),
          throwsA(anything),
        );
        expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);
        expect(await _inOpfs(name), isTrue);
        // The active model can still be built: its URL stays registered.
        final fileSystem =
            ServiceRegistry.instance.fileSystemService as WebFileSystemService;
        final url = fileSystem.getUrl(name);
        expect(url, isNotNull, reason: 'the URL the active model opens');
        final paths = await FlutterEdgeAiPlugin.instance.modelManager
            .getModelFilePaths(FlutterEdgeAi.activeModelSpec!);
        expect(paths?.values, contains(url));

        await FlutterEdgeAi.uninstallModel(name);
        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
        expect(await _inOpfs(name), isFalse);
        expect(fileSystem.getUrl(name), isNull);
      },
    );
  });

  group('OPFS that cannot be opened', () {
    setUp(() => start(WebStorageMode.cacheApi));

    test(
      'an error opening it keeps the record, and the retry goes on',
      () async {
        final url = _url([74, 75]);
        const name = '${_mark}_no_root.litertlm';
        await _installLlm(url, name);

        _failNextGetDirectory('InvalidStateError'.toJS);
        await expectLater(
          FlutterEdgeAi.uninstallModel(name),
          throwsA(anything),
        );
        expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);

        await FlutterEdgeAi.uninstallModel(name);
        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      },
    );

    test('a SecurityError is a context with no OPFS: a streaming record '
        'goes too', () async {
      // storage refused for the whole context: it can hold no OPFS file of
      // this page, so the uninstall does not wait on one.
      await start(WebStorageMode.streaming);
      const name = '${_mark}_no_storage.litertlm';
      await _installLlm(_url([76, 77]), name);

      _failNextGetDirectory('SecurityError'.toJS);
      await FlutterEdgeAi.uninstallModel(name);

      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    });
  });

  group('a page whose OPFS never opens', () {
    // As a page in a private window can be: getDirectory() refused with
    // SecurityError every time, while the Cache API works.
    setUp(() async {
      await start(WebStorageMode.cacheApi);
      addTearDown(() => _allowGetDirectory());
    });

    test('a cacheApi install can still be uninstalled', () async {
      final url = _url([78, 79]);
      const name = '${_mark}_private.litertlm';
      await _installLlm(url, name);

      _refuseGetDirectory('SecurityError'.toJS);
      await FlutterEdgeAi.uninstallModel(name);

      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      expect(await _cached(url), isFalse);
    });
  });

  group('WebStorageMode.streaming, a new source under an installed name', () {
    setUp(() => start(WebStorageMode.streaming));

    Future<repo.ModelInfo?> recordOf(String name) =>
        ServiceRegistry.instance.modelRepository.loadModel(name);

    test('the new source is downloaded, not the old file kept', () async {
      const name = '${_mark}_renamed.litertlm';
      await _installLlm(_url([1, 2, 3]), name);
      expect(await _opfsBytes(name), 3);

      final newer = _url([9, 9, 9, 9, 9]);
      await _installLlm(newer, name);

      expect(await _opfsBytes(name), 5, reason: 'the new source\'s bytes');
      expect(((await recordOf(name))!.source as NetworkSource).url, newer);
    });

    test('the same source again keeps the file, not downloads it', () async {
      final url = _url([1, 2, 3]);
      final spec = InferenceModelSpec(
        name: '${_mark}_same',
        modelSource: ModelSource.network(url),
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      );
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await manager.downloadModel(spec);
      await manager.downloadModel(spec);

      expect(_fetchCount(url.toJS), 1);
      expect(await _opfsBytes(_nameOf(url)), 3);
    });

    Future<String> failedReplacement(String name) async {
      final older = _url([1, 2, 3]);
      await _installLlm(older, name);
      const missing = 'https://models.test/${_mark}_missing.litertlm';
      _serveStatus(missing.toJS, 404);
      await expectLater(
        _installLlm(missing, name),
        throwsA(isA<DownloadException>()),
      );
      return older;
    }

    test('a replacement that fails leaves the name uninstalled, not '
        'recorded over a deleted file', () async {
      const name = '${_mark}_failed.litertlm';
      final older = await failedReplacement(name);
      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      expect(await _opfsBytes(name), isNull);

      // The old source installs again: nothing claims it is still there.
      await _installLlm(older, name);
      expect(await _opfsBytes(name), 3);
    });

    test('a replacement that fails leaves no URL for the old file', () async {
      const name = '${_mark}_unregistered.litertlm';
      await failedReplacement(name);
      final files =
          ServiceRegistry.instance.fileSystemService as WebFileSystemService;
      expect(files.getUrl(name), isNull);
    });

    test('a cancelled install deletes nothing', () async {
      const name = '${_mark}_cancelled.litertlm';
      final older = _url([1, 2, 3]);
      await _installLlm(older, name);
      final newer = ModelSource.network(_url([9, 9, 9, 9, 9]));
      final token = CancelToken()..cancel();

      await expectLater(
        ServiceRegistry.instance.sourceHandlerRegistry
            .getHandler(newer)!
            .install(newer, cancelToken: token, targetFilename: name),
        throwsA(isA<DownloadCancelledException>()),
      );
      expect(await _opfsBytes(name), 3);
      expect(((await recordOf(name))!.source as NetworkSource).url, older);
    });

    test('a record delete that fails leaves the record and its file', () async {
      final records = _DeleteFailsOnce();
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(
        webStorageMode: WebStorageMode.streaming,
        modelRepository: records,
        installStateStore: InMemoryInstallStateStore(),
      );
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
      const name = '${_mark}_record_first.litertlm';
      final older = _url([1, 2, 3]);
      await _installLlm(older, name);

      records.failNextDelete();
      // Item 40: the install's own error, naming the file and the way out,
      // with the store's failure as its cause.
      await expectLater(
        _installLlm(_url([9, 9, 9, 9, 9]), name),
        throwsA(
          isA<ModelStorageException>()
              .having((e) => e.cause, 'cause', isA<StateError>())
              .having(
                (e) => e.message,
                'message',
                'Failed to replace $name before its download: the '
                    'installed record and bytes are unchanged; the next start '
                    'reconciles the bookkeeping. Retry the install.',
              ),
        ),
      );
      expect(((await recordOf(name))!.source as NetworkSource).url, older);
      expect(await _opfsBytes(name), 3, reason: 'the file the record names');
    });

    test(
      'an OPFS file no record names is not taken for the download',
      () async {
        // What a download that failed leaves: opfs_helper.js writes through
        // createWritable, whose swap file is dropped on failure, and the file
        // it created stays empty; no record was written.
        const name = '${_mark}_empty.litertlm';
        await _opfsWrite(name.toJS, Uint8List(0).toJS).toDart;
        expect(await _opfsBytes(name), 0);

        await _installLlm(_url([9, 9, 9, 9, 9]), name);

        expect(await _opfsBytes(name), 5, reason: 'downloaded, not the file');
      },
    );
  });

  group('WebStorageMode.none', () {
    setUp(() => start(WebStorageMode.none));

    sharedEntryAlias(WebStorageMode.none);

    test('stores nothing, and its uninstall deletes nothing', () async {
      final url = _url([1, 2, 3]);
      await _installLlm(url, '${_mark}_a.litertlm');
      expect(await _cached(url), isFalse);

      await FlutterEdgeAi.uninstallModel('${_mark}_a.litertlm');
      expect(
        await FlutterEdgeAi.isModelInstalled('${_mark}_a.litertlm'),
        isFalse,
      );
    });

    test('an entry another mode stored stays', () async {
      // Stored by a page in WebStorageMode.cacheApi, whose record this page
      // (in-memory records) cannot see; the install here reads it.
      final url = _url([4, 5, 6]);
      await _seedCache(url, [4, 5, 6]);
      await _installLlm(url, '${_mark}_b.litertlm');

      await FlutterEdgeAi.uninstallModel('${_mark}_b.litertlm');

      expect(await _cached(url), isTrue);
    });
  });
}

/// An embedder that loads: the web shell builds it inline.
final class _LoadingBackend extends EmbeddingBackendProvider {
  const _LoadingBackend();

  @override
  String get name => 'Loading test backend';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) async => const EmbeddingPassDescriptor<String>(
    engineTag: 'Test',
    factory: _buildPass,
    config: 'test',
    activeBackend: PreferredBackend.cpu,
  );
}

EmbeddingPass _buildPass(String _) => _Pass();

final class _Pass extends EmbeddingPass {
  @override
  Future<EmbeddingPassInfo> load() async =>
      const EmbeddingPassInfo(dimension: 3);

  @override
  Future<List<double>> embed(EmbeddingInput input, TaskType taskType) async =>
      const [1.0, 0.0, 0.0];

  @override
  Future<void> close() async {}
}

/// Records whose deletion fails for the ids in [failing], as a write the
/// platform refuses would.
final class _FailingDeletes implements repo.ModelRepository {
  _FailingDeletes(this.inner);
  final repo.ModelRepository inner;
  final Set<String> failing = {};

  @override
  Future<void> deleteModel(String id) async {
    if (failing.contains(id)) throw StateError('delete of $id refused');
    await inner.deleteModel(id);
  }

  @override
  Future<void> saveModel(repo.ModelInfo info) => inner.saveModel(info);
  @override
  Future<repo.ModelInfo?> loadModel(String id) => inner.loadModel(id);
  @override
  Future<List<repo.ModelInfo>> listInstalled() => inner.listInstalled();
  @override
  Future<bool> isInstalled(String id) => inner.isInstalled(id);
  @override
  Future<List<String>> listUnknownRecordFileNames() =>
      inner.listUnknownRecordFileNames();
  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() =>
      inner.listUnknownRecordOwnedFileNames();
  @override
  Future<bool> isUnknownRecord(String id) => inner.isUnknownRecord(id);
}
