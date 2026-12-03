import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';

/// Downloads that finished while the app was not running (#873).
///
/// A background download can finish while the app is dead. The file is then at
/// its target path, but core never recorded the model as installed: that
/// happens in Dart once the download returns. Without this the next install
/// downloads the whole file again.
///
/// Internal to core: the network handler asks it before downloading. Only
/// Android answers; elsewhere there is no evidence and nothing changes.
abstract interface class CompletedDownloads {
  /// Evidence that the file at [targetPath] was downloaded from [url]'s source
  /// while the app was not running, or null when there is none.
  ///
  /// The evidence is the size of the whole file as the download's final
  /// response stated it, and the header that stated it. Reusing the file
  /// still needs its size to match; that is the caller's check. `generation`
  /// is for [putBack] alone.
  ///
  /// Evidence is not used up for an install whose [cancelToken] was cancelled
  /// meanwhile; it stays for the next install.
  Future<({int totalBytes, String statedBy, int generation})?>
  completedWhileAway(String url, String targetPath, {CancelToken? cancelToken});

  /// Gives back [completion], which [completedWhileAway] returned for [url]
  /// and [targetPath], when the install was cancelled before it recorded the
  /// file: the next install can still use it. Not when a download to
  /// [targetPath] has been started since [completion] was returned, even one
  /// that has ended again (its `generation` tells). Never throws.
  Future<void> putBack(
    String url,
    String targetPath,
    ({int totalBytes, String statedBy, int generation}) completion,
  );
}
