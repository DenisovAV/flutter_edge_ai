// The chat template's messages for staged core messages, by role, for the
// native session (a replayed history on a fresh generator) and the web one
// (every turn): what a live chat leaves in the context, as the template
// renders it. Pure Dart, web-safe; src-only, not barrel-exported.
import 'package:flutter_edge_ai/engine.dart';

/// [message] as a chat template message, `{role, content}`, or null for one
/// the model never sees: a [MessageType.systemInfo] (core sends none) and a
/// [MessageType.thinking] (the templates drop a reply's reasoning from the
/// history).
///
/// The role is the speaker's: a user message and a tool response are
/// `user`, a model reply and a tool call `assistant`. The content is what a
/// live chat sends or keeps for it: a tool response in core's
/// `<tool_response>` wrapper, as the live session sends it, and a tool call
/// as its [Message.text], the call as the model wrote it (or a converter's
/// JSON), after its [Message.narration] on the line before: the turn as the
/// model wrote it, which is what a live generator holds. So
/// a replay renders the turns the live chat had, with no `tool` role and no
/// `tool_calls`: core's tools prompt, not the template, declares the tools
/// on this engine, and several templates (Gemma 3, Phi-3.5) have neither.
Map<String, String>? onnxChatMessage(
  Message message, {
  required ModelType modelType,
  required ModelFileType fileType,
}) {
  if (message.type case MessageType.systemInfo || MessageType.thinking) {
    return null;
  }
  return {
    'role': message.isUser ? 'user' : 'assistant',
    'content': onnxPromptOf(message, modelType: modelType, fileType: fileType),
  };
}

/// What [message] stages as text: [MessageExtension.transformToChatPrompt],
/// and for a tool call with a [Message.narration] the narration on the line
/// before the call (core 2.10.0 keeps it out of a call's [Message.text]).
String onnxPromptOf(
  Message message, {
  required ModelType modelType,
  required ModelFileType fileType,
}) {
  final prompt = message.transformToChatPrompt(
    type: modelType,
    fileType: fileType,
  );
  if (message.type == MessageType.toolCall) {
    if (message.narration case final narration? when narration.isNotEmpty) {
      return '$narration\n$prompt';
    }
  }
  return prompt;
}

/// [messages] with consecutive messages of one role merged into one, their
/// contents joined: a user turn's parts (core's tools prompt and the
/// question, a tool response and the next question) and a model turn's
/// (its text, then its call) are one turn of the template's. Gemma 3's
/// template refuses two consecutive messages of one role ("Conversation
/// roles must alternate"). User contents are joined with a blank line, a
/// model turn's with a line break.
List<Map<String, String>> mergeOnnxChatRoles(
  Iterable<Map<String, String>> messages,
) {
  final merged = <Map<String, String>>[];
  for (final message in messages) {
    final role = message['role']!;
    final last = merged.isEmpty ? null : merged.last;
    if (last != null && last['role'] == role && role != 'system') {
      final joint = role == 'assistant' ? '\n' : '\n\n';
      merged[merged.length - 1] = {
        'role': role,
        'content': '${last['content']}$joint${message['content']}',
      };
    } else {
      merged.add({'role': role, 'content': message['content']!});
    }
  }
  return merged;
}

/// A replayed history split for a fresh generator: [seed], the turns before
/// the last, and [prompt], the content of the last turn, a user turn. Null
/// when [messages] hold no model turn (nothing was replayed: the session
/// sends what it staged as one user turn, as before), end with one (there
/// is no user turn to answer), or start with one (Gemma 3's template
/// refuses a conversation that does not start with the user).
({List<Map<String, String>> seed, String prompt})? splitOnnxReplay(
  List<Map<String, String>> messages,
) {
  final merged = mergeOnnxChatRoles(messages);
  if (!merged.any((m) => m['role'] == 'assistant')) return null;
  if (merged.first['role'] != 'user' || merged.last['role'] != 'user') {
    return null;
  }
  return (
    seed: merged.sublist(0, merged.length - 1),
    prompt: merged.last['content']!,
  );
}
