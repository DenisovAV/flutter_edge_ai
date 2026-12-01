import 'dart:io';

import 'package:flutter_edge_ai/src/infrastructure/io_v2_root.dart';

/// Host tests: the v2 root is one temporary directory per suite, and its
/// backup exclusion (iOS, macOS) a no-op, since `flutter_gemma_bundled` has
/// no native side here and most suites mock path_provider only where they
/// read it.
void setUpV2RootForTests() {
  final root = Directory.systemTemp.createTempSync('fea_v2_root_');
  debugV2RootPath = () async => root.path;
  debugExcludeFromBackup = (_) async {};
}
