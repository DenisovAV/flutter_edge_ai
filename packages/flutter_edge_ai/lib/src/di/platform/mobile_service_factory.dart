/// Mobile-platform service factory.
/// This file is only compiled on iOS/Android platforms.
/// Uses background_downloader for model downloads.
library;

import 'package:shared_preferences/shared_preferences.dart';
import '../../domain/web_storage_mode.dart';
import '../../infrastructure/background_completed_downloads.dart';
import '../../infrastructure/background_downloader_service.dart';
import '../../infrastructure/http_remote_size_probe.dart';
import '../../services/completed_downloads.dart';
import '../../services/download_service.dart';
import '../../services/file_system_service.dart';
import '../../services/remote_size_probe.dart';

/// Creates the default DownloadService for mobile platforms
///
/// Mobile platforms use BackgroundDownloaderService which handles
/// actual file downloads using native platform APIs.
///
/// Parameters are ignored on mobile (web-only), but included for
/// interface compatibility with web_service_factory.
DownloadService createDownloadService(
  FileSystemService fileSystem,
  WebStorageMode webStorageMode,
  SharedPreferences prefs,
) {
  // All parameters ignored - mobile uses BackgroundDownloaderService standalone
  return BackgroundDownloaderService();
}

/// Creates the default [RemoteSizeProbe]: HEAD requests over `dart:io`.
RemoteSizeProbe createRemoteSizeProbe() => HttpRemoteSizeProbe();

/// Downloads that finished while the app was closed (#873), for core's own
/// [BackgroundDownloaderService]. Returned on every `dart:io` platform; only
/// on Android does it find any — elsewhere its answer is always null (the
/// platform check is in `SmartDownloader.debugCompletedWhileAway`).
CompletedDownloads? createCompletedDownloads() =>
    const BackgroundCompletedDownloads();
