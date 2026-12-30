import 'dart:async';

import 'package:flutter_edge_ai/src/infrastructure/web_cache_interop_stub.dart';

/// Stub implementation for non-web platforms
class WebCacheService {
  WebCacheService(
    dynamic cacheInterop,
    dynamic prefs,
    dynamic fileSystem, {
    bool enableCache = true,
  }) {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<bool> isCached(String url) {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<String?> getCachedBlobUrl(String url) {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<void> cacheModel(String url, WebModelBody data) {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<void> clearCache() {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<bool> requestPersistentStorage() {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<StorageQuota> getStorageQuota() {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<List<String>> getCachedUrls() {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Stream<int> getOrCacheAndRegisterWithProgress({
    required String cacheKey,
    required Future<WebModelBody> Function(void Function(double) onProgress)
    loader,
    required String targetPath,
    bool lookUp = true,
  }) {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  Future<String> getOrCacheAndRegister({
    required String cacheKey,
    required Future<WebModelBody> Function() loader,
    required String targetPath,
  }) {
    throw UnsupportedError('WebCacheService is only available on web platform');
  }

  bool get enableCache => throw UnsupportedError(
    'WebCacheService is only available on web platform',
  );
}
