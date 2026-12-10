// Section 38's GPU cache label (native/litert_lm/program_cache_label.py)
// hashes the patches that change generated GPU code. Every ML Drift patch
// does, so each one must be in its lists: a new ML Drift patch left out would
// change the kernels without changing the label, and an upgraded app would
// restore another build's programs.

import 'dart:io';

import 'package:test/test.dart';

String _labelSource() => File(
  'native/litert_lm/program_cache_label.py',
).readAsStringSync().replaceAll('\r\n', '\n');

/// The names in `<name> = [ … ]` of program_cache_label.py.
List<String> _pythonList(String source, String name) {
  final block = RegExp(
    '^$name = \\[\n(.*?)^\\]',
    multiLine: true,
    dotAll: true,
  ).firstMatch(source);
  expect(block, isNotNull, reason: '$name = [ … ] not found');
  final names = [
    for (final m in RegExp(r'"([^"]+)"').allMatches(block!.group(1)!))
      m.group(1)!,
  ];
  expect(names, isNotEmpty, reason: '$name is empty');
  return names;
}

Set<String> _patchFiles() => Directory(
  'native/litert_lm/patches',
).listSync().whereType<File>().map((f) => f.uri.pathSegments.last).toSet();

void main() {
  test('every ML Drift patch is an input of the GPU cache label', () {
    final source = _labelSource();
    final listed = {
      ..._pythonList(source, 'CODEGEN_PATCHES'),
      ..._pythonList(source, 'ANDROID_CODEGEN_PATCHES'),
    };
    final mlDrift = _patchFiles().where(
      (name) => name.startsWith('ml_drift_') && name.endsWith('.patch'),
    );
    expect(mlDrift, isNotEmpty);
    for (final name in mlDrift) {
      expect(
        listed,
        contains(name),
        reason: '$name is not in CODEGEN_PATCHES or ANDROID_CODEGEN_PATCHES',
      );
    }
  });

  test('every patch the label names exists', () {
    final source = _labelSource();
    final patches = _patchFiles();
    for (final name in [
      ..._pythonList(source, 'CODEGEN_PATCHES'),
      ..._pythonList(source, 'ANDROID_CODEGEN_PATCHES'),
    ]) {
      expect(patches, contains(name), reason: '$name is listed but missing');
    }
  });
}
