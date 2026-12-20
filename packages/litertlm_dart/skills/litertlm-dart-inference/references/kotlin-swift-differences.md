# litertlm_dart next to LiteRT-LM's Kotlin and Swift APIs

The names follow LiteRT-LM's Kotlin and Swift APIs. Where they differ:

| | Kotlin / Swift | litertlm_dart |
|---|---|---|
| Load | `Engine(config)`, then `initialize()` | `await Engine.create(config)` |
| Streaming | `sendMessageAsync` (Kotlin), `sendMessageStream` (Swift) | `sendMessageStream`, a `Stream<Message>` |
| System prompt | `systemInstruction` (Kotlin), `systemMessage` (Swift) | `systemInstruction`, a `String` |
| Tools | Kotlin functions or `OpenApiTool`, called automatically by default | `Tool` with a JSON Schema; with `execute` called automatically, as in Kotlin and Swift; limit 25 |
| Speculative decoding | `SpeculativeDecodingConfig` on `EngineConfig`, `ConversationConfig`, `SessionConfig` and `benchmark()`; fields nullable (inherit) | the same (`speculativeDecoding`), fields nullable (inherit), also on `SessionConfig` |
| Thinking budget | -1 and 0 both no cap (0 skips the budget constraint; thinking still reaches the template) | unset, or 1 to 2,147,483,647; `enableThinking: false` turns thinking off |
| Several conversations per engine | yes, and `Conversation.clone()` | the same, `Conversation.clone()` included; each recovered after a stopped, refused or failed turn |
| Reading a bundle without loading it | `ModelInfo` | `readBundleInfo`, `readBundleGenericData`, read in Dart: sections, NPU stamps, generic data |
| Tokenizer | — | `Engine.tokenize`, `detokenize` |
| Option scoring | `Session.runTextScoring` | `Engine.scoreTargets`: the exact log-probability of each target as a continuation |
| Constrained decoding | `ResponseFormat` per message, after `ConversationConfig.enableResponseFormat` | `ConversationConfig.responseFormat`, for every message |
| `ModelSync` | `planSync`, `updateModel`, `cacheSync`, the remote a fetcher or a URL or path string; `createRangeFetcher(source)`; a fetcher takes an inclusive `startByte`-`endByte` | the same three, the remote always a fetcher, from `createHttpRangeFetcher` or `createFileRangeFetcher`: no `createRangeFetcher`, no URL or path overloads; a fetcher takes `offset` and `length` |
| `benchmark()` | `BenchmarkInfo`, with mark durations in Kotlin's (Swift's has none); `loraConfig` and `repetitionPenaltyConfig` in Kotlin's | `LlmBenchmarkResult`, plus the whole create's time, the backend and the GPU activation type; `loraConfig` and `repetitionPenaltyConfig` as Kotlin's; no mark durations (no C API getter); no media contents |
| EmbeddingGemma 2 | text, images, audio | the same, text with images and audio in one vector, per-SoC NPU bundles |
| Embedding options | `EmbeddingOptions` per request: `normalize`, `insertSpecialTokens`, `outputSize`, `visionTokensPerImage` | the same; a request's vision budget is 70 or 140, at most the engine's, and on the web and the NPU the engine's own unless `minVisionTokensPerImage` is set |
| `EmbeddingEngineConfig` | `maxInputLength` (Kotlin and Swift), `activationDataType` and `modelFd` (Kotlin) | `maxInputLength`; `activationDataType` natively; no `modelFd`: LiteRT-LM's C API creates embedding settings from a path only, and the bundle is read by path before the engine exists |
| `computeEmbeddingBatch` | Kotlin and Swift | not bound: one `computeEmbedding` per input |
| LoRA | `LoraConfig` on the conversation and the session (Kotlin); `loraPath`, `audioLoraPath` and `loraRank` (Swift) | `ConversationConfig.loraConfig`, `SessionConfig.loraConfig` and `benchmark(loraConfig:)` (`LoraConfig`), `EngineConfig.loraRank`; the native libraries carry a text LoRA backport (LiteRT-LM PR #2508) |
| Tool choice | `ToolChoice` per message, first round only (Kotlin and Swift) | the same; `auto` sent as an explicit auto choice, as Kotlin and Swift send one; another choice refused for a model family that drops it (all but Gemma 3, 3n, 4 and FunctionGemma) |
| Output cap per message | `maxOutputToken` (Kotlin), `maxOutputTokens` (Swift) on `sendMessage` | the same, `maxOutputTokens` |
| Visual token budget | `ExperimentalFlags.visualTokenBudget` (both); `ConversationConfig.visualTokenBudget` (Swift) | `EngineConfig.visualTokenBudget`, `ConversationConfig.visualTokenBudget`, checked against the bundle's vision budgets |
| Chat template | `ConversationConfig.chatTemplate` | the same |
| Tool call streaming | `ConversationConfig.enableToolCallStreaming` (Swift) | the same, into `channels['tool_call']` |
| Tool call ids | `ToolCall.id`, `Content.toolResponse(name:response:id:)` (Swift) | the same, `ToolCall.id`, `Content.toolResponse(name, response, id: ...)` |
| Conversation state | `getTokenCount()`, `renderMessageIntoString`, `renderPrefaceIntoString` | the same names; where conversations share one native conversation by replay, an `UnsupportedError` |
| Low-level session | `Engine.createSession(SessionConfig)`, `Session`; the stop is `cancelProcess()` (Kotlin), `cancel()` (Swift); also `runDecodeStream`, `runTextScoring`, `getBenchmarkInfo`, `isAlive` | `runPrefill`, `runDecode`, `generateContent`, `generateContentStream`, `clone`, `close`, and Kotlin's `cancelProcess`; no `runDecodeStream`, `runTextScoring` (see Option scoring), `getBenchmarkInfo` or `isAlive`; text only (raw media in a session refused, measured on LiteRT-LM 0.20.0); a cancelled session refuses later calls; refused on the PowerVR GPU and the MediaTek NPU; on the web no streaming |
| Activation types | `FLOAT32`, `FLOAT16`, `INT16`, `INT8` | the same four; int16/int8 refused on the GPU for Gemma 4 and FunctionGemma (measured nonsense on Metal) and for EmbeddingGemma 2 (ran as float16) |
| `Backend.GOOGLE_TENSOR` (Kotlin) | the `GOOGLE_TENSOR_ARTISAN` executor | refused: the open-source LiteRT-LM registers none; the Tensor NPU is `Backend.npu()` |
| Custom `channels`, `prefillPrefaceOnInit` (Kotlin) | through Kotlin's JNI | not offered: LiteRT-LM's C API has no setter for either |
| Prompt template | the bundle's | the bundle's; natively, LiteRT-LM's canonical one on litert-community's Gemma 4 E2B and E4B files unless `chatTemplate` is set |
| Thoughts in a conversation with tools | stripped from the KV cache after each reply (LiteRT-LM's default; Kotlin's `ExperimentalFlags.filterChannelContentFromKvCache` changes it) | kept in a live native conversation, so the turn a tool result continues sees the thought behind the call; a conversation rebuilt from its history replays none |
