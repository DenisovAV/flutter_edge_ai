// The runtime side's own vocabulary, where the adapter has core's: it imports
// neither Flutter nor core. `core_types.dart` maps each onto core's type.
// Not exported.

/// A processor a model runs on. Core's `PreferredBackend`.
enum RuntimeBackend { cpu, gpu, npu }

/// How a turn ended. Core's `TurnEnd`, which documents the values.
enum RuntimeTurnEnd {
  endOfSequence,
  outputLimit,
  contextLimit,
  stopped,
  closed,
}

/// The numbers of one turn; null for one that was not measured. Core's
/// `TurnMetrics`.
final class RuntimeTurnMetrics {
  const RuntimeTurnMetrics({
    required this.inputTokens,
    required this.outputTokens,
    required this.timeToFirstToken,
    required this.tokensPerSecond,
  });

  final int? inputTokens;
  final int? outputTokens;
  final Duration? timeToFirstToken;
  final double? tokensPerSecond;
}

/// A prompt that did not fit the context window; nothing of it was kept.
/// Core's `ContextLimitException`.
final class RuntimeContextLimitException implements Exception {
  const RuntimeContextLimitException(this.message);

  final String message;

  @override
  String toString() => 'RuntimeContextLimitException: $message';
}
