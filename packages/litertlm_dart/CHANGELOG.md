## Unreleased
- `internal_io.dart` reads a bundle's model type, prompt template, tool-call config and function-calling flag.
- Natively, the turn after a reply with a thought no longer fails on LFM2.5-230M.
- On the web, a `blob:` model is no longer copied into the runtime's model cache on every load.

## 0.21.0+2
- Natively, on Qwen3.5 and LFM2 `Conversation.clone()` replays and `Session.clone()` is refused.
- A LoRA adapter LiteRT-LM cannot activate is refused as an ArgumentError instead of crashing the process.

## 0.21.0+1
- `getTokenCount()` and `getBenchmarkInfo()` read settled numbers once a thinking reply ends.
- A stop as a thinking reply ends no longer leaves the KV cache without it.
- A QNN Skel whose ELF64 program-header offset is 2^63 or more is refused.

## 0.21.0
- LiteRT-LM 0.21.0 (`native-v0.21.0`) and `@litert-lm/core` 0.21.0; GPU caches rebuild once.
- NVIDIA TensorRT-RTX (`nvidia_npu: true`) and Apple Core AI (macOS 27) NPUs; Qwen4 models.
- `Message.finishReason` and `executorStats`; a stream ends with a message without text that carries them.
- `ModelSync` downloads only the changed sections of a model (native only).
- `Content.videoFrames`, `SessionConfig.maxOutputTokens` and `applyPromptTemplate`, `minVisionTokensPerImage` for embeddings.
- `backend` is optional in `EngineConfig` and `EmbeddingEngineConfig` (CPU natively, GPU on the web).
- Breaking: sealed `Content` gains `VideoFramesContent`; `benchmark()` with speculative decoding needs `prefillTokens: 0, decodeTokens: 0`.
- JPEG EXIF orientation is honoured; FunctionGemma tool arguments come in alphabetical order.

## 0.21.0-dev.20261214
- Pre-release on LiteRT-LM main `d5077e4e` (`native-v0.21.0-dev.20261214`, LiteRT `5d111371`).
- FunctionGemma tool-call arguments are now in alphabetical order, as LLGuidance writes them.
- JPEG EXIF orientation is honoured: answers and embeddings of rotated photos change.
- GPU program and weight caches are rebuilt once, on the first GPU load.
- Qualcomm NPU on QAIRT 2.53.0 (Android: Maven `qnn-runtime` 2.53.0; Linux arm64: the 2.53.0 zip).
- EmbeddingGemma 2 on the Apple Core AI NPU: the Core AI 740m runs text, vision and audio on the Neural Engine.
- macOS: an EmbeddingGemma 2 vision tower can run on the GPU beside a GPU text tower (`visionBackend: gpu`).

## 0.21.0-dev.20261211
- Pre-release on LiteRT-LM main `9fb36391` (`native-v0.21.0-dev.20261211`).
- Switching conversations on the CPU no longer copies the KV cache (#920).
- Includes main's changes up to 0.20.2+1.
- Not measured on devices: NVIDIA's on-device compile cache, Linux arm64, Mali.

## 0.21.0-dev.20261205.1
- NVIDIA TensorRT-RTX NPU on `native-v0.21.0-dev.20261205-a`: `nvidia_npu: true` (Linux x64, Windows x64).

## 0.21.0-dev.20261205
- Pre-release on LiteRT-LM main `20a7fbbf` (`native-v0.21.0-dev.20261205`).
- Qwen4 bundles run natively on CPU and GPU.
- A stopped turn is restored exactly on models with sliding-window state.
- Experimental Apple Core AI NPU on macOS 27.

## 0.20.2+1
- native-v0.20.2-a: Android Adreno GPU prefill up to ~5x faster; Android GPU caches rebuild once (#991).
- MediaTek NPU: a prompt longer than one prefill chunk prints a WARNING (LiteRT-LM #4256).

## 0.20.2
- LiteRT-LM 0.20.2 (`native-v0.20.2`); GPU caches rebuild once.
- Switching conversations on the CPU no longer copies the KV cache (#920).
- A local prebuilt override missing a library fails the build.

## 0.20.1+1
- `native-v0.20.1-a`: GPU speech fixes (int8 STT, Matcha's decoder, Adreno 610).
- A conversation refuses an image or audio its engine loaded no encoder for, before sending (`UnsupportedError`).
- Web: no sampler warning; each conversation gets its own sampler on `@litert-lm/core` 0.20.0.
- Agent skills in `skills/` (inference, function calling, embeddings, setup, web).
- 0.20.x is one compatibility line: no 0.20.x release breaks the Dart API (`^0.20.1+1`).

## 0.20.1
- LiteRT-LM 0.20.1 (`native-v0.20.1`): cached GPU programs of large models restore instead of recompiling (#906).
- Intel NPU on OpenVINO 2026.5.0 rc1; Linux arm64 Qualcomm NPU on QAIRT 2.52.0 (not run on a board).
- `gpu_artisan: true` bundles Google's prebuilt LiteRT-LM for GPU_ARTISAN `*-gpu.litertlm` (LoRA refused there).

## 0.20.0+4
- `native-v0.20.0-a`: Android GPU no longer fails with "Invalid work group size" on Adreno 830 FP32 and Adreno 610.
- Gemma 4 above a 2,048-token context runs float32 on the Android GPU too, as elsewhere.

## 0.20.0+3
- Gemma 4 with thinking answers tool results in text: canonical chat template, thoughts kept with tools.

## 0.20.0+2
- Web: tool results go as user text; `@litert-lm/core` often answered tool messages empty.

## 0.20.0+1
- Pub analysis: a signature list uses a null-aware element (no lint info left).

## 0.20.0
- LiteRT-LM 0.20.0 on `native-v0.20.0`; web on `@litert-lm/core` 0.20.0.
- Breaking (web): the page hands over `@litert-lm/core` once as `window.litertLm`; see the README.
- Breaking: `SpeculativeDecodingConfig` (mode, lenience; null inherits) replaces `SpeculativeDecodingMode`; `benchmark()` takes it.
- `ToolChoice` per message on `sendMessage`/`sendMessageStream` (native), as Kotlin and Swift send it.
- Text and audio LoRA: `ConversationConfig.loraConfig`, `EngineConfig.loraRank`/`audioLoraRank`.
- `EngineConfig.selectedSignatures`.
- Per-message `maxOutputTokens`; `visualTokenBudget` on `EngineConfig` and `ConversationConfig`.
- `ConversationConfig.chatTemplate` and `enableToolCallStreaming`; tool call ids (`ToolCall.id`).
- `Conversation.clone()`, `getTokenCount()`, `renderMessageIntoString()`, `renderPrefaceIntoString()`.
- `Engine.createSession()` (Kotlin's `Session`), text only; refused on PowerVR GPUs and MediaTek NPUs.
- Breaking: `ActivationDataType.int16` and `int8` (exhaustive switches); refused on the GPU for Gemma models.
- `Backend.googleTensor()` is refused: LiteRT-LM 0.20.0 has no executor for it.
- `ToolChoice` other than auto is refused for model families that drop it.
- Breaking: a tool response on a conversation without tools is an `ArgumentError`.
- Tool calls constrained with LLGuidance; Google's prebuilt constraint provider no longer ships.
- Each native CPU/GPU conversation keeps its own sampler (LiteRT-LM #2080).
- macOS needs no companions: `macos_companions` is ignored; see the README for the Podfile.
- A define under the old user_defines key now fails the build; see the README.
- Windows: `libLiteRt.dll` needs no Visual C++ runtime.
- Android Qualcomm NPU on QNN 2.52.0; Linux arm64 on QAIRT 2.51.1.
- Windows Intel GPU: prefill up to ~2x slower, so that Gemma 4 12B keeps answering.
- `LlmBenchmarkResult.initTime` counts the engine creation only, as in LiteRT-LM 0.20.
- `EmbeddingOptions` per request on `computeEmbedding`: `outputSize`, `normalize`, special tokens, vision budget.
- `EmbeddingEngineConfig.maxInputLength` and `activationDataType` (native), as Kotlin's.
- Web: the page's runtime is checked for `createSession`, `Session`, `Responses` and `Conversation.clone`.
- `benchmark()` takes `loraConfig` and `repetitionPenaltyConfig`, as Kotlin's.

## 0.19.1+4
- Plain Dart programs (`dart run`, `dart test`, `dart build cli`) on every backend; see the README.

## 0.19.1+3
- Automatic tool calling: `Tool.execute` and `ConversationConfig.automaticToolCalling`, as in Kotlin.

## 0.19.1+2
- Runs on the web over `@litert-lm/core` 0.19.0, images and audio included.
- Breaking: `EmbeddingEngineConfig.cacheDir` is now `String?`; natively a null one is refused.
- `maxNumTokens` unset: the bundle's context or 4096 (was 2048), so Gemma 4 GPU runs float32 off Android.
- Experimental `benchmark()`: exactly N prefill and N decode tokens, as in Kotlin.

## 0.19.1+1
- LiteRT-LM 0.19.1 on `native-v0.19.1-c`; replaces 0.1.x.
- An `Engine`/`Conversation`/`EmbeddingEngine` API shaped like LiteRT-LM's Kotlin and Swift APIs.
