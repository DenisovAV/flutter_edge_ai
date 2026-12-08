// Importing both core and this package is not ambiguous: the package
// re-exports core's own declarations, so each name is one element.
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as core;
// The point of this file: both libraries imported unprefixed, and the names
// used unprefixed below still resolve (an ambiguous import would not compile).
// ignore: unnecessary_import
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart' as lm;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('both libraries name the same BackendInitException', () {
    final failure = BackendInitAttemptFailure(
      backend: PreferredBackend.cpu,
      error: StateError('no cpu'),
      stackTrace: StackTrace.empty,
    );
    final e = BackendInitException(attempts: [failure]);
    expect(e, isA<core.BackendInitException>());
    expect(e, isA<lm.BackendInitException>());
    expect(failure, isA<lm.BackendInitAttemptFailure>());
    expect(core.BackendInitException, same(lm.BackendInitException));
    expect(core.BackendInitAttemptFailure, same(lm.BackendInitAttemptFailure));
  });
}
