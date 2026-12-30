// The web download path keeps a model's bytes in the browser: the body of a
// `fetch` streams into the Cache API (or into a `Blob` when nothing is
// cached), with no Dart typed array in between.
//
// Under dart2wasm a Dart `Uint8List` is a WasmGC array, which V8 (Chrome 157)
// caps at 2^30 - 20 bytes in every build mode; above that `new Uint8List`
// traps with `RuntimeError: requested new array is too large`, no Dart `catch`
// sees it, and an install that concatenated the body into one `Uint8List`
// (as `WebJsInterop.fetchFile` did) never completed.
//
// Small bodies are served from `blob:` URLs, so `fetchBody` reads a real
// `fetch` stream without a server. The body over the dart2wasm limit is a
// `Response` over a generated `ReadableStream`, read back by the test: the
// test page's Chrome runs as a guest profile whose blob and Cache API storage
// live in memory and refuse 1.1 GiB (`blob:` fetch: "Failed to fetch"; Blob
// read: NotReadableError, under dart2js and dart2wasm alike). Storing a large
// model in the Cache API is the drive test's part (`web_eg2_test.dart`, the
// 523 MB EmbeddingGemma 2 440m). The blob URL of a cached model is read from
// the Cache API by core itself, so it is checked on this page, which loads
// no `cache_api.js`. Run under both compilers:
//   flutter test test/web/web_model_body_test.dart --platform chrome
//   flutter test test/web/web_model_body_test.dart --platform chrome --wasm
// The body over the dart2wasm limit moves 1.1 GiB through the browser: about
// 5 s under dart2wasm, where it guards the fix and `tool/test_all.sh` runs it,
// and about 30 s under dart2js (DDC), where it is tagged `slow` and the
// script leaves it out.
@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWasm;
import 'package:flutter_edge_ai/src/infrastructure/web_cache_interop_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_cache_interop.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/infrastructure/blob_url_manager.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_js_interop.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

@JS('URL.createObjectURL')
external JSString _createObjectUrl(JSObject blob);

@JS('URL.revokeObjectURL')
external void _revokeObjectUrl(JSString url);

@JS('caches')
external _CacheStorage get _caches;

extension type _CacheStorage._(JSObject _) implements JSObject {
  external JSPromise<_Cache> open(JSString name);
  external JSPromise<JSBoolean> delete(JSString name);
}

extension type _Cache._(JSObject _) implements JSObject {
  external JSPromise<_Response?> match(JSString url);
}

@JS('Response')
extension type _Response._(JSObject _) implements JSObject {
  external factory _Response(JSObject? body);
  external _ReadableStream get body;
  external JSPromise<JSArrayBuffer> arrayBuffer();
}

@JS('Blob')
extension type _Blob._(JSObject _) implements JSObject {
  external factory _Blob(JSArray<JSAny> parts);
}

@JS('ReadableStream')
extension type _ReadableStream._(JSObject _) implements JSObject {
  external factory _ReadableStream(JSObject source);
  external _Reader getReader();
}

extension type _Reader._(JSObject _) implements JSObject {
  external JSPromise<_ReadResult> read();
}

extension type _ReadResult._(JSObject _) implements JSObject {
  external bool get done;
  external JSUint8Array? get value;
}

extension type _StreamController._(JSObject _) implements JSObject {
  external void enqueue(JSUint8Array chunk);
  external void close();
  external void error(JSAny reason);
}

/// A stream that gives [chunks] and then fails, or (when [fail] is false)
/// stays open forever.
_ReadableStream _stream(List<Uint8List> chunks, {bool fail = true}) {
  var next = 0;
  return _ReadableStream(
    JSObject()..setProperty(
      'pull'.toJS,
      ((_StreamController controller) {
        if (next < chunks.length) {
          controller.enqueue(chunks[next++].toJS);
        } else if (fail) {
          controller.error('network error'.toJS);
        }
      }).toJS,
    ),
  );
}

/// Byte `i` of a test body: `i * 7 + (i >> 16)` mod 256, so a chunk that is
/// dropped, repeated or reordered changes the content.
int _byteAt(int i) => (i * 7 + (i >> 16)) & 0xff;

Uint8List _pattern(int length, {int offset = 0}) {
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = _byteAt(offset + i);
  }
  return bytes;
}

/// A `blob:` URL over [parts]; revoked at the end of the test.
String _serve(List<Uint8List> parts) {
  final blob = _Blob([for (final p in parts) p.toJS].toJS);
  final url = _createObjectUrl(blob).toDart;
  addTearDown(() => _revokeObjectUrl(url.toJS));
  return url;
}

/// Counts, until the test ends, the page's calls that would copy a body into
/// a `Blob` built from bytes (`Response.prototype.arrayBuffer`, `new Blob`)
/// and `Response.prototype.blob`. [blobResult], when given, is what
/// `Response.prototype.blob` resolves to instead of the body: a JS expression
/// that sees `counts`, `blob` (the original) and `Blob0` (the original `Blob`).
_CopySpy _spyOnCopies({String? blobResult}) {
  final spy = globalContext.callMethod<JSObject>(
    'eval'.toJS,
    '''
    (() => {
      const counts = { arrayBuffer: 0, newBlob: 0, blob: 0, pulls: 0 };
      const P = Response.prototype;
      const arrayBuffer = P.arrayBuffer, blob = P.blob, Blob0 = window.Blob;
      P.arrayBuffer = function () { counts.arrayBuffer++; return arrayBuffer.call(this); };
      P.blob = function () {
        counts.blob++;
        return ${blobResult ?? 'blob.call(this)'};
      };
      window.Blob = function (...args) { counts.newBlob++; return new Blob0(...args); };
      window.Blob.prototype = Blob0.prototype;
      counts.restore = () => { P.arrayBuffer = arrayBuffer; P.blob = blob; window.Blob = Blob0; };
      return counts;
    })()
    '''
        .toJS,
  );
  final copySpy = spy as _CopySpy;
  addTearDown(copySpy.restore);
  return copySpy;
}

extension type _CopySpy._(JSObject _) implements JSObject {
  external int get arrayBuffer;
  external int get newBlob;
  external int get blob;
  external int get pulls;
  @JS('restore')
  external void _restore();
  void restore() => _restore();
}

/// Evaluates web_page_script_stand_ins.js, the page scripts' calls core
/// makes (`cacheHas` among them) over the page's real Cache API.
Future<void> _loadPageScriptStandIns() async {
  final response = await (globalContext.callMethod<JSPromise<JSObject>>(
    'fetch'.toJS,
    'web_page_script_stand_ins.js'.toJS,
  )).toDart;
  expect(response.getProperty<JSBoolean>('ok'.toJS).toDart, isTrue);
  final text = await response
      .callMethod<JSPromise<JSString>>('text'.toJS)
      .toDart;
  globalContext.callMethod<JSAny?>('eval'.toJS, text);
}

/// A [_spyOnCopies] `blobResult`: a real `Blob` whose stream gives one chunk,
/// then fails as Chrome 159 fails the read of a damaged entry ("TypeError:
/// network error"); each pull is counted.
const _damagedBlob = """(() => {
  const b = new Blob0([new Uint8Array(16)]);
  b.stream = () => new ReadableStream({
    start(c) { c.enqueue(new Uint8Array(8)); },
    pull(c) { counts.pulls++; c.error(new TypeError('network error')); },
  });
  return Promise.resolve(b);
})()""";

/// Records, until the test ends, the `blob:` URLs the page creates
/// (`URL.createObjectURL`) and revokes (`URL.revokeObjectURL`).
_ObjectUrlSpy _spyOnObjectUrls() {
  final spy = globalContext.callMethod<JSObject>(
    'eval'.toJS,
    '''
    (() => {
      const urls = { created: [], revoked: [] };
      const create = URL.createObjectURL, revoke = URL.revokeObjectURL;
      URL.createObjectURL = function (b) {
        const u = create.call(URL, b); urls.created.push(u); return u;
      };
      URL.revokeObjectURL = function (u) {
        urls.revoked.push(u); return revoke.call(URL, u);
      };
      urls.restore = () => {
        URL.createObjectURL = create; URL.revokeObjectURL = revoke;
      };
      return urls;
    })()
    '''
        .toJS,
  );
  final urlSpy = spy as _ObjectUrlSpy;
  addTearDown(urlSpy.restore);
  return urlSpy;
}

extension type _ObjectUrlSpy._(JSObject _) implements JSObject {
  @JS('created')
  external JSArray<JSString> get _created;
  @JS('revoked')
  external JSArray<JSString> get _revoked;
  @JS('restore')
  external void _restore();
  List<String> get created => [for (final u in _created.toDart) u.toDart];
  List<String> get revoked => [for (final u in _revoked.toDart) u.toDart];
  void restore() => _restore();
}

/// Runs [body], returning what it printed.
Future<(T, List<String>)> _printed<T>(Future<T> Function() body) async {
  final lines = <String>[];
  final result = await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => lines.add(line),
    ),
  );
  return (result, lines);
}

/// Reads [body] to its end, as the Cache API would.
Future<Uint8List> _readAll(WebModelBody body) async {
  final response = _Response(body.body as JSObject);
  return (await response.arrayBuffer().toDart).toDart.asUint8List();
}

/// A [WebJsInterop] whose `fetchBody` of a URL in [_served] fetches its
/// `blob:` URL instead (the Cache API refuses `blob:` keys), and records it.
class _ServingJsInterop extends WebJsInterop {
  _ServingJsInterop(this._served);

  final Map<String, String> _served;
  final fetched = <String>[];

  @override
  Future<WebModelBody> fetchBody(
    String url, {
    String? authToken,
    void Function(double progress)? onProgress,
    Future<void>? cancelled,
  }) {
    fetched.add(url);
    return super.fetchBody(
      _served[url] ?? url,
      authToken: authToken,
      onProgress: onProgress,
      cancelled: cancelled,
    );
  }
}

void main() {
  group('WebJsInterop.fetchBody', () {
    test('gives every byte in order and counts them', () async {
      // Several parts, so the stream gives more than one chunk.
      const part = 300 * 1024;
      final url = _serve([
        for (var i = 0; i < 5; i++) _pattern(part, offset: i * part),
      ]);
      final progress = <double>[];

      final body = await WebJsInterop().fetchBody(
        url,
        onProgress: progress.add,
      );

      expect(body.size, 0, reason: 'nothing is read before the reader asks');
      expect(await _readAll(body), _pattern(5 * part));
      expect(body.size, 5 * part);
      expect(progress, isNotEmpty);
      expect(progress.where((p) => p < 0), isEmpty);
      expect(progress.last, 1.0);
    });

    test('an empty body has size 0', () async {
      final body = await WebJsInterop().fetchBody(_serve([]));
      expect(await _readAll(body), isEmpty);
      expect(body.size, 0);
    });

    test('a failed request is a JsInteropException, not a hang', () async {
      final url = _serve([Uint8List(4)]);
      _revokeObjectUrl(url.toJS);

      await expectLater(
        WebJsInterop().fetchBody(url),
        throwsA(isA<JsInteropException>()),
      );
    });

    test('a cancel before the response aborts the request', () async {
      await expectLater(
        WebJsInterop().fetchBody(
          _serve([_pattern(4096)]),
          cancelled: Future<void>.value(),
        ),
        throwsA(isA<JsInteropException>()),
      );
    });

    test('abort makes the reader fail instead of finishing', () async {
      final body = await WebJsInterop().fetchBody(_serve([_pattern(4096)]));

      body.abort();

      await expectLater(_readAll(body), throwsA(anything));
    });

    test(
      'a body over the dart2wasm Uint8List limit passes through whole',
      () async {
        // 2^30 + 64 MiB: over V8's 2^30 - 20 byte WasmGC array cap, which a
        // body copied into one Dart Uint8List traps on under --wasm.
        const chunk = 64 * 1024 * 1024;
        const chunks = 17;
        const total = chunks * chunk;
        var sent = 0;
        final source = JSObject()
          ..setProperty(
            'pull'.toJS,
            ((_StreamController controller) {
              if (sent == chunks) {
                controller.close();
                return;
              }
              controller.enqueue(_pattern(chunk, offset: sent * chunk).toJS);
              sent++;
            }).toJS,
          );
        final progress = <double>[];

        final body = WebJsInterop().bodyOfResponse(
          _Response(_ReadableStream(source)),
          onProgress: progress.add,
        );

        // Read it back chunk by chunk, checking the bytes on each side of
        // the old limit and the last ones, never holding the whole body.
        const edge = (1 << 30) - 20;
        final reader = (body.body as _ReadableStream).getReader();
        var offset = 0;
        var checked = 0;
        while (true) {
          final result = await reader.read().toDart;
          if (result.done) break;
          final bytes = result.value!.toDart;
          for (final at in [edge - 1, edge, edge + 1, total - 1]) {
            if (at >= offset && at < offset + bytes.length) {
              expect(bytes[at - offset], _byteAt(at), reason: 'byte $at');
              checked++;
            }
          }
          offset += bytes.length;
        }

        expect(sent, chunks);
        expect(offset, total);
        expect(checked, 4);
        expect(body.size, total);
        expect(body.size, greaterThan(1 << 30));
        // No Content-Length on a generated stream: indeterminate, then done.
        expect(progress.last, 1.0);
      },
      tags: kIsWasm ? null : 'slow',
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  group('WebCacheService with a streamed body', () {
    const cacheKey = 'https://example.com/web-model-body-test.bin';

    Future<(WebCacheService, WebFileSystemService)> service({
      required bool enableCache,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final fileSystem = WebFileSystemService();
      final cacheService = WebCacheService(
        WebCacheInterop(),
        await SharedPreferences.getInstance(),
        fileSystem,
        enableCache: enableCache,
      );
      await _caches.delete(WebCacheService.cacheName.toJS).toDart;
      addTearDown(() => _caches.delete(WebCacheService.cacheName.toJS).toDart);
      return (cacheService, fileSystem);
    }

    Future<_Response?> cached() async {
      final cache = await _caches.open(WebCacheService.cacheName.toJS).toDart;
      return cache.match(cacheKey.toJS).toDart;
    }

    test('cacheModel streams a download into the Cache API', () async {
      final (cacheService, _) = await service(enableCache: true);
      final bytes = _pattern(700 * 1024);
      final body = await WebJsInterop().fetchBody(_serve([bytes]));

      await cacheService.cacheModel(cacheKey, body);

      expect(body.size, bytes.length);
      final entry = await cached();
      expect(entry, isNotNull);
      expect((await entry!.arrayBuffer().toDart).toDart.asUint8List(), bytes);
    });

    test('a body that fails part-way leaves nothing in the cache', () async {
      final (cacheService, _) = await service(enableCache: true);
      final body = WebJsInterop().bodyOfResponse(
        _Response(_stream([_pattern(4096), _pattern(4096)])),
      );

      await expectLater(
        cacheService.cacheModel(cacheKey, body),
        throwsA(anything),
      );
      // It failed after reading some of the body (an error drops queued
      // chunks, so how much is not fixed).
      expect(body.size, greaterThan(0));
      expect(await cached(), isNull);
      expect(await cacheService.getCachedUrls(), isEmpty);
    });

    test('cancelling the install stream aborts the download', () async {
      final (cacheService, fileSystem) = await service(enableCache: false);
      var aborted = false;
      final events = cacheService.getOrCacheAndRegisterWithProgress(
        cacheKey: cacheKey,
        loader: (onProgress) async => WebJsInterop().bodyOfResponse(
          _Response(_stream([_pattern(1024)], fail: false)),
          onProgress: onProgress,
          abort: () => aborted = true,
        ),
        targetPath: 'web-model-body-test.bin',
      );

      // The first progress event, then the listener leaves.
      await events.first;

      expect(aborted, isTrue);
      expect(fileSystem.getUrl('web-model-body-test.bin'), isNull);
    });

    test('without the cache it registers a blob URL of the body', () async {
      final (cacheService, fileSystem) = await service(enableCache: false);
      final bytes = _pattern(64 * 1024);
      final progress = await cacheService
          .getOrCacheAndRegisterWithProgress(
            cacheKey: cacheKey,
            loader: (onProgress) => WebJsInterop().fetchBody(
              _serve([bytes]),
              onProgress: onProgress,
            ),
            targetPath: 'web-model-body-test.bin',
          )
          .toList();

      expect(progress.last, 100);
      final url = fileSystem.getUrl('web-model-body-test.bin')!;
      expect(url, startsWith('blob:'));
      expect(await _readAll(await WebJsInterop().fetchBody(url)), bytes);
      expect(await cached(), isNull);
    });

    test('an empty body is a StateError, not a registered model', () async {
      final (cacheService, fileSystem) = await service(enableCache: false);

      await expectLater(
        cacheService
            .getOrCacheAndRegisterWithProgress(
              cacheKey: cacheKey,
              loader: (_) => WebJsInterop().fetchBody(_serve([])),
              targetPath: 'web-model-body-test.bin',
            )
            .drain<void>(),
        throwsA(isA<StateError>()),
      );
      expect(fileSystem.getUrl('web-model-body-test.bin'), isNull);
    });

    test('a cached model is a blob URL of its entry, '
        'with no cache_api.js on the page', () async {
      // The old path went through the page's `cacheGetBlobUrl`, which copied
      // the body into a new in-memory Blob; this page has no such function.
      expect(globalContext.has('cacheGetBlobUrl'), isFalse);
      final (cacheService, _) = await service(enableCache: true);
      final bytes = _pattern(256 * 1024);
      await cacheService.cacheModel(cacheKey, WebModelBody.ofBytes(bytes));

      final spy = _spyOnCopies();
      final (url, printed) = await _printed(
        () => WebCacheInterop().getBlobUrl(WebCacheService.cacheName, cacheKey),
      );
      spy.restore();

      // The entry's own body, never a copy built from its bytes: a copy needs
      // the whole model in Chrome's blob memory (500 MiB right after start).
      expect(spy.blob, 1);
      expect(spy.arrayBuffer, 0);
      expect(spy.newBlob, 0);
      expect(printed, isEmpty);
      expect(url, startsWith('blob:'));
      addTearDown(() => _revokeObjectUrl(url!.toJS));
      expect(await _readAll(await WebJsInterop().fetchBody(url!)), bytes);
    });

    test(
      'a model the cache does not hold has no blob URL and no warning',
      () async {
        await service(enableCache: true);

        final (url, printed) = await _printed(
          () =>
              WebCacheInterop().getBlobUrl(WebCacheService.cacheName, cacheKey),
        );

        expect(url, isNull);
        expect(printed, isEmpty);
      },
    );

    test('getBlobUrl of an entry whose body cannot be read to its end is '
        'null, with a warning in every build', () async {
      final (cacheService, _) = await service(enableCache: true);
      await cacheService.cacheModel(
        cacheKey,
        WebModelBody.ofBytes(_pattern(4096)),
      );
      final spy = _spyOnCopies(blobResult: _damagedBlob);

      // The debug log is off: the warning is printed whatever it says, so a
      // release build, where that log is compiled out, prints it too.
      final level = edgeAiLogLevel;
      edgeAiLogLevel = EdgeAiLogLevel.none;
      addTearDown(() => edgeAiLogLevel = level);
      final (url, printed) = await _printed(
        () => WebCacheInterop().getBlobUrl(WebCacheService.cacheName, cacheKey),
      );

      // Read past its first chunk, where the damage shows.
      expect(spy.pulls, 1);
      expect(url, isNull);
      expect(printed, hasLength(1));
      expect(printed.single, contains('WARNING'));
      expect(printed.single, contains(cacheKey));
      expect(printed.single, contains('network error'));
    });

    for (final token in [null, 'hf_test_token']) {
      test('a damaged cached model is downloaded again and its entry '
          'replaced (${token == null ? 'public' : 'authenticated'})', () async {
        // `WebCacheService` asks the page's `cacheHas` (cache_api.js) first.
        await _loadPageScriptStandIns();
        final (cacheService, fileSystem) = await service(enableCache: true);
        const url = 'https://example.com/web-model-body-damaged.bin';
        final fresh = _pattern(48 * 1024);
        await WebCacheInterop().put(
          WebCacheService.cacheName,
          UrlUtils.normalizeUrl(url),
          WebModelBody.ofBytes(_pattern(48 * 1024, offset: 7)),
        );
        final jsInterop = _ServingJsInterop({
          url: _serve([fresh]),
        });
        final download = WebDownloadService(
          fileSystem,
          jsInterop,
          BlobUrlManager(jsInterop, fileSystem),
          cacheService,
        );
        // The first read of the entry fails as a damaged one does; the read of
        // the entry the download stores is a real one. The fake leaves the
        // entry in the cache (a read that failed once, where Chrome drops a
        // damaged entry itself), so a second lookup before the download would
        // find it and the download would not run.
        final spy = _spyOnCopies(
          blobResult: 'counts.blob === 1 ? $_damagedBlob : blob.call(this)',
        );
        final level = edgeAiLogLevel;
        edgeAiLogLevel = EdgeAiLogLevel.none;
        addTearDown(() => edgeAiLogLevel = level);

        final (progress, printed) = await _printed(
          () => download
              .downloadWithProgress(url, 'damaged.bin', token: token)
              .toList(),
        );
        spy.restore();

        expect(progress.last, 100);
        expect(jsInterop.fetched, [url]);
        // The damaged entry once, the stored download once: never twice before
        // the download.
        expect(spy.blob, 2);
        expect(printed, hasLength(1));
        expect(printed.single, contains('network error'));
        final registered = fileSystem.getUrl('damaged.bin')!;
        expect(
          await _readAll(await WebJsInterop().fetchBody(registered)),
          fresh,
        );
        final cache = await _caches.open(WebCacheService.cacheName.toJS).toDart;
        final entry = await cache.match(UrlUtils.normalizeUrl(url).toJS).toDart;
        expect((await entry!.arrayBuffer().toDart).toDart.asUint8List(), fresh);
      });
    }

    test('a cancel while a cached model is read is a cancel, '
        'with nothing registered', () async {
      await _loadPageScriptStandIns();
      final (cacheService, fileSystem) = await service(enableCache: true);
      const url = 'https://example.com/web-model-body-cancelled.bin';
      await WebCacheInterop().put(
        WebCacheService.cacheName,
        UrlUtils.normalizeUrl(url),
        WebModelBody.ofBytes(_pattern(4096)),
      );
      final jsInterop = _ServingJsInterop({});
      final download = WebDownloadService(
        fileSystem,
        jsInterop,
        BlobUrlManager(jsInterop, fileSystem),
        cacheService,
      );
      final token = CancelToken();
      globalContext['__cancelDuringRead'] = (() => token.cancel()).toJS;
      addTearDown(() => globalContext.delete('__cancelDuringRead'.toJS));
      // The entry's read: one chunk, the cancel, then its end.
      _spyOnCopies(
        blobResult: """(() => {
          const b = new Blob0([new Uint8Array(16)]);
          b.stream = () => new ReadableStream({
            start(c) { c.enqueue(new Uint8Array(16)); },
            pull(c) { window.__cancelDuringRead(); c.close(); },
          });
          return Promise.resolve(b);
        })()""",
      );

      final urls = _spyOnObjectUrls();

      await expectLater(
        download
            .downloadWithProgress(url, 'cancelled.bin', cancelToken: token)
            .drain<void>(),
        throwsA(isA<DownloadCancelledException>()),
      );
      expect(token.isCancelled, isTrue);
      expect(jsInterop.fetched, isEmpty);
      expect(fileSystem.getUrl('cancelled.bin'), isNull);
      // The entry's URL was created, then revoked.
      expect(urls.created, hasLength(1));
      expect(urls.revoked, contains(urls.created.single));
    });

    test('without the cache a download becomes a Blob from its stream, '
        'never one built from its bytes', () async {
      await service(enableCache: false);
      final bytes = _pattern(64 * 1024);
      final body = await WebJsInterop().fetchBody(_serve([bytes]));

      final spy = _spyOnCopies();
      final url = await WebCacheInterop().createBlobUrl(body);
      spy.restore();

      // Chrome holds a Blob built from bytes, not one built from a stream,
      // to 500 MiB until it has computed its storage limits.
      expect(spy.arrayBuffer, 0);
      expect(spy.newBlob, 0);
      addTearDown(() => _revokeObjectUrl(url.toJS));
      expect(await _readAll(await WebJsInterop().fetchBody(url)), bytes);
    });

    test('WebStorageMode.none downloads a network model even when the '
        'Cache API holds an entry for its URL', () async {
      // `WebCacheService` asks the page's `cacheHas` (cache_api.js) first.
      await _loadPageScriptStandIns();
      final (cacheService, fileSystem) = await service(enableCache: false);
      const url = 'https://example.com/web-model-body-none-mode.bin';
      final fresh = _pattern(48 * 1024);
      // What an earlier cacheApi install of the same URL left behind.
      final stale = _pattern(48 * 1024, offset: 7);
      await WebCacheInterop().put(
        WebCacheService.cacheName,
        UrlUtils.normalizeUrl(url),
        WebModelBody.ofBytes(stale),
      );
      final jsInterop = _ServingJsInterop({
        url: _serve([fresh]),
      });
      final download = WebDownloadService(
        fileSystem,
        jsInterop,
        BlobUrlManager(jsInterop, fileSystem),
        cacheService,
        webStorageMode: WebStorageMode.none,
      );

      final progress = await download
          .downloadWithProgress(url, 'none-mode.bin')
          .toList();

      expect(progress.last, 100);
      expect(jsInterop.fetched, [url]);
      // The downloaded bytes, not the entry's.
      final registered = fileSystem.getUrl('none-mode.bin')!;
      expect(await _readAll(await WebJsInterop().fetchBody(registered)), fresh);
    });

    test('a body from Dart bytes is cached too', () async {
      final (cacheService, _) = await service(enableCache: true);
      final bytes = _pattern(32 * 1024);

      await cacheService.cacheModel(cacheKey, WebModelBody.ofBytes(bytes));

      final entry = await cached();
      expect((await entry!.arrayBuffer().toDart).toDart.asUint8List(), bytes);
    });
  });
}
