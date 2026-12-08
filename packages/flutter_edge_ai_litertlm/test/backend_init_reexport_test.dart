// An app that imports only this package names and catches core's
// BackendInitException and BackendInitAttemptFailure: the barrel re-exports
// them (they lived here up to 1.23 and moved to core in 2.9.0).
// Core only for the enum the attempt needs; the two names come from this
// package's barrel alone.
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show PreferredBackend;
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('BackendInitException is named and caught through this package '
      'alone', () {
    BackendInitException? caught;
    try {
      throw BackendInitException(
        attempts: [
          BackendInitAttemptFailure(
            backend: PreferredBackend.gpu,
            error: StateError('no gpu'),
            stackTrace: StackTrace.empty,
          ),
        ],
      );
    } on BackendInitException catch (e) {
      caught = e;
    }
    expect(caught.lastAttempt.backend, PreferredBackend.gpu);
  });
}
