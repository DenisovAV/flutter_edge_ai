import 'dart:convert';

import 'package:integration_test/integration_test_driver.dart';

/// Prints what the test recorded (`binding.reportData`) whether or not every
/// test passed: a suite whose record matters most when a case fails would
/// otherwise show nothing then.
Future<void> main() => integrationDriver(
  timeout: const Duration(minutes: 60),
  writeResponseOnFailure: true,
  responseDataCallback: (data) async {
    // ignore: avoid_print
    print('REPLIES ${jsonEncode(data)}');
  },
);
