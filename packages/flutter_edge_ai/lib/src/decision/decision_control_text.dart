// The template control text a decision prompt must not carry. Not exported.

/// Text a chat template or a tokenizer reads as structure rather than as
/// words: the turn, role, tool, thinking and media markers of the model
/// families a decision may be trained on, in the order of LiteTune's
/// `decision-control-text-v1.json` (`decisions.CONTROL_TEXT`). A state, a
/// question or an option carrying one is refused: it would change the
/// prompt's structure, which the model was never trained on.
///
/// An entry is a string that is one reserved (added) token in some family's
/// tokenizer, so typed text becomes that token: turn and role markers, BOS,
/// EOS, padding and unknown, thinking, tools, media, code infill and Qwen's
/// grounding markers. Some also occur in plain text or code (`<tools>`,
/// `<img>`), and a state holding one is refused all the same. Not listed:
/// ordinary words; the added tokens InternVL3 and MiniCPM5 share with plain
/// text or code (`<ref>`, `<box>`, `<quad>`, `<function`, `<param`); unused or
/// reserved slots; numbered image-grid tokens (`<row_1_col_1>`,
/// `<|img_row_1_col_1|>`).
const decisionControlText = [
  '<start_of_turn>',
  '<|turn>',
  '<|im_start|>',
  '<|start_header_id|>',
  '<start_of_image>',
  '<|start_of_role|>',
  '<end_of_turn>',
  '<bos>',
  '<eos>',
  '<pad>',
  '<|im_end|>',
  '<|endoftext|>',
  '<think>',
  '</think>',
  '<|end_of_role|>',
  '<|end_of_text|>',
  '<s>',
  '</s>',
  '<turn|>',
  '<|startoftext|>',
  '<|tool_call_start|>',
  '<|tool_call_end|>',
  '<|tool_list_start|>',
  '<|tool_list_end|>',
  '<|tool_response_start|>',
  '<|tool_response_end|>',
  '<|eot_id|>',
  '<|end_header_id|>',
  '<|begin_of_text|>',
  '<|eom_id|>',
  '<tool_call>',
  '</tool_call>',
  '<tool_response>',
  '</tool_response>',
  '<|object_ref_start|>',
  '<|object_ref_end|>',
  '<|box_start|>',
  '<|box_end|>',
  '<|quad_start|>',
  '<|quad_end|>',
  '<|vision_start|>',
  '<|vision_end|>',
  '<|vision_pad|>',
  '<|image_pad|>',
  '<|video_pad|>',
  '<|fim_prefix|>',
  '<|fim_middle|>',
  '<|fim_suffix|>',
  '<|fim_pad|>',
  '<|repo_name|>',
  '<|file_sep|>',
  '<|im_sep|>',
  '<|thought_begin|>',
  '<|thought_end|>',
  '<|tool_call|>',
  '<|execute_start|>',
  '<|execute_end|>',
  '<|pad|>',
  '<|unk|>',
  '<|start_of_plugin|>',
  '<|end_of_plugin|>',
  '<|filename|>',
  '<|reponame|>',
  '<|fim_pre|>',
  '<|fim_mid|>',
  '<|fim_suf|>',
  '<start_function_declaration>',
  '<end_function_declaration>',
  '<start_function_call>',
  '<end_function_call>',
  '<start_function_response>',
  '<end_function_response>',
  '<start_receiver>',
  '<end_receiver>',
  '<end_of_image>',
  '<|channel>',
  '<channel|>',
  '<|tool_call>',
  '<tool_call|>',
  '<|tool_response>',
  '<tool_response|>',
  '<|tool>',
  '<tool|>',
  '<|think|>',
  '<|image>',
  '<image|>',
  '<|image|>',
  '<|audio>',
  '<audio|>',
  '<|audio|>',
  '<|video|>',
  '<|"|>',
  '<end_of_utterance>',
  '<|image_start|>',
  '<|image_end|>',
  '<tools>',
  '</tools>',
  '<img>',
  '</img>',
  '<IMG_CONTEXT>',
  '<|python_tag|>',
  '<image>',
  '<video>',
  '<fake_token_around_image>',
  '<global-img>',
  '<escape>',
  '<image_soft_token>',
  '<unk>',
];

/// The first entry of [decisionControlText] that [text] contains, or null.
///
/// Every entry starts with `<`, so text without one is checked at once.
String? controlTextIn(String text) {
  if (!text.contains('<')) return null;
  for (final marker in decisionControlText) {
    if (text.contains(marker)) return marker;
  }
  return null;
}
