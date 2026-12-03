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
    // Not a private named initializing formal (`this._isAndroid`): review
    // doubted that form under the package's Dart 3.12 floor, so the public
    // parameter is assigned instead.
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
}
