// Backend fallback for engines: why a model did not load on the backends it
// was tried on (`BackendInitException`, which apps catch), and the loop that
// tries them in order (`initializeWithBackendFallback`, engine SPI). Plain
// Dart — no dart:io, no dart:ffi — so it is on every platform's graph.

import 'dart:async';
import 'dart:developer' as developer;

import '../domain/platform_types.dart';
import '../utils/edge_ai_log.dart' show warnInRelease;

/// One backend a model load tried, and why it failed.
///
/// A plain class, as it shipped in flutter_edge_ai_litertlm; it may become
/// `final` in the next major.
class BackendInitAttemptFailure {
  const BackendInitAttemptFailure({
    required this.backend,
    required this.error,
    required this.stackTrace,
  });

  /// The backend the failure is about: the one the attempt asked for, or one
  /// an engine left out before attempting (see `priorAttempts` of
  /// `initializeWithBackendFallback`).
  final PreferredBackend backend;

  /// Why it failed, as the engine reported it: the engine's own error type
  /// (see the engine package's documentation).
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
///
/// A plain class, as it shipped in flutter_edge_ai_litertlm; it may become
/// `final` in the next major.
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
/// awaited) before the next one is created. A shutdown that throws is
/// printed and ends the loop: the [BackendInitException] keeps the attempt's
/// own error, and no other backend loads beside a client that may still hold
/// its resources. On a fatal error the fatal error is thrown either way.
///
/// Each failure is printed as one `[flutter_edge_ai] WARNING: [logTag] …`
/// line — `print`, the channel that reaches both a release build and a
/// `flutter run` terminal — and logged with its error and stack trace through
/// `dart:developer` for DevTools. When every backend fails, a
/// [BackendInitException] with [priorAttempts] and every attempt is thrown
/// with the last attempt's stack trace.
///
/// What is the engine's own is passed in:
/// - [priorAttempts]: backends the engine left out before calling this (no
///   provider for them here, say), listed first in the exception. With none
///   left in [backends] the exception is thrown at once; the engine prints
///   its own notice about them.
/// - [isAttemptFailure]: which errors are a failed attempt (default: any
///   [Exception]). Anything else — a programming error — propagates as it
///   is, and that client is not shut down; an engine whose client holds
///   native state across such an error widens this.
/// - [isFatal]: a failure no other backend can avoid. The client is shut
///   down and [fatalError] (default: the error itself) is thrown at once,
///   with the failure's stack trace; it receives the attempts so far,
///   [priorAttempts] included, which the default drops.
/// - [skipAttempt]: a failure that means the backend is not there at all
///   rather than that it failed. With backends left it is no attempt: the
///   client is shut down and [skipNotice] (backend, error, the backends left)
///   is printed instead; as the last backend it is a failed attempt.
/// - [wireName]: how a backend is named in the lines (default: its name).
///
/// [isFatal] is asked before [skipAttempt]. A post-load check whose failure
/// should not move on to the next backend belongs after this call.
Future<({T client, PreferredBackend activeBackend})>
initializeWithBackendFallback<T>({
  required List<PreferredBackend> backends,
  required String logTag,
  required T Function() createClient,
  required Future<void> Function(T client, PreferredBackend backend)
  initializeClient,
  required FutureOr<void> Function(T client) shutdownClient,
  Iterable<BackendInitAttemptFailure> priorAttempts = const [],
  bool Function(Object error)? isAttemptFailure,
  bool Function(Object error)? isFatal,
  Object Function(
    PreferredBackend backend,
    Object error,
    StackTrace stackTrace,
    List<BackendInitAttemptFailure> attemptsSoFar,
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
  final attempts = [...priorAttempts];
  if (backends.isEmpty) {
    if (attempts.isEmpty) {
      throw ArgumentError.value(
        backends,
        'backends',
        'must name a backend, or priorAttempts must say why none is left',
      );
    }
    final exception = BackendInitException(attempts: attempts);
    Error.throwWithStackTrace(exception, exception.lastAttempt.stackTrace);
  }
  final wire = wireName ?? (PreferredBackend b) => b.name;

  // Whether [client] was released; a release that throws is printed, and the
  // caller then stops: the next backend must not load beside a client that
  // may still hold its resources.
  Future<bool> shutDown(T client, PreferredBackend backend) async {
    try {
      await shutdownClient(client);
      return true;
    } catch (e, st) {
      warnInRelease(
        '$logTag releasing the failed ${wire(backend)} attempt failed, so '
        'no other backend is tried: $e',
        st,
      );
      return false;
    }
  }

  Never stop() {
    final exception = BackendInitException(attempts: attempts);
    Error.throwWithStackTrace(exception, exception.lastAttempt.stackTrace);
  }

  for (final (index, backend) in backends.indexed) {
    final client = createClient();
    try {
      await initializeClient(client, backend);
      return (client: client, activeBackend: backend);
    } catch (error, stackTrace) {
      if (!(isAttemptFailure?.call(error) ?? error is Exception)) rethrow;
      if (isFatal?.call(error) ?? false) {
        await shutDown(client, backend);
        final thrown =
            fatalError?.call(
              backend,
              error,
              stackTrace,
              List.unmodifiable(attempts),
            ) ??
            error;
        if (identical(thrown, error)) rethrow;
        Error.throwWithStackTrace(thrown, stackTrace);
      }
      final rest = backends.sublist(index + 1);
      final skip =
          rest.isNotEmpty && (skipAttempt?.call(backend, error) ?? false);
      final released = await shutDown(client, backend);
      if (skip && released) {
        _warn(
          '$logTag '
          '${skipNotice?.call(backend, error, rest) ?? '${wire(backend)} was requested, but $error — trying ${rest.map(wire).join(" -> ")} instead.'}',
        );
        continue;
      }
      // A failed attempt — or a skip whose release failed, which ends the
      // loop and is reported as the failure it was.
      attempts.add(
        BackendInitAttemptFailure(
          backend: backend,
          error: error,
          stackTrace: stackTrace,
        ),
      );
      developer.log(
        '$logTag ${wire(backend)} backend failed: $error',
        name: 'flutter_edge_ai',
        level: 900,
        error: error,
        stackTrace: stackTrace,
      );
      final next = rest.isEmpty || !released
          ? 'no candidates are left'
          : 'trying the next candidate';
      _warn('$logTag ${wire(backend)} backend failed, $next: $error');
      if (!released) stop();
    }
  }

  stop();
}

/// Without a stack trace: the line is the one a person reads; the stack goes
/// to `dart:developer`.
void _warn(String message) => warnInRelease(message);
