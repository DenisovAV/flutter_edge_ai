import 'dart:async';

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/handlers/source_handler.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/services/completed_downloads.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/file_system_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/utils/network_url.dart';
import 'package:path/path.dart' as path;

/// Handles installation of models from network URLs (HTTP/HTTPS)
///
/// Features:
/// - Background downloads with progress tracking
/// - Resume capability for interrupted downloads
/// - HuggingFace authentication support
/// - HTTP-aware retry logic (auth errors fail after 1 attempt, others retry up to maxRetries)
class NetworkSourceHandler implements SourceHandler {
  final DownloadService downloadService;
  final FileSystemService fileSystem;
  final ModelRepository repository;
  final String? huggingFaceToken;
  final int maxDownloadRetries;

  /// Downloads that finished while the app was closed, whose files are
  /// recorded instead of downloaded again (#873). Null: none are reused.
  final CompletedDownloads? completedDownloads;

  NetworkSourceHandler({
    required this.downloadService,
    required this.fileSystem,
    required this.repository,
    this.huggingFaceToken,
    this.maxDownloadRetries = 10,
    this.completedDownloads,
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
    if (source is! NetworkSource) {
      throw ArgumentError('NetworkSourceHandler only supports NetworkSource');
    }

    final effectiveToken =
        source.authToken ??
        (_isHuggingFaceUrl(source.url) ? huggingFaceToken : null);
    final filename =
        targetFilename ?? path.basename(Uri.parse(source.url).path);
    final targetPath = await fileSystem.getWriteTargetPath(filename);

    // Download file with cancellation support, unless it already finished
    // while the app was closed (#873).
    if (!await _finishedWhileClosed(
      source.url,
      targetPath,
      cancelToken: cancelToken,
    )) {
      await downloadService.download(
        source.url,
        targetPath,
        token: effectiveToken,
        cancelToken: cancelToken,
      );
    }

    // Get file size for metadata
    final sizeBytes = await fileSystem.getFileSize(targetPath);

    // A download that reports success but leaves no file at targetPath means the
    // downloader wrote elsewhere (see the background_downloader BaseDirectory
    // note in smart_downloader.dart). Fail loudly instead of saving a broken
    // "installed" record.
    assertInstalledFilePresent(sizeBytes, targetPath);

    // Save metadata to repository
    final modelInfo = ModelInfo(
      id: filename,
      source: source,
      installedAt: DateTime.now(),
      sizeBytes: sizeBytes,
      type: modelType,
      hasLoraWeights: false,
    );

    await repository.saveModel(modelInfo);
  }

  @override
  Stream<int> installWithProgress(
    ModelSource source, {
    CancelToken? cancelToken,
    String? targetFilename,
    ModelType modelType = ModelType.inference,
  }) async* {
    if (source is! NetworkSource) {
      throw ArgumentError('NetworkSourceHandler only supports NetworkSource');
    }

    final effectiveToken =
        source.authToken ??
        (_isHuggingFaceUrl(source.url) ? huggingFaceToken : null);
    final filename =
        targetFilename ?? path.basename(Uri.parse(source.url).path);
    final targetPath = await fileSystem.getWriteTargetPath(filename);

    if (await _finishedWhileClosed(
      source.url,
      targetPath,
      cancelToken: cancelToken,
    )) {
      // Finished while the app was closed (#873): nothing to download, but the
      // caller still sees the stream end on 100.
      yield 100;
    } else {
      // Download with progress tracking, configurable retries, and cancellation support
      await for (final progress in downloadService.downloadWithProgress(
        source.url,
        targetPath,
        token: effectiveToken,
        maxRetries: maxDownloadRetries,
        cancelToken: cancelToken,
        foreground: source.foreground,
      )) {
        yield progress;
      }
    }

    // Get file size for metadata
    final sizeBytes = await fileSystem.getFileSize(targetPath);

    // A download that reports success but leaves no file at targetPath means the
    // downloader wrote elsewhere (see the background_downloader BaseDirectory
    // note in smart_downloader.dart). Fail loudly instead of saving a broken
    // "installed" record.
    assertInstalledFilePresent(sizeBytes, targetPath);

    // Save metadata to repository
    final modelInfo = ModelInfo(
      id: filename,
      source: source,
      installedAt: DateTime.now(),
      sizeBytes: sizeBytes,
      type: modelType,
      hasLoraWeights: false,
    );

    await repository.saveModel(modelInfo);
  }

  @override
  bool supportsResume(ModelSource source) {
    if (source is! NetworkSource) return false;
    return source.supportsResume;
  }

  /// Whether the file at [targetPath] is a download of [url] that finished
  /// while the app was closed, to be recorded instead of downloaded again
  /// (#873).
  ///
  /// Only on evidence: [completedDownloads] has a completion of this source
  /// for it, with no live or paused task, and the file is exactly the size
  /// the download's final response stated. Anything less, and the file is
  /// downloaded as before, over whatever is there; nothing is deleted first.
  ///
  /// The decision is printed in release builds too, once there is a
  /// completion: a file recorded without a download should leave a trace.
  /// The URL is printed without its query ([urlForLog]), which can carry a
  /// token. Throws [DownloadCancelledException] when [cancelToken] was
  /// cancelled before the lookup, during it (at once, not when the lookup
  /// ends), or before the file could be recorded. A completion the lookup
  /// handed out before the cancel is given back ([CompletedDownloads.putBack]).
  Future<bool> _finishedWhileClosed(
    String url,
    String targetPath, {
    CancelToken? cancelToken,
  }) async {
    final completed = completedDownloads;
    if (completed == null) return false;
    // Before the lookup too, which can wait for the replay and the task check.
    cancelToken?.throwIfCancelled();
    final lookup = completed.completedWhileAway(
      url,
      targetPath,
      cancelToken: cancelToken,
    );
    // A cancel during that wait ends the install at once. The lookup carries
    // on: it keeps the evidence itself, and gives back what it hands out after
    // the cancel all the same.
    final ({int totalBytes, String statedBy, int generation})? completion;
    if (cancelToken == null) {
      completion = await lookup;
    } else {
      try {
        completion = await Future.any([
          lookup,
          cancelToken.whenCancelled.then((_) {
            cancelToken.throwIfCancelled();
            return null;
          }),
        ]);
      } on DownloadCancelledException {
        // The install has already ended, so a failure here has nobody to
        // reach: it is printed.
        unawaited(
          lookup
              .then((handedOut) async {
                if (handedOut != null) {
                  await completed.putBack(url, targetPath, handedOut);
                }
              })
              .catchError(
                (Object error, StackTrace stackTrace) => warnInRelease(
                  'looking up or keeping for the next install the download '
                  'of ${path.basename(targetPath)} that finished while the '
                  'app was closed failed after the install was cancelled '
                  '(${describeError(error)}).',
                  stackTrace,
                ),
              ),
        );
        rethrow;
      }
    }
    if (completion == null) return false;
    final int size;
    try {
      size = await fileSystem.getFileSize(targetPath);
      cancelToken?.throwIfCancelled();
    } on DownloadCancelledException {
      // Cancelled after the lookup handed the evidence out: give it back.
      await completed.putBack(url, targetPath, completion);
      rethrow;
    }
    final what =
        '$targetPath (${urlForLog(url)}) finished downloading while '
        'the app was closed; the file is $size bytes, the response stated '
        '${completion.totalBytes} (${completion.statedBy})';
    if (size != completion.totalBytes) {
      _notice('$what: downloading it again.');
      return false;
    }
    _notice('$what: recording it instead of downloading again.');
    return true;
  }

  /// Printed in every build: [edgeAiLog] is silent in release.
  static void _notice(String message) {
    // ignore: avoid_print
    print('[flutter_edge_ai] ${sanitizeForLog(message)}');
  }

  /// Checks if URL is a HuggingFace URL that may require authentication
  bool _isHuggingFaceUrl(String url) {
    final uri = Uri.parse(url);
    return uri.host.contains('huggingface.co');
  }
}
