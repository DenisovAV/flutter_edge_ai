import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/src/model_management/storage/v2_root.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_windows/path_provider_windows.dart';

/// The channel core's slim native plugin hosts.
const MethodChannel _bundledChannel = MethodChannel('flutter_gemma_bundled');

/// Stands in for [setExcludedFromBackup] in host tests, where the plugin's
/// channel has no native side. Null outside tests.
@visibleForTesting
Future<void> Function(String path)? debugExcludeFromBackup;

/// Stands in for [defaultV2RootPath] in host tests, which mock path_provider
/// only where they read it. Null outside tests.
@visibleForTesting
Future<String> Function()? debugV2RootPath;

/// KNOWNFOLDERID FOLDERID_RoamingAppData and FOLDERID_LocalAppData (the
/// values of path_provider_windows' `WindowsKnownFolder`, whose library the
/// analyzer resolves to a stub off Windows).
const String _roamingAppData = '{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}';
const String _localAppData = '{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}';

/// The directory under each platform's base that holds the v2 root.
const String v2RootDirectoryName = 'flutter_edge_ai';

/// The directory under Windows' Local AppData that holds every app's v2
/// root. Not [v2RootDirectoryName]: an executable with no company name
/// named `flutter_edge_ai` has path_provider's cache directory at
/// `<Local AppData>\flutter_edge_ai`, which would contain every root.
const String windowsV2RootTag = 'flutter_edge_ai.v2';

/// The company segment of a Windows v2 root whose executable names none:
/// every root has two per-app segments, so a product never lands where
/// another app's company is.
const String windowsNoCompany = '_';

/// [V2Root] on Android, iOS, macOS, Linux and Windows (design 4.6, Q9):
/// - Android: `getNoBackupFilesDir()/flutter_edge_ai`, which no backup,
///   cloud or device-to-device, ever copies;
/// - iOS, macOS: `<Application Support>/flutter_edge_ai`, with
///   `NSURLIsExcludedFromBackupKey` set on it at every [open];
/// - Linux: `<application support>/flutter_edge_ai`;
/// - Windows: `<Local AppData>\flutter_edge_ai.v2\<company|_>\<product>`
///   ([windowsV2RootPath]).
final class IoV2Root implements V2Root {
  IoV2Root({
    Future<String> Function()? resolve,
    Future<void> Function(String path)? excludeFromBackup,
  }) : _resolve = resolve ?? debugV2RootPath ?? defaultV2RootPath,
       _excludeFromBackup =
           excludeFromBackup ??
           debugExcludeFromBackup ??
           (Platform.isIOS || Platform.isMacOS ? setExcludedFromBackup : null);

  final Future<String> Function() _resolve;
  final Future<void> Function(String path)? _excludeFromBackup;
  String? _path;

  @override
  String get path =>
      _path ?? (throw StateError('The v2 root has not been opened.'));

  @override
  Future<void> open() async {
    final String root;
    try {
      root = await _resolve();
      await Directory(p.join(root, 'installs')).create(recursive: true);
    } catch (e) {
      throw V2RootException('the v2 root could not be created', cause: e);
    }
    final exclude = _excludeFromBackup;
    if (exclude != null) {
      try {
        await exclude(root);
      } catch (e) {
        throw V2RootException(
          'the backup exclusion could not be set on $root',
          cause: e,
        );
      }
    }
    _path = root;
  }
}

/// The v2 root's path on this platform.
Future<String> defaultV2RootPath() async {
  if (Platform.isAndroid) {
    final noBackup = await _bundledChannel.invokeMethod<String>(
      'getNoBackupFilesDir',
    );
    if (noBackup == null || noBackup.isEmpty) {
      throw StateError('getNoBackupFilesDir returned no directory');
    }
    return p.join(noBackup, v2RootDirectoryName);
  }
  if (Platform.isWindows) {
    final windows = PathProviderWindows();
    // The real getPath answers null when the shell does not (the stub the
    // analyzer reads off Windows says String).
    final dynamic roaming = await windows.getPath(_roamingAppData);
    final dynamic local = await windows.getPath(_localAppData);
    if (roaming is! String || local is! String) {
      throw StateError('Windows did not answer the AppData known folders');
    }
    return windowsV2RootPath(
      applicationSupport: (await getApplicationSupportDirectory()).path,
      roamingAppData: roaming,
      localAppData: local,
    );
  }
  final support = (await getApplicationSupportDirectory()).path;
  return p.join(support, v2RootDirectoryName);
}

/// Sets `NSURLIsExcludedFromBackupKey` on [path] (iOS, macOS). Throws the
/// platform's error.
Future<void> setExcludedFromBackup(String path) =>
    _bundledChannel.invokeMethod<void>('setExcludedFromBackup', {'path': path});

/// The Windows v2 root,
/// `<Local AppData>\flutter_edge_ai.v2\<company|_>\<product>`.
///
/// The per-app segments are the ones path_provider derives for
/// [applicationSupport] (`<Roaming AppData>\<company>\<product>`, from the
/// executable's version resource), or its last two segments when it is not
/// under [roamingAppData]; an executable with no company name gets
/// [windowsNoCompany] in its place. The fixed [windowsV2RootTag] keeps every
/// root apart from each app's own cache directory
/// (`<Local AppData>\<company>\<product>`, or `<Local AppData>\<product>`). Under Local AppData, never Roaming, which a domain
/// may sync; and outside path_provider's application cache directory
/// (`<Local AppData>\<company>\<product>`), which apps and tools empty as a
/// cache, and where EmbeddingGemma 2 keeps its weight cache. The known
/// folders come from the shell, never from environment variables.
String windowsV2RootPath({
  required String applicationSupport,
  required String roamingAppData,
  required String localAppData,
}) {
  final win = p.windows;
  List<String> segments;
  if (win.isWithin(roamingAppData, applicationSupport)) {
    segments = win.split(
      win.relative(applicationSupport, from: roamingAppData),
    );
  } else {
    final all = win.split(applicationSupport);
    segments = all.length > 2 ? all.sublist(all.length - 2) : all.sublist(1);
  }
  if (segments.length == 1) segments = [windowsNoCompany, ...segments];
  return win.joinAll([localAppData, windowsV2RootTag, ...segments]);
}
