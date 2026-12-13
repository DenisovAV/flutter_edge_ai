/// Web-platform service factory.
/// This file is only compiled on web platform.
/// Uses dart:js_interop for browser-based downloads.
library;

import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/web_storage_mode.dart';
import '../../handlers/network_source_handler.dart';
import '../../lifecycle/lifecycle_lane.dart';
import '../../model_management/v2/v2_storage.dart';
import '../../services/asset_loader.dart';
import '../../services/model_repository.dart';
import '../../model_management/cancel_token.dart';
import '../../services/remote_size_probe.dart';
import '../../infrastructure/web_download_service.dart';
import '../../model_management/web_stored_bytes.dart'
    show deleteCacheEntryUnlessKept;
import '../../infrastructure/web_file_system_service.dart';
import '../../infrastructure/web_js_interop.dart';
import '../../infrastructure/blob_url_manager.dart';
import '../../infrastructure/web_cache_service.dart';
import '../../infrastructure/web_cache_interop_stub.dart'
    if (dart.library.js_interop) '../../infrastructure/web_cache_interop.dart';
import '../../infrastructure/web_opfs_interop_stub.dart'
    if (dart.library.js_interop) '../../infrastructure/web_opfs_service.dart';
import '../../services/completed_downloads.dart';
import '../../services/download_service.dart';
import '../../services/file_system_service.dart';

/// Creates the default DownloadService for web platform
///
/// Web platform uses WebDownloadService with authenticated fetch
/// support via WebJsInterop, blob URL management, and Cache API
/// or OPFS for persistent model storage.
///
/// The [fileSystem] parameter is required on web platform (must be WebFileSystemService).
/// The [webStorageMode] parameter controls storage strategy:
/// - cacheApi: Cache API with Blob URLs (for models <2GB)
/// - streaming: OPFS with streaming (for models >2GB)
/// - none: No caching (ephemeral)
/// The [prefs] parameter must be pre-initialized SharedPreferences instance.
DownloadService createDownloadService(
  FileSystemService fileSystem,
  WebStorageMode webStorageMode,
  SharedPreferences prefs,
) {
  // Cast to WebFileSystemService (guaranteed by ServiceRegistry validation)
  final webFs = fileSystem as WebFileSystemService;

  final jsInteropInstance = WebJsInterop();
  final blobManager = BlobUrlManager(jsInteropInstance, webFs);

  // Link cleanup callback
  webFs.setOnBlobUrlRemoved(blobManager.cleanupByUrl);

  // Create WebCacheService with pre-initialized SharedPreferences
  // enableCache is true for both cacheApi and streaming modes
  final enableCache = webStorageMode != WebStorageMode.none;
  final cacheService = WebCacheService(
    WebCacheInterop(),
    prefs,
    webFs,
    enableCache: enableCache,
    deleteUnlessKept: deleteCacheEntryUnlessKept,
  );

  // Create OPFS service for streaming mode
  final opfsService = webStorageMode == WebStorageMode.streaming
      ? WebOPFSService.fromWindow()
      : null;

  return WebDownloadService(
    webFs,
    jsInteropInstance,
    blobManager,
    cacheService,
    opfsService: opfsService,
    webStorageMode: webStorageMode,
  );
}

/// The web asks no size before a download (a cross-origin HEAD would need the
/// host's CORS for its headers): a byte-weighted `withProgress` there counts
/// a file by its `expectedSize` (every catalog install has one), else every
/// file the same.
RemoteSizeProbe createRemoteSizeProbe() => const _NoRemoteSizes();

final class _NoRemoteSizes implements RemoteSizeProbe {
  const _NoRemoteSizes();

  @override
  Future<int?> sizeOf(
    String url, {
    String? token,
    CancelToken? cancelToken,
  }) async => null;
}

/// A web download cannot outlive the page: nothing finishes while the app is
/// closed (#873).
CompletedDownloads? createCompletedDownloads() => null;

/// No install storage v2 on the web in this release (D6).
V2Storage? createV2Storage({
  required ModelRepository legacy,
  required LifecycleLane lane,
  required NetworkSourceHandler network,
  required AssetLoader assetLoader,
  required FileSystemService fileSystem,
  required bool coreDownloader,
}) => null;
