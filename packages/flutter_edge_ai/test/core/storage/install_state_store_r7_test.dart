// R7 (design 5.1): the install-state store uses the legacy SharedPreferences
// API, whose Android writes go through commit(). A source check, so on the
// VM only (it reads the file); the contract suite itself runs in browsers too.
//
// Run: flutter test test/core/storage/install_state_store_r7_test.dart

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('R7: the legacy SharedPreferences API, never SharedPreferencesAsync '
      '(commit() on Android)', () {
    final source = File(
      'lib/src/infrastructure/shared_preferences_install_state_store.dart',
    ).readAsLinesSync().where((l) => !l.trimLeft().startsWith('//')).join('\n');
    expect(source, isNot(contains('SharedPreferencesAsync')));
    expect(source, isNot(contains('SharedPreferencesWithCache')));
    expect(source, contains('SharedPreferences.getInstance'));
  });
}
