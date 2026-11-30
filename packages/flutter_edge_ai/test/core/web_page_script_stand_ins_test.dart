// test/web/web_page_script_stand_ins.js stands in for the page scripts an
// app loads (web/cache_api.js, web/opfs_helper.js) in a browser suite whose
// page loads neither. Each stand-in must still be a function the real file
// defines, with the same number of parameters: a renamed or reshaped page
// function would otherwise leave the suite green against a call no app page
// answers.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// `window.<name> = [async] function(<params>)`, name to parameter count.
Map<String, int> _windowFunctions(String source) => {
  for (final m in RegExp(
    r'^window\.(\w+)\s*=\s*(?:async\s+)?function\s*\(([^)]*)\)',
    multiLine: true,
  ).allMatches(source))
    m[1]!: _arity(m[2]!),
};

/// The methods of the `window.flutterGemmaOPFS = { ... };` object.
Map<String, int> _opfsMethods(String source) {
  final start = source.indexOf('window.flutterGemmaOPFS = {');
  expect(start, isNonNegative, reason: 'no window.flutterGemmaOPFS object');
  final end = source.indexOf(RegExp(r'^\};', multiLine: true), start);
  final body = source.substring(start, end);
  return {
    for (final m in RegExp(
      r'^\s+(?:async\s+)?(\w+)\(([^)]*)\)\s*\{',
      multiLine: true,
    ).allMatches(body))
      m[1]!: _arity(m[2]!),
  };
}

int _arity(String params) =>
    params.split(',').where((p) => p.trim().isNotEmpty).length;

void main() {
  final standIns = File(
    'test/web/web_page_script_stand_ins.js',
  ).readAsStringSync();

  test('each cache_api.js stand-in matches the real function', () {
    final real = _windowFunctions(File('web/cache_api.js').readAsStringSync());
    final stood = _windowFunctions(standIns);
    expect(stood, isNotEmpty);
    for (final MapEntry(:key, :value) in stood.entries) {
      expect(real, containsPair(key, value), reason: 'window.$key');
    }
  });

  test('each opfs_helper.js stand-in matches the real method', () {
    final real = _opfsMethods(File('web/opfs_helper.js').readAsStringSync());
    final stood = _opfsMethods(standIns);
    expect(stood, isNotEmpty);
    for (final MapEntry(:key, :value) in stood.entries) {
      expect(real, containsPair(key, value), reason: 'flutterGemmaOPFS.$key');
    }
  });
}
