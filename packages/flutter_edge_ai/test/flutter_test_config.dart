import 'dart:async';

import 'package:flutter_edge_ai/src/model_management/install_storage.dart';

import 'support/v2_root_test_setup_io.dart'
    if (dart.library.js_interop) 'support/v2_root_test_setup_web.dart';

/// Every core test, on the VM and in Chrome:
/// - install storage v2's strict mode (design 18.1): after every lifecycle
///   operation, reconciliation must find nothing to repair;
/// - on the VM, the v2 root in a temporary directory
///   (`support/v2_root_test_setup_io.dart`). `test/core/storage/v2_root_test.dart`
///   covers the real resolution and the backup-exclusion call.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  setUpV2RootForTests();
  InstallStorageTestMode.strict = true;
  await testMain();
}
