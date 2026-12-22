import 'dart:convert';
import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

/// Writes the suite's measurements next to the result, so a run reports them
/// without a browser console.
Future<void> main() => integrationDriver(
  responseDataCallback: (data) async {
    if (data == null) return;
    final out = Platform.environment['EMBEDDING_WEB_REPORT'];
    if (out != null && out.isNotEmpty) {
      await File(
        out,
      ).writeAsString(const JsonEncoder.withIndent(' ').convert(data));
    }
  },
);
