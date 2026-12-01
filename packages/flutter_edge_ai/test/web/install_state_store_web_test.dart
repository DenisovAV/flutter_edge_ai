// Install storage v2 on the web (PR 1 review, item 32): C8 counts what
// localStorage keeps (each value JSON-encoded under the plugin's `flutter.`
// prefix), and a web `fromFile` source never reaches an artifact key (item
// 22): a FileSource cannot be made on the web at all.
@TestOn('browser')
library;

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'C8 on the web measures the JSON-encoded value: quotes count twice',
    () async {
      SharedPreferences.setMockInitialValues({});
      final store = SharedPreferencesInstallStateStore();
      await store.open();
      // Natively within the per-value limit; JSON-encoded, over it.
      final quotes = '"' * (maxValueLength ~/ 2 + 1);
      await expectLater(
        store.put('inst_q', quotes),
        throwsA(isA<InstallStateWriteException>()),
      );
      expect(await store.read('inst_q'), isNull);
      await store.put('inst_q', '"' * (maxValueLength ~/ 2 - 8));
      expect(await store.read('inst_q'), hasLength(maxValueLength ~/ 2 - 8));
    },
  );

  test(
    'item 22: a FileSource, relative or absolute, is refused on the web',
    () {
      for (final path in ['assets/models/x.task', '/models/x.task']) {
        expect(() => FileSource(path), throwsUnsupportedError);
      }
    },
  );
}
