import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/services/completed_downloads.dart';

/// [CompletedDownloads] over background_downloader (#873): the completions
/// `resumeFromBackground()` replays for core's download group, on Android.
final class BackgroundCompletedDownloads implements CompletedDownloads {
  /// [isAndroid] stands in for `Platform.isAndroid` when given: tests run the
  /// Android path on the host.
  const BackgroundCompletedDownloads({@visibleForTesting bool? isAndroid})
    // A public parameter assigned to the private field, not a private named
    // initializing formal: the plainer form.
    // ignore: prefer_initializing_formals
    : _isAndroid = isAndroid;

  final bool? _isAndroid;

  @override
  Future<CompletedDownload?> completedWhileAway(
    String url,
    String targetPath, {
    CancelToken? cancelToken,
  }) => SmartDownloader.completedWhileAway(
    url,
    targetPath,
    isAndroid: _isAndroid ?? Platform.isAndroid,
    cancelToken: cancelToken,
  );

  @override
  Future<void> consume(String targetPath, CompletedDownload completion) =>
      SmartDownloader.consumeCompletion(targetPath, completion);

  /// Not gated on Android: forgetting what was never kept costs nothing.
  @override
  Future<void> forget(String targetPath) =>
      SmartDownloader.forgetCompletion(targetPath);
}
