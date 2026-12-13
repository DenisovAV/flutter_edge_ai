// A web session over a stub `@litert-lm/core` Conversation (a plain JS
// object): the adapter's LiteRtLmWebSession, over litertlm_dart's shared
// Conversation, over its WebConversationHandle — the whole path a real
// session takes, short of the runtime.
library;

import 'dart:js_interop';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/web_inference_model.dart';
import 'package:litertlm_dart/internal_web.dart'
    show JsLiteRtLmConversation, WebConversationHandle, conversationForTest;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;
import 'package:mutex/mutex.dart';

/// A conversation over the stub [conversation], as a session holds it.
lm.Conversation webConversationOver(
  JSObject conversation, {
  List<lm.Tool> tools = const [],
}) {
  final handle = WebConversationHandle(
    conversation as JsLiteRtLmConversation,
    enableThinking: false,
    extraContext: const {},
    rebuild: (_) => throw StateError('no rebuild in this fixture'),
    vision: false,
    maxImages: null,
    maxTokens: 0,
    audio: false,
  );
  return conversationForTest(
    handle,
    config: lm.ConversationConfig(tools: tools),
  );
}

LiteRtLmWebSession webSessionOver(
  JSObject conversation, {
  Future<lm.Conversation> Function(List<lm.Message> initialMessages)?
  reopenWith,
  ModelType modelType = ModelType.gemmaIt,
  Mutex? generationMutex,
  int? maxOutputTokens,
  void Function()? onClose,
  bool supportImage = false,
  bool supportAudio = false,
  bool? engineVision,
  void Function(WebConversationHandle handle)? onHandle,
  int? maxImages,
  int maxTokens = 0,
  List<lm.Tool> tools = const [],
}) {
  final handle = WebConversationHandle(
    conversation as JsLiteRtLmConversation,
    enableThinking: false,
    extraContext: const {},
    // A stop marks the conversation for a rebuild before its NEXT turn; these
    // suites send none after a stop.
    rebuild: (_) => throw StateError('no rebuild in this fixture'),
    // The engine's encoder, when it differs from what the session was told.
    vision: engineVision ?? supportImage,
    maxImages: maxImages,
    maxTokens: maxTokens,
    audio: supportAudio,
  );
  onHandle?.call(handle);
  return LiteRtLmWebSession(
    conversation: conversationForTest(
      handle,
      config: lm.ConversationConfig(tools: tools),
    ),
    reopenWith: reopenWith,
    declaresTools: tools.isNotEmpty,
    modelType: modelType,
    fileType: ModelFileType.litertlm,
    generationMutex: generationMutex ?? Mutex(),
    maxOutputTokens: maxOutputTokens,
    onClose: onClose ?? () {},
    supportImage: supportImage,
    supportAudio: supportAudio,
    multimodalOrder: MultimodalOrder.forModelType(modelType),
  );
}
