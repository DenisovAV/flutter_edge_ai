// ModelSync over LiteRT-LM's C API (`c/model_sync.h`).
//
// A native sync call blocks its thread and asks for byte ranges through a
// callback on that thread. So it runs on a worker isolate, and StreamProxy's
// `stream_proxy_model_sync_bridge_*` holds the worker while the calling isolate
// runs the Dart fetcher.

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' show min;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../api/model_sync_types.dart';
import '../runtime/errors.dart' show LiteRtLmNativeException;
import 'litert_lm_bindings.dart';
import 'litert_lm_client.dart' show LiteRtLmFfiClient, LiteRtLmLastErrorRead;
import 'litert_lm_status.dart';

const _fileChunkSize = 256 * 1024;
const _maxRedirects = 10;
const _credentialHeaders = {'authorization', 'proxy-authorization', 'cookie'};

typedef _OnRangeNative =
    Void Function(
      Uint64 offset,
      Uint64 length,
      Pointer<Void> writer,
      Pointer<Void> bridge,
    );

typedef _Fetcher =
    Pointer<NativeFunction<LiteRtLmModelSyncRangeFetcherCallbackFunction>>;

typedef _CreateBridge =
    Pointer<Void> Function(
      Pointer<NativeFunction<_OnRangeNative>> onRange,
      Pointer<_Fetcher> outFetcher,
    );

/// One native sync operation, run on the worker isolate.
typedef _SyncCall<T> =
    T Function(
      LiteRtLmBindings b,
      _Fetcher fetcher,
      Pointer<Void> userData,
      Pointer<LiteRtLmModelSyncOptions> options,
      Arena arena,
    );

/// Updates `.litertlm` files by downloading only the sections that changed.
///
/// A section is reused when the local and the remote file state the same
/// sha256 for it in their headers (the section's `sha256` item). A file without
/// these values is downloaded in full.
final class ModelSync {
  const ModelSync._();

  /// What updating [localModelPath] (`null` or missing: no local model) from
  /// [remoteFetcher] would download. Reads the remote header only.
  static Future<SyncPlan> planSync(
    String? localModelPath,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) async {
    checkModelSyncPath(localModelPath, 'localModelPath');
    return _run(remoteFetcher, options, (b, fetcher, userData, options, arena) {
      const name = 'litert_lm_model_sync_plan';
      final plan = arena.using(
        createLiteRtLm<LiteRtLmModelSyncPlan>(
          '${name}_create_from_file',
          (out) => b.litert_lm_model_sync_plan_create_from_file(
            _utf8(localModelPath, arena),
            fetcher,
            userData,
            options,
            out,
          ),
          b.lastError,
        ),
        b.litert_lm_model_sync_plan_delete,
      );
      int bytes(
        String what,
        int Function(Pointer<LiteRtLmModelSyncPlan>, Pointer<Uint64>) get,
      ) => readLiteRtLmSize(
        '${name}_get_$what',
        (out) => get(plan, out.cast()),
        b.lastError,
      );
      return SyncPlan(
        isUpToDate: readLiteRtLmBool(
          '${name}_is_up_to_date',
          (out) => b.litert_lm_model_sync_plan_is_up_to_date(plan, out),
          b.lastError,
        ),
        bytesToDownload: bytes(
          'bytes_to_download',
          b.litert_lm_model_sync_plan_get_bytes_to_download,
        ),
        bytesToReuse: bytes(
          'bytes_to_reuse',
          b.litert_lm_model_sync_plan_get_bytes_to_reuse,
        ),
        totalRemoteSize: bytes(
          'total_remote_size',
          b.litert_lm_model_sync_plan_get_total_remote_size,
        ),
        formatted: decodeLiteRtLmString(
          readLiteRtLmPointer(
            '${name}_format',
            (out) => b.litert_lm_model_sync_plan_format(plan, out),
            b.lastError,
          ),
          maxBytes: 1024 * 1024,
        ),
      );
    });
  }

  /// Updates [localModelPath] from [remoteFetcher] and writes the result to
  /// [outputModelPath], which may be the same path: the file is replaced only
  /// once the new one is complete.
  ///
  /// Do not run two updates of one output file at once: both write
  /// `<output>.tmp_updating`, without a lock.
  static Future<void> updateModel(
    String? localModelPath,
    String outputModelPath,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) async {
    _checkNotEmpty(outputModelPath, 'outputModelPath');
    checkModelSyncPath(localModelPath, 'localModelPath');
    checkModelSyncPath(outputModelPath, 'outputModelPath');
    return _run<void>(
      remoteFetcher,
      options,
      (b, fetcher, userData, options, arena) => checkLiteRtLmStatus(
        'litert_lm_model_sync_update',
        b.litert_lm_model_sync_update(
          _utf8(localModelPath, arena),
          _utf8(outputModelPath, arena),
          fetcher,
          userData,
          options,
        ),
        b.lastError,
      ),
    );
  }

  /// Updates [modelId]'s file inside [cacheDir] and returns its path.
  ///
  /// When the remote cannot be reached (a [SocketException], [HttpException]
  /// or [TimeoutException], HTTP 408 or 5xx) and a valid cached file exists,
  /// returns that file and prints a warning. A failed TLS handshake is thrown.
  ///
  /// Do not run two syncs of one [modelId] in one [cacheDir] at once, as for
  /// [updateModel].
  static Future<String> cacheSync(
    String cacheDir,
    String modelId,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) async {
    _checkNotEmpty(cacheDir, 'cacheDir');
    _checkNotEmpty(modelId, 'modelId');
    checkModelSyncPath(cacheDir, 'cacheDir');
    return _run(remoteFetcher, options, (b, fetcher, userData, options, arena) {
      final result = arena.using(
        createLiteRtLm<LiteRtLmModelSyncResult>(
          'litert_lm_model_sync_cache_sync',
          (out) => b.litert_lm_model_sync_cache_sync(
            _utf8(cacheDir, arena),
            _utf8(modelId, arena),
            fetcher,
            userData,
            options,
            out,
          ),
          b.lastError,
        ),
        b.litert_lm_model_sync_result_delete,
      );
      return decodeLiteRtLmString(
        readLiteRtLmPointer(
          'litert_lm_model_sync_result_get_cached_path',
          (out) => b.litert_lm_model_sync_result_get_cached_path(result, out),
          b.lastError,
        ),
      );
    });
  }

  /// A [RangeFetcher] over HTTP `Range` requests to [url].
  ///
  /// `Range` and `Accept-Encoding` in [headers] are replaced. `Authorization`,
  /// `Proxy-Authorization` and `Cookie` are dropped on a redirect to another
  /// origin, and a redirect from https to http is refused. [timeout] bounds
  /// the connection, the response and each pause in its body.
  static RangeFetcher createHttpRangeFetcher(
    Uri url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 30),
  }) {
    if (!_isHttpUrl(url)) {
      throw ArgumentError.value(_safeUrl(url), 'url', 'must be http or https');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    final ownHeaders = {...?headers};
    return (offset, length, writer) async {
      final client = HttpClient()
        ..connectionTimeout = timeout
        ..autoUncompress = false;
      try {
        final (response, from) = await _getRange(
          client,
          url,
          {...ownHeaders},
          'bytes=$offset-${offset + length - 1}',
          timeout,
        );
        final partial = response.statusCode == HttpStatus.partialContent;
        var left = switch (response.statusCode) {
          HttpStatus.partialContent => _statedLength(response, offset, length),
          HttpStatus.ok when offset == 0 => length,
          HttpStatus.ok => throw UnsupportedError(
            'The server ignored the Range header (HTTP 200) for $from',
          ),
          final code => throw HttpRangeStatusException(
            code,
            'HTTP $code for $from',
          ),
        };
        await for (final chunk in response.timeout(timeout)) {
          if (partial && chunk.length > left) {
            throw HttpRangeStatusException(
              response.statusCode,
              'The response is longer than its Content-Range for $from',
            );
          }
          final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
          final take = bytes.length < left ? bytes.length : left;
          writer.write(Uint8List.sublistView(bytes, 0, take));
          left -= take;
          // A 200 is the whole file, which goes on past the range.
          if (!partial && left == 0) break;
        }
        if (partial && left > 0) {
          throw HttpException('The response is $left bytes short', uri: from);
        }
      } on HttpException catch (e, st) {
        // dart:io puts the whole URL into its text.
        final uri = e.uri;
        Error.throwWithStackTrace(
          HttpException(e.message, uri: uri == null ? null : _safeUrl(uri)),
          st,
        );
      } finally {
        client.close(force: true);
      }
    };
  }

  /// A [RangeFetcher] that reads the local file at [path].
  static RangeFetcher createFileRangeFetcher(String path) =>
      (offset, length, writer) async {
        final file = await File(path).open();
        try {
          await file.setPosition(offset);
          for (var left = length; left > 0;) {
            final bytes = await file.read(
              left < _fileChunkSize ? left : _fileChunkSize,
            );
            if (bytes.isEmpty) break;
            writer.write(bytes);
            left -= bytes.length;
          }
        } finally {
          await file.close();
        }
      };

  static Future<T> _run<T>(
    RangeFetcher remoteFetcher,
    SyncOptions? options,
    _SyncCall<T> call,
  ) async {
    // The first load of the libraries takes long enough to drop frames; after
    // it, opening them here only adds a reference.
    await Isolate.run(_loadLibraries);
    final libs = LiteRtLmFfiClient.openOwnNativeLibraries();
    final b = LiteRtLmBindings(libs.lib);
    final complete = libs.proxyLib
        .lookupFunction<
          Void Function(Pointer<Void>, Int32),
          void Function(Pointer<Void>, int)
        >('stream_proxy_model_sync_bridge_complete');
    var requests = 0;
    (Object, StackTrace)? fetchFailure;

    Future<void> onRange(
      int offset,
      int length,
      Pointer<Void> nativeWriter,
      Pointer<Void> bridge,
    ) async {
      final isHeaderProbe = requests++ == 0;
      final writer = _NativeRangeWriter(b, nativeWriter.cast());
      var status = liteRtLmStatusOk;
      fetchFailure = null;
      try {
        await remoteFetcher(offset, length, writer);
        // The header probe has a fixed length, so a small file ends inside it.
        // Native checks no other length when the sections have no sha256.
        if (!isHeaderProbe && writer.written != length) {
          throw LiteRtLmNativeException(
            'ModelSync: ${writer.written} of $length bytes were fetched from '
            'offset $offset',
          );
        }
      } on Object catch (e, st) {
        fetchFailure = (e, st);
        status = modelSyncStatusCodeForError(e);
        writer.setError('$e');
      } finally {
        writer.close();
        complete(bridge, status); // Native waits for this.
      }
    }

    final listener = NativeCallable<_OnRangeNative>.listener(onRange);
    try {
      final result = await _runOnWorker(
        call,
        options?.fullDownloadThreshold,
        listener.nativeFunction.address,
      );
      // Success after a failed last request: cacheSync's cached file.
      if (fetchFailure case (final error, _)) {
        // ignore: avoid_print
        print(
          '[litertlm_dart] WARNING: ModelSync could not update the model '
          '($error); using the cached file $result',
        );
      }
      return result;
    } on LiteRtLmCallException catch (e, st) {
      if (fetchFailure case (final error, final fetchStack)) {
        Error.throwWithStackTrace(error, fetchStack);
      }
      Error.throwWithStackTrace(LiteRtLmNativeException('$e'), st);
    } finally {
      listener.close();
    }
  }
}

// A block body: an arrow would send the libraries back, which cannot be sent.
void _loadLibraries() {
  LiteRtLmFfiClient.openOwnNativeLibraries();
}

// Top-level, so that the closure sent to the worker holds only these three.
Future<T> _runOnWorker<T>(
  _SyncCall<T> call,
  double? threshold,
  int onRangeAddress,
) => Isolate.run(
  () => using((arena) {
    final libs = LiteRtLmFfiClient.openOwnNativeLibraries();
    final b = LiteRtLmBindings(libs.lib);
    final createBridge = libs.proxyLib
        .lookupFunction<_CreateBridge, _CreateBridge>(
          'stream_proxy_model_sync_bridge_create',
        );
    final destroyBridge = libs.proxyLib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('stream_proxy_model_sync_bridge_destroy');

    final fetcher = arena<_Fetcher>();
    final bridge = createBridge(Pointer.fromAddress(onRangeAddress), fetcher);
    if (bridge == nullptr) {
      throw StateError('stream_proxy_model_sync_bridge_create returned null.');
    }
    arena.using(bridge, destroyBridge);

    Pointer<LiteRtLmModelSyncOptions> options = nullptr;
    if (threshold != null) {
      options = arena.using(
        createLiteRtLm(
          'litert_lm_model_sync_options_create',
          b.litert_lm_model_sync_options_create,
          b.lastError,
        ),
        b.litert_lm_model_sync_options_delete,
      );
      checkLiteRtLmSetter(
        'litert_lm_model_sync_options_set_full_download_threshold',
        b.litert_lm_model_sync_options_set_full_download_threshold(
          options,
          threshold,
        ),
        b.lastError,
      );
    }
    return call(b, fetcher.value, bridge, options, arena);
  }),
);

Pointer<Char> _utf8(String? text, Arena arena) =>
    text == null ? nullptr : text.toNativeUtf8(allocator: arena).cast();

final class _NativeRangeWriter implements RangeWriter {
  _NativeRangeWriter(this._b, this._writer);

  final LiteRtLmBindings _b;
  final Pointer<LiteRtLmModelSyncRangeWriter> _writer;
  bool _closed = false;

  /// Bytes written so far.
  int written = 0;

  @override
  void write(Uint8List data) {
    if (_closed) {
      throw StateError('A RangeWriter is valid only until its fetcher returns');
    }
    if (data.isEmpty) return;
    final size = min(data.length, _fileChunkSize);
    final buffer = malloc<Uint8>(size);
    try {
      for (var at = 0; at < data.length; at += size) {
        final length = min(size, data.length - at);
        buffer.asTypedList(size).setRange(0, length, data, at);
        checkLiteRtLmStatus(
          'litert_lm_model_sync_range_writer_write',
          _b.litert_lm_model_sync_range_writer_write(
            _writer,
            buffer.cast(),
            length,
          ),
          _b.lastError,
        );
        written += length;
      }
    } on LiteRtLmCallException catch (e, st) {
      Error.throwWithStackTrace(LiteRtLmNativeException('$e'), st);
    } finally {
      malloc.free(buffer);
    }
  }

  void setError(String message) => using(
    (arena) => _b.litert_lm_model_sync_range_writer_set_error(
      _writer,
      _utf8(message, arena),
    ),
  );

  void close() => _closed = true;
}

/// The LiteRtLmStatusCode native gets for a [RangeFetcher]'s [error], as in
/// Kotlin and Swift. Native acts on these only: DEADLINE_EXCEEDED and
/// UNAVAILABLE let `cacheSync` keep a valid cached file, OUT_OF_RANGE and
/// UNIMPLEMENTED make it ask for the whole file. The caller gets [error].
@visibleForTesting
int modelSyncStatusCodeForError(Object error) => switch (error) {
  TimeoutException() || HttpRangeStatusException(statusCode: 408) => 4,
  HttpRangeStatusException(statusCode: 416) => 11,
  UnsupportedError() => 12,
  SocketException() ||
  HttpException() ||
  HttpRangeStatusException(statusCode: >= 500 && < 600) => 14,
  LiteRtLmNativeException() => 15, // DATA_LOSS
  _ => 2, // UNKNOWN
};

void _checkNotEmpty(String value, String name) {
  if (value.isEmpty) throw ArgumentError.value(value, name, 'is empty');
}

/// Refuses a [path] outside ASCII on Windows, where LiteRT-LM opens its UTF-8
/// bytes as text in the ANSI code page, unless that code page is UTF-8.
@visibleForTesting
void checkModelSyncPath(String? path, String name, {bool? ansiPaths}) {
  if (path != null &&
      path.codeUnits.any((unit) => unit > 0x7F) &&
      (ansiPaths ?? _ansiPaths)) {
    throw ArgumentError.value(
      path,
      name,
      'ModelSync needs an ASCII path on Windows unless the process code page '
      'is UTF-8',
    );
  }
}

final bool _ansiPaths =
    Platform.isWindows &&
    DynamicLibrary.open(
          'kernel32.dll',
        ).lookupFunction<Uint32 Function(), int Function()>('GetACP')() !=
        65001;

bool _isHttpUrl(Uri url) =>
    (url.isScheme('http') || url.isScheme('https')) && url.host.isNotEmpty;

/// [url] without its user info, query and fragment, which may hold secrets.
Uri _safeUrl(Uri url) => Uri(
  scheme: url.scheme,
  host: url.host,
  port: url.hasPort ? url.port : null,
  path: url.path,
);

/// Requests [range] of [url], following redirects. Returns the response and
/// the URL it came from, safe to print.
Future<(HttpClientResponse, Uri)> _getRange(
  HttpClient client,
  Uri url,
  Map<String, String> headers,
  String range,
  Duration timeout,
) async {
  for (var redirects = 0; ; redirects++) {
    final request = await client.getUrl(url).timeout(timeout);
    request.followRedirects = false;
    headers.forEach((name, value) {
      try {
        request.headers.set(name, value);
      } on FormatException {
        // Its text holds the value, which may be a secret.
        throw ArgumentError('Invalid HTTP header name or value for "$name".');
      }
    });
    request.headers
      ..set(HttpHeaders.acceptEncodingHeader, 'identity')
      ..set(HttpHeaders.rangeHeader, range);
    final response = await request.close().timeout(timeout);
    final from = _safeUrl(url);
    if (!response.isRedirect) return (response, from);

    final header = response.headers.value(HttpHeaders.locationHeader);
    final location = header == null ? null : Uri.tryParse(header);
    if (location == null || redirects == _maxRedirects) {
      throw HttpRangeStatusException(
        response.statusCode,
        location == null
            ? 'Redirect without a valid Location from $from'
            : 'Too many redirects, the last from $from',
      );
    }
    final next = url.resolveUri(location);
    if (!_isHttpUrl(next) || (url.isScheme('https') && next.isScheme('http'))) {
      throw HttpRangeStatusException(
        response.statusCode,
        'Redirect from $from to ${_safeUrl(next)} refused: not http(s), or '
        'https to http',
      );
    }
    if (next.origin != url.origin) {
      headers.removeWhere(
        (name, _) => _credentialHeaders.contains(name.toLowerCase()),
      );
    }
    url = next;
  }
}

/// How many bytes the Content-Range of a 206 [response] states, which must
/// start at [offset] and stay inside the [length] asked for.
int _statedLength(HttpClientResponse response, int offset, int length) {
  final header = response.headers.value(HttpHeaders.contentRangeHeader);
  if (header == null) return length;
  final match = RegExp(
    r'^bytes\s+(\d+)-(\d+)/',
    caseSensitive: false,
  ).firstMatch(header.trim());
  final start = int.tryParse(match?[1] ?? '');
  final end = int.tryParse(match?[2] ?? '');
  if (start != offset ||
      end == null ||
      end < offset ||
      end - offset >= length) {
    throw HttpRangeStatusException(
      response.statusCode,
      'Content-Range "$header" does not answer $length bytes from $offset',
    );
  }
  return end - offset + 1;
}
