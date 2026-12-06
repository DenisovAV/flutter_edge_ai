// Every public type of the package's API is @experimental (0.x promises no
// compatibility). The annotation must sit directly on the declaration: a
// line inserted between them moves it, and the doc comment, to that line.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final _decl = RegExp(
  r'^(final |sealed |abstract |base |interface |mixin )*'
  r'(class|enum|mixin|extension type|typedef) ([A-Z]\w*)',
);

void main() {
  test('every public API type is directly annotated @experimental', () {
    final files = [
      ...Directory('lib/src/api').listSync().whereType<File>(),
      ...Directory('lib').listSync().whereType<File>(),
    ].where((f) => f.path.endsWith('.dart'));
    final missing = <String>[];
    var checked = 0;
    for (final f in files) {
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final m = _decl.firstMatch(lines[i]);
        if (m == null) continue;
        checked++;
        if (i == 0 || lines[i - 1].trim() != '@experimental') {
          missing.add('${f.path}:${i + 1} ${m.group(3)}');
        }
      }
    }
    expect(checked, greaterThan(10), reason: 'the scan found the API types');
    expect(missing, isEmpty);
  });
}
