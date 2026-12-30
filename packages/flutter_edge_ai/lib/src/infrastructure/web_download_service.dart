import 'dart:async';

import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

import 'dart:js_interop';

import 'package:flutter_edge_ai/src/domain/download_exception.dart';
import 'package:flutter_edge_ai/src/domain/download_error.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_js_interop.dart';
import 'package:flutter_edge_ai/src/infrastructure/blob_url_manager.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_opfs_interop_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_opfs_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/model_management/web_location.dart';

/// JavaScript AbortController for cancelling fetch requests
@JS('AbortController')
extension type JSAbortController._(JSObject _) implements JSObject {
  external factory JSAbortController();
  external JSObject get signal;
  external void abort();
}

/// Web implementation of DownloadService
///
/// Supports multiple storage modes:
/// - cacheApi: Cache API with Blob URLs (for models <2GB)
/// - streaming: OPFS with streaming (for models >2GB)
/// - none: No caching (ephemeral)
///
/// Features:
/// - URL registration (cacheApi/none modes)
/// - OPFS streaming download (streaming mode)
/// - Progress tracking for all modes
/// - Authentication token support
///
/// Design rationale:
/// - Cache API mode: Fast for small models, browser handles caching
/// - Streaming mode: Bypasses ArrayBuffer limits for large models
/// - OPFS provides persistent storage with streaming support
///
/// Platform: Web only
class WebDownloadService implements DownloadService {
  final WebFileSystemService _fileSystem;
  final WebJsInterop _jsInterop;
  final BlobUrlManager _blobUrlManager;
  final WebCacheService cacheService;
  final WebOPFSService? opfsService;
  final WebStorageMode webStorageMode;

  WebDownloadService(
    this._fileSystem,
    this._jsInterop,
    this._blobUrlManager,
    this.cacheService, {
    this.opfsService,
    this.webStorageMode = WebStorageMode.cacheApi,
  });

  @override
  Future<void> download(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async {
    // Delegate to downloadWithProgress, ignore progress events
    await for (final _ in downloadWithProgress(
      url,
      targetPath,
      token: token,
      cancelToken: cancelToken,
    )) {
      // Ignore progress updates
    }
  }

  /// Where [downloadWithProgress] of [url] to [targetPath] stores the
  /// bytes, as its record keeps it (B124): the OPFS file when it streams,
  /// else what the cache service stores. The branch below decides by the
  /// same test.
  String locationOf(String url, String targetPath) => _streams
      ? WebOpfsLocation(opfsFileNameOf(targetPath)).encode()
      : cacheService.locationOf(UrlUtils.normalizeUrl(url));

  bool get _streams =>
      webStorageMode == WebStorageMode.streaming && opfsService != null;

  @override
  Stream<int> downloadWithProgress(
    String url,
    String targetPath, {
    String? token,
    int maxRetries = 10,
    CancelToken? cancelToken,
    bool? foreground, // Ignored on web - no foreground service concept
  }) async* {
    // Check cancellation before starting
    cancelToken?.throwIfCancelled();

    // STREAMING MODE: Use OPFS for large models (the test [locationOf]
    // records the location by).
    if (_streams) {
      yield* _downloadToOPFS(
        url,
        targetPath,
        token: token,
        cancelToken: cancelToken,
      );
      return;
    }
    if (webStorageMode == WebStorageMode.streaming) {
      edgeAiLog('[WARNING] OPFS not available, falling back to cacheApi mode');
      edgeAiLog(
        '[WARNING] Large models (>2GB) may fail with ArrayBuffer limit',
      );
      edgeAiLog(
        '[WARNING] Use a browser that supports OPFS (Chrome 86+, Edge 86+, Safari 15.2+)',
      );
    }

    // CACHE API / NONE MODES: Use blob URLs
    yield* _downloadToCache(
      url,
      targetPath,
      token: token,
      cancelToken: cancelToken,
    );
  }

  /// Download to cache (Cache API or None mode)
  Stream<int> _downloadToCache(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async* {
    // Normalize URL for cache lookup
    final normalizedUrl = UrlUtils.normalizeUrl(url);

    // Check cache first (works for both public and private models). In
    // `WebStorageMode.none` a model is downloaded on every load, as that mode
    // promises, even when an earlier cacheApi install left an entry.
    final cachedBlobUrl = cacheService.enableCache
        ? await cacheService.getCachedBlobUrl(normalizedUrl)
        : null;
    if (cachedBlobUrl != null) {
      // Reading a large entry takes seconds: a cancel during it is a cancel.
      if (cancelToken?.isCancelled ?? false) {
        _blobUrlManager.cleanupByUrl(cachedBlobUrl);
        cancelToken!.throwIfCancelled();
      }
      edgeAiLog('✅ Model found in cache (skipping download): $url');

      // Register cached blob URL
      _fileSystem.registerUrl(targetPath, cachedBlobUrl);
      _blobUrlManager.track(targetPath, cachedBlobUrl);

      // Simulate instant progress
      yield 100;
      return;
    }

    // Not in cache - proceed with download
    edgeAiLog('📥 Model not in cache, downloading: $url');

    if (token == null) {
      // PUBLIC PATH: Download and cache
      yield* _downloadPublic(url, normalizedUrl, targetPath, cancelToken);
    } else {
      // PRIVATE PATH: Fetch with auth
      edgeAiLog(
        'WebDownloadService: Starting authenticated download for $targetPath',
      );

      yield* _downloadWithAuth(
        url,
        normalizedUrl,
        targetPath,
        token,
        cancelToken,
      );
    }
  }

  /// Download to OPFS (streaming mode for large models >2GB)
  ///
  /// Uses AbortController for proper cancellation of fetch requests.
  Stream<int> _downloadToOPFS(
    String url,
    String targetPath, {
    String? token,
    CancelToken? cancelToken,
  }) async* {
    StreamController<int>? streamController;
    JSAbortController? abortController;

    // The record's name, flattened for the OPFS root.
    final opfsName = opfsFileNameOf(targetPath);
    try {
      cancelToken?.throwIfCancelled();

      edgeAiLog('[WebDownloadService] 🚀 OPFS streaming download: $targetPath');

      // Check if already in OPFS
      final isAlreadyCached = await opfsService!.isModelCached(opfsName);
      // ignore: dead_code
      if (isAlreadyCached) {
        edgeAiLog('[WebDownloadService] ✅ Model already in OPFS: $targetPath');

        // Register as OPFS file (special marker for getStreamReader)
        _fileSystem.registerUrl(targetPath, 'opfs://$opfsName');

        yield 100;
        return;
      }

      // Create AbortController for cancellation support
      abortController = JSAbortController();

      // Download to OPFS with progress tracking
      streamController = StreamController<int>();

      // Start download in background with abort signal
      // ignore: receiver_of_type_never
      opfsService!
          .downloadToOPFS(
            url,
            opfsName,
            authToken: token,
            onProgress: (percentage) {
              if (streamController != null && !streamController.isClosed) {
                streamController.add(percentage);
              }
            },
            abortSignal: abortController.signal,
          )
          .then((_) {
            edgeAiLog(
              '[WebDownloadService] ✅ OPFS download complete: $targetPath',
            );

            // Register as OPFS file
            _fileSystem.registerUrl(targetPath, 'opfs://$opfsName');

            if (streamController != null && !streamController.isClosed) {
              streamController.close();
            }
          })
          .catchError((error) {
            edgeAiLog('[WebDownloadService] ❌ OPFS download failed: $error');
            if (streamController != null && !streamController.isClosed) {
              streamController.addError(error);
              streamController.close();
            }
          });

      // Yield progress events
      await for (final progress in streamController.stream) {
        cancelToken?.throwIfCancelled();
        yield progress;
      }
    } on DownloadCancelledException {
      // Abort the JS fetch request
      abortController?.abort();
      edgeAiLog('[WebDownloadService] 🛑 OPFS download cancelled: $targetPath');
      rethrow;
    } catch (e) {
      edgeAiLog('[WebDownloadService] ❌ OPFS download error: $e');
      throw DownloadException(
        DownloadError.unknown('Failed to download to OPFS: $e'),
      );
    } finally {
      // Cleanup StreamController
      if (streamController != null && !streamController.isClosed) {
        streamController.close();
      }
    }
  }

  /// A cancel that lands after the body was read (while the cache stores it
  /// or its blob URL is made) aborts nothing: the install registered the
  /// model. Undo that, putting back the URL [targetPath] had before
  /// ([previousUrl]: a model this install was replacing), and report the
  /// cancel.
  Future<void> _unregisterIfCancelled(
    String targetPath,
    String? previousUrl,
    CancelToken? cancelToken,
  ) async {
    if (!(cancelToken?.isCancelled ?? false)) return;
    final url = _fileSystem.getUrl(targetPath);
    if (url != previousUrl) {
      if (previousUrl != null) {
        _fileSystem.registerUrl(targetPath, previousUrl);
      } else {
        await _fileSystem.deleteFile(targetPath);
      }
      if (url != null) _blobUrlManager.cleanupByUrl(url);
    }
    cancelToken!.throwIfCancelled();
  }

  /// Download public model (no auth) and cache
  Stream<int> _downloadPublic(
    String url,
    String normalizedUrl,
    String targetPath,
    CancelToken? cancelToken,
  ) async* {
    try {
      cancelToken?.throwIfCancelled();

      final previousUrl = _fileSystem.getUrl(targetPath);

      // Use unified caching helper with progress
      yield* cacheService.getOrCacheAndRegisterWithProgress(
        cacheKey: normalizedUrl,
        loader: (onProgress) async {
          cancelToken?.throwIfCancelled();

          edgeAiLog('[WebDownloadService] 📥 Downloading public model: $url');

          // The cache reads the body; progress comes as it does.
          return _jsInterop.fetchBody(
            url,
            onProgress: onProgress,
            cancelled: cancelToken?.whenCancelled,
          );
        },
        targetPath: targetPath,
        lookUp: false,
      );
      await _unregisterIfCancelled(targetPath, previousUrl, cancelToken);

      // Track blob URL for cleanup (works with or without cache)
      final blobUrl = _fileSystem.getUrl(targetPath);
      if (blobUrl != null) {
        _blobUrlManager.track(targetPath, blobUrl);
      }

      edgeAiLog('[WebDownloadService] ✅ Public model downloaded and cached');
    } on DownloadCancelledException {
      rethrow;
    } catch (e, st) {
      // A cancel aborts the fetch; the reader then fails with an AbortError.
      if (cancelToken?.isCancelled ?? false) {
        throw DownloadCancelledException('Download cancelled: $url', st);
      }
      edgeAiLog('[WebDownloadService] ❌ Public download failed: $e');
      throw DownloadException(
        DownloadError.unknown('Failed to download public model: $e'),
      );
    }
  }

  Stream<int> _downloadWithAuth(
    String url,
    String normalizedUrl,
    String targetPath,
    String authToken,
    CancelToken? cancelToken,
  ) async* {
    try {
      cancelToken?.throwIfCancelled();

      edgeAiLog(
        'WebDownloadService: Starting authenticated download for $targetPath',
      );

      final previousUrl = _fileSystem.getUrl(targetPath);

      // Use unified caching helper with auth download
      yield* cacheService.getOrCacheAndRegisterWithProgress(
        cacheKey: normalizedUrl,
        loader: (onProgress) async {
          cancelToken?.throwIfCancelled();

          edgeAiLog(
            '[WebDownloadService] 📥 Downloading authenticated model: $url',
          );

          return _jsInterop.fetchBody(
            url,
            authToken: authToken,
            onProgress: onProgress, // Pass progress callback directly
            cancelled: cancelToken?.whenCancelled,
          );
        },
        targetPath: targetPath,
        lookUp: false,
      );
      await _unregisterIfCancelled(targetPath, previousUrl, cancelToken);

      // Track blob URL for cleanup (works with or without cache)
      final blobUrl = _fileSystem.getUrl(targetPath);
      if (blobUrl != null) {
        _blobUrlManager.track(targetPath, blobUrl);
      }

      edgeAiLog(
        '[WebDownloadService] ✅ Authenticated model downloaded and cached',
      );
    } on DownloadCancelledException {
      edgeAiLog('WebDownloadService: Download cancelled for $targetPath');
      rethrow;
    } catch (e, st) {
      // A cancel aborts the fetch; the reader then fails with an AbortError.
      if (cancelToken?.isCancelled ?? false) {
        throw DownloadCancelledException('Download cancelled: $url', st);
      }
      edgeAiLog('[WebDownloadService] ❌ Authenticated download failed: $e');
      throw DownloadException(
        DownloadError.unknown('Failed to download authenticated model: $e'),
      );
    }
  }
}
