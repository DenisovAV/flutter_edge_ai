// OnnxSttBackend's public surface is the approved one on both arms (design
// rev. 2, AGENTS.md Rule 1b): `const OnnxSttBackend({bool backendFallback})`
// and the SttBackendProvider members. The tests' seams live in
// `lib/src/onnx_stt_debug.dart`, which the barrel does not export.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The body of `class OnnxSttBackend` in [path], up to its closing brace at
/// column 0.
String _classBody(String path) {
  final source = File(path).readAsStringSync();
  final start = source.indexOf(
    RegExp(r'^class OnnxSttBackend\b', multiLine: true),
  );
  expect(start, isNonNegative, reason: '$path declares no OnnxSttBackend');
  final end = source.indexOf(RegExp(r'^}', multiLine: true), start);
  return source.substring(start, end);
}

void main() {
  for (final path in [
    'lib/src/onnx_stt_backend.dart',
    'lib/src/web/onnx_stt_backend_web.dart',
  ]) {
    test('$path: the constructor takes backendFallback alone', () {
      final body = _classBody(path);
      expect(
        RegExp(
          r'const OnnxSttBackend\(\{([^}]*)\}\)',
        ).firstMatch(body)?[1]?.trim(),
        'this.backendFallback = true',
      );
      expect(body, isNot(contains('visibleForTesting')));
      // Any static a caller can reach.
      expect(
        RegExp(r'^\s*static\s+(?!const\s+_|[\w<>?, ]*\s_)', multiLine: true)
            .allMatches(body)
            .map((m) => body.substring(m.start, body.indexOf('\n', m.start))),
        isEmpty,
      );
    });
  }
}
