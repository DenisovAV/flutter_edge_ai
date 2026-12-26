// The `preserve_thinking` template variable a native conversation is created
// with.
//
// LiteRT-LM renders the history, then the history with the new message, and
// refuses the send unless the second starts with the first
// (`Conversation::GetSingleTurnTextFromFullHistory`, conversation.cc). A
// reply's thought stays in its history as `reasoning_content`. Some templates
// render it only while the reply comes after the last user message, unless
// `preserve_thinking` is set (litert-community's LFM2.5-230M): the next user
// message drops the thought from the render, and that send failed with
// INTERNAL "The new rendered template string does not start with the previous
// rendered template string" (LiteRT-LM 0.21.0, LFM2.5-230M int4, macOS CPU,
// 2026-12-26). With the variable on, the thought renders in every turn.
//
// Set in the conversation's own template variables (its preface), so every
// render native makes sees it: a send, the refill after channel filtering,
// `render_message_to_string`, a rewind. A send's own value overrides it.
//
// No dart:ffi: pure, unit-tested.

import 'send_options.dart' show ConversationExtras;

/// The template variable that keeps earlier replies' thoughts in the render.
const preserveThinkingKey = 'preserve_thinking';

final _comment = RegExp(r'\{#[\s\S]*?#\}');
final _identifier = RegExp(
  r'(?<![A-Za-z0-9_.])preserve_thinking(?![A-Za-z0-9_])',
);

/// Whether [template] names the `preserve_thinking` variable outside its
/// comments. Textual: a name only inside a string literal also counts, which
/// sends a variable nobody reads. A null template (none read) names nothing.
bool templateReadsPreserveThinking(String? template) =>
    template != null && _identifier.hasMatch(template.replaceAll(_comment, ''));

/// The template variables a native conversation is created with:
/// [extraContext] with `preserve_thinking: true` added when [template], the
/// template the conversation renders, names it and the caller did not set it.
/// A value the caller set, `false` included, is kept.
Map<String, Object?> withPreserveThinkingDefault(
  Map<String, Object?> extraContext, {
  required String? template,
}) =>
    extraContext.containsKey(preserveThinkingKey) ||
        !templateReadsPreserveThinking(template)
    ? extraContext
    : {preserveThinkingKey: true, ...extraContext};

/// The template variables of a native conversation created with [extras]:
/// [withPreserveThinkingDefault] on the template it renders, the caller's
/// `chatTemplate`, else [templateOverride] (promptTemplateOverrideFor), else
/// [bundleTemplate], the bundle's own (null when it was not read: then no
/// default is added).
Map<String, Object?> conversationCreateContext(
  ConversationExtras extras, {
  required String? templateOverride,
  required String? bundleTemplate,
}) => withPreserveThinkingDefault(
  extras.extraContext,
  template: extras.chatTemplate ?? templateOverride ?? bundleTemplate,
);
