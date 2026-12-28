---
title: Capabilities
description: Which runtime gives you text generation, embeddings and speech on each platform, what each engine supports, and how to check support at runtime.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

Flutter Edge AI is modular: core runs nothing on its own, and each runtime you
add brings its own capabilities. This page shows what you can swap for what.

## What each runtime provides

| | LiteRT | ONNX Runtime | MediaPipe | Built-in AI |
|---|---|---|---|---|
| **Text generation** | ✅ All | ✅ All | — (removed in 2.0.0) | ✅ All but Linux |
| **Embeddings** | ✅ All | ✅ All | ✅ Images: Mobile, macOS, Web | — |
| **Speech-to-text** | ✅ Native | — | — | — |
| **Text-to-speech** | ✅ Native | — | — | — |

All means Android, iOS, macOS, Windows, Linux and Web; Native means all of
them except Web; Mobile means Android and iOS. On the Web, LiteRT-LM text
generation runs the builds made for it: Gemma 4 E2B's GPU export and the
Gemma 3n `-web.litertlm` exports. The MediaPipe column is Google's Image Embedder (on macOS
15+ on Apple silicon); its `.task` LLM engine was removed in
`flutter_edge_ai_mediapipe` 2.0.0 ([MediaPipe](/docs/mediapipe#removed-in-200)).
The packages are
`flutter_edge_ai_litertlm` (plus `flutter_edge_ai_speech` for speech),
`flutter_edge_ai_onnx`, `flutter_edge_ai_mediapipe` and
`flutter_edge_ai_builtin_ai`.

So text generation has four interchangeable runtimes (the fourth is llama.cpp through `flutter_edge_ai_llama`, for GGUF models, with image and audio input through a compatible GGUF projector; see [llama.cpp](/docs/llama)), embeddings have four
(LiteRT and ONNX on every platform, llama.cpp for EmbeddingGemma 2 GGUF text,
native and web, and MediaPipe for images), speech has one (LiteRT, on native platforms), and image
generation has one, experimental: stable-diffusion.cpp through
`flutter_edge_ai_llama` (see [llama.cpp](/docs/llama#image-generation)).

- **Embeddings**: LiteRT runs `.tflite` models (EmbeddingGemma 1, Gecko) and
  EmbeddingGemma 2 `.litertlm` bundles: text with all of them, JPEG/PNG/GIF/BMP
  images with the 440m and 740m bundles, and WAV/MP3/FLAC audio or several parts
  in one vector with the 740m bundle, on native platforms and on the Web (WebGPU).
  ONNX runs `.onnx`
  models (MiniLM, EmbeddingGemma). The `.tflite` and `.onnx` models take their
  tokenizer from `flutter_edge_ai_embeddings`; an EmbeddingGemma 2 bundle
  carries its own. On the Web, ONNX embeddings accept WordPiece (BERT-style)
  models only. MediaPipe runs Google's Image Embedder (MobileNetV3-small, JPEG
  and PNG, CPU) on Android, iOS, macOS 15+ and the Web. Every embedding model
  takes all nine `TaskType`s.
- **Speech**: speech-to-text runs moonshine, Whisper and Parakeet on a finished
  recording, and Parakeet on a live stream too; text-to-speech runs Matcha, Qwen3-TTS and
  Inflect. `VoiceSession` combines the two into a voice loop.
- **Built-in AI** uses the model the OS ships: Gemini Nano on Android, Apple
  Foundation Models on iOS and macOS 26+, Phi Silica on Windows, and the Chrome
  Prompt API on the Web.
- LiteRT-LM's native libraries are built for arm64 on Android, iOS and macOS,
  for x64 on Windows, and for x64 and arm64 on Linux; ONNX Runtime adds
  Windows ARM64 and has no Linux arm64 build; llama.cpp follows llamadart's
  targets.

## What each engine supports for text generation

| | LiteRT-LM | ONNX | Built-in AI |
|---|---|---|---|
| **Vision** | ✅ Native, Web | ✅ Native (`lfm2_vl` and Gemma 4 folders; run on macOS, Linux x64, Windows x64, Android and the iOS simulator; Gemma 4 on the GPU refuses a second image in a conversation, see [ONNX](/docs/onnx#images-and-audio)) | ✅ Android |
| **Audio** | ✅ Native, Web | ✅ Native (Gemma 4 folders; a real Gemma 4 E2B run on macOS, a test export elsewhere, see [ONNX](/docs/onnx#images-and-audio)) | — |
| **Function calling** | ✅ Native/Prompt | ✅ Prompt | ✅ Prompt |
| **Thinking** | ✅ Full | ✅ Tags | — |
| **Structured output (`responseFormat`)** | ✅ native CPU and GPU, see below | ✅ native macOS arm64, Linux x64 and Windows x64 | ❌ refused |

`flutter_edge_ai_llama` also supports response formats on macOS arm64 CPU/Metal
and in Chrome on macOS with dart2wasm + WebGPU, and refuses them elsewhere. ONNX
enforces them natively on macOS arm64, Linux x64 and Windows x64 with a model
directory that contains `tokenizer.json`, and refuses them elsewhere. LiteRT-LM
enforces the whole dialect on macOS and iOS arm64 CPU/Metal, Linux x64
CPU/Vulkan, Windows x64 CPU/D3D12, and Android arm64 CPU plus Adreno/Mali/PowerVR
GPU; the NPU, the Web and every unlisted row are refused.

- **Function calling.** *Native*: the engine hands the tools to the runtime.
  LiteRT-LM does this for Gemma 4 and FunctionGemma, and on native platforms
  also constrains decoding to the call format; natively it also runs the tools
  of the Qwen3.5 0.8B, Qwen2.5 1.5B and LFM2/LFM2.5 bundles listed in
  [Function Calling](/docs/function-calling#who-renders-the-declarations),
  without constraining them. Other models on LiteRT-LM use the prompt path. *Prompt*: `InferenceChat` describes the tools in the prompt
  and parses the call out of the reply, so it works with any model that follows
  the format.
- **Gemma 4 function calling** is native on LiteRT-LM (`.litertlm`) only. On
  ONNX a Gemma 4 chat takes the prompt path; `.litertlm` is the recommended
  path.
- **Thinking.** *Tags*: models that write their reasoning between `<think>`
  tags (Qwen3, DeepSeek R1). Core parses the tags, so this works on any engine.
  *Full* adds Gemma 4's separate thinking channel, which needs LiteRT-LM
  (`.litertlm`) — native or web.
- **Built-in AI**: vision works on Android. On iOS and macOS it needs OS 27 and
  an app built with the OS 27 SDK; on OS 26
  it is text-only. Apple Foundation Models (iOS and macOS 26+) also has native
  tool calling, and so, experimentally, has Gemini Nano 4 on compatible Android
  devices in on-device-only sessions.
  `BuiltInAiEngine` does not pass tools to it, because `InferenceChat` already
  runs the tool loop; you can reach it through the experimental
  `BuiltInAiModel.localAiModel`. Phi Silica and the Chrome Prompt API have no
  native tool calling here. Phi Silica returns the whole reply as one
  chunk instead of streaming it.

## Checking support at runtime

There is no single "what can this engine do" call. Support is settled in three
places.

**Which runtime runs a model** follows the file type you declare when you
install it (`ModelFileType`). If no registered engine can run it, creating the
model throws a `StateError` that names the `ModelFileType` and the registered
engines. Embedding and speech
backends are chosen the same way; a vector store is chosen by its
`VectorStoreSpec.providerId` among the providers passed to `FlutterEdgeAiRag`.

**What the device can do** has explicit checks:

```dart
// OS models: is Gemini Nano, Apple Foundation Models or Phi Silica ready here?
final availability = await BuiltInAi.availability();

// OS models: native tool calling, vision, structured output.
// LocalAi comes from flutter_local_ai, which flutter_edge_ai_builtin_ai uses;
// add it as a direct dependency to import it.
final caps = await LocalAi.capabilities();
final nativeTools = caps.supportsToolCalling;

final format = ResponseFormat.jsonObject();
final support = model.structuredOutputSupport;
final refusal = model.refusalFor(format);
if (support.isSupported && refusal == null) {
  final session = await model.openSession(responseFormat: format);
  try {
    // Use the structured session.
  } finally {
    await session.close();
  }
}

// Vector stores: can a registered provider open this store on this platform?
// (rag: a FlutterEdgeAiRag instance)
final canOpen = rag.canOpen(spec);
```

`LocalAi.capabilities()` describes the underlying OS API; it does not bypass
`flutter_edge_ai`'s own per-platform check.

**Model features are flags you set**: `supportImage` and `supportAudio` on
`getActiveModel`, `supportsFunctionCalls` and `enableThinking` on `openChat`.
ONNX and Built-in AI throw `UnsupportedError` for image or audio input they
cannot take, and so does LiteRT-LM for a session without
`supportImage`/`supportAudio`. LiteRT-LM on web takes images and audio with
Gemma 4 E2B's GPU export.

After a model loads, `InferenceModel.activeBackend` and
`EmbeddingModel.activeBackend` report the accelerator it actually runs on, and
`InferenceModel.activeVisionBackend` and `activeAudioBackend` where its vision
and audio encoders run (null when the model has no such encoder or
the engine does not say).

### Options an engine may refuse

Each of these needs an engine that supports it; another throws
`UnsupportedError` before the model gets anything.

| Option | Where | Details |
|---|---|---|
| `visualTokenBudget` | `openSession`, `openChat` | [Vision tokens per image](/docs/multimodal#vision-tokens-per-image) |
| `thinkingTokenBudget` | `openSession`, `openChat` | [A budget per session](/docs/thinking-mode#a-budget-per-session) |
| `repetitionPenalty` | `openSession`, `openChat` | [Sampling](/docs/getting-started#sampling) |
| `toolChoice`, `allowedTools` | one message | [Tool choice for one message](/docs/function-calling#tool-choice-for-one-message) |
| `Message.withVideo` | `addQueryChunk` | [Video](/docs/multimodal#video) |
| `InferenceChat.clone()` | chat | [Copying a chat](/docs/getting-started#copying-a-chat) |
| `EmbeddingInput(visionTokensPerImage:)` | one request | [Image budget for one request](/docs/embeddings-and-rag#image-budget-for-one-request) |

[Turn reports](/docs/getting-started#turn-outcomes-and-chat-history)
(`lastTurnEnd`, `lastTurnMetrics`, `contextTokens()`) never throw for this: they
are null where the engine does not report them.
