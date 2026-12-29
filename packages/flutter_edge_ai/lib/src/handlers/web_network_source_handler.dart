import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/download_exception.dart';
import 'package:flutter_edge_ai/src/domain/download_error.dart';
import 'package:flutter_edge_ai/src/handlers/source_handler.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/lifecycle/web_locks.dart' show WebLockHold;
import 'package:flutter_edge_ai/src/model_management/web_stored_bytes.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:path/path.dart' as path;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/utils/network_url.dart'
    show isHuggingFaceUrl;

/// Handles installation of models from network URLs on web platform
///
/// On web, network models are downloaded and optionally cached:
/// - With cache: saved to Cache API, blob URL created, metadata saved
/// - Without cache: blob URL created in memory only, NO metadata saved
///
/// This handler:
/// 1. Downloads model using WebDownloadService (with unified caching)
/// 2. Conditionally saves metadata based on enableCache
/// 3. MediaPipe loads directly from blob URL
///
/// Features:
/// - Cache API persistent storage (optional)
/// - In-memory blob URLs when cache disabled
/// - Simulated progress for UX consistency
/// - Authentication token support (HuggingFace)
///
/// Platform: Web only
class WebNetworkSourceHandler implements SourceHandler {
  final DownloadService downloadService;
  final ModelRepository repository;
  final WebCacheService cacheService;
  final String? huggingFaceToken;

  WebNetworkSourceHandler({
    required this.downloadService,
    required this.repository,
    required this.cacheService,
    this.huggingFaceToken,
  });

  @override
  bool supports(ModelSource source) => source is NetworkSource;

  @override
  Future<void> install(
    ModelSource source, {
    CancelToken? cancelToken,
    String? targetFilename,
    ModelType modelType = ModelType.inference,
  }) async {
    // Delegate to installWithProgress, ignore progress events
    await for (final _ in installWithProgress(
      source,
      cancelToken: cancelToken,
      targetFilename: targetFilename,
      modelType: modelType,
    )) {
      // Ignore progress updates
    }
  }

  @override
  Stream<int> installWithProgress(
    ModelSource source, {
    CancelToken? cancelToken,
    String? targetFilename,
    ModelType modelType = ModelType.inference,
  }) async* {
    if (source is! NetworkSource) {
      throw ArgumentError(
        'WebNetworkSourceHandler only supports NetworkSource',
      );
    }

    // Extract filename and validate
    final uri = Uri.parse(source.url);
    final filename = targetFilename ?? path.basename(uri.path);
    if (filename.isEmpty) {
      throw ArgumentError('URL must contain a filename: ${source.url}');
    }

    // Get token: prefer from source, fallback to constructor
    final token = webDownloadToken(source, huggingFaceToken);

    WebLockHold? hold;
    try {
      // Where the bytes go (B124).
      final location = switch (downloadService) {
        final WebDownloadService web => web.locationOf(source.url, filename),
        final other => throw StateError(
          'A web install needs core\'s web download service, not '
          '${other.runtimeType}.',
        ),
      };
      // Held until the record is written, so no uninstall, replacement or
      // sweep, in this tab or another, deletes the bytes meanwhile (PR W).
      hold = await holdStoreLocation(location, filename);
      // An installed record of the name that stored its bytes elsewhere
      // frees them first. The order of these two steps matters:
      // [clearReplacedWebBytes] reads the record, which
      // [clearReplacedWebOpfsFile] may delete, and leaves an OPFS file under
      // the name to it.
      await clearReplacedWebBytes(filename, location, cancelToken: cancelToken);
      // A streaming download keeps an OPFS file already under this name:
      // one another source wrote, or a failed download left, goes first.
      await clearReplacedWebOpfsFile(
        filename,
        source,
        cancelToken: cancelToken,
      );

      // Download with progress tracking (uses unified caching helper internally)
      await for (final progress in downloadService.downloadWithProgress(
        source.url,
        filename, // targetPath is just filename on web
        token: token,
        maxRetries: 10, // Explicit (matches ServiceRegistry default)
        cancelToken: cancelToken,
      )) {
        yield progress;
      }

      // An OPFS file's size, which a later load checks it against
      // (opfsFileIsWhole); not known (-1) for a Cache API entry. A file
      // whose size cannot be read gets no record, and goes with its URL.
      final int sizeBytes;
      try {
        sizeBytes = await webRecordSizeOf(location);
      } catch (e, stack) {
        await dropUnrecordedWebBytes(filename, location, e, stack);
      }

      // Save metadata to repository
      // Repository type is selected by ServiceRegistry based on enableCache:
      // - enableCache=true: SharedPreferencesModelRepository (persistent)
      // - enableCache=false: InMemoryModelRepository (ephemeral)
      final modelInfo = ModelInfo(
        id: filename,
        source: source,
        installedAt: DateTime.now(),
        sizeBytes: sizeBytes,
        type: modelType,
        hasLoraWeights: false,
        webLocation: location,
      );

      await saveWebRecord(repository, modelInfo);
    } on DownloadCancelledException {
      edgeAiLog('[WebNetworkSourceHandler] ⏸️  Installation cancelled');
      rethrow;
    } on DownloadException catch (e) {
      final errorMsg = switch (e.error) {
        UnauthorizedError() => 'Unauthorized (401) - authentication required',
        ForbiddenError() => 'Forbidden (403) - invalid token or gated model',
        NotFoundError() => 'Not Found (404) - resource not found',
        RateLimitedError() => 'Rate Limited (429) - too many requests',
        ServerError(:final statusCode) => 'Server Error ($statusCode)',
        NetworkError(:final message) => 'Network Error: $message',
        CanceledError() => 'Canceled',
        UnknownError(:final message) => 'Unknown Error: $message',
      };
      edgeAiLog('[WebNetworkSourceHandler] ❌ Download failed: $errorMsg');
      rethrow;
    } catch (e) {
      edgeAiLog(
        '[WebNetworkSourceHandler] ❌ Failed to install network model: $e',
      );
      rethrow;
    } finally {
      await hold?.release();
    }
  }

  @override
  bool supportsResume(ModelSource source) {
    if (source is! NetworkSource) return false;
    // Web doesn't support resume (downloads are fast with caching)
    return false;
  }
}

/// The token a web download of [source] sends: the source's own, else
/// [huggingFaceToken] for a URL on `huggingface.co` or a subdomain of it
/// ([isHuggingFaceUrl]). Shared by the install and by the restore of a model
/// whose bytes are gone (`WebModelManager`).
String? webDownloadToken(NetworkSource source, String? huggingFaceToken) =>
    source.authToken ??
    (isHuggingFaceUrl(source.url) ? huggingFaceToken : null);
