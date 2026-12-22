// A replayed history by role, for the native and the web session alike: the
// messages staged for a session's first turn, sent as LiteRT-LM's
// conversation (user, model with its text and tool calls, tool results)
// instead of one user message holding every turn.

import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

import 'user_message.dart';

/// [staged], the messages of a session's first turn, as a history and the
/// message that is the turn: every message but the last turn goes to the
/// conversation as its `initialMessages`, by role, and the last turn (a user
/// message or the tool results) is sent. Null when [staged] hold no model
/// message (nothing is replayed: the turn is the one user message it always
/// was), end with one (there is no turn to answer) or start with one or with
/// tool results (the templates refuse a conversation that does not start with
/// the user, and `InferenceChat` trims the oldest user message first, so a
/// restored history can start with its reply); [liteRtLmFlatReplayNotice]
/// says so where that sends a tool history flat. ONNX's replay follows the
/// same rule.
///
/// A model message is the model's turn: its text, and the calls of a tool
/// call message where [sendsToolResults] (a model whose tool calling
/// LiteRT-LM runs, on a conversation that declares the tools), with its
/// [Message.narration] as the turn's text where core's rule for the model's
/// family keeps it ([MessageExtension.transformToReplayPrompt]: not for Gemma
/// 4 and Llama 3), so the model's own template renders both in its turn;
/// elsewhere a tool call is the model's text as it wrote it, the narration
/// then the call. A tool response is a `tool` message where it follows the
/// calls it answers, else user text in core's wrapper, as a live session
/// sends it. Consecutive messages of one role are one message: core stages a
/// model turn as several tool call messages, and a user turn as its tools
/// prompt and question; a model turn's text comes before its calls. A
/// [MessageType.systemInfo] and a [MessageType.thinking] are not sent (the
/// templates drop a reply's reasoning from the history), nor is an empty
/// model message.
///
/// Measured on macOS CPU, greedy (2026-12-13): a history replayed as one
/// user message makes FunctionGemma 270M call the tool it already called
/// instead of answering; replayed by role it answers.
({List<lm.Message> history, lm.Message send})? liteRtLmReplay(
  List<Message> staged, {
  required ModelType modelType,
  required ModelFileType fileType,
  required bool sendsToolResults,
  required MultimodalOrder order,
}) {
  final turns = <_Turn>[];
  _Turn turnOf(lm.Role role) {
    if (turns.lastOrNull case final last? when last.role == role) return last;
    final turn = _Turn(role);
    turns.add(turn);
    return turn;
  }

  for (final message in staged) {
    if (message.type case MessageType.systemInfo || MessageType.thinking) {
      continue;
    }
    final prompt = message.transformToReplayPrompt(
      type: modelType,
      fileType: fileType,
    );
    final previous = turns.lastOrNull;
    final answersCalls =
        previous != null &&
        (previous.role == lm.Role.tool ||
            (previous.role == lm.Role.model && previous.calls.isNotEmpty));
    if (sendsToolResults &&
        message.type == MessageType.toolResponse &&
        answersCalls) {
      turnOf(lm.Role.tool).results.add(
        lm.Content.toolResponse(
          message.toolName!,
          SdkResponseParser.toolResponsePayload(message.text),
          id: message.toolCallId,
        ),
      );
      continue;
    }
    if (!message.isUser) {
      final calls = sendsToolResults && message.type == MessageType.toolCall
          ? toolCallsOf(message)
          : const <FunctionCallResponse>[];
      if (calls.isEmpty) {
        // The call as text, after the words the model wrote before it.
        if (prompt.isNotEmpty) turnOf(lm.Role.model).addText(prompt);
      } else {
        // The words the model wrote beside its calls are the turn's text;
        // the model's template places them (Gemma 4 and LFM2 after the
        // calls, FunctionGemma and Qwen before).
        final turn = turnOf(lm.Role.model);
        if (_narrationBesideCalls(
              message,
              modelType: modelType,
              fileType: fileType,
            )
            case final narration?) {
          turn.addText(narration);
        }
        turn.calls.addAll([
          for (final call in calls)
            lm.ToolCall(call.name, call.args, id: call.id),
        ]);
      }
      continue;
    }
    final turn = turnOf(lm.Role.user)..addText(prompt, joint: '');
    // As a live turn stages them: a message's images are [Message.images]
    // when it has any, else its [Message.imageBytes].
    if (message.hasImage) {
      if (message.images.isNotEmpty) {
        turn.images.addAll(message.images);
      } else if (message.imageBytes case final image?) {
        turn.images.add(image);
      }
    }
    if (liteRtLmVideoOf(message) case final video?) turn.videos.add(video);
    if (message.audioBytes case final audio? when message.hasAudio) {
      turn.audio.add(audio);
    }
  }
  if (!turns.any((t) => t.role == lm.Role.model)) return null;
  if (turns.first.role != lm.Role.user) return null;
  if (turns.last.role == lm.Role.model) return null;
  final messages = [for (final turn in turns) turn.message(order)];
  return (
    history: messages.sublist(0, messages.length - 1),
    send: messages.last,
  );
}

/// What a session says, once, when the history of its first turn holds tool
/// calls and still replays as one user message (the `print` of a release
/// build, which [edgeAiLog] is not): [liteRtLmReplay] sends a history that
/// ends with a model message or starts with a model turn that way, and that
/// is the replay under which FunctionGemma calls the tool it already
/// called. Null when [staged] hold no tool call.
String? liteRtLmFlatReplayNotice(List<Message> staged) =>
    staged.any((m) => m.type == MessageType.toolCall)
    ? '[flutter_edge_ai_litertlm] WARNING: a history with tool calls does not '
          'start with a user message and end with one (a context trim can '
          'leave a reply first), so it is replayed as one user message; the '
          'model may repeat a tool call it already made.'
    : null;

/// [message]'s [Message.narration] where core keeps it beside the calls of
/// its model family, else null: the narration [MessageExtension
/// .transformToReplayPrompt] adds to the call as text is the narration this
/// returns, so the rule (left out for Gemma 4 and Llama 3, placed by family
/// elsewhere) stays core's.
String? _narrationBesideCalls(
  Message message, {
  required ModelType modelType,
  required ModelFileType fileType,
}) {
  final narration = message.narration;
  if (narration == null || narration.isEmpty) return null;
  final asText = message.transformToReplayPrompt(
    type: modelType,
    fileType: fileType,
  );
  final alone = message.transformToChatPrompt(
    type: modelType,
    fileType: fileType,
  );
  return asText == alone ? null : narration;
}

/// One turn of a replayed history: consecutive staged messages of a role.
final class _Turn {
  _Turn(this.role);

  final lm.Role role;
  String? text;
  final images = <Uint8List>[];
  final videos = <lm.Content>[];
  final audio = <Uint8List>[];
  final calls = <lm.ToolCall>[];
  final results = <lm.Content>[];

  void addText(String more, {String joint = '\n'}) =>
      text = text == null ? more : '$text$joint$more';

  lm.Message message(MultimodalOrder order) {
    switch (role) {
      case lm.Role.tool:
        return lm.Message.tool(results);
      case lm.Role.model:
        return lm.Message(
          role: lm.Role.model,
          contents: [
            if (text case final t? when t.isNotEmpty) lm.Content.text(t),
          ],
          toolCalls: calls,
        );
      case lm.Role.system:
        throw StateError('A replayed history holds no system turn.');
      case lm.Role.user:
        final before = <lm.Content>[];
        final after = <lm.Content>[];
        List<lm.Content> side(MediaPosition position) =>
            position == MediaPosition.beforeText ? before : after;
        for (final image in images) {
          side(order.images).add(lm.Content.imageBytes(image));
        }
        side(order.images).addAll(videos);
        for (final clip in audio) {
          side(order.audio).add(lm.Content.audioBytes(clip));
        }
        return lm.Message(
          role: lm.Role.user,
          contents: [...before, lm.Content.text(text ?? ''), ...after],
        );
    }
  }
}
