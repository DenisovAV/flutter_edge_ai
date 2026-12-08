import 'dart:io';

import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show installationDirName;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// The install storage v2 root of a test on a macOS or Linux host: under the
/// application support directory path_provider gives.
Future<String> testV2Root() async => p.join(
  (await PathProviderPlatform.instance.getApplicationSupportPath())!,
  'fea',
);

/// The directory name and the 16 hex digits of an installation.
extension DraftDirs on InstallationDraft {
  /// Its directory under `i/`.
  String get dir => installationDirName(installationId);

  /// The 16 hex digits of its id, as its artifact keys name them.
  String get hex => installationId.substring(installationId.indexOf(':') + 1);
}

/// The path of [relative] (`/`-separated) in the one installation directory
/// under the v2 root that holds it, or null when none does.
Future<String?> installedV2Path(String relative) async {
  final installs = Directory(p.join(await testV2Root(), 'i'));
  if (!installs.existsSync()) return null;
  for (final dir in installs.listSync().whereType<Directory>()) {
    final candidate = p.joinAll([dir.path, ...relative.split('/')]);
    if (FileSystemEntity.typeSync(candidate) != FileSystemEntityType.notFound) {
      return candidate;
    }
  }
  return null;
}
