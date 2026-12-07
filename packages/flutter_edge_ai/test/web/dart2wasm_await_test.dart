@TestOn('browser')
library;

// dart2wasm of Dart 3.13.1 (Flutter 3.47.1, the llama connector's CI SDK)
// evaluates a logical expression whose first operand is `!await ...` wrongly:
// `!await t() && !await f()` is true, `!await f() || !await t()` is false.
// A negated await as the second operand is read right (the second test
// passes on 3.47.1). Dart 3.14.0 (Flutter 3.50) and dart2js are right. Core
// awaits a first operand into a local (activation_step.dart,
// web_model_manager.dart, flutter_edge_ai.dart's uninstallModel).
//
// Run: flutter test --platform chrome --wasm test/web/dart2wasm_await_test.dart

import 'package:flutter_test/flutter_test.dart';

Future<bool> _true() async => true;
Future<bool> _false() async => false;

void main() {
  test('a negated await as the first operand of && and ||', () async {
    expect(!await _true() && !await _false(), isFalse);
    expect(!await _false() && !await _true(), isFalse);
    expect(!await _false() || !await _true(), isTrue);
    expect(!await _true() || !await _true(), isFalse);
  });

  // The shapes of embedder_loader.dart and install_expectations.dart.
  test('a negated await as the second operand of && and ||', () async {
    final yes = DateTime.now().year > 0;
    expect(yes && !await _true(), isFalse);
    expect(yes && !await _false(), isTrue);
    expect(!yes || !await _true(), isFalse);
    expect(!yes || !await _false(), isTrue);
  });
}
