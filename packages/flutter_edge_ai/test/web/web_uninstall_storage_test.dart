// On the web, an install records where it stored the bytes (B124): the
// Cache API entry (WebStorageMode.cacheApi; assets and bundled files in any
// mode that caches) or the OPFS file (WebStorageMode.streaming). Uninstalling
// frees exactly that, whatever the page's mode is then; a record without a
// location (2.8's) is searched for as #909 does. Bytes another installed
// file or an active model still uses stay, a delete that fails keeps the
// record so the uninstall can be retried, and WebStorageMode.none, which
// stores nothing, deletes nothing.
//
// An install of a new source under an installed name frees what the old
// record stored, in any mode, bytes before record; a streaming install also
// downloads instead of keeping the old OPFS file, or the empty file a failed
// download left (#917); the same source again keeps the file.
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

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/model_leases.dart'
    show ModelLeases;
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart'
    show DecisionSlot;
import 'package:flutter_edge_ai/src/model_management/managers/web_model_manager.dart'
    show WebModelManager;
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
import 'package:flutter_edge_ai/src/model_management/model_activation.dart'
    show activateInstalledModel;
import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_edge_ai/src/web/flutter_edge_ai_web.dart';
import 'package:flutter_edge_ai/src/model_management/web_stored_bytes.dart'
    show webStoreLockName;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../catalog/catalog_fixtures.dart' show TestLlm, catalogName;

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

@JS('__uninstallTest.serveBroken')
external void _serveBroken(JSString url);

@JS('__uninstallTest.holdNext')
external void _holdNext(JSString url);

@JS('__uninstallTest.releaseHeld')
external void _releaseHeld(JSString url);

@JS('__uninstallTest.holdLock')
external JSPromise<JSAny?> _holdLock(JSString name);

@JS('__uninstallTest.releaseLock')
external void _releaseLock();

@JS('__uninstallTest.fetchCount')
external int _fetchCount(JSString url);

@JS('__uninstallTest.lastAuthorization')
external JSString? _lastAuthorization(JSString url);

@JS('__uninstallTest.cacheDelete')
external JSPromise<JSAny?> _cacheDelete(JSString cache, JSString key);

@JS('__uninstallTest.failNextBodyRead')
external void _failNextBodyRead(JSString cache, JSString key);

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

@JS('__uninstallTest.failNextGetFile')
external void _failNextGetFile();

/// The next [calls] `getFile()` calls answer, the one after fails.
@JS('__uninstallTest.failGetFileAfter')
external void _failGetFileAfter(int calls);

@JS('__uninstallTest.opfsRemove')
external JSPromise<JSAny?> _opfsRemove(JSString name);

@JS('__uninstallTest.hideStorage')
external void _hideStorage();

@JS('__uninstallTest.showStorage')
external void _showStorage();

@JS('__uninstallTest.reset')
external JSPromise<JSAny?> _reset(JSString cache, JSString mark);

/// The suite's own helpers: model URLs `fetch` answers, reads of the Cache
/// API and OPFS, one-shot failures, and a clean-up of this suite's entries.
const _helpers = r'''
const served = new Map();
const realFetch = window.fetch.bind(window);
const hits = new Map();
const auths = new Map();
const held = new Map();
const releases = new Map();
let lockRelease = null;
window.fetch = (input, init) => {
  const url = typeof input === 'string' ? input : input.url;
  const bytes = served.get(url);
  if (bytes === undefined) return realFetch(input, init);
  hits.set(url, (hits.get(url) ?? 0) + 1);
  auths.set(url, init?.headers?.Authorization ?? null);
  const gate = held.get(url);
  if (gate !== undefined) {
    held.delete(url);
    return gate.then(() => new Response(bytes, {
      status: 200,
      headers: {'Content-Length': String(bytes.length)},
    }));
  }
  if (bytes === 'broken') {
    // A body that fails after its first chunk, as a dropped connection does.
    return Promise.resolve(new Response(new ReadableStream({
      start(c) { c.enqueue(new Uint8Array([1, 2])); },
      pull(c) { c.error(new TypeError('network error')); },
    }), {status: 200, headers: {'Content-Length': '8'}}));
  }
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
  serveBroken(url) { served.set(url, 'broken'); },
  // The next fetch of [url] answers once releaseHeld(url) is called.
  holdNext(url) {
    held.set(url, new Promise((resolve) => releases.set(url, resolve)));
  },
  releaseHeld(url) { releases.get(url)?.(); releases.delete(url); },
  // Holds the Web Lock [name] exclusively, as another tab would, until
  // releaseLock().
  async holdLock(name) {
    await new Promise((held) => {
      navigator.locks.request(name, {mode: 'exclusive'},
          () => new Promise((release) => { lockRelease = release; held(); }));
    });
  },
  releaseLock() { lockRelease?.(); lockRelease = null; },
  fetchCount(url) { return hits.get(url) ?? 0; },
  lastAuthorization(url) { return auths.get(url) ?? null; },
  async cacheDelete(cache, key) { await (await caches.open(cache)).delete(key); },
  // The next read of a cached body fails at its end and its entry
  // [key] goes, as Chrome 159 does with a damaged entry ("TypeError: network
  // error"; the entry is doomed).
  failNextBodyRead(cache, key) {
    const real = Response.prototype.blob;
    Response.prototype.blob = async function () {
      Response.prototype.blob = real;
      await (await caches.open(cache)).delete(key);
      const b = new Blob([new Uint8Array(4)]);
      b.stream = () => new ReadableStream({
        pull(c) { c.error(new TypeError('network error')); },
      });
      return b;
    };
  },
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
  failGetFileAfter(calls) {
    const proto = FileSystemFileHandle.prototype;
    const real = proto.getFile;
    let left = calls;
    proto.getFile = function (...args) {
      if (left-- > 0) return real.apply(this, args);
      proto.getFile = real;
      return Promise.reject(new DOMException('getFile failed', 'InvalidStateError'));
    };
  },
  failNextGetFile() {
    failOnce(FileSystemFileHandle.prototype, 'getFile',
      () => new DOMException('getFile failed', 'InvalidStateError'));
  },
  failNextOpfsRemove() {
    failOnce(FileSystemDirectoryHandle.prototype, 'removeEntry',
      () => new DOMException('removeEntry failed', 'InvalidStateError'));
  },
  async opfsRemove(name) {
    const dir = await navigator.storage.getDirectory();
    await dir.removeEntry(name);
  },
  hideStorage() {
    Object.defineProperty(navigator, 'storage', {value: undefined, configurable: true});
  },
  showStorage() { delete navigator.storage; },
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

/// The location [name]'s record keeps, as stored.
Future<String?> _locationOf(String name) async =>
    (await ServiceRegistry.instance.modelRepository.loadModel(name))
        ?.webLocation;

/// [name]'s record as 2.8 wrote it: without a location.
Future<void> _dropLocation(String name) async {
  final records = SharedPreferencesModelRepository();
  final record = (await records.loadModel(name))!;
  await records.saveModel(
    repo.ModelInfo(
      id: record.id,
      source: record.source,
      installedAt: record.installedAt,
      sizeBytes: record.sizeBytes,
      type: record.type,
      hasLoraWeights: record.hasLoraWeights,
    ),
  );
  expect(await _locationOf(name), isNull, reason: 'the premise');
}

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
  Future<void> restart(WebStorageMode mode, {String? huggingFaceToken}) async {
    ServiceRegistry.reset();
    await ServiceRegistry.initialize(
      webStorageMode: mode,
      huggingFaceToken: huggingFaceToken,
    );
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

  group('installations by id on the web (PR 6, option A)', () {
    test('a built-in model on the web is no installation: not listed, and '
        'its name is "Model not found" (F11)', () async {
      await start(WebStorageMode.cacheApi);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.builtIn,
      ).fromBundled('${_mark}_nano').install();

      expect(
        await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.inference,
        ),
        isEmpty,
      );
      await expectLater(
        FlutterEdgeAi.uninstallModel('${_mark}_nano'),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'message',
            contains('Model not found'),
          ),
        ),
      );
      expect(FlutterEdgeAi.activeModelSpec?.name, '${_mark}_nano');
    });

    test('a catalog ONNX model on the web without its catalog\'s provider is '
        'refused before Transformers.js could download it', () async {
      await start(WebStorageMode.cacheApi);
      EngineRegistry.instance.reset();
      addTearDown(EngineRegistry.instance.reset);
      final before = FlutterEdgeAi.activeModelSpec?.name;

      await expectLater(
        FlutterEdgeAi.installModelFromCatalog(
          TestLlm('onnx-web', fileType: ModelFileType.onnx),
        ).install(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains("installs only with $catalogName's provider"),
          ),
        ),
      );
      expect(FlutterEdgeAi.activeModelSpec?.name, before);
    });

    for (final mode in [WebStorageMode.cacheApi, WebStorageMode.streaming]) {
      test('a catalog model on the web without its catalog\'s provider is '
          'refused before anything: no fetch, no stored bytes, no record '
          '($mode)', () async {
        await start(mode);
        EngineRegistry.instance.reset();
        addTearDown(EngineRegistry.instance.reset);
        final variant = TestLlm('${_mark}_pinned');
        final url = variant.file!.url;
        _serve(url.toJS, Uint8List.fromList([1, 2, 3]).toJS);

        await expectLater(
          FlutterEdgeAi.installModelFromCatalog(variant).install(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains("installs only with $catalogName's provider"),
            ),
          ),
        );
        expect(_fetchCount(url.toJS), 0);
        expect(await _cached(url), isFalse);
        expect((await _opfsHas(_nameOf(url).toJS).toDart).toDart, isFalse);
        expect(await FlutterEdgeAi.listInstallations(), isEmpty);
      });
    }

    for (final fileType in [ModelFileType.builtIn, ModelFileType.onnx]) {
      test('a ${fileType.name} model on the web has no installation id: the '
          'install result\'s installationId throws StateError (Sasha '
          '2026-12-10)', () async {
        await start(WebStorageMode.cacheApi);
        final installation = await FlutterEdgeAi.installModel(
          modelType: ModelType.general,
          fileType: fileType,
        ).fromBundled('${_mark}_${fileType.name}').install();

        expect(() => installation.installationId, throwsStateError);
      });
    }

    test('a decision model on the web is installed by its record, read '
        'through the browser, and uninstalled', () async {
      await start(WebStorageMode.cacheApi);
      final provider = _WebDecisionProvider();
      DecisionModelRegistry.instance.registerAll([provider]);
      addTearDown(DecisionModelRegistry.instance.reset);
      final url = _url([7, 8, 9], extension: 'task');

      final installation = await FlutterEdgeAi.installDecisionModel()
          .fromNetwork(url)
          .install();
      final [listed] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.decision,
      );
      expect(listed.installationId, installation.installationId);
      expect(listed.state, InstallationState.legacy);

      final model = await FlutterEdgeAi.getActiveDecisionModel();
      final files = provider.files!;
      expect(await files.readBytes(_nameOf(url)), [7, 8, 9]);

      await FlutterEdgeAi.uninstallDecisionModel();
      expect(model.isClosed, isTrue);
      expect(FlutterEdgeAi.hasActiveDecisionModel(), isFalse);
    });

    test('openDecisionModel on the web opens a record\'s model; its lease '
        'refuses the uninstall until it closes', () async {
      await start(WebStorageMode.cacheApi);
      final provider = _WebDecisionProvider();
      DecisionModelRegistry.instance.registerAll([provider]);
      addTearDown(DecisionModelRegistry.instance.reset);
      addTearDown(ModelLeases.reset);
      final url = _url([4, 5, 6], extension: 'task');
      final installation = await FlutterEdgeAi.installDecisionModel()
          .fromNetwork(url)
          .install();
      final active = await FlutterEdgeAi.getActiveDecisionModel();

      final opened = await FlutterEdgeAi.openDecisionModel(
        installation.installationId,
      );
      expect(opened, isNot(same(active)));
      expect(await provider.files!.readBytes(_nameOf(url)), [4, 5, 6]);
      await expectLater(
        FlutterEdgeAi.uninstallDecisionModel(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('close the model opened with openDecisionModel'),
          ),
        ),
      );
      expect(active.isClosed, isFalse);

      await opened.close();
      await FlutterEdgeAi.uninstallDecisionModel();
      expect(active.isClosed, isTrue);
    });

    test('a decision model in streaming storage is read through the browser; '
        'its url loads until the model closes; a file gone is a StateError '
        'naming it', () async {
      await start(WebStorageMode.streaming);
      final provider = _WebDecisionProvider();
      DecisionModelRegistry.instance.registerAll([provider]);
      addTearDown(DecisionModelRegistry.instance.reset);
      final url = _url([1, 2, 3], extension: 'task');
      await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
      addTearDown(FlutterEdgeAi.uninstallDecisionModel);

      await FlutterEdgeAi.getActiveDecisionModel();
      final files = provider.files!;
      final name = _nameOf(url);
      expect(files.path(name), startsWith('opfs://'));
      expect(await files.readBytes(name), [1, 2, 3]);
      final blob = await files.url(name);
      expect(blob.scheme, 'blob');
      expect(
        (await (await _fetch(
          blob.toString().toJS,
        ).toDart).text().toDart).toDart.codeUnits,
        [1, 2, 3],
      );

      // Another backend replaces the model; the closed one's blob: URL is
      // revoked while the file is still there.
      await FlutterEdgeAi.getActiveDecisionModel(
        preferredBackend: PreferredBackend.cpu,
      );
      await expectLater(_fetch(blob.toString().toJS).toDart, throwsA(anything));
      expect(await provider.files!.readBytes(name), [1, 2, 3]);

      await _opfsRemove(name.toJS).toDart;
      await expectLater(
        files.readBytes(name),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', contains(name)),
        ),
      );
      // The new model's URL of a file gone fails, and is asked again once
      // the file is back: a failure is not kept.
      final current = provider.files!;
      await expectLater(current.url(name), throwsStateError);
      await _opfsWrite(name.toJS, Uint8List.fromList([1, 2, 3]).toJS).toDart;
      expect((await current.url(name)).scheme, 'blob');
    });

    test('a decision model on the web is restored at the next start', () async {
      await start(WebStorageMode.cacheApi);
      DecisionModelRegistry.instance.registerAll([_WebDecisionProvider()]);
      addTearDown(DecisionModelRegistry.instance.reset);
      addTearDown(ModelLeases.reset);
      final url = _url([4, 5, 6], extension: 'task');
      await FlutterEdgeAi.installDecisionModel().fromNetwork(url).install();
      addTearDown(FlutterEdgeAi.uninstallDecisionModel);

      // The next start: a manager that knows only what was stored.
      final fresh = WebModelManager();
      await fresh.ensureInitialized();

      expect(
        (fresh as DecisionSlot).activeDecisionModel?.files.single.filename,
        _nameOf(url),
      );
    });

    test('a lease in streaming storage serves a blob: URL until its release, '
        'which revokes it; the file stays', () async {
      await start(WebStorageMode.streaming);
      final model = _url([2, 7, 1], extension: 'tflite');
      final installation = await FlutterEdgeAi.installCustomModel(
        name: '${_mark}_leased',
      ).fromNetwork(model).install();
      addTearDown(() => FlutterEdgeAi.uninstallCustomModel('${_mark}_leased'));
      final file = _nameOf(model);

      final lease = await installation.acquire(holder: 'web test');
      final blob = await lease.url(file);
      expect(blob.scheme, 'blob');
      expect(
        (await (await _fetch(
          blob.toString().toJS,
        ).toDart).text().toDart).toDart.codeUnits,
        [2, 7, 1],
      );

      lease.release();
      await expectLater(_fetch(blob.toString().toJS).toDart, throwsA(anything));
      final again = await installation.acquire(holder: 'web test');
      expect(await again.readBytes(file), [2, 7, 1]);
      again.release();
    });

    test('a custom model on the web is installed by its records, served by a '
        'lease, which holds it, and uninstalled', () async {
      await start(WebStorageMode.cacheApi);
      final model = _url([3, 1, 4], extension: 'tflite');

      final installation = await FlutterEdgeAi.installCustomModel(
        name: '${_mark}_custom',
      ).fromNetwork(model).install();
      expect(() => installation.paths, throwsUnsupportedError);

      final lease = await installation.acquire(holder: 'web test');
      expect(() => lease.path(_nameOf(model)), throwsUnsupportedError);
      expect(await lease.readBytes(_nameOf(model)), [3, 1, 4]);
      expect((await lease.url(_nameOf(model))).scheme, isNotEmpty);
      await expectLater(
        FlutterEdgeAi.uninstallCustomModel('${_mark}_custom'),
        throwsStateError,
      );

      lease.release();
      await FlutterEdgeAi.uninstallCustomModel('${_mark}_custom');
      await expectLater(
        FlutterEdgeAi.customInstallation('${_mark}_custom'),
        throwsStateError,
      );
    });

    test(
      'an image generator in streaming storage reads its files; a '
      'companion of the same name from another URL is another generator',
      () async {
        await start(WebStorageMode.streaming);
        final provider = _WebImageGeneratorProvider();
        ImageGeneratorRegistry.instance.registerAll([provider]);
        addTearDown(ImageGeneratorRegistry.instance.reset);
        addTearDown(FlutterEdgeAi.uninstallImageGenerator);
        final checkpoint = _url([4, 5, 6], extension: 'gguf');
        Future<void> install(List<int> vae) =>
            FlutterEdgeAi.installImageGenerator()
                .fromNetwork(
                  checkpoint,
                  role: const ModelFileRole('checkpoint'),
                )
                .fromNetwork(
                  _url(vae, extension: 'gguf'),
                  filename: '${_mark}_vae.gguf',
                )
                .install();

        await install([1, 2]);
        final first = await FlutterEdgeAi.getActiveImageGenerator();
        expect(
          provider.files!.path('${_mark}_vae.gguf'),
          startsWith('opfs://'),
        );
        expect(await provider.files!.readBytes(_nameOf(checkpoint)), [4, 5, 6]);
        expect(await provider.files!.readBytes('${_mark}_vae.gguf'), [1, 2]);

        await install([7, 8, 9]);
        final second = await FlutterEdgeAi.getActiveImageGenerator();

        expect(second, isNot(same(first)));
        expect(await provider.files!.readBytes('${_mark}_vae.gguf'), [7, 8, 9]);
      },
    );

    test('an image generator on the web is installed by its records, read '
        'through the browser, restored with its files\' roles, and '
        'uninstalled', () async {
      await start(WebStorageMode.cacheApi);
      final provider = _WebImageGeneratorProvider();
      ImageGeneratorRegistry.instance.registerAll([provider]);
      addTearDown(ImageGeneratorRegistry.instance.reset);
      final checkpoint = _url([4, 5, 6], extension: 'gguf');
      final taesd = _url([1, 2], extension: 'gguf');

      await FlutterEdgeAi.installImageGenerator()
          .fromNetwork(checkpoint, role: const ModelFileRole('checkpoint'))
          .fromNetwork(taesd)
          .install();
      await FlutterEdgeAi.getActiveImageGenerator();
      expect(await provider.files!.readBytes(_nameOf(checkpoint)), [4, 5, 6]);
      expect(await provider.files!.readBytes(_nameOf(taesd)), [1, 2]);

      await restart(WebStorageMode.cacheApi);
      final generator = await FlutterEdgeAi.getActiveImageGenerator();
      expect(
        [for (final f in provider.spec!.files) f.role],
        [const ModelFileRole('checkpoint'), null],
      );

      await FlutterEdgeAi.uninstallImageGenerator();
      expect(generator.isClosed, isTrue);
      expect(FlutterEdgeAi.hasActiveImageGenerator(), isFalse);
      expect(
        await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.imageGen,
        ),
        isEmpty,
      );
    });

    test('an install is one legacy entry: listed and uninstalled by its id, '
        'not made active by it', () async {
      await start(WebStorageMode.cacheApi);
      const name = '${_mark}_by_id.litertlm';
      final installation = await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromNetwork(_url([70, 71]), filename: name).install();

      final [info] = await FlutterEdgeAi.listInstallations(
        type: ModelManagementType.inference,
      );
      expect(info.installationId, installation.installationId);
      expect(info.state, InstallationState.legacy);
      expect(info.files, [name]);
      expect(info.isActive, isTrue);
      await expectLater(
        FlutterEdgeAi.activateModel(info.installationId),
        throwsArgumentError,
      );

      await FlutterEdgeAi.uninstallModel(info.installationId);

      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      expect(
        await FlutterEdgeAi.listInstallations(
          type: ModelManagementType.inference,
        ),
        isEmpty,
      );
    });
  });

  group('what an install records', () {
    test(
      'a network file: its cache entry under WebStorageMode.cacheApi',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([90, 91]);
        const name = '${_mark}_rec_cache.litertlm';
        await _installLlm(url, name);

        expect(
          await _locationOf(name),
          WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(url)).encode(),
        );
      },
    );

    test(
      'a network file: its OPFS file under WebStorageMode.streaming',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_rec_opfs.litertlm';
        await _installLlm(_url([92, 93]), name);

        expect(await _locationOf(name), WebOpfsLocation(name).encode());
      },
    );

    test('a network file: nothing under WebStorageMode.none', () async {
      await start(WebStorageMode.none);
      const name = '${_mark}_rec_none.litertlm';
      await _installLlm(_url([94, 95]), name);

      expect(await _locationOf(name), const WebNoLocation().encode());
    });

    test('an asset: its cache entry, keyed by its asset path', () async {
      await start(WebStorageMode.streaming);
      const path = 'models/${_mark}_rec_asset.litertlm';
      final key = ModelSource.asset(path) as AssetSource;
      await _seedCache(key.normalizedPath, [96, 97]);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromAsset(path).install();

      expect(
        await _locationOf('${_mark}_rec_asset.litertlm'),
        WebCacheLocation(_cacheName, key.normalizedPath).encode(),
      );
    });

    test('a bundled file: its cache entry, keyed by its name', () async {
      await start(WebStorageMode.cacheApi);
      const name = '${_mark}_rec_bundled.litertlm';
      await _seedCache(name, [98, 99]);
      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromBundled(name).install();

      expect(
        await _locationOf(name),
        WebCacheLocation(_cacheName, name).encode(),
      );
    });

    test('a pre-refactor companion keeps its location when its record is '
        'renamed at restore', () async {
      await start(WebStorageMode.cacheApi);
      final model = _url([100, 101], extension: 'tflite');
      final tokenizer = _url([102, 103], extension: 'json');
      await FlutterEdgeAi.installStt()
          .modelFromNetwork(model)
          .tokenizerFromNetwork(tokenizer)
          .ofType(SttModelType.moonshine)
          .install();
      final prefs = await SharedPreferences.getInstance();
      final identity = ActiveIdentityStore.read(prefs, ActiveIdentityKind.stt)!;
      final namespaced = identity[PreferencesKeys.activeSttTokenizerFilename]!;
      final plain = _nameOf(tokenizer);
      expect(namespaced, isNot(plain), reason: 'the premise');
      // As a release before the namespacing left it: the companion's record
      // and the identity under its plain name.
      final records = SharedPreferencesModelRepository();
      final record = (await records.loadModel(namespaced))!;
      final location = record.webLocation!;
      await records.saveModel(
        repo.ModelInfo(
          id: plain,
          source: record.source,
          installedAt: record.installedAt,
          sizeBytes: record.sizeBytes,
          type: record.type,
          hasLoraWeights: false,
          webLocation: location,
        ),
      );
      await records.deleteModel(namespaced);
      await ActiveIdentityStore.write(prefs, ActiveIdentityKind.stt, {
        ...identity,
        PreferencesKeys.activeSttTokenizerFilename: plain,
      });

      await restart(WebStorageMode.cacheApi);
      // The manager outlives the page start in this suite: its restore runs
      // again as at a reload.
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
      manager.forgetInitialization();
      await manager.ensureInitialized();

      expect(await _locationOf(namespaced), location);
    });
  });

  group('the recorded location decides, not the page\'s mode', () {
    test('a cacheApi install never opens OPFS to be uninstalled', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([104, 105]);
      const name = '${_mark}_cache_only.litertlm';
      await _installLlm(url, name);

      // Any OPFS call would fail; the record says the bytes are cached.
      _refuseGetDirectory('InvalidStateError'.toJS);
      try {
        await FlutterEdgeAi.uninstallModel(name);
      } finally {
        _allowGetDirectory();
      }

      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      expect(await _cached(url), isFalse);
    });

    test('a streaming install uninstalled from a cacheApi page deletes its '
        'OPFS file and no cache entry of its URL', () async {
      await start(WebStorageMode.streaming);
      final url = _url([106, 107]);
      const name = '${_mark}_opfs_only.litertlm';
      await _installLlm(url, name);
      // An entry of that URL another install stored.
      await _seedCache(url, [1]);

      await restart(WebStorageMode.cacheApi);
      await FlutterEdgeAi.uninstallModel(name);

      expect(await _inOpfs(name), isFalse);
      expect(await _cached(url), isTrue);
    });
  });

  group('an install over a name whose record keeps another location', () {
    // The same source again is installed already: nothing is replaced.
    test('a cacheApi install of a new source over a streaming one frees its '
        'OPFS file', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_moved_mode.litertlm';
      await _installLlm(_url([114, 115]), name);
      expect(await _inOpfs(name), isTrue, reason: 'the premise');

      await restart(WebStorageMode.cacheApi);
      final url = _url([128, 129]);
      await _installLlm(url, name);

      expect(await _inOpfs(name), isFalse);
      expect(await _cached(url), isTrue);
      expect(
        await _locationOf(name),
        WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(url)).encode(),
      );
    });

    test('an asset installed under a streamed network file\'s name frees '
        'its OPFS file', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_asset_over.litertlm';
      await _installLlm(_url([116, 117]), name);
      const path = 'models/$name';
      final key = ModelSource.asset(path) as AssetSource;
      await _seedCache(key.normalizedPath, [118, 119]);

      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromAsset(path).install();

      expect(await _inOpfs(name), isFalse);
    });

    test('a streaming install of a new source over a cacheApi one frees its '
        'cache entry', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([120, 121]);
      const name = '${_mark}_to_opfs.litertlm';
      await _installLlm(url, name);
      expect(await _cached(url), isTrue, reason: 'the premise');

      await restart(WebStorageMode.streaming);
      await _installLlm(_url([130, 131]), name);

      expect(await _cached(url), isFalse);
      expect(await _inOpfs(name), isTrue);
    });

    test('a bundled file installed under a streamed network file\'s name '
        'frees its OPFS file', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_bundled_over.litertlm';
      await _installLlm(_url([132, 133]), name);
      await _seedCache(name, [134, 135]);

      await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromBundled(name).install();

      expect(await _inOpfs(name), isFalse);
    });

    test('a replaced cache entry another record stores under stays', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([136, 137]);
      const name = '${_mark}_shared_a.litertlm';
      await _installLlm(url, name);
      await _installLlm(url, '${_mark}_shared_b.litertlm');

      await restart(WebStorageMode.streaming);
      await _installLlm(_url([138, 139]), name);

      expect(await _cached(url), isTrue, reason: 'shared_b stores there');
    });

    test('a 2.8 record\'s OPFS file is searched for and freed when a new '
        'source replaces it on a cacheApi page', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_28_opfs_over.litertlm';
      await _installLlm(_url([140, 141]), name);
      await _dropLocation(name);

      await restart(WebStorageMode.cacheApi);
      await _installLlm(_url([142, 143]), name);

      expect(await _inOpfs(name), isFalse);
    });

    test('a 2.8 record\'s cache entry is freed when a new source replaces '
        'it', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([144, 145]);
      const name = '${_mark}_28_cache_over.litertlm';
      await _installLlm(url, name);
      await _dropLocation(name);

      await _installLlm(_url([146, 147]), name);

      expect(await _cached(url), isFalse);
    });

    test(
      'a record in another cache is refused before anything changes',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([148, 149]);
        const name = '${_mark}_other_cache_over.litertlm';
        await _installLlm(url, name);
        final records = SharedPreferencesModelRepository();
        final record = (await records.loadModel(name))!;
        await records.saveModel(
          repo.ModelInfo(
            id: record.id,
            source: record.source,
            installedAt: record.installedAt,
            sizeBytes: record.sizeBytes,
            type: record.type,
            hasLoraWeights: false,
            webLocation: 'cache:other_cache|key',
          ),
        );

        await expectLater(
          _installLlm(_url([150, 151]), name),
          throwsA(anything),
        );

        expect(
          (await records.loadModel(name))?.webLocation,
          'cache:other_cache|key',
        );
        expect(await _cached(url), isTrue);
      },
    );
  });

  group('an active model of another role', () {
    test(
      'that reads the same URL from OPFS keeps no cache entry alive',
      () async {
        await start(WebStorageMode.streaming);
        final model = _url([122, 123], extension: 'tflite');
        final tokenizer = _url([124, 125], extension: 'json');
        await FlutterEdgeAi.installStt()
            .modelFromNetwork(model)
            .tokenizerFromNetwork(tokenizer)
            .ofType(SttModelType.moonshine)
            .install();
        expect(await _inOpfs(_nameOf(model)), isTrue, reason: 'the premise');

        await restart(WebStorageMode.cacheApi);
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork(model, filename: '${_mark}_reader.tflite')
            .tokenizerFromNetwork(
              _url([126, 127], extension: 'json'),
              filename: '${_mark}_reader.json',
            )
            .install();
        expect(await _cached(model), isTrue, reason: 'the premise');

        await FlutterEdgeAi.uninstallEmbedder();

        // The STT model reads its OPFS file, not this entry.
        expect(await _cached(model), isFalse);
        expect(await _inOpfs(_nameOf(model)), isTrue);
      },
    );
  });

  group('a recorded location this release does not keep', () {
    for (final (what, location) in [
      ('another cache', 'cache:other_cache|key'),
      ('a location it does not write', 'idb:models'),
    ]) {
      test(
        '$what: the uninstall throws and keeps the record and its bytes',
        () async {
          await start(WebStorageMode.cacheApi);
          final url = _url([112, 113]);
          const name = '${_mark}_unknown_location.litertlm';
          await _installLlm(url, name);
          final records = SharedPreferencesModelRepository();
          final record = (await records.loadModel(name))!;
          await records.saveModel(
            repo.ModelInfo(
              id: record.id,
              source: record.source,
              installedAt: record.installedAt,
              sizeBytes: record.sizeBytes,
              type: record.type,
              hasLoraWeights: false,
              webLocation: location,
            ),
          );

          await expectLater(
            FlutterEdgeAi.uninstallModel(name),
            throwsA(anything),
          );

          expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);
          expect(await _cached(url), isTrue);
        },
      );
    }

    test(
      'another cache\'s record of the same key shares no entry here',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([159, 160]);
        const name = '${_mark}_this_cache.litertlm';
        await _installLlm(url, name);
        await SharedPreferencesModelRepository().saveModel(
          repo.ModelInfo(
            id: '${_mark}_other_cache.litertlm',
            source: ModelSource.network(url),
            installedAt: DateTime.utc(2026, 12, 9),
            sizeBytes: -1,
            type: repo.ModelType.inference,
            hasLoraWeights: false,
            webLocation: WebCacheLocation(
              'other_cache',
              UrlUtils.normalizeUrl(url),
            ).encode(),
          ),
        );

        await FlutterEdgeAi.uninstallModel(name);

        expect(await _cached(url), isFalse);
        await SharedPreferencesModelRepository().deleteModel(
          '${_mark}_other_cache.litertlm',
        );
      },
    );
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

  group('WebStorageMode.streaming', () {
    setUp(() => start(WebStorageMode.streaming));

    test('an install whose OPFS file size cannot be read keeps no record, '
        'file or URL', () async {
      final url = _url([7, 8, 9]);
      const name = '${_mark}_unsized.litertlm';
      _failNextGetFile();
      await expectLater(
        _installLlm(url, name),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('getFile failed')),
          ),
        ),
      );
      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      expect(await _inOpfs(name), isFalse);
      expect(
        (ServiceRegistry.instance.fileSystemService as WebFileSystemService)
            .getUrl(name),
        isNull,
      );
    });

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

    test('an error opening it keeps a record without a location (2.8\'s), and '
        'the retry goes on', () async {
      final url = _url([74, 75]);
      const name = '${_mark}_no_root.litertlm';
      await _installLlm(url, name);
      // Its search looks for an OPFS file too; a recorded cache entry is
      // never looked for there.
      await _dropLocation(name);

      _failNextGetDirectory('InvalidStateError'.toJS);
      await expectLater(FlutterEdgeAi.uninstallModel(name), throwsA(anything));
      expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);

      await FlutterEdgeAi.uninstallModel(name);
      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    });

    test('a SecurityError on a recorded OPFS file keeps the record, and the '
        'retry frees it', () async {
      // The record says the bytes are there: a refusal is no proof they
      // are gone (design 11).
      await start(WebStorageMode.streaming);
      const name = '${_mark}_no_storage.litertlm';
      await _installLlm(_url([76, 77]), name);

      _failNextGetDirectory('SecurityError'.toJS);
      await expectLater(FlutterEdgeAi.uninstallModel(name), throwsA(anything));
      expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);
      expect(await _inOpfs(name), isTrue);

      await FlutterEdgeAi.uninstallModel(name);
      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      expect(await _inOpfs(name), isFalse);
    });

    test('a SecurityError is a context with no OPFS for a record without a '
        'location (2.8\'s): it goes', () async {
      // storage refused for the whole context: it can hold no OPFS file of
      // this page, so the uninstall does not wait on one.
      await start(WebStorageMode.streaming);
      const name = '${_mark}_no_storage_28.litertlm';
      await _installLlm(_url([108, 109]), name);
      await _dropLocation(name);

      _failNextGetDirectory('SecurityError'.toJS);
      await FlutterEdgeAi.uninstallModel(name);

      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    });

    test('a record without a location (2.8\'s) frees its OPFS file in any '
        'mode, as before', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_opfs_28.litertlm';
      await _installLlm(_url([110, 111]), name);
      await _dropLocation(name);

      await restart(WebStorageMode.cacheApi);
      await FlutterEdgeAi.uninstallModel(name);

      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
      expect(await _inOpfs(name), isFalse);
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

    test('the same source again over a 2.8 record keeps the file, not '
        'downloads it', () async {
      final url = _url([152, 153, 154]);
      final spec = InferenceModelSpec(
        name: '${_mark}_same_28',
        modelSource: ModelSource.network(url),
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      );
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await manager.downloadModel(spec);
      await _dropLocation(_nameOf(url));
      await manager.downloadModel(spec);

      expect(_fetchCount(url.toJS), 1);
      expect(await _opfsBytes(_nameOf(url)), 3);
    });

    test('the same source again on a streaming page over a 2.8 cacheApi '
        'record frees its cache entry', () async {
      final url = _url([155, 156]);
      final spec = InferenceModelSpec(
        name: '${_mark}_cache_to_stream_28',
        modelSource: ModelSource.network(url),
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      );
      await restart(WebStorageMode.cacheApi);
      await FlutterEdgeAiPlugin.instance.modelManager.downloadModel(spec);
      await _dropLocation(_nameOf(url));
      expect(await _cached(url), isTrue, reason: 'the premise');

      await restart(WebStorageMode.streaming);
      await FlutterEdgeAiPlugin.instance.modelManager.downloadModel(spec);

      expect(await _cached(url), isFalse);
      expect(await _opfsBytes(_nameOf(url)), 2);
    });

    test('an OPFS that cannot be read keeps a 2.8 cacheApi record and its '
        'entry: the install fails first', () async {
      final url = _url([157, 158]);
      final spec = InferenceModelSpec(
        name: '${_mark}_probe_fails_28',
        modelSource: ModelSource.network(url),
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      );
      await restart(WebStorageMode.cacheApi);
      await FlutterEdgeAiPlugin.instance.modelManager.downloadModel(spec);
      await _dropLocation(_nameOf(url));

      await restart(WebStorageMode.streaming);
      _failNextGetDirectory('InvalidStateError'.toJS);
      await expectLater(
        FlutterEdgeAiPlugin.instance.modelManager.downloadModel(spec),
        throwsA(anything),
      );

      expect(await FlutterEdgeAi.isModelInstalled(_nameOf(url)), isTrue);
      expect(await _cached(url), isTrue);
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

    Future<_DeleteFailsOnce> failingRecords() async {
      final records = _DeleteFailsOnce();
      ServiceRegistry.reset();
      await ServiceRegistry.initialize(
        webStorageMode: WebStorageMode.streaming,
        modelRepository: records,
      );
      FlutterEdgeAiPlugin.instance = FlutterEdgeAiWeb();
      return records;
    }

    test(
      'a record delete that fails leaves a 2.8 record and its file',
      () async {
        final records = await failingRecords();
        const name = '${_mark}_record_first.litertlm';
        final older = _url([1, 2, 3]);
        await _installLlm(older, name);
        await _dropLocation(name);

        records.failNextDelete();
        await expectLater(
          _installLlm(_url([9, 9, 9, 9, 9]), name),
          throwsA(isA<StateError>()),
        );
        expect(((await recordOf(name))!.source as NetworkSource).url, older);
        expect(await _opfsBytes(name), 3, reason: 'the file the record names');
      },
    );

    test('a record delete that fails after a recorded file went leaves the '
        'record, which the next install replaces', () async {
      // A recorded file goes before its record (B124): a refusal keeps both,
      // and a record over a missing file is what the next install repairs.
      final records = await failingRecords();
      const name = '${_mark}_bytes_first.litertlm';
      await _installLlm(_url([1, 2, 3]), name);

      records.failNextDelete();
      await expectLater(
        _installLlm(_url([9, 9, 9, 9, 9]), name),
        throwsA(isA<StateError>()),
      );

      final newest = _url([7, 7, 7, 7]);
      await _installLlm(newest, name);
      expect(((await recordOf(name))!.source as NetworkSource).url, newest);
      expect(await _opfsBytes(name), 4);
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

  group('a reload whose stored bytes are gone, loaded without an install', () {
    // What the engine is handed for the active model's file after a reload:
    // the restore, with no install call in between.
    Future<String> pathOf({required bool load}) async {
      final manager =
          FlutterEdgeAiPlugin.instance.modelManager as WebModelManager;
      await manager.ensureInitialized();
      final active = manager.activeInferenceModel!;
      final paths = load
          ? await manager.loadModelFilePaths(active)
          : await manager.getModelFilePaths(active);
      return paths![PreferencesKeys.installedModelFileName]!;
    }

    Future<String> restoredPath() => pathOf(load: true);

    // What [body] printed, with its result.
    Future<(T, List<String>)> printedBy<T>(Future<T> Function() body) async {
      final lines = <String>[];
      final result = await runZoned(
        body,
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) {
            lines.add(line);
            parent.print(zone, line);
          },
        ),
      );
      return (result, lines);
    }

    // Another tab's write to [name]'s record, under this tab's copy of the
    // preferences: seen only once they are read again.
    Future<void> elsewhere(String name, repo.ModelInfo? record) async {
      final key = 'flutter.model_$name';
      final store = SharedPreferencesStorePlatform.instance;
      if (record == null) {
        await store.remove(key);
      } else {
        await store.setValue('String', key, jsonEncode(record.toJson()));
      }
    }

    // [load] started, its download fetched and held until [during] has run.
    Future<String> restoreHolding(
      String url,
      Future<void> Function() during,
    ) async {
      _holdNext(url.toJS);
      final restore = restoredPath();
      for (var i = 0; i < 400 && _fetchCount(url.toJS) < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(_fetchCount(url.toJS), 2, reason: 'the download again started');
      await during();
      _releaseHeld(url.toJS);
      return restore;
    }

    Future<void> evict(String url) =>
        _cacheDelete(_cacheName.toJS, UrlUtils.normalizeUrl(url).toJS).toDart;

    test('an evicted cache entry is downloaded again into the cache and '
        'its blob: URL handed out, never the network URL', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([110, 111, 112]);
      const name = '${_mark}_evicted.litertlm';
      await _installLlm(url, name);
      await evict(url);

      await restart(WebStorageMode.cacheApi);
      final path = await restoredPath();

      expect(path, startsWith('blob:'));
      expect(_fetchCount(url.toJS), 2);
      expect(await _cached(url), isTrue);
    });

    test('a damaged cache entry is downloaded again', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([113, 114, 115]);
      const name = '${_mark}_damaged.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.cacheApi);
      _failNextBodyRead(_cacheName.toJS, UrlUtils.normalizeUrl(url).toJS);
      final path = await restoredPath();

      expect(path, startsWith('blob:'));
      expect(_fetchCount(url.toJS), 2);
      expect(await _cached(url), isTrue);
    });

    test('the download again sends the token the install would', () async {
      const token = 'hf_restore_test';
      await start(WebStorageMode.cacheApi);
      await restart(WebStorageMode.cacheApi, huggingFaceToken: token);
      const url =
          'https://huggingface.co/a/b/resolve/main/${_mark}_gated.litertlm';
      _serve(url.toJS, Uint8List.fromList([116, 117]).toJS);
      const name = '${_mark}_gated.litertlm';
      await _installLlm(url, name);
      await evict(url);

      await restart(WebStorageMode.cacheApi, huggingFaceToken: token);
      final path = await restoredPath();

      expect(path, startsWith('blob:'));
      expect(_fetchCount(url.toJS), 2);
      expect(_lastAuthorization(url.toJS)?.toDart, 'Bearer $token');
    });

    test('the download again sends no initialize token to a host that only '
        'contains huggingface.co', () async {
      const token = 'hf_restore_test';
      await start(WebStorageMode.cacheApi);
      await restart(WebStorageMode.cacheApi, huggingFaceToken: token);
      const url =
          'https://huggingface.co.evil.test/a/resolve/main/${_mark}_evil.litertlm';
      _serve(url.toJS, Uint8List.fromList([116, 117]).toJS);
      const name = '${_mark}_evil.litertlm';
      await _installLlm(url, name);
      expect(_lastAuthorization(url.toJS), isNull, reason: 'the install');
      await evict(url);

      await restart(WebStorageMode.cacheApi, huggingFaceToken: token);
      final path = await restoredPath();

      expect(path, startsWith('blob:'));
      expect(_fetchCount(url.toJS), 2);
      expect(_lastAuthorization(url.toJS), isNull, reason: 'the restore');
    });

    test('a streaming model whose OPFS file is there is opened from OPFS, '
        'with no download', () async {
      await start(WebStorageMode.streaming);
      final url = _url([118, 119]);
      const name = '${_mark}_opfs_kept.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.streaming);
      final path = await restoredPath();

      expect(path, startsWith('opfs://'));
      expect(_fetchCount(url.toJS), 1);
      expect(await _opfsBytes(name), 2);
    });

    test('a record this page would store elsewhere is an error naming the '
        'file, not the network URL', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([120, 121]);
      const name = '${_mark}_moved.litertlm';
      await _installLlm(url, name);
      await evict(url);

      await restart(WebStorageMode.streaming);

      await expectLater(
        restoredPath(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('stores downloads elsewhere')),
          ),
        ),
      );
      expect(_fetchCount(url.toJS), 1);
      expect(await _inOpfs(name), isFalse);
    });

    test(
      'the paths an uninstall or a lease compares never download: an '
      'evicted entry is named by its URL, and the uninstall goes through',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([124, 125]);
        const name = '${_mark}_listed.litertlm';
        await _installLlm(url, name);
        await evict(url);

        await restart(WebStorageMode.cacheApi);
        expect(await pathOf(load: false), url);
        await FlutterEdgeAi.uninstallModel(name);

        expect(_fetchCount(url.toJS), 1);
        expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
        expect(await _cached(url), isFalse);
      },
    );

    test('a streaming reload whose OPFS file is whole says nothing and '
        'waits for no lock another tab holds', () async {
      await start(WebStorageMode.streaming);
      final url = _url([126, 127, 128]);
      const name = '${_mark}_opfs_quiet.litertlm';
      await _installLlm(url, name);
      expect(await _opfsBytes(name), 3);

      await restart(WebStorageMode.streaming);
      await _holdLock(
        webStoreLockName(WebLocation.parse((await _locationOf(name))!)).toJS,
      ).toDart;
      try {
        final (path, printed) = await printedBy(restoredPath);
        expect(path, 'opfs://$name');
        expect(printed.where((l) => l.contains('WARNING')), isEmpty);
      } finally {
        _releaseLock();
      }
      expect(_fetchCount(url.toJS), 1);
    });

    test('an OPFS file left empty, or not of the recorded size, is '
        'downloaded again', () async {
      await start(WebStorageMode.streaming);
      final url = _url([129, 130, 131, 132]);
      const name = '${_mark}_opfs_partial.litertlm';
      await _installLlm(url, name);
      final record = await ServiceRegistry.instance.modelRepository.loadModel(
        name,
      );
      expect(record!.sizeBytes, 4, reason: 'the install records the size');

      for (final (i, left) in [
        <int>[],
        [1, 2],
      ].indexed) {
        await _opfsWrite(name.toJS, Uint8List.fromList(left).toJS).toDart;
        await restart(WebStorageMode.streaming);
        final (path, printed) = await printedBy(restoredPath);
        expect(path, 'opfs://$name', reason: '$left');
        expect(_fetchCount(url.toJS), i + 2, reason: '$left');
        expect(await _opfsBytes(name), 4, reason: '$left');
        expect(
          printed.where((l) => l.contains('downloading it again')),
          hasLength(1),
        );
      }
    });

    // [name]'s record as another tab wrote it: [url]'s bytes, [size] of
    // them, at the same OPFS location.
    Future<void> storedElsewhere(String name, String url, int size) async {
      final before = (await ServiceRegistry.instance.modelRepository.loadModel(
        name,
      ))!;
      await elsewhere(
        name,
        repo.ModelInfo(
          id: name,
          source: NetworkSource(url),
          installedAt: before.installedAt,
          sizeBytes: size,
          type: before.type,
          hasLoraWeights: false,
          webLocation: before.webLocation,
        ),
      );
    }

    test('an OPFS file another tab installed again from another URL is '
        'neither deleted nor downloaded over', () async {
      await start(WebStorageMode.streaming);
      final url = _url([141, 142, 143]);
      final other = _url([144, 145, 146, 147, 148]);
      const name = '${_mark}_opfs_raced_replace.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.streaming);
      // The other tab's install, after this tab read the preferences.
      await _opfsWrite(name.toJS, Uint8List(5).toJS).toDart;
      await storedElsewhere(name, other, 5);
      await expectLater(
        restoredPath(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('uninstalled or installed again')),
          ),
        ),
      );
      expect(await _opfsBytes(name), 5, reason: 'the other tab\'s file');
      expect(_fetchCount(url.toJS), 1);
    });

    test('an OPFS file another tab stored whole meanwhile is opened as it '
        'is', () async {
      await start(WebStorageMode.streaming);
      final url = _url([149, 150, 151]);
      const name = '${_mark}_opfs_raced_restore.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.streaming);
      // The other tab's restore, of a source whose size changed.
      await _opfsWrite(name.toJS, Uint8List(4).toJS).toDart;
      await storedElsewhere(name, url, 4);
      final (path, printed) = await printedBy(restoredPath);
      expect(path, 'opfs://$name');
      expect(await _opfsBytes(name), 4);
      expect(_fetchCount(url.toJS), 1);
      expect(printed.where((l) => l.contains('downloading it again')), isEmpty);
    });

    test('an OPFS file not whole that cannot be deleted fails the load, '
        'and is not taken as the model', () async {
      await start(WebStorageMode.streaming);
      final url = _url([152, 153, 154]);
      const name = '${_mark}_opfs_stuck.litertlm';
      await _installLlm(url, name);
      await _opfsWrite(name.toJS, Uint8List(1).toJS).toDart;

      await restart(WebStorageMode.streaming);
      _failNextOpfsRemove();
      final (result, printed) = await printedBy(
        () => restoredPath().then<Object>((p) => p, onError: (Object e) => e),
      );
      expect(
        result,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains(name), contains('could not be deleted')),
        ),
      );
      expect(
        printed.where((l) => l.contains('downloading it again')),
        isEmpty,
        reason: 'nothing was downloaded',
      );
      expect(_fetchCount(url.toJS), 1);
      expect(await _opfsBytes(name), 1);
      final record = await ServiceRegistry.instance.modelRepository.loadModel(
        name,
      );
      expect(record!.sizeBytes, 3, reason: 'the recorded size is kept');
      expect(
        (ServiceRegistry.instance.fileSystemService as WebFileSystemService)
            .getUrl(name),
        isNull,
      );
    });

    test('an OPFS read that fails other than as not found fails the load, '
        'and deletes and downloads nothing', () async {
      await start(WebStorageMode.streaming);
      final url = _url([155, 156, 157]);
      const name = '${_mark}_opfs_unreadable.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.streaming);
      _failNextGetFile();
      final (result, printed) = await printedBy(
        () => restoredPath().then<Object>((p) => p, onError: (Object e) => e),
      );
      expect(
        result,
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains(name), contains('getFile failed')),
        ),
      );
      expect(printed.where((l) => l.contains('downloading it again')), isEmpty);
      expect(await _opfsBytes(name), 3);
      expect(_fetchCount(url.toJS), 1);

      expect(await restoredPath(), 'opfs://$name', reason: 'read again');
      expect(_fetchCount(url.toJS), 1);
    });

    // This tab's spec of [name] is [url]'s; another tab installed the name
    // again from [other], with [size] bytes at the same location. The first
    // load is refused and reads the other tab's record.
    Future<void> installedAgainFrom(
      String name,
      String url,
      String other,
      int size,
    ) async {
      await storedElsewhere(name, other, size);
      await expectLater(
        restoredPath(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('uninstalled or installed again'),
          ),
        ),
      );
    }

    Matcher refusedFor(String name, String url, String other) => throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        allOf(contains(name), contains('installed from $other, not $url')),
      ),
    );

    test('a record of another URL under the name is not downloaded over with '
        'this spec\'s bytes', () async {
      await start(WebStorageMode.streaming);
      final url = _url([158, 159, 160]);
      final other = _url([161, 162, 163, 164, 165]);
      const name = '${_mark}_opfs_other_url.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.streaming);
      await _opfsRemove(name.toJS).toDart;
      // A signed URL: the message shows it without its query.
      await installedAgainFrom(name, url, '$other?sig=secret', 5);
      await expectLater(restoredPath(), refusedFor(name, url, other));
      await expectLater(
        restoredPath(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            isNot(contains('secret')),
          ),
        ),
      );
      expect(_fetchCount(url.toJS), 1);
      expect(_fetchCount(other.toJS), 0);
      expect(await _inOpfs(name), isFalse);
    });

    test('a whole OPFS file of another URL under the name is not handed to '
        'this spec', () async {
      await start(WebStorageMode.streaming);
      final url = _url([166, 167, 168]);
      final other = _url([169, 170, 171, 172, 173]);
      const name = '${_mark}_opfs_other_whole.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.streaming);
      await _opfsWrite(name.toJS, Uint8List(5).toJS).toDart;
      await installedAgainFrom(name, url, other, 5);
      await expectLater(restoredPath(), refusedFor(name, url, other));
      expect(await _opfsBytes(name), 5, reason: 'the other tab\'s file');
      expect(_fetchCount(url.toJS), 1);
      expect(
        (ServiceRegistry.instance.fileSystemService as WebFileSystemService)
            .getUrl(name),
        isNull,
      );
    });

    test('a download again whose size cannot be read keeps no copy and no '
        'URL', () async {
      await start(WebStorageMode.streaming);
      final url = _url([174, 175, 176]);
      const name = '${_mark}_opfs_restore_unsized.litertlm';
      await _installLlm(url, name);
      await _opfsWrite(name.toJS, Uint8List(0).toJS).toDart;

      await restart(WebStorageMode.streaming);
      // Read before the lock and under it; the read after the download
      // fails.
      _failGetFileAfter(2);
      await expectLater(
        restoredPath(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('getFile failed')),
          ),
        ),
      );
      expect(_fetchCount(url.toJS), 2, reason: 'downloaded again');
      expect(await _inOpfs(name), isFalse);
      expect(
        (ServiceRegistry.instance.fileSystemService as WebFileSystemService)
            .getUrl(name),
        isNull,
      );
      final record = await ServiceRegistry.instance.modelRepository.loadModel(
        name,
      );
      expect(record!.sizeBytes, 3, reason: 'the recorded size is kept');
    });

    test('a streaming download again that fails leaves no OPFS file', () async {
      await start(WebStorageMode.streaming);
      final url = _url([133, 134]);
      const name = '${_mark}_opfs_failed.litertlm';
      await _installLlm(url, name);
      await _opfsWrite(name.toJS, Uint8List(0).toJS).toDart;
      _serveBroken(url.toJS);

      await restart(WebStorageMode.streaming);
      await expectLater(
        restoredPath(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('downloading it again failed')),
          ),
        ),
      );
      expect(await _inOpfs(name), isFalse);
      expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);
    });

    test('a record uninstalled by another tab while it was downloaded again '
        'keeps no copy', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([135, 136]);
      const name = '${_mark}_raced_uninstall.litertlm';
      await _installLlm(url, name);
      await evict(url);

      await restart(WebStorageMode.cacheApi);
      await expectLater(
        restoreHolding(url, () => elsewhere(name, null)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('uninstalled or installed again')),
          ),
        ),
      );
      expect(await _cached(url), isFalse);
      expect(
        (ServiceRegistry.instance.fileSystemService as WebFileSystemService)
            .getUrl(name),
        isNull,
      );
    });

    test('a record another tab installed again from another URL is not '
        'pointed at the old copy', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([137, 138]);
      final other = _url([139, 140]);
      const name = '${_mark}_raced_replace.litertlm';
      await _installLlm(url, name);
      await evict(url);
      final before = (await ServiceRegistry.instance.modelRepository.loadModel(
        name,
      ))!;

      await restart(WebStorageMode.cacheApi);
      await expectLater(
        restoreHolding(
          url,
          () => elsewhere(
            name,
            repo.ModelInfo(
              id: name,
              source: NetworkSource(other),
              installedAt: before.installedAt,
              sizeBytes: -1,
              type: before.type,
              hasLoraWeights: false,
              webLocation: WebCacheLocation(
                _cacheName,
                UrlUtils.normalizeUrl(other),
              ).encode(),
            ),
          ),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('uninstalled or installed again')),
          ),
        ),
      );
      expect(await _cached(url), isFalse, reason: 'no record names it');
      expect(
        (ServiceRegistry.instance.fileSystemService as WebFileSystemService)
            .getUrl(name),
        isNull,
      );
    });

    test('a download again that fails is an error naming the file', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([122, 123]);
      const name = '${_mark}_gone.litertlm';
      await _installLlm(url, name);
      await evict(url);
      _serveStatus(url.toJS, 404);

      await restart(WebStorageMode.cacheApi);

      await expectLater(
        restoredPath(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(name), contains('downloading it again failed')),
          ),
        ),
      );
      expect(_fetchCount(url.toJS), 2);
    });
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

  group('a replacement keeps the old record when its bytes cannot go', () {
    test('a recorded OPFS file refused by a SecurityError', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_keep_opfs.litertlm';
      await _installLlm(_url([170, 171]), name);
      final before = await _locationOf(name);

      await restart(WebStorageMode.cacheApi);
      _failNextGetDirectory('SecurityError'.toJS);
      await expectLater(_installLlm(_url([172, 173]), name), throwsA(anything));
      expect(await _locationOf(name), before);
      expect(await _inOpfs(name), isTrue);

      await _installLlm(_url([174, 175]), name);
      expect(await _inOpfs(name), isFalse);
    });

    test('a recorded cache entry whose delete fails', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([176, 177]);
      const name = '${_mark}_keep_cache.litertlm';
      await _installLlm(url, name);
      final before = await _locationOf(name);

      await restart(WebStorageMode.streaming);
      _failNextCacheDelete();
      await expectLater(_installLlm(_url([178, 179]), name), throwsA(anything));
      expect(await _locationOf(name), before);
      expect(await _cached(url), isTrue);
    });

    test(
      '#917\'s step on a recorded OPFS file refused by a SecurityError',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_keep_917.litertlm';
        final older = _url([180, 181]);
        await _installLlm(older, name);

        _failNextGetDirectory('SecurityError'.toJS);
        await expectLater(
          _installLlm(_url([182, 183]), name),
          throwsA(anything),
        );
        expect(
          ((await ServiceRegistry.instance.modelRepository.loadModel(name))!
                      .source
                  as NetworkSource)
              .url,
          older,
        );
        expect(await _inOpfs(name), isTrue);
      },
    );

    test('a cancelled install of a new source over another mode\'s record '
        'deletes nothing', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([184, 185]);
      const name = '${_mark}_cancel_cross.litertlm';
      await _installLlm(url, name);

      await restart(WebStorageMode.streaming);
      final newer = ModelSource.network(_url([186, 187]));
      await expectLater(
        ServiceRegistry.instance.sourceHandlerRegistry
            .getHandler(newer)!
            .install(
              newer,
              cancelToken: CancelToken()..cancel(),
              targetFilename: name,
            ),
        throwsA(isA<DownloadCancelledException>()),
      );
      expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);
      expect(await _cached(url), isTrue);
    });

    test(
      'a cancelled asset install over a streamed record deletes nothing',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_cancel_asset.litertlm';
        await _installLlm(_url([188, 189]), name);
        final asset = ModelSource.asset('models/$name') as AssetSource;

        await expectLater(
          ServiceRegistry.instance.sourceHandlerRegistry
              .getHandler(asset)!
              .install(
                asset,
                cancelToken: CancelToken()..cancel(),
                targetFilename: name,
              ),
          throwsA(isA<DownloadCancelledException>()),
        );
        expect(await _inOpfs(name), isTrue);
      },
    );
  });

  group('bytes something else may use stay', () {
    test('a record whose location this release cannot read keeps an entry '
        'of the same key', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([190, 191]);
      const name = '${_mark}_beside_unknown.litertlm';
      await _installLlm(url, name);
      await SharedPreferencesModelRepository().saveModel(
        repo.ModelInfo(
          id: '${_mark}_unknown_form.litertlm',
          source: ModelSource.network(url),
          installedAt: DateTime.utc(2026, 12, 9),
          sizeBytes: -1,
          type: repo.ModelType.inference,
          hasLoraWeights: false,
          webLocation:
              '${WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(url)).encode()}|v2',
        ),
      );
      addTearDown(
        () => SharedPreferencesModelRepository().deleteModel(
          '${_mark}_unknown_form.litertlm',
        ),
      );

      await FlutterEdgeAi.uninstallModel(name);

      expect(await _cached(url), isTrue);
    });

    test('a later release\'s record of the same URL keeps the entry', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([223, 224]);
      const name = '${_mark}_beside_foreign.litertlm';
      await _installLlm(url, name);
      // A record a later release wrote: its location is not text, so this
      // release keeps it and does not list it.
      const foreign = '${_mark}_foreign.litertlm';
      final prefs = await SharedPreferences.getInstance();
      final json = jsonDecode(prefs.getString('model_$name')!) as Map;
      await prefs.setString(
        'model_$foreign',
        jsonEncode({
          ...json,
          'id': foreign,
          'location': {'kind': 'later'},
        }),
      );
      await prefs.setString(
        'model_index',
        jsonEncode([
          ...(jsonDecode(prefs.getString('model_index')!) as List),
          foreign,
        ]),
      );
      addTearDown(() => prefs.remove('model_$foreign'));

      await FlutterEdgeAi.uninstallModel(name);

      expect(await _cached(url), isTrue);
    });

    test('a later release\'s record that names the entry by its location '
        'alone keeps it', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([225, 226]);
      const name = '${_mark}_beside_foreign_location.litertlm';
      await _installLlm(url, name);
      // A type this release does not know, another source, and the entry
      // only in its location.
      const foreign = '${_mark}_foreign_location.litertlm';
      final prefs = await SharedPreferences.getInstance();
      final json = jsonDecode(prefs.getString('model_$name')!) as Map;
      await prefs.setString(
        'model_$foreign',
        jsonEncode({
          ...json,
          'id': foreign,
          'type': 'ModelType.later',
          'source': {'type': 'network', 'url': 'https://models.test/other'},
          'location': WebCacheLocation(
            _cacheName,
            UrlUtils.normalizeUrl(url),
          ).encode(),
        }),
      );
      await prefs.setString(
        'model_index',
        jsonEncode([
          ...(jsonDecode(prefs.getString('model_index')!) as List),
          foreign,
        ]),
      );
      addTearDown(() => prefs.remove('model_$foreign'));

      await FlutterEdgeAi.uninstallModel(name);

      expect(await _cached(url), isTrue);
    });

    test(
      'a 2.8 record handed to #917\'s step loses its unused cache entry',
      () async {
        // 2.8 installed it through the Cache API; an OPFS file sits under the
        // name too (a failed earlier stream).
        final url = _url([192, 193]);
        final spec = InferenceModelSpec(
          name: '${_mark}_28_both',
          modelSource: ModelSource.network(url),
          modelType: ModelType.gemma4,
          fileType: ModelFileType.litertlm,
        );
        await start(WebStorageMode.cacheApi);
        await FlutterEdgeAiPlugin.instance.modelManager.downloadModel(spec);
        await _dropLocation(_nameOf(url));
        await _opfsWrite(
          _nameOf(url).toJS,
          Uint8List.fromList([192, 193]).toJS,
        ).toDart;

        await restart(WebStorageMode.streaming);
        await FlutterEdgeAiPlugin.instance.modelManager.downloadModel(spec);

        expect(await _cached(url), isFalse);
        expect(await _inOpfs(_nameOf(url)), isTrue);
      },
    );
  });

  group('a 2.8 record\'s replacement, corner cases', () {
    test(
      'a cacheApi install over a 2.8 record whose name has a slash',
      () async {
        await start(WebStorageMode.cacheApi);
        const name = '${_mark}_dir/model.litertlm';
        await SharedPreferencesModelRepository().saveModel(
          repo.ModelInfo(
            id: name,
            source: ModelSource.network(_url([227, 228])),
            installedAt: DateTime.utc(2026, 12, 9),
            sizeBytes: -1,
            type: repo.ModelType.inference,
            hasLoraWeights: false,
          ),
        );
        final newer = ModelSource.network(_url([229, 230]));

        await ServiceRegistry.instance.sourceHandlerRegistry
            .getHandler(newer)!
            .install(newer, targetFilename: name);

        expect(
          ((await ServiceRegistry.instance.modelRepository.loadModel(name))!
                      .source
                  as NetworkSource)
              .url,
          (newer as NetworkSource).url,
        );
      },
    );

    test(
      'a failure after part of a 2.8 record\'s bytes went says so',
      () async {
        // 2.8 kept both a cache entry and an OPFS file under the name.
        await start(WebStorageMode.cacheApi);
        final url = _url([231, 232]);
        const name = '${_mark}_28_partly.litertlm';
        await _installLlm(url, name);
        await _dropLocation(name);
        await _opfsWrite(name.toJS, Uint8List.fromList([231, 232]).toJS).toDart;

        _failNextOpfsRemove();
        Object? error;
        try {
          await _installLlm(_url([233, 234]), name);
        } catch (e) {
          error = e;
        }

        expect(await _cached(url), isFalse, reason: 'the entry went first');
        expect('$error', isNot(contains('stays installed')));
        expect('$error', contains('part'));
      },
    );

    test(
      'a failure with nothing deleted says the model stays installed',
      () async {
        // A 2.8 streaming record: its bytes in OPFS, no cache entry.
        await start(WebStorageMode.streaming);
        const name = '${_mark}_28_opfs_only.litertlm';
        await _installLlm(_url([235, 236]), name);
        await _dropLocation(name);

        await restart(WebStorageMode.cacheApi);
        _failNextOpfsRemove();
        Object? error;
        try {
          await _installLlm(_url([237, 238]), name);
        } catch (e) {
          error = e;
        }

        expect(await _inOpfs(name), isTrue);
        expect('$error', contains('stays installed'));
      },
    );
  });

  group('an active reader and the same source', () {
    test(
      'an active model whose record is gone keeps the entry it reads',
      () async {
        await start(WebStorageMode.cacheApi);
        final model = _url([215, 216], extension: 'tflite');
        await FlutterEdgeAi.installStt()
            .modelFromNetwork(model)
            .tokenizerFromNetwork(_url([217, 218], extension: 'json'))
            .ofType(SttModelType.moonshine)
            .install();
        // The active STT model's own record is gone (its bytes are not).
        await SharedPreferencesModelRepository().deleteModel(_nameOf(model));
        const name = '${_mark}_beside_reader.tflite';
        await FlutterEdgeAi.installEmbedder()
            .modelFromNetwork(model, filename: name)
            .tokenizerFromNetwork(
              _url([219, 220], extension: 'json'),
              filename: '${_mark}_beside_reader.json',
            )
            .install();

        await FlutterEdgeAi.uninstallEmbedder();

        expect(await _cached(model), isTrue, reason: 'the STT model reads it');
      },
    );

    test('a 2.8 record installed again from its source keeps its entry and '
        'is not fetched again', () async {
      await start(WebStorageMode.cacheApi);
      final url = _url([221, 222]);
      final spec = InferenceModelSpec(
        name: '${_mark}_28_same_cache',
        modelSource: ModelSource.network(url),
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      );
      final manager = FlutterEdgeAiPlugin.instance.modelManager;
      await manager.downloadModel(spec);
      await _dropLocation(_nameOf(url));

      await manager.downloadModel(spec);

      expect(_fetchCount(url.toJS), 1);
      expect(await _cached(url), isTrue);
      expect(
        await _locationOf(_nameOf(url)),
        WebCacheLocation(_cacheName, UrlUtils.normalizeUrl(url)).encode(),
      );
    });
  });

  group('a recorded OPFS file', () {
    test(
      'on a page with no OPFS keeps its record, and the retry frees it',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_no_api.litertlm';
        await _installLlm(_url([196, 197]), name);

        await restart(WebStorageMode.cacheApi);
        _hideStorage();
        try {
          await expectLater(
            FlutterEdgeAi.uninstallModel(name),
            throwsA(anything),
          );
        } finally {
          _showStorage();
        }
        expect(await FlutterEdgeAi.isModelInstalled(name), isTrue);

        await FlutterEdgeAi.uninstallModel(name);
        expect(await _inOpfs(name), isFalse);
      },
    );

    test('already gone is uninstalled', () async {
      await start(WebStorageMode.streaming);
      const name = '${_mark}_gone.litertlm';
      await _installLlm(_url([198, 199]), name);
      await _opfsRemove(name.toJS).toDart;

      await restart(WebStorageMode.cacheApi);
      await FlutterEdgeAi.uninstallModel(name);

      expect(await FlutterEdgeAi.isModelInstalled(name), isFalse);
    });
  });

  group('the common replacements', () {
    test(
      'a new source over a 2.8 streaming record on a streaming page',
      () async {
        await start(WebStorageMode.streaming);
        const name = '${_mark}_28_new_url.litertlm';
        await _installLlm(_url([1, 2, 3]), name);
        await _dropLocation(name);

        await _installLlm(_url([4, 5, 6, 7, 8]), name);

        expect(await _opfsBytes(name), 5);
        expect(await _locationOf(name), WebOpfsLocation(name).encode());
      },
    );

    test(
      'a new source over a recorded cacheApi install frees the old entry',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([200, 201]);
        const name = '${_mark}_cache_new_url.litertlm';
        await _installLlm(url, name);

        await _installLlm(_url([202, 203]), name);

        expect(await _cached(url), isFalse);
      },
    );

    test(
      'the same source again on a cacheApi page is not fetched again',
      () async {
        await start(WebStorageMode.cacheApi);
        final url = _url([204, 205]);
        final spec = InferenceModelSpec(
          name: '${_mark}_cache_same',
          modelSource: ModelSource.network(url),
          modelType: ModelType.gemma4,
          fileType: ModelFileType.litertlm,
        );
        final manager = FlutterEdgeAiPlugin.instance.modelManager;
        await manager.downloadModel(spec);
        await manager.downloadModel(spec);

        expect(_fetchCount(url.toJS), 1);
        expect(await _cached(url), isTrue);
      },
    );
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

final class _WebDecisionProvider extends DecisionModelProvider
    implements MultiModelEngine {
  InstallationFiles? files;

  @override
  String get name => 'WebDecision';

  @override
  bool canHandle(DecisionModelSpec spec) => true;

  @override
  DecisionModelDescription describe(DecisionModelSpec spec) =>
      DecisionModelDescription(
        questionTypes: {DeciderQuestionType.choice},
        maxInputTokens: 256,
        backends: {PreferredBackend.gpu},
      );

  @override
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) async {
    this.files = files;
    return _WebDecisionModel(spec, describe(spec));
  }
}

final class _WebDecisionModel extends DecisionModel {
  _WebDecisionModel(this.spec, this.description);

  @override
  final DecisionModelSpec spec;

  @override
  final DecisionModelDescription description;

  var closeModelCalls = 0;

  @override
  PreferredBackend get activeBackend => PreferredBackend.gpu;

  @override
  Future<void> closeModel() async => closeModelCalls++;

  @override
  Future<DecisionSession> openSession(DecisionSessionRequest request) =>
      throw UnimplementedError();
}

final class _WebImageGeneratorProvider extends ImageGeneratorProvider {
  InstallationFiles? files;
  ImageGenModelSpec? spec;

  @override
  String get name => 'WebImageGenerator';

  @override
  bool canHandle(ImageGenModelSpec spec) => true;

  @override
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) async {
    this.files = files;
    this.spec = spec;
    return _WebImageGenerator(spec);
  }
}

final class _WebImageGenerator extends ImageGenerator {
  _WebImageGenerator(this.spec);

  @override
  final ImageGenModelSpec spec;

  var closeModelCalls = 0;

  @override
  PreferredBackend get activeBackend => PreferredBackend.gpu;

  @override
  Future<void> closeModel() async => closeModelCalls++;

  @override
  ImageGenerationTask runGeneration(ImageRequest request) =>
      throw UnimplementedError();
}
