// Why an ONNX (ORT-GenAI) model did not load on the backend asked for. Plain
// Dart, exported on every platform, so an app that catches them compiles for
// the web too. Shaped like `flutter_edge_ai_litertlm`'s
// `BackendInitException`, under names of its own so an app that imports both
// packages has no clash.

import 'package:flutter_edge_ai/engine.dart' show PreferredBackend;

/// One backend an ONNX model load tried, and why it failed.
class OnnxBackendInitAttemptFailure {
  const OnnxBackendInitAttemptFailure({
    required this.backend,
    required this.error,
    required this.stackTrace,
  });

  /// The backend this attempt asked for.
  final PreferredBackend backend;

  /// Why it failed: ORT-GenAI's own error for a model it would not create on
  /// that backend's execution provider, an [UnsupportedError] for a backend
  /// with no execution provider in this build (nothing was loaded), or a
  /// [StateError] for a model that loaded on another device than asked for.
  final Object error;

  /// Stack trace captured with [error].
  final StackTrace stackTrace;

  @override
  String toString() => '${backend.name}: $error';
}

/// Every backend an ONNX model load tried failed: one attempt with
/// `OnnxEngine(backendFallback: false)`, else one per backend of the fallback
/// order. [attempts] says why each failed.
class OnnxBackendInitException implements Exception {
  OnnxBackendInitException({
    required Iterable<OnnxBackendInitAttemptFailure> attempts,
  }) : attempts = List.unmodifiable(attempts) {
    if (this.attempts.isEmpty) {
      throw ArgumentError.value(
        attempts,
        'attempts',
        'must contain at least one failed backend attempt',
      );
    }
  }

  /// Failed backend attempts in the order they were tried.
  final List<OnnxBackendInitAttemptFailure> attempts;

  /// Last backend attempt, usually the most actionable failure.
  OnnxBackendInitAttemptFailure get lastAttempt => attempts.last;

  @override
  String toString() {
    final failures = attempts.join('; ');
    if (attempts.length == 1) {
      return 'OnnxBackendInitException: the model did not load on '
          '${lastAttempt.backend.name}: $failures';
    }
    return 'OnnxBackendInitException: every backend failed. Last attempted '
        '${lastAttempt.backend.name}. Attempts: $failures';
  }
}
