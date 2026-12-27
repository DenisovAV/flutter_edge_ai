// The chat template's messages for staged core messages, by role, for the
// native session (a replayed history on a fresh generator) and the web one
// (every turn): what a live chat leaves in the context, as the template
// renders it. Pure Dart, web-safe; src-only, not barrel-exported.
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';

import 'onnx_media.dart';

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
/// JSON), after its [Message.narration] placed as core places it for the
/// model's family ([MessageExtension.transformToReplayPrompt]: on the line
/// before the call, directly before it for FunctionGemma, left out for Gemma
/// 4 and Llama 3): the turn as the model wrote it, which is what a live
/// generator holds. So a replay renders the turns the live chat had, with no
/// `tool` role and no `tool_calls`: core's tools prompt, not the template,
/// declares the tools on this engine, and several templates (Gemma 3,
/// Phi-3.5) have neither.
///
/// [modelType] decides the narration only: [fileType] `onnx` is core's raw
/// mode for every model type, so nothing else of the prompt depends on it.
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
    'content': message.transformToReplayPrompt(
      type: modelType,
      fileType: fileType,
    ),
  };
}

/// What a session says, once, when a history with tool calls is sent without
/// its roles (the `print` of a release build): it does not start with a user
/// turn (a context trim can leave a reply first), or on the native session
/// ends with a model turn, so the model sees the oldest turn as the user's,
/// or all of it as one user message, and may repeat a tool call it already
/// made.
String onnxFlatReplayNotice() =>
    '[flutter_edge_ai_onnx] WARNING: a history with tool calls does not start '
    'with a user message and end with one (a context trim can leave a reply '
    'first), so its turns are not replayed by role; the model may repeat a '
    'tool call it already made.';

/// [messages] for a template that refuses a conversation that does not start
/// with the user (Gemma 3), the web session's turns: the leading run of
/// non-user turns after a system message is sent as user text. The same
/// rule as [splitOnnxReplay]'s, which sends the whole replayed history as
/// one user message instead; the web session holds turns it has already
/// answered, which it keeps by role.
List<Map<String, String>> startOnnxChatOnUser(
  List<Map<String, String>> messages,
) {
  final first = messages.indexWhere((m) => m['role'] != 'system');
  if (first < 0 || messages[first]['role'] == 'user') return messages;
  final out = List.of(messages);
  for (var i = first; i < out.length && out[i]['role'] != 'user'; i++) {
    out[i] = {'role': 'user', 'content': out[i]['content']!};
  }
  return out;
}

/// [messages] with consecutive messages of one role merged into one, their
/// contents joined: a user turn's parts (core's tools prompt and the
/// question, a tool response and the next question) and a model turn's
/// (its text, then its call) are one turn of the template's. Gemma 3's
/// template refuses two consecutive messages of one role ("Conversation
/// roles must alternate"). User contents are joined with a blank line, a
/// model turn's with a line break; a merged message carries the images and
/// clips of its parts ([onnxImagesKey], [onnxAudiosKey]), in order.
List<Map<String, V>> mergeOnnxChatRoles<V extends Object>(
  Iterable<Map<String, V>> messages,
) {
  final merged = <Map<String, V>>[];
  for (final message in messages) {
    final role = message['role']! as String;
    final last = merged.isEmpty ? null : merged.last;
    if (last != null && last['role'] == role && role != 'system') {
      final joint = role == 'assistant' ? '\n' : '\n\n';
      merged[merged.length - 1] = {
        ...last,
        'content': '${last['content']}$joint${message['content']}' as V,
        for (final key in const [onnxImagesKey, onnxAudiosKey])
          if (last.containsKey(key) || message.containsKey(key))
            key:
                [
                      ...?last[key] as List<Uint8List>?,
                      ...?message[key] as List<Uint8List>?,
                    ]
                    as V,
      };
    } else {
      merged.add({...message});
    }
  }
  return merged;
}

/// A replayed history split for a fresh generator: [seed], the turns before
/// the last, and [prompt], the content of the last turn, a user turn, with
/// its media ([promptMedia]: its [onnxImagesKey] and [onnxAudiosKey]
/// entries). Null when [messages] hold no model turn (nothing was replayed:
/// the session sends what it staged as one user turn, as before), end with
/// one (there is no user turn to answer), or start with one (Gemma 3's
/// template refuses a conversation that does not start with the user).
({
  List<Map<String, Object>> seed,
  String prompt,
  Map<String, Object> promptMedia,
})?
splitOnnxReplay(List<Map<String, Object>> messages) {
  final merged = mergeOnnxChatRoles(messages);
  if (!merged.any((m) => m['role'] == 'assistant')) return null;
  if (merged.first['role'] != 'user' || merged.last['role'] != 'user') {
    return null;
  }
  final last = merged.last;
  return (
    seed: merged.sublist(0, merged.length - 1),
    prompt: last['content']! as String,
    promptMedia: {
      for (final key in const [onnxImagesKey, onnxAudiosKey]) key: ?last[key],
    },
  );
}
