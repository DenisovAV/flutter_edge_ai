// The check of a thinking budget, `LiteRtLmEngine(thinkingTokenBudget:)`'s and
// a session's, that both arms run. Web-safe.

/// The largest budget LiteRT-LM can take: its setter's parameter is a C
/// `int`, 32 bits on every platform the plugin runs on.
const maxThinkingTokenBudget = 0x7fffffff;

/// Throws [ArgumentError] for a [budget] LiteRT-LM cannot take: below 1, or
/// above [maxThinkingTokenBudget], which the C `int` would wrap (`1 << 32`
/// would arrive as 0, which is no budget). Null, no budget, passes.
void checkThinkingTokenBudget(int? budget) {
  if (budget == null) return;
  if (budget < 1 || budget > maxThinkingTokenBudget) {
    throw ArgumentError.value(
      budget,
      'thinkingTokenBudget',
      'must be between 1 and $maxThinkingTokenBudget; null sets no budget',
    );
  }
}
