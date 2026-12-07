// Only lib/lifecycle.dart may import Flutter: the main library runs in
// plain Dart processes too (pubspec.yaml).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('no library but lib/lifecycle.dart imports Flutter or dart:ui', () {
    final offenders = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      if (f.path.replaceAll(r'\', '/') == 'lib/lifecycle.dart') continue;
      final text = f.readAsStringSync();
      if (RegExp(
        r'''(import|export)\s+['"](package:flutter/|dart:ui)''',
      ).hasMatch(text)) {
        offenders.add(f.path);
      }
    }
    expect(offenders, isEmpty);
  });
}
