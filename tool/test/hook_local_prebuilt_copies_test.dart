// The local prebuilt override block (`watchableAncestor`,
// `incompleteOverrideWarning`) is copied into four hooks, which publish
// independently and share no dependency a hook could import it from. The
// copies are held byte-identical here, so a fix to one reaches all four.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _copies = [
  'packages/litertlm_dart/hook/build.dart',
  'packages/flutter_edge_ai_onnx/lib/src/hook/local_prebuilt.dart',
  'packages/flutter_edge_ai_sqlite/hook/build.dart',
  'packages/flutter_edge_ai_any/hook/build.dart',
];

const _begin = '// ---- local prebuilt override: begin ';
const _end = '// ---- local prebuilt override: end ';

/// The repository root: `flutter test tool/test` runs from it, an IDE may
/// run this file from `tool/test/`.
Directory _root() {
  var dir = Directory.current;
  while (!File('${dir.path}/tool/test_all.sh').existsSync()) {
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError('no repository root above ${Directory.current.path}');
    }
    dir = parent;
  }
  return dir;
}

String _block(String path) {
  final source = File('${_root().path}/$path').readAsStringSync();
  final begin = source.indexOf(_begin);
  final end = source.indexOf(_end);
  expect(begin, isNot(-1), reason: '$path has no block');
  expect(source.indexOf(_begin, begin + 1), -1, reason: '$path has two');
  expect(end, greaterThan(begin), reason: '$path has no end of the block');
  return source.substring(begin, source.indexOf('\n', end));
}

void main() {
  test('every hook carries the same local prebuilt override block', () {
    final first = _block(_copies.first);
    expect(first, contains('Directory watchableAncestor(Directory dir)'));
    expect(first, contains('String? incompleteOverrideWarning('));
    for (final path in _copies.skip(1)) {
      expect(
        _block(path),
        first,
        reason: '$path differs from ${_copies.first}',
      );
    }
  });
}
