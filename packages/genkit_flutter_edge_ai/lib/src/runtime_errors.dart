// The image generation and decision APIs are experimental in
// flutter_edge_ai; their use draws the experimental_member_use warning.
// ignore_for_file: experimental_member_use

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';

/// Runs a flutter_edge_ai call of any role (load, open, feed, generate) and
/// gives what it throws a Genkit status through [toGenkitError]. A
/// [GenkitException] (a Genkit cancel included) passes through unchanged.
Future<T> withRuntimeErrors<T>(
  String what,
  Future<T> Function() call, {
  CancellationToken? cancel,
}) async {
  try {
    return await call();
  } on GenkitException {
    // A Genkit cancel (CancelledException) among them.
    rethrow;
  } catch (e, stack) {
    final mapped = toGenkitError(e, stack, what, cancel: cancel);
    if (identical(mapped, e)) rethrow;
    Error.throwWithStackTrace(mapped, stack);
  }
}

/// Whether [error] says that a role has no active model.
///
/// TODO(core 2.9.1): core throws `NoActiveModelError` for every role from
/// 2.9.1; until then the speech, image generation and decision roles throw a
/// plain `StateError` whose message starts "No active", matched here.
bool isNoActiveModel(Object error) =>
    error is gemma.NoActiveModelError ||
    (error is StateError && error.message.startsWith('No active '));

/// Whether [error] says that no registered engine package runs the model of
/// an image generation or decision role here (core 2.9.0's `StateError`
/// "No image generator provider handles …" / "No decision model provider
/// handles …"): a capability the device lacks, like `UnsupportedError`.
bool isNoProvider(Object error) =>
    error is StateError &&
    (error.message.startsWith('No image generator provider handles ') ||
        error.message.startsWith('No decision model provider handles '));

/// The Genkit error for what a flutter_edge_ai role threw: one table for
/// every role (model, embedder, image generator, speech-to-text,
/// text-to-speech, decider). The core error is the [GenkitException.cause].
///
/// | Core error | Status |
/// |---|---|
/// | no active model of the role ([isNoActiveModel]), `BackendInitException` | UNAVAILABLE |
/// | no provider runs the model here ([isNoProvider]), `UnsupportedError`, `ImageGenUnsupportedException`, `UnsupportedEmbeddingCombinationException`, `DeciderUnsupportedException` | UNIMPLEMENTED |
/// | `ImageGenMemoryException` | RESOURCE_EXHAUSTED |
/// | `ContextLimitException`, `EmbeddingInputTooLongException`, `DeciderInputTooLongException` | OUT_OF_RANGE |
/// | `ArgumentError` (not a `RangeError`), `EmbeddingFormatNotSupportedException` | INVALID_ARGUMENT |
/// | `EmbeddingLoadException`, `EmbeddingModalityNotLoadedException`, `DeciderSpaceMismatchException`, any other `StateError` | FAILED_PRECONDITION |
/// | `EmbedderClosedException` (closed under the call, after the one retry) | ABORTED |
/// | a cancel (`EmbeddingCancelledException`, `DeciderCancelledException`, `ImageGenCancelledException`) | Genkit's `CancelledException` when [cancel] was cancelled, else ABORTED |
/// | `EmbeddingEngineException`, `DeciderEngineException`, any other `ImageGenException` or core exception | INTERNAL |
///
/// genkit_hybrid moves a call to a cloud target on UNAVAILABLE,
/// UNIMPLEMENTED and RESOURCE_EXHAUSTED (and DEADLINE_EXCEEDED); every other
/// status, INTERNAL included, and an error without a Genkit status stay on
/// the device, or move only to another on-device target. Anything else (a
/// `RangeError`, a bug) is returned as it is, and Genkit reports it as
/// INTERNAL. Structured-output failures have their own mapping,
/// [structuredOutputError].
Object toGenkitError(
  Object error,
  StackTrace stack,
  String what, {
  CancellationToken? cancel,
}) {
  if (error is GenkitException) return error;
  GenkitException as(StatusCode status, [String? detail]) => GenkitException(
    '$what: ${detail ?? _describe(error)}',
    status: status,
    cause: error,
    stackTrace: stack,
  );

  if (isNoActiveModel(error)) return as(StatusCode.unavailable);
  if (isNoProvider(error)) return as(StatusCode.unimplemented);
  switch (error) {
    case gemma.EmbeddingCancelledException() ||
        gemma.DeciderCancelledException() ||
        gemma.ImageGenCancelledException():
      if (cancel != null && cancel.isCancelled) {
        return CancelledException(reason: cancel.reason, token: cancel);
      }
      return as(StatusCode.aborted);
    case gemma.EmbedderClosedException():
      // Closed under the call, after the one retry with the loader's next
      // model: as a chat turn whose model closed under it.
      return as(StatusCode.aborted);
    case gemma.BackendInitException():
      return as(StatusCode.unavailable);
    case gemma.EmbeddingLoadException():
      // The engine refused this embedder here (a bundle, backend or setting
      // it does not take): the app's configuration, which another branch
      // does not fix.
      return as(StatusCode.failedPrecondition);
    case gemma.ImageGenUnsupportedException() ||
        gemma.UnsupportedEmbeddingCombinationException() ||
        gemma.DeciderUnsupportedException() ||
        UnsupportedError():
      return as(StatusCode.unimplemented);
    case gemma.ImageGenMemoryException():
      return as(StatusCode.resourceExhausted);
    case gemma.ContextLimitException() ||
        gemma.EmbeddingInputTooLongException() ||
        gemma.DeciderInputTooLongException():
      return as(StatusCode.outOfRange);
    case gemma.EmbeddingFormatNotSupportedException():
      return as(StatusCode.invalidArgument);
    case RangeError():
      // An index out of range is a bug, not the caller's argument.
      return error;
    case ArgumentError():
      return as(StatusCode.invalidArgument);
    case gemma.EmbeddingModalityNotLoadedException() ||
        gemma.DeciderSpaceMismatchException() ||
        StateError():
      return as(StatusCode.failedPrecondition);
    case gemma.EmbeddingException() ||
        gemma.DeciderException() ||
        gemma.ImageGenException():
      return as(StatusCode.internal);
  }
  return error;
}

String _describe(Object error) => switch (error) {
  StateError(:final message) => message,
  gemma.ContextLimitException(:final message) => message,
  _ => '$error',
};

/// [error], an input the model refused as too long for what its context
/// window had left, as OUT_OF_RANGE: not transient for genkit_hybrid, so no
/// router moves the prompt off the device for it, as for a structured reply
/// cut by the window ([structuredOutputError]).
GenkitException contextLimitError(
  gemma.ContextLimitException error,
  StackTrace stack,
) => GenkitException(
  'The input does not fit the on-device model\'s context window: '
  '${error.message}',
  status: StatusCode.outOfRange,
  cause: error,
  stackTrace: stack,
);

/// [error], a typed-response failure, as a Genkit error.
///
/// None of these statuses moves the request off the device: genkit_hybrid's
/// router moves a call to a cloud target on UNAVAILABLE, DEADLINE_EXCEEDED,
/// RESOURCE_EXHAUSTED and UNIMPLEMENTED. A reply that failed its schema here
/// is this model's, and would fail the same way again; sending the prompt to
/// the cloud instead is the app's decision, not a side effect of a status.
///
/// - [gemma.IncompleteStructuredOutputException] by its end:
///   - [gemma.TurnEnd.outputLimit] and [gemma.TurnEnd.contextLimit] →
///     OUT_OF_RANGE: the request's `maxOutputTokens` or the model's context
///     window cut the value. A plain turn that fills either ends normally
///     and stays local too;
///   - [gemma.TurnEnd.closed] → ABORTED: the model was closed or replaced
///     under the turn, which fails a plain turn locally as well;
///   - [gemma.TurnEnd.stopped] → ABORTED. A turn the caller's cancel ended
///     is reported as Genkit's cancel before it gets here;
/// - [gemma.NonConformingStructuredOutputException] → FAILED_PRECONDITION:
///   the engine accepted a format it did not enforce, an engine bug, as a
///   `refusalFor` that throws is;
/// - [gemma.ResponseFormatUnsupportedException] → FAILED_PRECONDITION. A
///   refusal at the first send runs the request again prompt-only, so this
///   is reported only when that cannot happen: a chunk already reached the
///   caller.
///
/// The core exception is the [GenkitException.cause], with the partial or
/// non-conforming text on it.
GenkitException structuredOutputError(
  String what,
  gemma.StructuredOutputException error,
  StackTrace stack,
) {
  final status = switch (error) {
    gemma.ResponseFormatUnsupportedException() => StatusCode.failedPrecondition,
    gemma.IncompleteStructuredOutputException(:final end) => switch (end) {
      gemma.TurnEnd.outputLimit ||
      gemma.TurnEnd.contextLimit => StatusCode.outOfRange,
      gemma.TurnEnd.closed || gemma.TurnEnd.stopped => StatusCode.aborted,
      // Core never ends an incomplete value this way.
      gemma.TurnEnd.endOfSequence => StatusCode.internal,
    },
    gemma.NonConformingStructuredOutputException() =>
      StatusCode.failedPrecondition,
  };
  return GenkitException(
    '$what: $error',
    status: status,
    cause: error,
    stackTrace: stack,
  );
}
