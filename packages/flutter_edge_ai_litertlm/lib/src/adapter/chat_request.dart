import 'package:flutter_edge_ai/engine.dart';

/// [InferenceModel.resolveChatRequest] for a `.litertlm` model, native and
/// web alike: an unset model type is the model's own; images and audio are
/// what the chat's session takes ([sessionTakesMedium]: the request, unset
/// the model's own, and only what the engine loaded an encoder for
/// ([imageLoaded], [audioLoaded])), as `createChat` fills them; everything
/// else is core's rule.
ResolvedChatRequest resolveLiteRtLmChatRequest(
  ChatRequest request, {
  required ModelType modelType,
  required bool supportImage,
  required bool supportAudio,
  required bool imageLoaded,
  required bool audioLoaded,
}) => ResolvedChatRequest(
  modelType: request.modelType ?? modelType,
  supportImage: sessionTakesMedium(
    openedWith: request.supportImage,
    modelDefault: supportImage,
    loaded: imageLoaded,
  ),
  supportAudio: sessionTakesMedium(
    openedWith: request.supportAudio,
    modelDefault: supportAudio,
    loaded: audioLoaded,
  ),
  supportsFunctionCalls: request.supportsFunctionCalls ?? false,
  tools: request.tools,
  maxFunctionBufferLength:
      request.maxFunctionBufferLength ?? defaultMaxFunctionBufferLength,
  temperature: request.temperature,
  randomSeed: request.randomSeed,
  topK: request.topK,
  topP: request.topP,
  tokenBuffer: request.tokenBuffer,
  loraPath: request.loraPath,
  enableThinking: request.enableThinking,
  toolChoice: request.toolChoice,
  systemInstruction: request.systemInstruction,
  maxOutputTokens: request.maxOutputTokens,
  responseFormat: request.responseFormat,
);

/// Whether a session takes a medium (images, audio): opened with it
/// ([openedWith]; unset: the model's [modelDefault]) and its engine loaded
/// that encoder ([loaded]). A session is never handed media its engine
/// cannot encode, whatever it was opened with, so validateMessage refuses
/// them before a chat changes anything.
bool sessionTakesMedium({
  required bool? openedWith,
  required bool modelDefault,
  required bool loaded,
}) => loaded && (openedWith ?? modelDefault);
