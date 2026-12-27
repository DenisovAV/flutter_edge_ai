// The `preserve_thinking` template variable a native conversation is created
// with.
//
// LiteRT-LM requires each render of a conversation to start with the previous
// one. A template that renders a reply's thought only while the reply is the
// latest, unless `preserve_thinking` is set (litert-community's LFM2.5-230M),
// breaks that on the next send after a thought. Where the conversation keeps
// its thoughts in the KV cache (channel filtering off), `true` makes the
// render match the cache. Where native filters them out, it would put them
// back (LiteRT-LM's Qwen4 template wants `false` there), so nothing is added.

/// [extraContext] with `preserve_thinking: true` added when the conversation
/// keeps thoughts in its KV cache, its [template] reads the variable, and the
/// caller did not set it.
Map<String, Object?> withPreserveThinkingDefault(
  Map<String, Object?> extraContext, {
  required String? template,
  required bool filterChannelContent,
}) =>
    filterChannelContent ||
        extraContext.containsKey('preserve_thinking') ||
        !(template?.contains('preserve_thinking') ?? false)
    ? extraContext
    : {'preserve_thinking': true, ...extraContext};
