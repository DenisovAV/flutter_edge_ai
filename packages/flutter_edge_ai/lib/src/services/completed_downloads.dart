import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';

/// Evidence that a download finished while the app was not running: the size
/// of the whole file as the download's final response stated it, and the
/// header that stated it.
///
/// Internal to core.
abstract interface class CompletedDownload {
  int get totalBytes;
  String get statedBy;
}

/// Downloads that finished while the app was not running (#873).
///
/// A background download can finish while the app is dead. The file is then at
/// its target path, but core never recorded the model as installed: that
/// happens in Dart once the download returns. Without this the next install
/// downloads the whole file again.
///
/// The contract: [completedWhileAway] looks the evidence up and leaves it
/// where it is; the install [consume]s it only after it has recorded the file
/// (or found the file is not the size the evidence states). An install that
/// ends any other way — cancelled, failed — does nothing, and the evidence
/// stays for the next install. A download core starts for the path drops it,
/// and so does a write of the path by another route ([forget]).
///
/// Internal to core: the network handler asks it before downloading. Only
/// Android answers; elsewhere there is no evidence and nothing changes.
abstract interface class CompletedDownloads {
  /// Evidence that the file at [targetPath] was downloaded from [url]'s source
  /// while the app was not running, or null when there is none.
  ///
  /// Reusing the file still needs its size to match; that is the caller's
  /// check. The lookup does not use the evidence up: until [consume], another
  /// lookup returns it again. Null when [cancelToken] was cancelled meanwhile.
  Future<CompletedDownload?> completedWhileAway(
    String url,
    String targetPath, {
    CancelToken? cancelToken,
  });

  /// Drops [completion], which [completedWhileAway] returned for [targetPath],
  /// once the install has recorded the file, has found the file is not the
  /// size [completion] states (it would never match, so it is not looked up
  /// again), or could not read the file's size (which would likely fail
  /// again). Only that very completion: one kept for [targetPath] since stays.
  /// Never throws.
  Future<void> consume(String targetPath, CompletedDownload completion);

  /// Drops whatever is kept for [targetPath]: core is about to write that
  /// file by another route than a download (an asset or a bundled resource
  /// copied there), so no completion describes the file any more. Never
  /// throws.
  Future<void> forget(String targetPath);
}
