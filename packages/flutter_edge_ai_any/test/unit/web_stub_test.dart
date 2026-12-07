// The web arm (lib/src/native/web_runtime.dart) run on the VM: what an app
// compiled for the web gets from the public API.
import 'package:flutter_edge_ai_any/flutter_edge_ai_any.dart';
// ignore: implementation_imports
import 'package:flutter_edge_ai_any/src/native/any_native.dart'
    show debugAnyNativeOverride;
// ignore: implementation_imports
import 'package:flutter_edge_ai_any/src/native/web_runtime.dart' as web;
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() => debugAnyNativeOverride = web.createAnyNative());
  tearDown(() => debugAnyNativeOverride = null);

  test('open, newMnemonic and newDeviceKey throw UnsupportedError', () async {
    await expectLater(
      AnySyncAccount.open(
        dataDirectory: '/x/sdk',
        indexDirectory: '/x/index',
        mnemonic: 'm',
        deviceKey: 'k',
        nodeConfYaml: '',
      ),
      throwsUnsupportedError,
    );
    await expectLater(AnySyncAccount.newMnemonic(), throwsUnsupportedError);
    await expectLater(AnySyncAccount.newDeviceKey(), throwsUnsupportedError);
  });
}
