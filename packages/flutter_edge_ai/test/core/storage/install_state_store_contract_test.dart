// The InstallStateStore contracts (design 5.1) every implementation runs:
// InMemoryInstallStateStore and SharedPreferencesInstallStateStore over the
// mocked plugin store. C1-C3 under a real process kill are the
// process-death test's (tool/install_store_process_death/); here: C5
// enumeration, C6 typed failure, C7 namespace, C8 size.
//
// Run: flutter test test/core/storage/install_state_store_contract_test.dart

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Each store starts from [initial] (keys relative to the namespace).
  for (final (name, create)
      in <(String, Future<InstallStateStore> Function([Map<String, String>?]))>[
        (
          'InMemoryInstallStateStore',
          ([initial]) async => InMemoryInstallStateStore(initial),
        ),
        (
          'SharedPreferencesInstallStateStore',
          ([initial]) async {
            SharedPreferences.setMockInitialValues({
              for (final MapEntry(:key, :value) in (initial ?? {}).entries)
                '$installStateNamespace$key': value,
            });
            return SharedPreferencesInstallStateStore();
          },
        ),
      ]) {
    group(name, () {
      late InstallStateStore store;
      setUp(() async {
        store = await create();
        await store.open();
      });

      test('reads back what it stored, and null for an absent key', () async {
        await store.put('inst_a', 'one');
        expect(await store.read('inst_a'), 'one');
        expect(await store.read('inst_b'), isNull);
      });

      test('C5: readPrefix returns exactly the keys last put', () async {
        await store.put('inst_a', '1');
        await store.put('inst_b', '2');
        await store.put('op_c', '3');
        await store.put('inst_b', '22');
        await store.remove('inst_a');
        expect(await store.readPrefix('inst_'), {'inst_b': '22'});
        expect(await store.readPrefix('op_'), {'op_c': '3'});
        expect(await store.readPrefix('none_'), isEmpty);
      });

      test('removing an absent key succeeds', () async {
        await store.remove('never');
        expect(await store.read('never'), isNull);
      });

      test('C8: a value over 256 KiB code units is refused', () async {
        final big = 'x' * (maxValueLength + 1);
        await expectLater(
          store.put('inst_big', big),
          throwsA(isA<InstallStateWriteException>()),
        );
        expect(await store.read('inst_big'), isNull);
        await store.put('inst_edge', 'x' * maxValueLength);
        expect((await store.read('inst_edge'))!.length, maxValueLength);
      });

      test('C8: the namespace is held to 2 MiB code units', () async {
        final chunk = 'y' * (maxValueLength - 64);
        var written = 0;
        InstallStateWriteException? refused;
        for (var i = 0; i < 20; i++) {
          try {
            await store.put('inst_$i', chunk);
            written++;
          } on InstallStateWriteException catch (e) {
            refused = e;
            break;
          }
        }
        expect(refused, isNotNull);
        expect(written, maxNamespaceLength ~/ (chunk.length + 20));
        // Rewriting a stored key with a value of the same size still fits,
        // and so does one a little longer: its old value does not count
        // twice.
        await store.put('inst_0', chunk);
        await store.put('inst_0', '${chunk}z');
      });

      test('C8 (item 26): a write no longer than the value it replaces is '
          'never refused, even in a namespace over its limit', () async {
        // Over the limit, as a later release or a smaller limit may leave
        // it.
        final full = await create({
          for (var i = 0; i < 10; i++) 'inst_$i': 'y' * (maxValueLength - 64),
        });
        await full.open();
        await full.put('inst_0', 'y' * 100);
        expect(await full.read('inst_0'), 'y' * 100);
        await full.put('inst_1', 'y' * (maxValueLength - 64));
        // A write that grows is still refused.
        await expectLater(
          full.put('inst_0', 'y' * 101),
          throwsA(isA<InstallStateWriteException>()),
        );
        await expectLater(
          full.put('inst_new', 'v'),
          throwsA(isA<InstallStateWriteException>()),
        );
      });
    });
  }

  group('SharedPreferencesInstallStateStore', () {
    test('C7: every key is stored under fea_v2_', () async {
      SharedPreferences.setMockInitialValues({'model_index': '[]'});
      final store = SharedPreferencesInstallStateStore();
      await store.open();
      await store.put('inst_a', 'v');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('fea_v2_inst_a'), 'v');
      expect(prefs.getString('model_index'), '[]');
      // A 2.8 key never shows through the store.
      expect(await store.readPrefix(''), {'inst_a': 'v'});
    });

    test('C6: a write the platform answers false for throws typed, and the '
        'cache is reloaded', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore();
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final store = SharedPreferencesInstallStateStore();
      await store.open();
      failing.fail = true;
      await expectLater(
        store.put('inst_a', 'v'),
        throwsA(
          isA<InstallStateWriteException>().having(
            (e) => e.key,
            'key',
            'inst_a',
          ),
        ),
      );
      // The legacy API had cached the value; the reload dropped it.
      expect(await store.read('inst_a'), isNull);
      expect(failing.reloads, greaterThan(0));
      failing.fail = false;
      await store.put('inst_a', 'v');
      failing.fail = true;
      await expectLater(
        store.remove('inst_a'),
        throwsA(isA<InstallStateWriteException>()),
      );
      expect(await store.read('inst_a'), 'v');
    });

    test('C6: a write the platform throws on is typed too', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore()..throwInstead = true;
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final store = SharedPreferencesInstallStateStore();
      await store.open();
      failing.fail = true;
      await expectLater(
        store.put('inst_a', 'v'),
        throwsA(
          isA<InstallStateWriteException>().having(
            (e) => '${e.cause}',
            'cause',
            contains('QuotaExceededError'),
          ),
        ),
      );
    });

    test('item 32: a value of another type under fea_v2_ is said once, read '
        'as absent, and costs no other key; its text counts in C8', () async {
      SharedPreferences.setMockInitialValues({
        'fea_v2_inst_x': 3,
        'fea_v2_inst_a': 'one',
      });
      final store = SharedPreferencesInstallStateStore();
      await store.open();
      final said = <String>[];
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) => said.add(message ?? '');
      try {
        expect(await store.readPrefix('inst_'), {'inst_a': 'one'});
        expect(await store.readPrefix('inst_'), {'inst_a': 'one'});
      } finally {
        debugPrint = print;
      }
      expect(said.where((m) => m.contains('fea_v2_inst_x')), hasLength(1));
      expect(await store.read('inst_x'), isNull);
      await store.put('inst_y', 'v');
      expect(await store.read('inst_y'), 'v');

      // Room a stray value takes: a list of nearly the whole budget.
      SharedPreferences.setMockInitialValues({
        'fea_v2_inst_big': <String>['y' * (maxNamespaceLength - 16)],
      });
      final full = SharedPreferencesInstallStateStore();
      await full.open();
      await expectLater(
        full.put('inst_y', 'v' * 64),
        throwsA(isA<InstallStateWriteException>()),
      );
    });

    test(
      'item 38: read says a value of another type too, the marker key '
      'included, and reads it as absent; an absent key is said nothing',
      () async {
        SharedPreferences.setMockInitialValues({'fea_v2_store': 7});
        final store = SharedPreferencesInstallStateStore();
        await store.open();
        final said = <String>[];
        final print = debugPrint;
        debugPrint = (message, {wrapWidth}) => said.add(message ?? '');
        try {
          expect(await store.read('store'), isNull);
          expect(await store.read('store'), isNull);
          expect(await store.read('inst_absent'), isNull);
        } finally {
          debugPrint = print;
        }
        expect(said, hasLength(1));
        expect(said.single, contains('fea_v2_store'));
        expect(said.single, contains('int'));
      },
    );

    test('R7: the legacy SharedPreferences API, never SharedPreferencesAsync '
        '(commit() on Android)', () {
      final source = File(
        'lib/src/infrastructure/shared_preferences_install_state_store.dart',
      ).readAsLinesSync().where((l) => !l.trimLeft().startsWith('//')).join('\n');
      expect(source, isNot(contains('SharedPreferencesAsync')));
      expect(source, isNot(contains('SharedPreferencesWithCache')));
      expect(source, contains('SharedPreferences.getInstance'));
    });
  });
}

/// A plugin store whose writes the platform refuses while [fail] is set.
final class _FailingStore extends SharedPreferencesStorePlatform {
  final Map<String, Object> _values = {};
  bool fail = false;
  bool throwInstead = false;
  int reloads = 0;

  @override
  Future<bool> clear() async => true;

  @override
  Future<Map<String, Object>> getAll() async {
    reloads++;
    return Map.of(_values);
  }

  @override
  Future<bool> remove(String key) async {
    if (fail) return false;
    _values.remove(key);
    return true;
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (fail && throwInstead) throw StateError('QuotaExceededError');
    if (fail) return false;
    _values[key] = value;
    return true;
  }
}
