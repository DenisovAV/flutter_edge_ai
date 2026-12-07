import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// The install storage v2 root of a test on a macOS or Linux host: under the
/// application support directory path_provider gives.
Future<String> testV2Root() async => p.join(
  (await PathProviderPlatform.instance.getApplicationSupportPath())!,
  'flutter_edge_ai',
);

/// The path of [relative] (`/`-separated) in the one installation directory
/// under the v2 root that holds it, or null when none does.
Future<String?> installedV2Path(String relative) async {
  final installs = Directory(p.join(await testV2Root(), 'installs'));
  if (!installs.existsSync()) return null;
  for (final dir in installs.listSync().whereType<Directory>()) {
    final candidate = p.joinAll([dir.path, ...relative.split('/')]);
    if (FileSystemEntity.typeSync(candidate) != FileSystemEntityType.notFound) {
      return candidate;
    }
  }
  return null;
}
