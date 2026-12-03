// The InstallStateStore contracts (design 5.1) every implementation runs:
// InMemoryInstallStateStore and SharedPreferencesInstallStateStore over the
// mocked plugin store. C1-C3 under a real process kill belong to the
// device session before the release (design r22, 0.1); here: C5
// enumeration, C6 typed failure, C7 namespace.
//
// Run: flutter test test/core/storage/install_state_store_contract_test.dart

import 'dart:async';

import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The plugin store the tests below replace, put back after each test so
  // no suite that runs after them (the browser companions import this one)
  // inherits a failing store.
  final originalPlatform = SharedPreferencesStorePlatform.instance;
  tearDown(() {
    SharedPreferencesStorePlatform.instance = originalPlatform;
    SharedPreferences.resetStatic();
  });

  // Each store starts empty.
  for (final (name, create) in <(String, Future<InstallStateStore> Function())>[
    ('InMemoryInstallStateStore', () async => InMemoryInstallStateStore()),
    (
      'SharedPreferencesInstallStateStore',
      () async {
        SharedPreferences.setMockInitialValues({});
        return SharedPreferencesInstallStateStore();
      },
    ),
  ]) {
    group(name, () {
      late InstallStateStore store;
      setUp(() async {
        store = await create();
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
    });
  }

  group('SharedPreferencesInstallStateStore', () {
    test('C7: every key is stored under fea_v2_', () async {
      SharedPreferences.setMockInitialValues({
        PreferencesKeys.installedModels: ['a.task'],
      });
      final store = SharedPreferencesInstallStateStore();
      await store.read('warm');
      await store.put('inst_a', 'v');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('fea_v2_inst_a'), 'v');
      expect(prefs.getStringList(PreferencesKeys.installedModels), ['a.task']);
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
      await store.read('warm');
      // The first load reads the platform too: count from here.
      failing.reloads = 0;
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
      expect(failing.reloads, 1);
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
      await store.read('warm');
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
      // The cache was reloaded from the platform: the value is gone.
      expect(await store.read('inst_a'), isNull);
    });

    test('item 87: a failed reload keeps its stack trace', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore();
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final store = SharedPreferencesInstallStateStore();
      await store.read('warm');
      failing
        ..fail = true
        ..reloadThrows = true;
      InstallStateWriteException? failure;
      try {
        await store.put('inst_a', 'v');
      } on InstallStateWriteException catch (e) {
        failure = e;
      }
      expect(failing.reloadTrace, isNotNull);
      expect('${failure!.reloadStackTrace}', '${failing.reloadTrace}');
    });

    test('item 81: a platform error keeps its stack trace', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore()..throwInstead = true;
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final store = SharedPreferencesInstallStateStore();
      await store.read('warm');
      failing.fail = true;
      StackTrace? trace;
      try {
        await store.put('inst_a', 'v');
      } on InstallStateWriteException catch (_, st) {
        trace = st;
      }
      expect(failing.thrownTrace, isNotNull);
      expect('$trace', '${failing.thrownTrace}');
    });

    test('item 59: remove reaches the platform for a key this engine\'s '
        'cache does not hold (another tab or writer put it)', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore();
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final store = SharedPreferencesInstallStateStore();
      await store.read('warm');
      failing.values['flutter.fea_v2_inst_x'] = 'theirs';
      expect(await store.read('inst_x'), isNull, reason: 'not in the cache');
      await store.remove('inst_x');
      expect(failing.values, isNot(contains('flutter.fea_v2_inst_x')));
    });

    test('item 58: a write that succeeds while a failed one reloads the '
        'cache is not dropped from it', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore()..failKeys.add('flutter.fea_v2_inst_a');
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final store = SharedPreferencesInstallStateStore();
      await store.read('warm');
      failing.reloadGate = Completer<void>();
      final a = store.put('inst_a', 'v');
      await failing.reloadStarted.future;
      // B is put while A's reload, snapshot taken, is still running.
      final b = store.put('inst_b', 'w');
      await Future<void>.delayed(Duration.zero);
      failing.reloadGate!.complete();
      await expectLater(a, throwsA(isA<InstallStateWriteException>()));
      await b;
      expect(await store.read('inst_b'), 'w');
      expect(await store.readPrefix('inst_'), {'inst_b': 'w'});
    });

    test('item 81: writes through two store instances share one lane, so '
        'a failed write\'s reload does not drop the other\'s', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore()..failKeys.add('flutter.fea_v2_inst_a');
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final first = SharedPreferencesInstallStateStore();
      final second = SharedPreferencesInstallStateStore();
      await first.read('warm');
      failing.reloadGate = Completer<void>();
      final a = first.put('inst_a', 'v');
      await failing.reloadStarted.future;
      final b = second.put('inst_b', 'w');
      await Future<void>.delayed(Duration.zero);
      failing.reloadGate!.complete();
      await expectLater(a, throwsA(isA<InstallStateWriteException>()));
      await b;
      expect(await first.read('inst_b'), 'w');
      expect(await second.readPrefix('inst_'), {'inst_b': 'w'});
    });

    test('item 58: a reload that fails is reported in the write\'s '
        'exception, not swallowed', () async {
      SharedPreferences.setMockInitialValues({});
      final failing = _FailingStore();
      SharedPreferencesStorePlatform.instance = failing;
      SharedPreferences.resetStatic();
      final store = SharedPreferencesInstallStateStore();
      await store.read('warm');
      failing
        ..fail = true
        ..reloadThrows = true;
      await expectLater(
        store.put('inst_a', 'v'),
        throwsA(
          isA<InstallStateWriteException>()
              .having(
                (e) => '${e.reloadError}',
                'reloadError',
                contains('platform read failed'),
              )
              .having(
                (e) => e.message,
                'message',
                'not stored (the platform answered false); cache not '
                    'reloaded',
              ),
        ),
      );
    });

    test('a value of another type under fea_v2_ reads as absent; the '
        'others read on', () async {
      SharedPreferences.setMockInitialValues({
        'fea_v2_inst_x': 3,
        'fea_v2_inst_a': 'one',
        'fea_v2_store': 7,
      });
      final store = SharedPreferencesInstallStateStore();
      await store.read('warm');
      expect(await store.readPrefix('inst_'), {'inst_a': 'one'});
      expect(await store.read('inst_x'), isNull);
      expect(await store.read('store'), isNull);
    });
  });
}

/// A plugin store whose writes the platform refuses while [fail] is set,
/// or for the keys in [failKeys]. A reload can be held open at [reloadGate]
/// (its snapshot taken when it starts, as a platform read is) or made to
/// throw ([reloadThrows]).
final class _FailingStore extends SharedPreferencesStorePlatform {
  final Map<String, Object> values = {};
  bool fail = false;
  final Set<String> failKeys = {};
  bool throwInstead = false;
  StackTrace? thrownTrace;
  StackTrace? reloadTrace;
  int reloads = 0;
  Completer<void>? reloadGate;
  final Completer<void> reloadStarted = Completer<void>();
  bool reloadThrows = false;

  @override
  Future<bool> clear() async => true;

  @override
  Future<Map<String, Object>> getAll() async {
    reloads++;
    if (reloadThrows) {
      final trace = reloadTrace = StackTrace.current;
      Error.throwWithStackTrace(StateError('platform read failed'), trace);
    }
    final snapshot = Map.of(values);
    if (reloadGate case final gate?) {
      if (!reloadStarted.isCompleted) reloadStarted.complete();
      await gate.future;
    }
    return snapshot;
  }

  @override
  Future<bool> remove(String key) async {
    if (fail) return false;
    values.remove(key);
    return true;
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if ((fail || failKeys.contains(key)) && throwInstead) {
      final trace = thrownTrace = StackTrace.current;
      Error.throwWithStackTrace(StateError('QuotaExceededError'), trace);
    }
    if (fail || failKeys.contains(key)) return false;
    values[key] = value;
    return true;
  }
}
