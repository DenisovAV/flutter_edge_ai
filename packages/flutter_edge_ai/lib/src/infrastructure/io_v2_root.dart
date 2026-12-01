import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/src/model_management/storage/v2_root.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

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

/// The directory under each platform's base that holds the v2 root.
const String v2RootDirectoryName = 'flutter_edge_ai';

/// [V2Root] on Android, iOS, macOS, Linux and Windows (design 4.6, Q9):
/// - Android: `getNoBackupFilesDir()/flutter_edge_ai`, which no backup,
///   cloud or device-to-device, ever copies;
/// - iOS, macOS: `<Application Support>/flutter_edge_ai`, with
///   `NSURLIsExcludedFromBackupKey` set on it at every [open];
/// - Linux: `<application support>/flutter_edge_ai`;
/// - Windows: `%LOCALAPPDATA%\<company>\<product>\flutter_edge_ai`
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
  final support = (await getApplicationSupportDirectory()).path;
  if (Platform.isWindows) {
    return windowsV2RootPath(
      applicationSupport: support,
      environment: Platform.environment,
    );
  }
  return p.join(support, v2RootDirectoryName);
}

/// Sets `NSURLIsExcludedFromBackupKey` on [path] (iOS, macOS). Throws the
/// platform's error.
Future<void> setExcludedFromBackup(String path) =>
    _bundledChannel.invokeMethod<void>('setExcludedFromBackup', {'path': path});

/// The Windows v2 root: the per-app segments path_provider derives for
/// [applicationSupport] (`%APPDATA%\<company>\<product>`), under Local
/// AppData instead of Roaming, which a domain may sync.
///
/// Local AppData is `LOCALAPPDATA` when it is absolute, else
/// `USERPROFILE\AppData\Local`; the per-app segments are [applicationSupport]
/// relative to `APPDATA`, or its last two segments when it is not under
/// `APPDATA`. Without either base the root stays under
/// [applicationSupport], the last resort of the legacy root's chain too.
String windowsV2RootPath({
  required String applicationSupport,
  required Map<String, String> environment,
}) {
  final win = p.windows;
  String? absolute(String? value) =>
      value != null && value.isNotEmpty && win.isAbsolute(value) ? value : null;
  final local =
      absolute(environment['LOCALAPPDATA']) ??
      switch (absolute(environment['USERPROFILE'])) {
        final profile? => win.join(profile, 'AppData', 'Local'),
        null => null,
      };
  if (local == null) {
    return win.join(applicationSupport, v2RootDirectoryName);
  }
  final roaming = absolute(environment['APPDATA']);
  final List<String> segments;
  if (roaming != null && win.isWithin(roaming, applicationSupport)) {
    segments = win.split(win.relative(applicationSupport, from: roaming));
  } else {
    final all = win.split(applicationSupport);
    segments = all.length > 2 ? all.sublist(all.length - 2) : all.sublist(1);
  }
  return win.joinAll([local, ...segments, v2RootDirectoryName]);
}
