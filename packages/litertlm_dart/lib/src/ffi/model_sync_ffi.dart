// Native ModelSync over LiteRT-LM's C API (`c/model_sync.h`).
//
// `model_sync.cc` invokes the range-fetcher callback synchronously on the
// calling thread with no worker threads of its own, so each operation runs in
// `Isolate.run` and bridges range requests back to the caller isolate via
// `StreamProxy`'s `stream_proxy_model_sync_bridge_*` condition variable and a
// `NativeCallable.listener`.

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../api/model_sync_types.dart';
import '../runtime/errors.dart' show LiteRtLmNativeException;
import 'litert_lm_bindings.dart';
import 'litert_lm_client.dart' show LiteRtLmFfiClient, LiteRtLmLastErrorRead;
import 'litert_lm_status.dart';

const _kStatusInvalidArgument = 3;
const _kStatusDeadlineExceeded = 4;
const _kStatusNotFound = 5;
const _kStatusPermissionDenied = 7;
const _kStatusResourceExhausted = 8;
const _kStatusOutOfRange = 11;
const _kStatusInternal = 13;
const _kStatusUnavailable = 14;
const _kStatusUnauthenticated = 16;

const _chunkSize = 256 * 1024;
const _maxRedirects = 5;
const _maxInt64 = 0x7fffffffffffffff;

typedef _ModelSyncDartListenerNative =
    Void Function(
      Uint64 offset,
      Uint64 length,
      Pointer<Void> writer,
      Pointer<Void> bridge,
    );

typedef _ModelSyncBridgeCreateNative =
    Pointer<Void> Function(
      Pointer<NativeFunction<_ModelSyncDartListenerNative>> listener,
      Pointer<Pointer<Void>> outCallback,
    );
typedef _ModelSyncBridgeCreateDart = _ModelSyncBridgeCreateNative;

typedef _ModelSyncBridgeCompleteNative =
    Void Function(Pointer<Void> bridge, Int32 status);
typedef _ModelSyncBridgeCompleteDart =
    void Function(Pointer<Void> bridge, int status);

typedef _ModelSyncBridgeDestroyNative = Void Function(Pointer<Void> bridge);
typedef _ModelSyncBridgeDestroyDart = void Function(Pointer<Void> bridge);

enum _ModelSyncOp { plan, update, cacheSync }

typedef _WorkerResult = ({
  int code,
  String? error,
  SyncPlan? plan,
  String? cachedPath,
});

/// Differential model synchronization for `.litertlm` bundles over HTTP range
/// requests or arbitrary [RangeFetcher]s.
final class ModelSync {
  const ModelSync._();

  /// Computes a [SyncPlan] comparing [localModelPath] (which may be `null` or
  /// missing) against [remoteFetcher].
  static Future<SyncPlan> planFromFile(
    String? localModelPath,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) async {
    final result = await _run(
      op: _ModelSyncOp.plan,
      localModelPath: localModelPath,
      outputOrCacheDir: null,
      modelId: null,
      remoteFetcher: remoteFetcher,
      options: options,
    );
    return result.plan!;
  }

  /// Synchronizes [localModelPath] against [remoteFetcher] and writes the
  /// result to [outputModelPath]. Passing the same path for both updates in
  /// place atomically.
  static Future<void> update(
    String? localModelPath,
    String outputModelPath,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) async {
    if (outputModelPath.isEmpty) {
      throw ArgumentError.value(outputModelPath, 'outputModelPath', 'is empty');
    }
    await _run(
      op: _ModelSyncOp.update,
      localModelPath: localModelPath,
      outputOrCacheDir: outputModelPath,
      modelId: null,
      remoteFetcher: remoteFetcher,
      options: options,
    );
  }

  /// Differentially updates [modelId] inside [cacheDir] and returns the cached
  /// file path. When [remoteFetcher] fails with a transient network error or
  /// timeout and a valid cached file already exists, returns that cached path.
  static Future<String> cacheSync(
    String cacheDir,
    String modelId,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) async {
    if (cacheDir.isEmpty) {
      throw ArgumentError.value(cacheDir, 'cacheDir', 'is empty');
    }
    if (modelId.isEmpty) {
      throw ArgumentError.value(modelId, 'modelId', 'is empty');
    }
    final result = await _run(
      op: _ModelSyncOp.cacheSync,
      localModelPath: null,
      outputOrCacheDir: cacheDir,
      modelId: modelId,
      remoteFetcher: remoteFetcher,
      options: options,
    );
    return result.cachedPath!;
  }

  /// A [RangeFetcher] backed by `dart:io`'s [HttpClient].
  ///
  /// Strips `Authorization`, `Proxy-Authorization`, and `Cookie` headers on
  /// cross-origin redirects, validates `206` / `200` responses, and throws
  /// [HttpRangeStatusException] for unexpected status codes.
  static RangeFetcher httpRangeFetcher(
    Uri url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 30),
  }) {
    final initialScheme = url.scheme.toLowerCase();
    if (initialScheme != 'http' && initialScheme != 'https') {
      throw ArgumentError.value(url, 'url', 'must use http or https scheme');
    }
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout', 'must be positive');
    }
    final initialHeaders = headers == null
        ? const <String, String>{}
        : Map<String, String>.unmodifiable(headers);
    return (int offset, int length, RangeWriter writer) async {
      if (offset < 0 || length < 0) {
        throw ArgumentError(
          'Byte range must be non-negative (offset: $offset, length: $length).',
        );
      }
      if (length == 0) return;
      if (length > _maxInt64 - offset) {
        throw RangeError(
          'Byte range overflows 64-bit signed integer '
          '(offset: $offset, length: $length).',
        );
      }

      final client = HttpClient()
        ..connectionTimeout = timeout
        ..autoUncompress = false;
      try {
        var currentUri = url;
        var currentHeaders = Map<String, String>.of(initialHeaders);
        HttpClientResponse? response;

        for (var redirects = 0; ; redirects++) {
          final request = await client.getUrl(currentUri).timeout(timeout);
          request.followRedirects = false;
          for (final entry in currentHeaders.entries) {
            request.headers.set(entry.key, entry.value);
          }
          request.headers.set(
            HttpHeaders.rangeHeader,
            'bytes=$offset-${offset + length - 1}',
          );
          final res = await request.close().timeout(timeout);
          if (_isRedirect(res.statusCode)) {
            final location = res.headers.value(HttpHeaders.locationHeader);
            await res
                .drain<void>()
                .timeout(timeout)
                .catchError((_) {}, test: (e) => e is Exception);
            if (location == null || redirects >= _maxRedirects) {
              throw HttpRangeStatusException(
                res.statusCode,
                currentUri,
                message: location == null
                    ? 'redirect missing Location header'
                    : 'too many redirects',
              );
            }
            final nextUri = currentUri.resolve(location);
            final scheme = nextUri.scheme.toLowerCase();
            if (scheme != 'http' && scheme != 'https') {
              throw FormatException(
                'Unsupported redirect scheme "${nextUri.scheme}" for $nextUri',
              );
            }
            if (!_sameOrigin(currentUri, nextUri)) {
              currentHeaders.removeWhere((k, _) {
                final lower = k.toLowerCase();
                return lower == 'authorization' ||
                    lower == 'proxy-authorization' ||
                    lower == 'cookie';
              });
            }
            currentUri = nextUri;
            continue;
          }
          response = res;
          break;
        }

        final statusCode = response.statusCode;
        if (statusCode == HttpStatus.partialContent) {
          final contentRange = response.headers.value(
            HttpHeaders.contentRangeHeader,
          );
          int? expectedBytes;
          if (contentRange != null) {
            final match = RegExp(
              r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
              caseSensitive: false,
            ).firstMatch(contentRange.trim());
            if (match == null) {
              await response
                  .drain<void>()
                  .timeout(timeout)
                  .catchError((_) {}, test: (e) => e is Exception);
              throw FormatException(
                'Invalid Content-Range header: $contentRange',
              );
            }
            final start = int.tryParse(match.group(1)!);
            final end = int.tryParse(match.group(2)!);
            final totalStr = match.group(3)!;
            final total = totalStr == '*' ? null : int.tryParse(totalStr);
            if (start == null ||
                end == null ||
                (totalStr != '*' && total == null)) {
              await response
                  .drain<void>()
                  .timeout(timeout)
                  .catchError((_) {}, test: (e) => e is Exception);
              throw FormatException(
                'Invalid Content-Range header: $contentRange',
              );
            }
            if (start != offset || end < start || (end - start) >= length) {
              await response
                  .drain<void>()
                  .timeout(timeout)
                  .catchError((_) {}, test: (e) => e is Exception);
              throw HttpRangeStatusException(
                statusCode,
                currentUri,
                message:
                    'unexpected Content-Range "$contentRange" for '
                    'bytes=$offset-${offset + length - 1}',
              );
            }
            expectedBytes = end - start + 1;
            // A range shorter than asked is taken only where the response says
            // the file ends there; with the total unknown (`*`) nothing does.
            if ((total != null && end >= total) ||
                (expectedBytes < length && end + 1 != total)) {
              await response
                  .drain<void>()
                  .timeout(timeout)
                  .catchError((_) {}, test: (e) => e is Exception);
              throw HttpRangeStatusException(
                statusCode,
                currentUri,
                message:
                    'unexpected Content-Range "$contentRange" for '
                    'bytes=$offset-${offset + length - 1}',
              );
            }
          }
          var written = 0;
          await for (final chunk in response.timeout(timeout)) {
            if (chunk.length > length - written) {
              throw FormatException(
                'Server returned more bytes than requested ($length).',
              );
            }
            writer.write(
              chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
            );
            written += chunk.length;
          }
          // Without a Content-Range nothing says the file ends early, a short
          // Content-Length included: the whole range is owed.
          final want = expectedBytes ?? length;
          if (written != want) {
            throw HttpException(
              'Truncated 206 response: expected $want bytes, '
              'got $written.',
              uri: currentUri,
            );
          }
          return;
        }

        if (statusCode == HttpStatus.ok) {
          var skipped = 0;
          var written = 0;
          final sub = response.timeout(timeout);
          await for (final chunk in sub) {
            var start = 0;
            if (skipped < offset) {
              final remainingSkip = offset - skipped;
              if (chunk.length <= remainingSkip) {
                skipped += chunk.length;
                continue;
              }
              start = remainingSkip;
              skipped = offset;
            }
            final remaining = length - written;
            if (remaining <= 0) break;
            final available = chunk.length - start;
            final take = available < remaining ? available : remaining;
            if (start == 0 && take == chunk.length && chunk is Uint8List) {
              writer.write(chunk);
            } else {
              writer.write(
                Uint8List.fromList(chunk.sublist(start, start + take)),
              );
            }
            written += take;
            if (written >= length) break;
          }
          if (skipped < offset) {
            if (response.contentLength >= 0 &&
                skipped < response.contentLength) {
              throw HttpException(
                'Truncated 200 response: expected ${response.contentLength} '
                'bytes, got $skipped.',
                uri: currentUri,
              );
            }
            throw HttpRangeStatusException(
              HttpStatus.requestedRangeNotSatisfiable,
              currentUri,
              message: 'offset $offset exceeds response size',
            );
          }
          // Without a Content-Length nothing says where the file ends, so a
          // body that stops inside the range is short.
          final available = response.contentLength >= 0
              ? response.contentLength - offset
              : length;
          final want = available < length ? available : length;
          if (written < want) {
            throw HttpException(
              'Truncated 200 response: expected $want bytes, got $written.',
              uri: currentUri,
            );
          }
          return;
        }

        await response
            .drain<void>()
            .timeout(timeout)
            .catchError((_) {}, test: (e) => e is Exception);
        throw HttpRangeStatusException(statusCode, currentUri);
      } finally {
        client.close(force: true);
      }
    };
  }

  /// A [RangeFetcher] that reads byte ranges directly from a local file at
  /// [path].
  static RangeFetcher fileRangeFetcher(
    String path,
  ) => (int offset, int length, RangeWriter writer) async {
    if (offset < 0 || length < 0) {
      throw ArgumentError(
        'Byte range must be non-negative (offset: $offset, length: $length).',
      );
    }
    final file = await File(path).open();
    try {
      final fileLength = await file.length();
      if (offset > fileLength) {
        throw RangeError.range(offset, 0, fileLength, 'offset');
      }
      await file.setPosition(offset);
      var remaining = length < fileLength - offset
          ? length
          : fileLength - offset;
      while (remaining > 0) {
        final toRead = remaining < _chunkSize ? remaining : _chunkSize;
        final bytes = await file.read(toRead);
        if (bytes.isEmpty) break;
        writer.write(bytes);
        remaining -= bytes.length;
      }
    } finally {
      await file.close();
    }
  };

  static Future<_WorkerResult> _run({
    required _ModelSyncOp op,
    required String? localModelPath,
    required String? outputOrCacheDir,
    required String? modelId,
    required RangeFetcher remoteFetcher,
    required SyncOptions? options,
  }) async {
    final libs = LiteRtLmFfiClient.openOwnNativeLibraries();
    final bindings = LiteRtLmBindings(libs.lib);
    final bridgeCreate = libs.proxyLib
        .lookupFunction<
          _ModelSyncBridgeCreateNative,
          _ModelSyncBridgeCreateDart
        >('stream_proxy_model_sync_bridge_create');
    final bridgeComplete = libs.proxyLib
        .lookupFunction<
          _ModelSyncBridgeCompleteNative,
          _ModelSyncBridgeCompleteDart
        >('stream_proxy_model_sync_bridge_complete');
    final bridgeDestroy = libs.proxyLib
        .lookupFunction<
          _ModelSyncBridgeDestroyNative,
          _ModelSyncBridgeDestroyDart
        >('stream_proxy_model_sync_bridge_destroy');

    Object? lastFetcherError;
    StackTrace? lastFetcherStack;
    int? lastFetcherCode;

    late final NativeCallable<_ModelSyncDartListenerNative> listener;
    listener = NativeCallable<_ModelSyncDartListenerNative>.listener((
      int offset,
      int length,
      Pointer<Void> writerPtr,
      Pointer<Void> bridgePtr,
    ) {
      unawaited(() async {
        lastFetcherError = null;
        lastFetcherStack = null;
        lastFetcherCode = null;
        final writer = _NativeRangeWriter(
          bindings,
          writerPtr.cast<LiteRtLmModelSyncRangeWriter>(),
        );
        var status = liteRtLmStatusOk;
        try {
          await remoteFetcher(offset, length, writer);
        } on Object catch (e, st) {
          status = modelSyncStatusCodeForError(e);
          lastFetcherError = e;
          lastFetcherStack = st;
          lastFetcherCode = status;
          try {
            writer.setError('$e');
          } on Object catch (_) {}
        } finally {
          writer.close();
          bridgeComplete(bridgePtr, status);
        }
      }());
    });

    final outCallback = calloc<Pointer<Void>>();
    final Pointer<Void> bridge;
    final Pointer<Void> callback;
    try {
      bridge = bridgeCreate(listener.nativeFunction, outCallback);
      callback = outCallback.value;
    } finally {
      calloc.free(outCallback);
    }
    if (bridge == nullptr || callback == nullptr) {
      listener.close();
      throw StateError('stream_proxy_model_sync_bridge_create returned null.');
    }

    final threshold = options?.fullDownloadThreshold;
    final bridgeAddr = bridge.address;
    final callbackAddr = callback.address;
    try {
      final result =
          await _spawnModelSyncWorker(
            op: op,
            localModelPath: localModelPath,
            outputOrCacheDir: outputOrCacheDir,
            modelId: modelId,
            fullDownloadThreshold: threshold,
            callbackAddr: callbackAddr,
            bridgeAddr: bridgeAddr,
          ).onError<LiteRtLmCallException>(
            (e, st) => Error.throwWithStackTrace(
              LiteRtLmNativeException(e.toString()),
              st,
            ),
          );
      if (result.code != liteRtLmStatusOk) {
        if (lastFetcherError != null && lastFetcherCode == result.code) {
          final error = lastFetcherError!;
          Error.throwWithStackTrace(
            error is LiteRtLmCallException
                ? LiteRtLmNativeException(error.toString())
                : error,
            lastFetcherStack ?? StackTrace.current,
          );
        }
        final callName = switch (op) {
          _ModelSyncOp.plan => 'litert_lm_model_sync_plan_create_from_file',
          _ModelSyncOp.update => 'litert_lm_model_sync_update',
          _ModelSyncOp.cacheSync => 'litert_lm_model_sync_cache_sync',
        };
        throw LiteRtLmNativeException(
          LiteRtLmCallException(callName, result.code, result.error).toString(),
        );
      }
      return result;
    } finally {
      bridgeDestroy(bridge);
      listener.close();
    }
  }
}

// Runs in a top-level helper so the closure passed to `Isolate.run` does not
// capture `ModelSync._run`'s shared context (which holds `DynamicLibrary` and
// `LiteRtLmBindings`).
Future<_WorkerResult> _spawnModelSyncWorker({
  required _ModelSyncOp op,
  required String? localModelPath,
  required String? outputOrCacheDir,
  required String? modelId,
  required double? fullDownloadThreshold,
  required int callbackAddr,
  required int bridgeAddr,
}) => Isolate.run(
  () => _runOnWorker(
    op: op,
    localModelPath: localModelPath,
    outputOrCacheDir: outputOrCacheDir,
    modelId: modelId,
    fullDownloadThreshold: fullDownloadThreshold,
    callbackAddr: callbackAddr,
    bridgeAddr: bridgeAddr,
  ),
);

_WorkerResult _runOnWorker({
  required _ModelSyncOp op,
  required String? localModelPath,
  required String? outputOrCacheDir,
  required String? modelId,
  required double? fullDownloadThreshold,
  required int callbackAddr,
  required int bridgeAddr,
}) {
  final libs = LiteRtLmFfiClient.openOwnNativeLibraries();
  final b = LiteRtLmBindings(libs.lib);
  Pointer<LiteRtLmModelSyncOptions> optionsPtr = nullptr;
  try {
    if (fullDownloadThreshold != null) {
      final outOpts = calloc<Pointer<LiteRtLmModelSyncOptions>>();
      try {
        final code = b.litert_lm_model_sync_options_create(outOpts);
        if (code != liteRtLmStatusOk) {
          return (
            code: code,
            error: b.lastError(),
            plan: null,
            cachedPath: null,
          );
        }
        optionsPtr = outOpts.value;
      } finally {
        calloc.free(outOpts);
      }
      final setCode = b
          .litert_lm_model_sync_options_set_full_download_threshold(
            optionsPtr,
            fullDownloadThreshold,
          );
      if (setCode != liteRtLmStatusOk) {
        return (
          code: setCode,
          error: b.lastError(),
          plan: null,
          cachedPath: null,
        );
      }
    }

    final fetcher =
        Pointer<
          NativeFunction<LiteRtLmModelSyncRangeFetcherCallbackFunction>
        >.fromAddress(callbackAddr);
    final userData = Pointer<Void>.fromAddress(bridgeAddr);

    final localPtr = localModelPath != null
        ? localModelPath.toNativeUtf8()
        : nullptr;
    try {
      switch (op) {
        case _ModelSyncOp.plan:
          final outPlan = calloc<Pointer<LiteRtLmModelSyncPlan>>();
          try {
            b.litert_lm_clear_last_error();
            final code = b.litert_lm_model_sync_plan_create_from_file(
              localPtr.cast(),
              fetcher,
              userData,
              optionsPtr,
              outPlan,
            );
            if (code != liteRtLmStatusOk) {
              return (
                code: code,
                error: b.lastError(),
                plan: null,
                cachedPath: null,
              );
            }
            final planPtr = outPlan.value;
            try {
              final upToDateOut = calloc<Bool>();
              final dlOut = calloc<Uint64>();
              final reuseOut = calloc<Uint64>();
              final totalOut = calloc<Uint64>();
              final fmtOut = calloc<Pointer<Char>>();
              try {
                checkLiteRtLmStatus(
                  'litert_lm_model_sync_plan_is_up_to_date',
                  b.litert_lm_model_sync_plan_is_up_to_date(
                    planPtr,
                    upToDateOut,
                  ),
                  b.lastError,
                );
                checkLiteRtLmStatus(
                  'litert_lm_model_sync_plan_get_bytes_to_download',
                  b.litert_lm_model_sync_plan_get_bytes_to_download(
                    planPtr,
                    dlOut,
                  ),
                  b.lastError,
                );
                checkLiteRtLmStatus(
                  'litert_lm_model_sync_plan_get_bytes_to_reuse',
                  b.litert_lm_model_sync_plan_get_bytes_to_reuse(
                    planPtr,
                    reuseOut,
                  ),
                  b.lastError,
                );
                checkLiteRtLmStatus(
                  'litert_lm_model_sync_plan_get_total_remote_size',
                  b.litert_lm_model_sync_plan_get_total_remote_size(
                    planPtr,
                    totalOut,
                  ),
                  b.lastError,
                );
                checkLiteRtLmStatus(
                  'litert_lm_model_sync_plan_format',
                  b.litert_lm_model_sync_plan_format(planPtr, fmtOut),
                  b.lastError,
                );
                final formatted = fmtOut.value == nullptr
                    ? ''
                    : decodeLiteRtLmString(fmtOut.value, maxBytes: 1024 * 1024);
                return (
                  code: liteRtLmStatusOk,
                  error: null,
                  plan: SyncPlan(
                    isUpToDate: upToDateOut.value,
                    bytesToDownload: dlOut.value,
                    bytesToReuse: reuseOut.value,
                    totalRemoteSize: totalOut.value,
                    formatted: formatted,
                  ),
                  cachedPath: null,
                );
              } finally {
                calloc.free(upToDateOut);
                calloc.free(dlOut);
                calloc.free(reuseOut);
                calloc.free(totalOut);
                calloc.free(fmtOut);
              }
            } finally {
              b.litert_lm_model_sync_plan_delete(planPtr);
            }
          } finally {
            calloc.free(outPlan);
          }

        case _ModelSyncOp.update:
          final outputPtr = outputOrCacheDir!.toNativeUtf8();
          try {
            b.litert_lm_clear_last_error();
            final code = b.litert_lm_model_sync_update(
              localPtr.cast(),
              outputPtr.cast(),
              fetcher,
              userData,
              optionsPtr,
            );
            return (
              code: code,
              error: code == liteRtLmStatusOk ? null : b.lastError(),
              plan: null,
              cachedPath: null,
            );
          } finally {
            calloc.free(outputPtr);
          }

        case _ModelSyncOp.cacheSync:
          final cachePtr = outputOrCacheDir!.toNativeUtf8();
          final idPtr = modelId!.toNativeUtf8();
          final outResult = calloc<Pointer<LiteRtLmModelSyncResult>>();
          try {
            b.litert_lm_clear_last_error();
            final code = b.litert_lm_model_sync_cache_sync(
              cachePtr.cast(),
              idPtr.cast(),
              fetcher,
              userData,
              optionsPtr,
              outResult,
            );
            if (code != liteRtLmStatusOk) {
              return (
                code: code,
                error: b.lastError(),
                plan: null,
                cachedPath: null,
              );
            }
            final resultPtr = outResult.value;
            try {
              final pathOut = calloc<Pointer<Char>>();
              try {
                checkLiteRtLmStatus(
                  'litert_lm_model_sync_result_get_cached_path',
                  b.litert_lm_model_sync_result_get_cached_path(
                    resultPtr,
                    pathOut,
                  ),
                  b.lastError,
                );
                final cachedPath = pathOut.value == nullptr
                    ? ''
                    : decodeLiteRtLmString(pathOut.value);
                return (
                  code: liteRtLmStatusOk,
                  error: null,
                  plan: null,
                  cachedPath: cachedPath,
                );
              } finally {
                calloc.free(pathOut);
              }
            } finally {
              b.litert_lm_model_sync_result_delete(resultPtr);
            }
          } finally {
            calloc.free(cachePtr);
            calloc.free(idPtr);
            calloc.free(outResult);
          }
      }
    } finally {
      if (localPtr != nullptr) calloc.free(localPtr);
    }
  } finally {
    if (optionsPtr != nullptr) {
      b.litert_lm_model_sync_options_delete(optionsPtr);
    }
  }
}

final class _NativeRangeWriter implements RangeWriter {
  _NativeRangeWriter(this._bindings, this._writer);

  final LiteRtLmBindings _bindings;
  final Pointer<LiteRtLmModelSyncRangeWriter> _writer;
  bool _closed = false;

  @override
  void write(Uint8List data) {
    if (_closed) {
      throw StateError(
        'RangeWriter is only valid during its RangeFetcher callback.',
      );
    }
    if (data.isEmpty) return;
    var offset = 0;
    while (offset < data.length) {
      final count = (data.length - offset) < _chunkSize
          ? (data.length - offset)
          : _chunkSize;
      final buf = calloc<Uint8>(count);
      try {
        buf.asTypedList(count).setRange(0, count, data, offset);
        final code = _bindings.litert_lm_model_sync_range_writer_write(
          _writer,
          buf.cast(),
          count,
        );
        if (code != liteRtLmStatusOk) {
          throw LiteRtLmCallException(
            'litert_lm_model_sync_range_writer_write',
            code,
            _bindings.lastError(),
          );
        }
      } finally {
        calloc.free(buf);
      }
      offset += count;
    }
  }

  void setError(String message) {
    if (_closed) return;
    final ptr = message.toNativeUtf8();
    try {
      _bindings.litert_lm_model_sync_range_writer_set_error(
        _writer,
        ptr.cast(),
      );
    } finally {
      calloc.free(ptr);
    }
  }

  void close() {
    _closed = true;
  }
}

/// Maps a Dart error from a [RangeFetcher] to a canonical `LiteRtLmStatusCode`.
///
/// Preserves `UNAVAILABLE` (14) and `DEADLINE_EXCEEDED` (4) so
/// `ModelSync.cacheSync` falls back to an existing valid cached model offline.
@visibleForTesting
int modelSyncStatusCodeForError(Object error) => switch (error) {
  TimeoutException() => _kStatusDeadlineExceeded,
  SocketException() ||
  HttpException() ||
  TlsException() ||
  HandshakeException() => _kStatusUnavailable,
  HttpRangeStatusException(statusCode: 404 || 410) => _kStatusNotFound,
  HttpRangeStatusException(statusCode: 401) => _kStatusUnauthenticated,
  HttpRangeStatusException(statusCode: 403) => _kStatusPermissionDenied,
  HttpRangeStatusException(statusCode: 408) => _kStatusDeadlineExceeded,
  HttpRangeStatusException(statusCode: 416) => _kStatusOutOfRange,
  HttpRangeStatusException(statusCode: 429) => _kStatusResourceExhausted,
  HttpRangeStatusException(:final statusCode)
      when statusCode >= 500 && statusCode < 600 =>
    _kStatusUnavailable,
  HttpRangeStatusException() => _kStatusInternal,
  LiteRtLmCallException(:final code) => code != 0 ? code : _kStatusInternal,
  RangeError() => _kStatusOutOfRange,
  FormatException() || ArgumentError() => _kStatusInvalidArgument,
  PathNotFoundException() => _kStatusNotFound,
  _ => _kStatusInternal,
};

bool _isRedirect(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;

bool _sameOrigin(Uri a, Uri b) =>
    a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    a.port == b.port;
