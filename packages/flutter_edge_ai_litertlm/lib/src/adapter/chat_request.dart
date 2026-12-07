import 'package:flutter_edge_ai/engine.dart';

/// [InferenceModel.resolveChatRequest] for a `.litertlm` model, native and
/// web alike: an unset model type, image and audio are the model's own, as
/// `createChat` fills them; everything else is core's rule.
ResolvedChatRequest resolveLiteRtLmChatRequest(
  ChatRequest request, {
  required ModelType modelType,
  required bool supportImage,
  required bool supportAudio,
}) => ResolvedChatRequest(
  modelType: request.modelType ?? modelType,
  supportImage: request.supportImage ?? supportImage,
  supportAudio: request.supportAudio ?? supportAudio,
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
