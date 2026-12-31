// The runtime side's types (`runtime/runtime_types.dart`) as core's, and back.
// The switches have no default, so a new value of the type they read is a
// compile error here; a turn end only core knows is found by
// `core_types_test.dart`, and a new field of core's `TurnMetrics` by nothing.

import 'package:flutter_edge_ai/engine.dart'
    show ContextLimitException, PreferredBackend, TurnEnd, TurnMetrics;

import 'runtime/runtime_types.dart';

extension RuntimeBackendToCore on RuntimeBackend {
  PreferredBackend get core => switch (this) {
    RuntimeBackend.cpu => PreferredBackend.cpu,
    RuntimeBackend.gpu => PreferredBackend.gpu,
    RuntimeBackend.npu => PreferredBackend.npu,
  };
}

extension PreferredBackendToRuntime on PreferredBackend {
  RuntimeBackend get runtime => switch (this) {
    PreferredBackend.cpu => RuntimeBackend.cpu,
    PreferredBackend.gpu => RuntimeBackend.gpu,
    PreferredBackend.npu => RuntimeBackend.npu,
  };
}

extension RuntimeTurnEndToCore on RuntimeTurnEnd {
  TurnEnd get core => switch (this) {
    RuntimeTurnEnd.endOfSequence => TurnEnd.endOfSequence,
    RuntimeTurnEnd.outputLimit => TurnEnd.outputLimit,
    RuntimeTurnEnd.contextLimit => TurnEnd.contextLimit,
    RuntimeTurnEnd.stopped => TurnEnd.stopped,
    RuntimeTurnEnd.closed => TurnEnd.closed,
  };
}

extension RuntimeTurnMetricsToCore on RuntimeTurnMetrics {
  TurnMetrics get core => TurnMetrics(
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    timeToFirstToken: timeToFirstToken,
    tokensPerSecond: tokensPerSecond,
  );
}

/// [text] with a [RuntimeContextLimitException] as core's
/// [ContextLimitException]; every other error unchanged.
Stream<String> withCoreErrors(Stream<String> text) => text.handleError(
  (Object error, StackTrace stack) => Error.throwWithStackTrace(
    ContextLimitException((error as RuntimeContextLimitException).message),
    stack,
  ),
  test: (error) => error is RuntimeContextLimitException,
);
