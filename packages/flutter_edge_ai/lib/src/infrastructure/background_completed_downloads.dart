import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/services/completed_downloads.dart';

/// [CompletedDownloads] over background_downloader (#873): the completions
/// `resumeFromBackground()` replays for core's download group, on Android.
final class BackgroundCompletedDownloads implements CompletedDownloads {
  /// [isAndroid] stands in for `Platform.isAndroid` when given: tests run the
  /// Android path on the host.
  const BackgroundCompletedDownloads({this._isAndroid});

  final bool? _isAndroid;

  @override
  Future<({int totalBytes, String statedBy, int generation})?>
  completedWhileAway(
    String url,
    String targetPath, {
    CancelToken? cancelToken,
  }) async {
    final completion = await SmartDownloader.completedWhileAway(
      url,
      targetPath,
      cancelToken: cancelToken,
      isAndroid: _isAndroid,
    );
    return completion == null
        ? null
        : (
            totalBytes: completion.totalBytes,
            statedBy: completion.statedBy,
            generation: completion.generation,
          );
  }

  @override
  Future<void> putBack(
    String url,
    String targetPath,
    ({int totalBytes, String statedBy, int generation}) completion,
  ) => SmartDownloader.putBackCompletion(
    url,
    targetPath,
    totalBytes: completion.totalBytes,
    statedBy: completion.statedBy,
    generation: completion.generation,
  );
}
