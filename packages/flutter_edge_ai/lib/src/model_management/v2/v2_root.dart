/// The v2 root, which holds `i/<8 hex>/` for every v2 installation (design
/// 4.6, 22). Native only.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show ModelStorageException;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:path_provider_windows/path_provider_windows.dart';

/// The directory under the root that holds the installations.
const String v2InstallsDir = 'i';

/// The directory of the installation [installationId] (or of its 16 hex
/// digits) under [v2InstallsDir]: the first 8 of them. Short for Windows'
/// MAX_PATH; the full id stays in the manifest, and an install whose
/// directory another installation has is refused (`V2Install`).
String installationDirName(String installationId) =>
    installationId.substring(installationId.indexOf(':') + 1).substring(0, 8);

/// Where the file at [path] (`/`-separated, relative to its installation)
/// of the installation [installationId] is under [root]:
/// `<root>/i/<8 hex>/` and the path's segments, joined with [context]'s
/// separator (`\` on Windows). An empty [path] is the directory itself.
String v2FilePath(
  String root,
  String installationId,
  String path, {
  p.Context? context,
}) => (context ?? p.context).joinAll([
  root,
  v2InstallsDir,
  installationDirName(installationId),
  ...path.split('/'),
]);

const MethodChannel _channel = MethodChannel('flutter_gemma_bundled');

/// The v2 root, created if missing:
/// - Android: `<noBackupFilesDir>/fea`, never in a backup;
/// - iOS: `<Application Support>/fea`, flagged as excluded from backup;
/// - macOS: `<Application Support>/fea`, not flagged, as core's 2.8 storage
///   is not;
/// - Linux: `<application support>/fea`;
/// - Windows: `<Local AppData>\fea\<company|_>\<product>`.
///
/// Short names keep a model's path under Windows' MAX_PATH; the same layout
/// everywhere.
///
/// Throws [ModelStorageException] (operation `v2Root`) when the directory
/// cannot be found or created. A root that cannot be excluded from backup
/// is said in release builds and opened (D3).
///
/// [platform] is the operating system the process runs on (as core's 2.8
/// storage reads it), not the debug target platform; tests pass one.
Future<String> openV2Root({@visibleForTesting TargetPlatform? platform}) async {
  final host = platform ?? hostPlatform();
  final String root;
  try {
    root = switch (host) {
      TargetPlatform.android => p.join(
        await _channel.invokeMethod<String>('getNoBackupFilesDir') ??
            (throw StateError('the platform gave no no_backup directory')),
        'fea',
      ),
      TargetPlatform.windows => await _windowsRoot(),
      _ => p.join((await getApplicationSupportDirectory()).path, 'fea'),
    };
    await Directory(root).create(recursive: true);
  } on ModelStorageException {
    rethrow;
  } on Object catch (e) {
    throw ModelStorageException(
      'Cannot open the install storage directory: $e',
      e,
      'v2Root',
    );
  }
  // D3: no read depends on the root's flag; each installation's directory
  // is flagged before anything is written into it. The root, once opened,
  // is kept for the run: its flag is tried again at the next launch.
  try {
    await excludeFromBackup(root, platform: host);
  } on ModelStorageException catch (e) {
    warnInRelease(
      'Install storage: ${e.message}; each model is excluded '
      'from backup by its own directory.',
    );
  }
  return root;
}

/// The operating system this process runs on.
TargetPlatform hostPlatform() {
  if (Platform.isAndroid) return TargetPlatform.android;
  if (Platform.isIOS) return TargetPlatform.iOS;
  if (Platform.isMacOS) return TargetPlatform.macOS;
  if (Platform.isWindows) return TargetPlatform.windows;
  return TargetPlatform.linux;
}

/// Flags [directory] as excluded from backup on iOS (iCloud and Finder
/// backups), what it holds included, files renamed into it later too (the
/// flag is on the directory: a file loses its own when replaced, D3); core
/// flags the root and each installation's directory. Elsewhere it does
/// nothing: Android's no_backup is never backed up, and on macOS core's
/// storage is not flagged, as in 2.8. Throws [ModelStorageException] with
/// operation `v2BackupFlag` and the platform's error text.
Future<void> excludeFromBackup(
  String directory, {
  @visibleForTesting TargetPlatform? platform,
}) async {
  final host = platform ?? hostPlatform();
  if (host != TargetPlatform.iOS) return;
  try {
    await _channel.invokeMethod<void>('setExcludedFromBackup', {
      'path': directory,
    });
  } on Object catch (e) {
    throw ModelStorageException(
      'Cannot exclude $directory from backup: $e',
      e,
      'v2BackupFlag',
    );
  }
}

Future<String> _windowsRoot() async {
  final provider = PathProviderPlatform.instance;
  if (provider is! PathProviderWindows) {
    throw StateError('path_provider is not the Windows implementation');
  }
  // FOLDERID_LocalAppData (WindowsKnownFolder.LocalAppData, which the
  // package's non-ffi stub, read by the analyzer, does not declare).
  // The ffi implementation returns String?; the stub the analyzer reads,
  // String.
  // ignore: unnecessary_nullable_for_final_variable_declarations
  final String? local = await provider.getPath(
    '{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}',
  );
  final cache = await provider.getApplicationCachePath();
  if (local == null || cache == null) {
    throw StateError('Local AppData is not available');
  }
  return windowsV2Root(localAppData: local, appCacheDir: cache);
}

/// The Windows v2 root under [localAppData] (Local AppData, from the shell's
/// known folders), named after the per-app segments path_provider derives
/// for [appCacheDir] (`<Local AppData>\<company>\<product>`, or
/// `<Local AppData>\<product>` with no company name, which becomes `_`).
@visibleForTesting
String windowsV2Root({
  required String localAppData,
  required String appCacheDir,
}) {
  final windows = p.windows;
  final segments = windows.isWithin(localAppData, appCacheDir)
      ? windows.split(windows.relative(appCacheDir, from: localAppData))
      : const <String>[];
  if (segments.isEmpty || segments.length > 2) {
    throw ModelStorageException(
      'Cannot name the install storage directory: $appCacheDir is not an '
          "app's directory under $localAppData",
      null,
      'v2Root',
    );
  }
  final company = segments.length == 2 ? segments.first : '_';
  return windows.join(localAppData, 'fea', company, segments.last);
}
