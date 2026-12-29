/// Web cache service for persistent model storage
///
/// Provides persistent caching using browser Cache API.
/// Models cached here survive browser restarts.
///
/// Features:
/// - Cache API for binary data storage (no serialization needed)
/// - SharedPreferences for metadata (URLs, sizes, timestamps)
/// - Blob URL creation on-demand
/// - URL normalization (same URL = same cache entry)
/// - Storage quota management
/// - Persistent storage support
library;

import 'package:flutter_edge_ai/src/model_management/web_location.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_edge_ai/src/domain/cache_metadata.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_interop_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_cache_interop.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

/// Web cache service
///
/// Coordinates caching using:
/// - Cache API: Binary model data storage
/// - SharedPreferences: Metadata storage
/// - Blob URLs: Created on-demand from cached data
class WebCacheService {
  /// Cache name for models
  static const String cacheName = 'flutter_gemma_models';

  /// Maximum cache age before cleanup (30 days)
  static const Duration maxCacheAge = Duration(days: 30);

  final WebCacheInterop _cacheInterop;
  final SharedPreferences _prefs;
  final WebFileSystemService _fileSystem;
  final bool enableCache;

  /// Deletes an old entry ([_cleanupOldEntries]) only when nothing keeps
  /// it: runs the delete it is given unless an install record this tab has
  /// read names the entry (a later release's record and an active model's
  /// file included; any record whose location this release cannot read keeps
  /// every entry), or an install stores it now, and says whether it ran (PR
  /// W; the web service factory passes `deleteCacheEntryUnlessKept`).
  /// Without it, every old entry goes.
  final Future<bool> Function(String cacheKey, Future<void> Function() delete)?
  _deleteUnlessKept;

  WebCacheService(
    this._cacheInterop,
    this._prefs,
    this._fileSystem, {
    this.enableCache = true,
    this._deleteUnlessKept,
  });

  /// Check if a URL is cached
  ///
  /// Uses URL normalization to ensure same URL = same cache entry.
  /// Returns true if model exists in Cache API.
  Future<bool> isCached(String url) async {
    try {
      final normalizedUrl = UrlUtils.normalizeUrl(url);
      final cached = await _cacheInterop.has(cacheName, normalizedUrl);

      if (kDebugMode) {
        edgeAiLog(
          '[WebCacheService] 🔍 isCached($url) -> $cached (normalized: $normalizedUrl)',
        );
      }

      return cached;
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ isCached failed for $url: $e');
      return false;
    }
  }

  /// Get cached blob URL
  ///
  /// Returns blob URL created from cached data.
  /// Returns null if not cached or error.
  Future<String?> getCachedBlobUrl(String url) async {
    try {
      final normalizedUrl = UrlUtils.normalizeUrl(url);

      if (kDebugMode) {
        edgeAiLog(
          'WebCacheService: getCachedBlobUrl($url) normalized: $normalizedUrl',
        );
      }

      // Check cache first
      final cached = await _cacheInterop.has(cacheName, normalizedUrl);
      if (!cached) {
        if (kDebugMode) {
          edgeAiLog('[WebCacheService] ⚠️  Not cached: $normalizedUrl');
        }
        return null;
      }

      // Get blob URL from cache
      final blobUrl = await _cacheInterop.getBlobUrl(cacheName, normalizedUrl);

      if (blobUrl == null) {
        edgeAiLog(
          '[WebCacheService] ❌ Failed to create blob URL for $normalizedUrl',
        );
        // Cache corrupted? Delete metadata
        await _deleteMetadata(url);
        return null;
      }

      if (kDebugMode) {
        edgeAiLog('[WebCacheService] ✅ Created blob URL: $blobUrl');
      }

      return blobUrl;
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ getCachedBlobUrl failed for $url: $e');
      return null;
    }
  }

  /// Cache a model
  ///
  /// Stores [data] in Cache API, reading it to its end, and metadata in
  /// SharedPreferences. Uses URL normalization.
  ///
  /// Throws if storage quota exceeded or other error. Over quota, entries
  /// older than [maxCacheAge] are deleted and the put retried, but only for a
  /// body that can be read again; a download (read once) gets the error.
  Future<void> cacheModel(String url, WebModelBody data) async {
    try {
      final normalizedUrl = UrlUtils.normalizeUrl(url);

      if (kDebugMode) {
        edgeAiLog(
          'WebCacheService: cacheModel($url) normalized: $normalizedUrl',
        );
      }

      // Store in Cache API
      await _cacheInterop.put(cacheName, normalizedUrl, data);

      // Store metadata
      await _saveMetadata(
        CacheMetadata(
          url: url,
          sizeInBytes: data.size,
          timestamp: DateTime.now(),
          cacheKey: normalizedUrl,
        ),
      );

      if (kDebugMode) {
        edgeAiLog('[WebCacheService] ✅ Successfully cached $url');
      }
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ cacheModel failed for $url: $e');

      // Handle QuotaExceededError
      if (e.toString().toLowerCase().contains('quota')) {
        edgeAiLog(
          '[WebCacheService] ⚠️  Storage quota exceeded, attempting cleanup',
        );
        // A download is read once: it cannot be retried, so old entries are
        // kept rather than deleted for nothing; the error goes to the caller.
        if (data.replayable) {
          await _cleanupOldEntries();
          try {
            final normalizedUrl = UrlUtils.normalizeUrl(url);
            await _cacheInterop.put(cacheName, normalizedUrl, data);
            await _saveMetadata(
              CacheMetadata(
                url: url,
                sizeInBytes: data.size,
                timestamp: DateTime.now(),
                cacheKey: normalizedUrl,
              ),
            );
            edgeAiLog('[WebCacheService] ✅ Cached after cleanup: $url');
            return;
          } catch (retryError) {
            edgeAiLog('[WebCacheService] ❌ Retry failed: $retryError');
          }
        }
      }

      rethrow;
    }
  }

  /// Where an install through this service stores the bytes of
  /// [cacheKey], as its record keeps it (B124): its entry in [cacheName],
  /// or nothing when caching is off.
  String locationOf(String cacheKey) => enableCache
      ? WebCacheLocation(cacheName, cacheKey).encode()
      : const WebNoLocation().encode();

  /// Deletes the entry stored under [cacheKey] (the key the install passed to
  /// [getOrCacheAndRegisterWithProgress]) and its metadata. No entry is no
  /// error. A Cache API failure throws, and so does an entry still there
  /// afterwards ([StateError]), so an uninstall that calls this before it
  /// deletes its record can be retried. Returns whether there was an entry.
  Future<bool> deleteEntry(String cacheKey) async {
    final normalizedUrl = UrlUtils.normalizeUrl(cacheKey);
    final existed = await _cacheInterop.hasStrict(cacheName, normalizedUrl);
    if (existed) {
      await _cacheInterop.deleteStrict(cacheName, normalizedUrl);
      if (await _cacheInterop.hasStrict(cacheName, normalizedUrl)) {
        throw StateError(
          'The cached copy of $cacheKey could not be deleted from the '
          'browser cache.',
        );
      }
    }
    await _deleteMetadata(cacheKey);
    if (normalizedUrl != cacheKey) await _deleteMetadata(normalizedUrl);
    return existed;
  }

  /// Clear all cache
  ///
  /// Deletes entire cache and all metadata.
  Future<void> clearCache() async {
    try {
      if (kDebugMode) {
        edgeAiLog('[WebCacheService] 🗑️ Clearing cache');
      }

      // Delete Cache API
      await _cacheInterop.deleteCache(cacheName);

      // Delete all metadata
      final prefs = _prefs;
      final keys = prefs.getKeys();
      for (final key in keys) {
        if (key.startsWith(PreferencesKeys.webCacheMetadataPrefix)) {
          await prefs.remove(key);
        }
      }

      if (kDebugMode) {
        edgeAiLog('[WebCacheService] ✅ Cache cleared');
      }
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ clearCache failed: $e');
      rethrow;
    }
  }

  /// Request persistent storage
  ///
  /// Requests browser to persist cache across sessions.
  /// Returns true if granted.
  Future<bool> requestPersistentStorage() async {
    try {
      final granted = await _cacheInterop.requestPersistentStorage();

      if (kDebugMode) {
        edgeAiLog(
          '[WebCacheService] ${granted ? "✅" : "⚠️ "} Persistent storage ${granted ? "granted" : "denied"}',
        );
      }

      // Save grant status
      final prefs = _prefs;
      await prefs.setBool(PreferencesKeys.webCachePersistentGranted, granted);

      return granted;
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ requestPersistentStorage failed: $e');
      return false;
    }
  }

  /// Get storage quota information
  ///
  /// Returns current usage and quota in bytes.
  Future<StorageQuota> getStorageQuota() async {
    try {
      final quota = await _cacheInterop.getStorageQuota();

      if (kDebugMode) {
        edgeAiLog('[WebCacheService] 📊 Storage quota: $quota');
      }

      return quota;
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ getStorageQuota failed: $e');
      return StorageQuota(0, 0);
    }
  }

  /// Forgets the metadata of the entry cached for [url] (the start clean-up
  /// deletes the entry under the browser's spelling of its key, which is not
  /// the spelling its metadata is stored under).
  Future<void> forgetMetadata(String url) => _deleteMetadata(url);

  /// Get all cached URLs
  Future<List<String>> getCachedUrls() async {
    try {
      final urls = await _cacheInterop.getAllKeys(cacheName);

      if (kDebugMode) {
        edgeAiLog('[WebCacheService] 🔍 Found ${urls.length} cached URLs');
      }

      return urls;
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ getCachedUrls failed: $e');
      return [];
    }
  }

  // === Private Helpers ===

  /// Get metadata key for URL
  String _getMetadataKey(String url) {
    final hash = url.hashCode.abs();
    return '${PreferencesKeys.webCacheMetadataPrefix}$hash';
  }

  /// Save metadata to SharedPreferences
  Future<void> _saveMetadata(CacheMetadata metadata) async {
    try {
      final prefs = _prefs;
      final key = _getMetadataKey(metadata.url);
      final json = jsonEncode(metadata.toJson());
      await prefs.setString(key, json);

      if (kDebugMode) {
        edgeAiLog('[WebCacheService] 💾 Saved metadata for ${metadata.url}');
      }
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ _saveMetadata failed: $e');
    }
  }

  /// Delete metadata for URL
  Future<void> _deleteMetadata(String url) async {
    try {
      final prefs = _prefs;
      final key = _getMetadataKey(url);
      await prefs.remove(key);

      if (kDebugMode) {
        edgeAiLog('[WebCacheService] 🗑️ Deleted metadata for $url');
      }
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ _deleteMetadata failed: $e');
    }
  }

  /// Get all metadata entries
  Future<List<CacheMetadata>> _getAllMetadata() async {
    try {
      final prefs = _prefs;
      final keys = prefs.getKeys();
      final metadataList = <CacheMetadata>[];

      for (final key in keys) {
        if (key.startsWith(PreferencesKeys.webCacheMetadataPrefix)) {
          final jsonString = prefs.getString(key);
          if (jsonString != null) {
            try {
              final json = jsonDecode(jsonString) as Map<String, dynamic>;
              final metadata = CacheMetadata.fromJson(json);
              metadataList.add(metadata);
            } catch (e) {
              edgeAiLog('[WebCacheService] ❌ Failed to parse metadata: $e');
              // Invalid metadata - delete it
              await prefs.remove(key);
            }
          }
        }
      }

      return metadataList;
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ _getAllMetadata failed: $e');
      return [];
    }
  }

  /// Cleanup old cache entries
  ///
  /// Deletes entries older than maxCacheAge, unless something keeps them
  /// ([_deleteUnlessKept]).
  Future<void> _cleanupOldEntries() async {
    try {
      if (kDebugMode) {
        edgeAiLog('[WebCacheService] 🗑️ Running cleanup');
      }

      final now = DateTime.now();
      final metadata = await _getAllMetadata();

      // Sort by timestamp (oldest first)
      metadata.sort((a, b) => a.timestamp.compareTo(b.timestamp));

      int deletedCount = 0;

      for (final meta in metadata) {
        final age = now.difference(meta.timestamp);

        if (age > maxCacheAge) {
          Future<void> delete() async {
            await _cacheInterop.deleteStrict(cacheName, meta.cacheKey);
            await _deleteMetadata(meta.url);
          }

          // An entry a record this tab has read names stays, however old, and
          // so does one an install stores now (PR W).
          final keep = _deleteUnlessKept;
          if (keep != null) {
            if (!await keep(meta.cacheKey, delete)) continue;
          } else {
            await delete();
          }

          deletedCount++;

          if (kDebugMode) {
            edgeAiLog(
              '[WebCacheService] 🗑️ Deleted old entry: ${meta.url} (age: ${age.inDays} days)',
            );
          }
        }
      }

      if (kDebugMode) {
        edgeAiLog(
          '[WebCacheService] ✅ Cleanup complete, deleted $deletedCount entries',
        );
      }

      // Update last cleanup timestamp
      final prefs = _prefs;
      await prefs.setInt(
        PreferencesKeys.webCacheLastCleanup,
        now.millisecondsSinceEpoch,
      );
    } catch (e) {
      edgeAiLog('[WebCacheService] ❌ _cleanupOldEntries failed: $e');
    }
  }

  /// Universal caching wrapper with progress tracking (stream version)
  ///
  /// Checks cache first (if enabled), loads if needed, caches (if enabled),
  /// creates blob URL, registers in file system.
  /// Yields progress as int percentage (0-100).
  ///
  /// [cacheKey] - Key for Cache API storage
  /// [loader] - Async function that opens the data and reports progress via
  /// callback. It returns a [WebModelBody], which the Cache API (or a `Blob`
  /// without the cache) reads to its end, so a download streams into the
  /// cache and its bytes never reach a Dart typed array.
  /// [targetPath] - Path to register in WebFileSystemService
  ///
  /// An empty body is refused with [StateError] (and not left in the cache).
  ///
  /// [lookUp] false skips the cache lookup, for a caller that has just made
  /// it ([WebDownloadService]).
  ///
  /// Returns: Stream of progress percentages (0-100)
  Stream<int> getOrCacheAndRegisterWithProgress({
    required String cacheKey,
    required Future<WebModelBody> Function(void Function(double) onProgress)
    loader,
    required String targetPath,
    bool lookUp = true,
  }) async* {
    try {
      // 1. Check cache first (only if caching enabled and the caller has not
      // just looked: each lookup reads the whole entry).
      if (enableCache && lookUp) {
        final cachedBlobUrl = await getCachedBlobUrl(cacheKey);
        if (cachedBlobUrl != null) {
          edgeAiLog('[WebCacheService] ✅ Found in cache: $cacheKey');
          _fileSystem.registerUrl(targetPath, cachedBlobUrl);
          yield 100; // Instant completion
          return;
        }
      }

      // 2. Load data with progress tracking
      edgeAiLog(
        '[WebCacheService] 📥 Loading: $cacheKey (cache: ${enableCache ? "enabled" : "disabled"})',
      );

      WebModelBody? opened;
      var cancelled = false;
      final controller = StreamController<int>(
        // The listener left (the install was cancelled): stop the download
        // rather than finish it into the cache and an unregistered blob URL.
        onCancel: () {
          cancelled = true;
          opened?.abort();
        },
      );
      String? blobUrl;
      var lastPercent = -1;

      // Open the body, then read it into the cache or a Blob, in the
      // background: the body reports progress while it is read.
      () async {
            final body = await loader((progress) {
              final percent = (progress * 100).clamp(0, 99).toInt();
              // One event per percent, not per network chunk.
              if (percent != lastPercent && !controller.isClosed) {
                lastPercent = percent;
                controller.add(percent);
              }
            });
            opened = body;
            if (cancelled) body.abort();
            if (enableCache) {
              await cacheModel(cacheKey, body);
              if (body.size == 0) {
                final deleted = await _cacheInterop.delete(
                  cacheName,
                  UrlUtils.normalizeUrl(cacheKey),
                );
                await _deleteMetadata(cacheKey);
                throw StateError(
                  deleted
                      ? _emptyBody(cacheKey)
                      : '${_emptyBody(cacheKey)} Its empty cache entry could '
                            'not be deleted; clear the cache before retrying.',
                );
              }
              if (cancelled) return;
              blobUrl = await getCachedBlobUrl(cacheKey);
              if (blobUrl == null) {
                throw Exception('Failed to create blob URL for: $cacheKey');
              }
            } else {
              // Temporary blob URL without caching
              final url = await _cacheInterop.createBlobUrl(body);
              if (cancelled || body.size == 0) {
                _cacheInterop.revokeBlobUrl(url);
                if (cancelled) return;
                throw StateError(_emptyBody(cacheKey));
              }
              blobUrl = url;
            }
          }()
          .then((_) {
            if (!controller.isClosed) {
              controller.close();
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            if (!controller.isClosed) {
              controller.addError(error, stackTrace);
              controller.close();
            }
          });

      // Yield progress updates
      await for (final progress in controller.stream) {
        yield progress;
      }

      // 3. Register in file system
      _fileSystem.registerUrl(targetPath, blobUrl!);
      edgeAiLog(
        '[WebCacheService] ✅ ${enableCache ? "Cached and registered" : "Registered (no cache)"}: $cacheKey',
      );

      yield 100; // Final completion
    } catch (e) {
      edgeAiLog(
        '[WebCacheService] ❌ getOrCacheAndRegisterWithProgress failed: $e',
      );
      rethrow;
    }
  }

  static String _emptyBody(String cacheKey) =>
      'Model file is empty: $cacheKey. '
      'Check that the file exists and is served with its content.';

  /// Simple version without progress tracking
  ///
  /// Use this for instant loads (assets, bundled) where progress isn't needed.
  /// Delegates to getOrCacheAndRegisterWithProgress and ignores progress events.
  Future<String> getOrCacheAndRegister({
    required String cacheKey,
    required Future<WebModelBody> Function() loader,
    required String targetPath,
  }) async {
    // Delegate to progress version, ignore progress events
    await for (final _ in getOrCacheAndRegisterWithProgress(
      cacheKey: cacheKey,
      loader: (_) => loader(), // Ignore progress callback
      targetPath: targetPath,
    )) {
      // Ignore progress updates
    }

    return targetPath;
  }
}
