// sameModelSource: what tells an uninstall that the model it closed was
// replaced by another with the same file names (Codex #941 P1).
//
// Run: flutter test test/core/same_model_source_test.dart

import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show sameModelSource;

void main() {
  test('one URL, refreshed or not, is one source; another URL is not', () {
    expect(
      sameModelSource(
        ModelSource.network('https://example.com/m.task?sig=1'),
        ModelSource.network('https://example.com/m.task?sig=2'),
      ),
      isTrue,
    );
    expect(
      sameModelSource(
        ModelSource.network('https://example.com/m.task'),
        ModelSource.network('https://example.com/other/m.task'),
      ),
      isFalse,
    );
  });

  test('a file the app passed is the same source at the same path only', () {
    expect(
      sameModelSource(
        ModelSource.file('/a/m.task'),
        ModelSource.file('/a/m.task'),
      ),
      isTrue,
    );
    expect(
      sameModelSource(
        ModelSource.file('/a/m.task'),
        ModelSource.file('/b/m.task'),
      ),
      isFalse,
    );
  });

  test('sources of two kinds are never the same', () {
    expect(
      sameModelSource(
        ModelSource.asset('assets/m.task'),
        ModelSource.network('https://example.com/m.task'),
      ),
      isFalse,
    );
  });
}
