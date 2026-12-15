import 'package:flutter_edge_ai/flutter_edge_ai.dart' show Message, MessageType;

/// Renders a conversation into the Llama 3 / 3.2 chat template — the format
/// Meta's published ExecuTorch Llama exports were trained on. This engine
/// owns template application (core hands it `.pte` messages raw), because the
/// ExecuTorch program itself carries no template, unlike a `.gguf` file.
///
/// Meta's Llama 3.2 prompt format:
/// ```
/// <|begin_of_text|><|start_header_id|>system<|end_header_id|>
///
/// {system}<|eot_id|><|start_header_id|>user<|end_header_id|>
///
/// {user}<|eot_id|><|start_header_id|>assistant<|end_header_id|>
///
/// {assistant}<|eot_id|>...<|start_header_id|>assistant<|end_header_id|>
///
/// ```
/// — the turn ends on an open assistant header, so the next token starts the
/// reply. `sizeInTokens` estimates with ~4 characters per token, the same
/// approximation MediaPipe's `sizeInTokens` uses.
String renderLlamaChatTemplate(
  Iterable<Message> history, {
  String? systemInstruction,
}) {
  final buffer = StringBuffer('<|begin_of_text|>');
  void header(String role) {
    buffer
      ..write('<|start_header_id|>')
      ..write(role)
      ..write('<|end_header_id|>\n\n');
  }

  final system = systemInstruction?.trim();
  if (system != null && system.isNotEmpty) {
    header('system');
    buffer..write(system)..write('<|eot_id|>');
  }
  for (final message in history) {
    if (message.type == MessageType.systemInfo) {
      // A system message in the history takes the same slot as the
      // instruction; the last one wins, matching one system header per
      // prompt.
      header('system');
      buffer..write(message.text)..write('<|eot_id|>');
      continue;
    }
    final role = message.isUser ? 'user' : 'assistant';
    header(role);
    buffer..write(message.text)..write('<|eot_id|>');
  }
  // The open assistant header the model generates into.
  header('assistant');
  return buffer.toString();
}

/// The token estimate the session's `sizeInTokens` reports: ~4 characters
/// per token of content, the same coarse estimate MediaPipe's sizeInTokens
/// uses.
int estimateTokens(String text) => (text.length / 4).ceil();
