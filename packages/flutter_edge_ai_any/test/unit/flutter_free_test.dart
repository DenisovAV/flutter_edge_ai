// A layering rule: of this package's libraries only lib/lifecycle.dart
// imports Flutter directly (the main library still reaches Flutter through
// flutter_edge_ai_rag and core). Conditional branches count too.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('no library but lib/lifecycle.dart imports Flutter or dart:ui', () {
    final offenders = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      if (f.path.replaceAll(r'\', '/') == 'lib/lifecycle.dart') continue;
      final text = f.readAsStringSync();
      // Any URI of an import or export directive, its `if (...)` branches
      // included.
      final directives = RegExp(
        r'''^\s*(?:import|export)\b[^;]*;''',
        multiLine: true,
      ).allMatches(text).map((m) => m.group(0)!);
      if (directives.any(
        (d) => RegExp(r'''['"](package:flutter/|dart:ui)''').hasMatch(d),
      )) {
        offenders.add(f.path);
      }
    }
    expect(offenders, isEmpty);
  });
}
