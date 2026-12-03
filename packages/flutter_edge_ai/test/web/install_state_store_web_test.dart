// The install-state store over the real web SharedPreferences plugin
// (localStorage), in a browser: what it stores, and a value of another type
// another writer left under the namespace.
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_web/shared_preferences_web.dart';

JSObject get _localStorage => globalContext['localStorage']! as JSObject;

String? _get(String key) =>
    (_localStorage.callMethod<JSAny?>('getItem'.toJS, key.toJS) as JSString?)
        ?.toDart;

void _set(String key, String value) =>
    _localStorage.callMethod<JSAny?>('setItem'.toJS, key.toJS, value.toJS);

/// A store over the real web plugin and an empty localStorage. Called in
/// the test body: the plugin set in setUp never answered.
SharedPreferencesInstallStateStore _fresh() {
  _localStorage.callMethod<JSAny?>('clear'.toJS);
  SharedPreferencesStorePlatform.instance = SharedPreferencesPlugin();
  SharedPreferences.resetStatic();
  return SharedPreferencesInstallStateStore();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final originalPlatform = SharedPreferencesStorePlatform.instance;
  tearDown(() {
    SharedPreferencesStorePlatform.instance = originalPlatform;
    SharedPreferences.resetStatic();
  });

  test('a put lands in localStorage under flutter.fea_v2_', () async {
    final store = _fresh();
    await store.put('inst_a', 'v');
    expect(_get('flutter.fea_v2_inst_a'), '"v"');
    expect(await store.read('inst_a'), 'v');
    await store.remove('inst_a');
    expect(_get('flutter.fea_v2_inst_a'), isNull);
  });

  test('a value of another type another writer left is absent from read and '
      'readPrefix, and can be removed', () async {
    final store = _fresh();
    _set('flutter.fea_v2_inst_x', '3');
    _set('flutter.fea_v2_inst_a', '"one"');
    expect(await store.read('inst_x'), isNull);
    expect(await store.readPrefix('inst_'), {'inst_a': 'one'});
    await store.remove('inst_x');
    expect(_get('flutter.fea_v2_inst_x'), isNull);
  });
}
