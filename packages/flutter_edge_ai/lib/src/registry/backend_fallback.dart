// Backend fallback for engines: why a model did not load on the backends it
// was tried on (`BackendInitException`, which apps catch), and the loop that
// tries them in order (`initializeWithBackendFallback`, engine SPI). Plain
// Dart — no dart:io, no dart:ffi — so it is on every platform's graph.

import 'dart:async';
import 'dart:developer' as developer;

import '../domain/platform_types.dart';

/// One backend a model load tried, and why it failed.
class BackendInitAttemptFailure {
  const BackendInitAttemptFailure({
    required this.backend,
    required this.error,
    required this.stackTrace,
  });

  /// The backend this attempt asked for.
  final PreferredBackend backend;

  /// Why it failed, as the engine reported it: the engine's own exception
  /// type (see the engine package's documentation), or an [UnsupportedError]
  /// for a backend the engine has nothing for here.
  final Object error;

  /// Stack trace captured with [error].
  final StackTrace stackTrace;

  @override
  String toString() => '${backend.name}: $error';
}

/// Every backend a model load tried failed: one attempt when the engine
/// makes exactly one (an engine's `backendFallback: false`, a model that runs
/// on one backend only), else one per backend of its fallback order.
/// [attempts] says why each failed.
class BackendInitException implements Exception {
  BackendInitException({required Iterable<BackendInitAttemptFailure> attempts})
    : attempts = List.unmodifiable(attempts) {
    if (this.attempts.isEmpty) {
      throw ArgumentError.value(
        attempts,
        'attempts',
        'must contain at least one failed backend attempt',
      );
    }
  }

  /// Failed backend attempts in the order they were tried.
  final List<BackendInitAttemptFailure> attempts;

  /// Last backend attempt, usually the most actionable failure.
  BackendInitAttemptFailure get lastAttempt => attempts.last;

  @override
  String toString() {
    final failures = attempts.join('; ');
    if (attempts.length == 1) {
      return 'BackendInitException: the model did not load on '
          '${lastAttempt.backend.name}: $failures';
    }
    return 'BackendInitException: every backend failed. '
        'Last attempted ${lastAttempt.backend.name}. '
        'Attempts: $failures';
  }
}

/// Tries [backends] in order — [createClient], then [initializeClient] on
/// that backend — and returns the first client that initializes, with its
/// backend. A client whose attempt failed is shut down ([shutdownClient],
/// awaited) before the next one is created.
///
/// Each failure is printed as one `[flutter_edge_ai] WARNING: [logTag] …`
/// line — `print`, the channel that reaches both a release build and a
/// `flutter run` terminal — and logged with its error and stack trace through
/// `dart:developer` for DevTools. When every backend fails, a
/// [BackendInitException] with every attempt is thrown with the last
/// attempt's stack trace.
///
/// What is the engine's own is passed in:
/// - [isAttemptFailure]: which errors are a failed attempt (default: any
///   [Exception]). Anything else — a programming error — propagates as it
///   is, and that client is not shut down.
/// - [isFatal]: a failure no other backend can avoid. The client is shut
///   down and [fatalError] (default: the error itself) is thrown at once.
/// - [skipAttempt]: a failure that means the backend is not there at all
///   rather than that it failed. With backends left it is no attempt: the
///   client is shut down and [skipNotice] (backend, error, the backends left)
///   is printed instead; as the last backend it is a failed attempt.
/// - [wireName]: how a backend is named in the lines (default: its name).
///
/// Notices about backends the engine left out before calling this — a
/// request the host or the model file cannot honour — are the engine's to
/// print.
Future<({T client, PreferredBackend activeBackend})>
initializeWithBackendFallback<T>({
  required List<PreferredBackend> backends,
  required String logTag,
  required T Function() createClient,
  required Future<void> Function(T client, PreferredBackend backend)
  initializeClient,
  required FutureOr<void> Function(T client) shutdownClient,
  bool Function(Object error)? isAttemptFailure,
  bool Function(Object error)? isFatal,
  Object Function(
    PreferredBackend backend,
    Object error,
    StackTrace stackTrace,
  )?
  fatalError,
  bool Function(PreferredBackend backend, Object error)? skipAttempt,
  String Function(
    PreferredBackend backend,
    Object error,
    List<PreferredBackend> rest,
  )?
  skipNotice,
  String Function(PreferredBackend backend)? wireName,
}) async {
  if (backends.isEmpty) {
    throw StateError('No backend candidates are available.');
  }
  final wire = wireName ?? (PreferredBackend b) => b.name;
  final attempts = <BackendInitAttemptFailure>[];

  for (final (index, backend) in backends.indexed) {
    final client = createClient();
    try {
      await initializeClient(client, backend);
      return (client: client, activeBackend: backend);
    } catch (error, stackTrace) {
      if (!(isAttemptFailure?.call(error) ?? error is Exception)) rethrow;
      if (isFatal?.call(error) ?? false) {
        await shutdownClient(client);
        final thrown = fatalError?.call(backend, error, stackTrace) ?? error;
        if (identical(thrown, error)) rethrow;
        Error.throwWithStackTrace(thrown, stackTrace);
      }
      final rest = backends.sublist(index + 1);
      if (rest.isNotEmpty && (skipAttempt?.call(backend, error) ?? false)) {
        await shutdownClient(client);
        _warn(
          '$logTag '
          '${skipNotice?.call(backend, error, rest) ?? '${wire(backend)} was requested, but $error — trying ${rest.map(wire).join(" -> ")} instead. InferenceModel.activeBackend names what actually ran.'}',
        );
        continue;
      }
      attempts.add(
        BackendInitAttemptFailure(
          backend: backend,
          error: error,
          stackTrace: stackTrace,
        ),
      );
      await shutdownClient(client);
      developer.log(
        '$logTag ${wire(backend)} backend failed: $error',
        name: 'flutter_edge_ai',
        level: 900,
        error: error,
        stackTrace: stackTrace,
      );
      final next = rest.isEmpty
          ? 'no candidates are left'
          : 'trying the next candidate';
      _warn('$logTag ${wire(backend)} backend failed, $next: $error');
    }
  }

  final exception = BackendInitException(attempts: attempts);
  Error.throwWithStackTrace(exception, exception.lastAttempt.stackTrace);
}

void _warn(String message) {
  // ignore: avoid_print
  print('[flutter_edge_ai] WARNING: $message');
}
