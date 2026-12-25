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
  bool bundleNativeTools = false,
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
  runtimeInjectsToolDeclarations: bundleRunsChatTools(
    bundleNativeTools: bundleNativeTools,
    tools: request.tools,
    toolChoice: request.toolChoice,
  ),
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

/// Whether a [bundleNativeTools] model (Qwen3.5, Qwen2.5, LFM2: see
/// `FfiInferenceModel.bundleNativeTools`) hands its tools to LiteRT-LM under
/// [toolChoice], which renders them and parses the calls: always, except
/// under [ToolChoice.required], which these families cannot apply (only a
/// constraint can, and LiteRT-LM builds one for the Gemma families alone).
/// Under it a chat writes core's tools prompt, which asks for the call; a
/// session of its own declares no tools. The one rule for chats
/// ([bundleRunsChatTools]) and sessions (`FfiInferenceModel.runsToolsNatively`).
bool bundleRunsTools({
  required bool bundleNativeTools,
  required ToolChoice toolChoice,
}) => bundleNativeTools && toolChoice != ToolChoice.required;

/// Whether a chat of a [bundleNativeTools] model hands [tools] to LiteRT-LM
/// ([bundleRunsTools]), so core writes no tools prompt and reads the calls
/// from the session's structured response. Gemma 4 and FunctionGemma get the
/// same from their model type, so this is false for them.
bool bundleRunsChatTools({
  required bool bundleNativeTools,
  required List<Tool> tools,
  required ToolChoice toolChoice,
}) =>
    tools.isNotEmpty &&
    bundleRunsTools(
      bundleNativeTools: bundleNativeTools,
      toolChoice: toolChoice,
    );
