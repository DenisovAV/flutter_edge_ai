import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// Points path_provider at a temporary directory for the current test and
/// deletes it after.
Future<void> useTempPathProvider() async {
  final dir = await Directory.systemTemp.createTemp('fea_test_paths_');
  final previous = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _TempPathProvider(dir.path);
  addTearDown(() async {
    PathProviderPlatform.instance = previous;
    if (dir.existsSync()) await dir.delete(recursive: true);
  });
}

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;
}
