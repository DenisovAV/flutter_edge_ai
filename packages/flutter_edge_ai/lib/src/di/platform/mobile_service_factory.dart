/// Mobile-platform service factory.
/// This file is only compiled on iOS/Android platforms.
/// Uses background_downloader for model downloads.
library;

import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../infrastructure/io_artifact_bytes.dart';
import '../../infrastructure/io_v2_root.dart';
import '../../infrastructure/legacy_artifact_locator.dart';
import '../../model_management/storage/artifacts.dart';
import '../../model_management/storage/v2_root.dart';
import '../../model_management/utils/local_file.dart'
    show bundledResourcesAreCopies;
import '../../domain/web_storage_mode.dart';
import '../../infrastructure/background_downloader_service.dart';
import '../../infrastructure/http_remote_size_probe.dart';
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

/// The v2 root of this platform (design 4.6).
V2Root? createV2Root() => IoV2Root();

/// Where the four old roles' files are: the legacy storage root, adopted in
/// place.
ArtifactLocator createArtifactLocator(WebStorageMode webStorageMode) =>
    LegacyArtifactLocator.native(
      bundledResourcesAreCopies: () => bundledResourcesAreCopies,
    );

/// Probes over the file system.
ArtifactBytes createArtifactBytes(
  FileSystemService fileSystem,
  DownloadService downloadService,
  V2Root? v2Root,
) => IoArtifactBytes(
  legacyRoot: fileSystem.getModelStorageDirectory,
  v2Root: v2Root,
);

/// The home directory of a non-sandboxed macOS app, the container of its
/// `fromFile` sources in `idv1` (design 4.3); null elsewhere and in a
/// sandbox (whose container `idv1` recognises by its path). Read from
/// path_provider's Application Support
/// (`<home>/Library/Application Support/<bundle id>`), never from `HOME`, which a launcher can set.
Future<String?> macHomeDirectory() async {
  if (!Platform.isMacOS) return null;
  final support = (await getApplicationSupportDirectory()).path;
  if (support.contains('/Library/Containers/')) return null;
  final library = support.indexOf('/Library/Application Support');
  return library > 0 ? support.substring(0, library) : null;
}

/// Whether a lost record of a file in the legacy root may be rebuilt from
/// its manifest: not on Windows, whose legacy root every app shares.
bool rebuildsLegacyRecords() => !Platform.isWindows;
