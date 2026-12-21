---
title: Models
description: Supported models, file formats, capabilities, ModelType reference, and download URLs.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

flutter_edge_ai runs any model a registered engine runs: `.litertlm`
(LiteRT-LM), `.task`/`.bin` (MediaPipe), ONNX (ORT-GenAI natively,
Transformers.js on web), GGUF (llama.cpp), or the OS model (built-in AI). On
desktop (macOS, Windows, Linux) there is no MediaPipe engine: use `.litertlm`,
ONNX, GGUF or the OS model.

For a small custom model, [LiteTune](https://litetune.dev) goes from Hugging Face
data and checkpoints through fine-tuning, `.litertlm` conversion, verification and
bundling. It is alpha software: verify the converted model on the devices and
backends you plan to ship.

## Model file types

Flutter Edge AI supports different model file formats, grouped into **three types**
based on how chat templates are handled.

### Type 1: SDK-managed templates

- **`.gguf` files:** llama.cpp through the optional [llama engine](/docs/llama);
  the GGUF supplies its own chat template.
- **`.task` files:** MediaPipe-optimized format for mobile (Android/iOS) and web.
- **`.litertlm` files:** LiteRT-LM format for Android, iOS, Desktop, and web
  (early preview). Never handled by MediaPipe — the two formats go to different
  engines.
- **ONNX models (`ModelFileType.onnx`):** an ORT-GenAI model directory on
  native platforms, a Hugging Face repo through Transformers.js on web.

Chat templates are applied by the runtime rather than by your code — MediaPipe
for `.task`, LiteRT-LM for `.litertlm`, ORT-GenAI or Transformers.js for ONNX —
on every platform, iOS included.

### Type 2: Template from the model type

- **`.bin` files:** standard binary format.
- **`.tflite` files:** LiteRT format (formerly TensorFlow Lite).

The runtime applies no template to these. Core wraps each message in the turn
markers of the `ModelType` you install with, so declare the right one (see the
[ModelType reference](#modeltype-reference)).

### Type 3: System OS models (no file)

**Gemini Nano** (Android, via AICore / ML Kit GenAI), **Apple Foundation Models**
(iOS 26+/macOS), **Windows AI Foundry / Phi Silica** (Windows), and **Gemini Nano
via the browser Prompt API** (Web — Gemini Nano in Chrome, Phi-4-mini in Edge) are **built into the
OS/browser** — there is no model file to bundle or download; the platform owns the
weights. Add [`flutter_edge_ai_builtin_ai`](/docs/packages), register
`BuiltInAiEngine()`, and use `ModelFileType.builtIn`. Availability is
device-gated — Gemini Nano needs a phone on [Google's Prompt API device list](https://developers.google.com/ml-kit/genai#prompt-device), Apple FM needs Apple
Intelligence enabled on iPhone 15 Pro+/M-series, and Windows needs Windows 11
25H2+ on Copilot+-class hardware and a packaged app. On Android
the package requires **`minSdk 26`** and Kotlin 2.3.21.

👉 See **[Built-in AI](/docs/builtin-ai)** for the full setup, the availability
probe (`BuiltInAi.availability()` / `BuiltInAi.ensureReady()`), and fallback
guidance.

<Info>

`ModelFileType` is what selects the engine — it is **not** inferred from the file
name. `installModel` defaults it to `ModelFileType.task`, so declare it
explicitly: `ModelFileType.litertlm` for `.litertlm` files (omitting it routes the
model to MediaPipe, which cannot read that format), `ModelFileType.task` for
`.task`, `ModelFileType.binary` for `.bin` and `.tflite`, `ModelFileType.onnx`
for ONNX models ([`flutter_edge_ai_onnx`](/docs/onnx)), and
`ModelFileType.builtIn` for OS-provided models. `ModelFileType.gguf` selects the optional [llama.cpp engine](/docs/llama),
`flutter_edge_ai_llama`.

</Info>

### Format by platform

| Format | Android | iOS | Web | Desktop | Use Case |
|---|:---:|:---:|:---:|:---:|---|
| `.gguf` | ✅ | ✅ | ✅ | ✅ | Optional llama.cpp engine; model-provided templates ([llama.cpp](/docs/llama)) |
| `.task` | ✅ | ✅ ⁴ | ✅ | ❌ | Every model shipped as `.task` (see the tables below). MediaPipe is maintenance-only — new apps should use `.litertlm` |
| `.litertlm` | ✅ | ✅ ¹ | ⚠️ ² | ✅ | Every model shipped as `.litertlm` (see the tables below); EmbeddingGemma 2 embeddings (every platform) |
| `-web.task` | ❌ | ❌ | ✅ | ❌ | Web-specific MediaPipe builds (Gemma 4, Gemma 3 1B and Gemma 3 270M in the current catalog) |
| `.bin` | ✅ | ✅ | ✅ | ❌ | Core formats the prompt from the `ModelType` |
| `.tflite` | ✅ | ✅ | ✅ | ✅ | LLM via `ModelFileType.binary` (MediaPipe, mobile and web), and LiteRT embedding models (EmbeddingGemma, Gecko) on every platform |
| `onnx` | ✅ | ✅ | ✅ | ✅ | ONNX models — an ORT-GenAI model directory on native, a Hugging Face repo via Transformers.js on Web — [ONNX](/docs/onnx) |
| `builtIn` (no file) | ✅ | ✅ | ✅ | ⚠️ ³ | OS/browser model — [Built-in AI](/docs/builtin-ai) |

¹ iOS `.litertlm` runs on the FFI engine — vision and audio supported on physical
devices. The Simulator stays CPU-only because Metal sim has a 256 MB
single-allocation cap.

² Web `.litertlm` is an **early preview** via `@litert-lm/core` 0.21.0. A
language model runs only from a build for the web, such as Gemma 4 E2B's GPU
export (`LiteRtLmModels.gemma4E2bIt.webGpu`: text, images and audio); a native
`.litertlm` does not run there. EmbeddingGemma 2 is the exception: its generic
`.litertlm` bundles run on the web through WebGPU (see
[Embedding models](#embedding-models)). On the web LoRA works only on MediaPipe
`.task`; natively also on a `.litertlm` exported with LoRA input signatures.

³ On desktop the OS model exists on **macOS** (Apple Foundation Models) and
**Windows** (AI Foundry; Windows 11 25H2+ on Copilot+-class hardware, packaged
app) — not on Linux. Every platform still gates it at
runtime: probe with `BuiltInAi.availability()`.

⁴ On iOS run `.task` models on `PreferredBackend.cpu`: on the GPU, MediaPipe is
killed for memory while loading even Gemma 3 1B. See
[MediaPipe → Backends](/docs/mediapipe#backends).

## Model capabilities

| Model Family | Best For | Function Calling | Thinking Mode | Vision | Languages | Size |
|---|---|:---:|:---:|:---:|---|---|
| **Gemma 4 E2B** | Next-gen multimodal chat — text, image, audio | ✅ | ✅ ⁵ | ✅ | Multilingual | 2.6GB |
| **Gemma 4 E4B** | Next-gen multimodal chat — text, image, audio | ✅ | ✅ ⁵ | ✅ | Multilingual | 3.7GB |
| **Gemma3n** | On-device multimodal chat and image analysis | ⚠️ ⁶ | ❌ | ✅ ⁶ | Multilingual | 3.1-4.9GB |
| **FastVLM 0.5B** | Fast vision-language inference | ❌ | ❌ | ✅ | Multilingual | 1.2GB |
| **Qwen2-VL 2B** | Vision-language chat (image + text) | ❌ | ❌ | ✅ | Multilingual | 1.8GB |
| **SmolVLM2 500M** | Compact vision-language model | ❌ | ❌ | ✅ | Multilingual | 0.36GB |
| **LLaVA-OneVision 0.5B** | Compact vision-language model | ❌ | ❌ | ✅ | Multilingual | 0.83GB |
| **VibeVoice-ASR 2.2B (BitNet)** | Speech to text: a spoken clip in, its transcript out | ❌ | ❌ | ❌ | en, zh, fr, it, ko, pt, vi | 2.0GB |
| **Phi-4 Mini** | Advanced reasoning and instruction following | ✅ | ❌ | ❌ | Multilingual | 3.9GB |
| **Phi-4 Mini Reasoning** | Step-by-step reasoning | ❌ | ⚠️ ‡ | ❌ | Multilingual | 2.8GB |
| **DeepSeek R1** | High-performance reasoning and code generation | ✅ | ✅ | ❌ | Multilingual | 1.8–1.9GB |
| **Qwen3 0.6B** | Compact multilingual chat with function calling | ✅ | ✅ | ❌ | Multilingual | 345MB |
| **Qwen 2.5** | Strong multilingual chat and instruction following | ✅ | ❌ | ❌ | Multilingual | 0.5-1.6GB |
| **Gemma 3 1B** | Balanced and efficient text generation | ❌ | ❌ | ❌ | Multilingual | 0.6GB |
| **Gemma 3 270M** | Ideal for fine-tuning (LoRA on the `.task` build) for specific tasks | ❌ | ❌ | ❌ | Multilingual | 0.3GB |
| **FunctionGemma 270M** | Specialized for function calling on-device | ✅ | ❌ | ❌ | Multilingual | 284MB |
| **SmolLM 135M** | Ultra-compact, resource-constrained devices | ❌ | ❌ | ❌ | English | 167MB |
| **LFM2.5 230M (Liquid AI)** | Smallest desktop entry; no HF token needed | ❌ | ❌ | ❌ | Multilingual | 177MB |
| **SmolLM3 3B** | Multilingual small LLM with reasoning mode | ❌ | ⚠️ ‡ | ❌ | Multilingual | 2.0GB |
| **TranslateGemma 4B** † | Single-shot 55-language translation | ❌ | ❌ | ❌ | 55 languages | 2.0–3.9GB |
| **Phi-3.5 Mini (ONNX)** | Text chat through ORT-GenAI on native platforms | — | ❌ | ❌ | Multilingual | 2.8GB |
| **Qwen 2.5 0.5B (ONNX)** | Text chat in the browser through Transformers.js | — | ❌ | ❌ | Multilingual | 0.5GB |
| **Gemini Nano** (built-in) | The OS model on Android, and in Chrome | ✅ prompt-based | ❌ | ✅ Android | varies | system |
| **Apple Foundation Models** (built-in) | The OS model on iOS and macOS | ✅ prompt-based | ❌ | ⚠️ OS 27 | varies | system |
| **Phi Silica** (built-in) | The OS model on Windows | ✅ prompt-based | ❌ | ❌ | varies | system |

⁵ Gemma 4 **Thinking Mode** needs LiteRT-LM (`.litertlm`): Android, iOS, Desktop
and Web. MediaPipe Web cannot enable it and
ONNX Web ignores it.
Qwen3 is different: core parses its emitted `<think>` tags on every platform,
including Web.

⁶ Gemma3n function calling: the downloadable catalog enables it only on the E4B
`.litertlm` build. On iOS its images need a `.litertlm` build too.

— The ONNX engine is text-only and ignores `enableThinking`; see
[ONNX](/docs/onnx). Built-in AI calls functions through the prompt; Apple
Foundation Models takes images only on OS 27 with an OS 27 SDK, and the Chrome Prompt API and Phi Silica are text-only — see
[Built-in AI](/docs/builtin-ai), which also covers Phi-4-mini in Edge.

‡ SmolLM3 runs as `ModelType.general`, Phi-4 Mini Reasoning as
`ModelType.phi`. These `.litertlm` bundles stream their reasoning
on a thought channel, which arrives as `ThinkingResponse`; a model without such a
channel keeps its raw thinking text inside the answer. See
[Thinking Mode](/docs/thinking-mode).

<Warning>

† **TranslateGemma runs on the CPU only.** The community-converted bundles
(`LiteRtLmModels.translategemma4bIt`, from
[`barakplasma/translategemma-4b-it-android-task-quantized`](https://huggingface.co/barakplasma/translategemma-4b-it-android-task-quantized))
answer correctly on `PreferredBackend.cpu`. On the GPU the engine loads without an
error and then returns only `<pad>` tokens
([LiteRT-LM#1748](https://github.com/google-ai-edge/LiteRT-LM/issues/1748)).

</Warning>

## ModelType reference

When installing models, specify the correct `ModelType`:

| Model Family | ModelType | Examples |
|---|---|---|
| **Gemma 4** | `ModelType.gemma4` | Gemma 4 E2B, Gemma 4 E4B (native function-call tokens) |
| **Gemma 3 / Gemma3n** | `ModelType.gemmaIt` | Gemma 3 1B, Gemma 3 270M, Gemma3n E2B/E4B, TranslateGemma 4B |
| **DeepSeek** | `ModelType.deepSeek` | DeepSeek R1 |
| **Qwen 2.5, Qwen3-2507** | `ModelType.qwen` | Qwen 2.5 1.5B, Qwen 2.5 0.5B, Qwen3 4B Instruct/Thinking 2507 (installed from a Hugging Face manifest, 2507 still resolves to `qwen3`; pass `qwen` yourself) |
| **Qwen 3** (the original hybrid) | `ModelType.qwen3` | Qwen3 0.6B |
| **Qwen 3.5 / 3.6 / 3.8** | `ModelType.qwen35` | Qwen3.5 0.8B, 2B, 4B |
| **Phi-4** | `ModelType.phi` | Phi-4 Mini (parses Phi's own tool-call markers), Phi-4 Mini Reasoning |
| **Llama** | `ModelType.llama` | Llama 3.2 Instruct (its sampling defaults; not in the tables above) |
| **Hammer** | `ModelType.hammer` | Hammer 2.1 (its sampling defaults; not in the tables above) |
| **FunctionGemma** | `ModelType.functionGemma` | FunctionGemma 270M IT |
| **General** | `ModelType.general` | FastVLM 0.5B, SmolLM 135M, LFM2.5 230M (Liquid AI), SmolLM3 3B, Qwen2-VL 2B, SmolVLM2 500M, LLaVA-OneVision 0.5B, VibeVoice-ASR, Phi-3.5 Mini (ONNX), the built-in OS models |

<Info>

Gemma 4 (`ModelType.gemma4`) and FunctionGemma on a `.litertlm` route their native
tool-call tokens through the LiteRT-LM SDK's chat-template path. For Gemma 3 and
earlier, keep `ModelType.gemmaIt`; a `.task` FunctionGemma keeps the text format
flutter_edge_ai renders itself.

</Info>

**Usage example:**

```dart
// Gemma models
await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
  .fromNetwork(url).install();

// DeepSeek models
await FlutterEdgeAi.installModel(modelType: ModelType.deepSeek)
  .fromNetwork(url).install();

// Phi-4 (its own type — parses Phi's tool-call markers)
await FlutterEdgeAi.installModel(modelType: ModelType.phi)
  .fromNetwork(url).install();
```

## Supported models & platforms

The LiteRT-LM (`.litertlm`) language models, from the
[Model Registry](/docs/registry). A cell shows, per backend, the best that any
build of the model has on that platform: ✅ verified by a recorded run,
📝 documented to work, ⚪ the package runs it but no run is recorded, ❌ known
broken. The registry page lists every build with its pinned file and the source of
each mark.

<!-- registry:llm-platforms -->

<!-- GENERATED by tool/model_registry from model_registry/. Edit the registry, not this table. -->

| Model | Size | Android | iOS | macOS | Windows x64 | Linux x64 | Linux arm64 | Web | HF token |
|---|---|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|
| [DeepSeek R1 Distill Qwen 1.5B](/docs/registry#deepseek-r1-distill-qwen-1.5b) | 1.83&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [FastVLM 0.5B](/docs/registry#fastvlm-0.5b) | 1.16&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;🕓 NPU&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;⚪ |  | no |
| [FunctionGemma 270M (Flutter demo fine-tune)](/docs/registry#functiongemma-270m-flutter-demo) | 284&nbsp;MB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [FunctionGemma 270M](/docs/registry#functiongemma-270m-it) | 284&nbsp;MB | GPU&nbsp;🕓 CPU&nbsp;✅ | GPU&nbsp;🕓 CPU&nbsp;✅ | GPU&nbsp;🕓 CPU&nbsp;✅ | GPU&nbsp;🕓 CPU&nbsp;✅ NVIDIA&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;✅ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Gemma 3 1B](/docs/registry#gemma-3-1b-it) | 584&nbsp;MB | GPU&nbsp;🕓 CPU&nbsp;🕓 NPU&nbsp;📝 | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;⚪ |  | yes |
| [Gemma 3 270M](/docs/registry#gemma-3-270m-it) | 304&nbsp;MB | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | yes |
| [Gemma 3n E2B](/docs/registry#gemma-3n-e2b-it) | 3.04–3.66&nbsp;GB | GPU&nbsp;🕓 CPU&nbsp;🕓 NPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 | yes |
| [Gemma 3n E4B](/docs/registry#gemma-3n-e4b-it) | 4.28–4.92&nbsp;GB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 | yes |
| [Gemma 4 26B A4B](/docs/registry#gemma-4-26b-a4b-it) | 16.39&nbsp;GB | GPU&nbsp;⚪ | GPU&nbsp;⚪ | GPU&nbsp;⚪ | GPU&nbsp;⚪ | GPU&nbsp;⚪ | GPU&nbsp;⚪ |  | no |
| [Gemma 4 E2B](/docs/registry#gemma-4-e2b-it) | 2.01–2.59&nbsp;GB | GPU&nbsp;✅ CPU&nbsp;✅ NPU&nbsp;✅ | GPU&nbsp;✅ CPU&nbsp;✅ | GPU&nbsp;✅ CPU&nbsp;✅ | GPU&nbsp;✅ CPU&nbsp;✅ NPU&nbsp;✅ NVIDIA&nbsp;⚪ | GPU&nbsp;✅ CPU&nbsp;✅ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;🕓 NPU&nbsp;📝 | GPU&nbsp;📝 | no |
| [Gemma 4 E4B](/docs/registry#gemma-4-e4b-it) | 2.97–3.66&nbsp;GB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⏸️ | no |
| [LFM2 700M](/docs/registry#lfm2-700m) | 482–810&nbsp;MB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5 1.2B Instruct](/docs/registry#lfm2.5-1.2b-instruct) | 736–1.25&nbsp;GB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5 1.2B JP 202606](/docs/registry#lfm2.5-1.2b-jp-202606) | 1.21&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;⚪ |  | no |
| [LFM2.5 1.2B JP](/docs/registry#lfm2.5-1.2b-jp) | 736–1.25&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5 1.2B Thinking](/docs/registry#lfm2.5-1.2b-thinking) | 736–1.25&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5 2.6B](/docs/registry#lfm2.5-2.6b) | 1.67–2.87&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5 230M](/docs/registry#lfm2.5-230m) | 177–268&nbsp;MB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;📝 | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5 350M](/docs/registry#lfm2.5-350m) | 249–406&nbsp;MB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5-Audio 1.5B JP](/docs/registry#lfm2.5-audio-1.5b-jp) | 1.47&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5-Audio 1.5B](/docs/registry#lfm2.5-audio-1.5b) | 1.47&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;⚪ |  | no |
| [LFM2.5-VL 1.6B Extract](/docs/registry#lfm2.5-vl-1.6b-extract) | 1.65&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5-VL 1.6B](/docs/registry#lfm2.5-vl-1.6b) | 1.30–1.31&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5-VL 3B](/docs/registry#lfm2.5-vl-3b) | 2.35–2.37&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LFM2.5-VL 450M Extract](/docs/registry#lfm2.5-vl-450m-extract) | 480&nbsp;MB | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;⚪ |  | no |
| [LFM2.5-VL 450M](/docs/registry#lfm2.5-vl-450m) | 407–417&nbsp;MB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [LLaVA-OneVision 0.5B](/docs/registry#llava-onevision-0.5b) | 829&nbsp;MB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Phi-4 Mini Instruct](/docs/registry#phi-4-mini-instruct) | 3.91&nbsp;GB | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Phi-4 Mini Reasoning](/docs/registry#phi-4-mini-reasoning) | 2.78&nbsp;GB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Qwen2-VL 2B](/docs/registry#qwen2-vl-2b) | 1.78&nbsp;GB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Qwen 2.5 1.5B Instruct](/docs/registry#qwen2.5-1.5b-instruct) | 1.60–6.18&nbsp;GB | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Qwen3 0.6B](/docs/registry#qwen3-0.6b) | 345&nbsp;MB | GPU&nbsp;⚪ CPU&nbsp;📝 NPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;📝 | GPU&nbsp;⚪ CPU&nbsp;📝 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;📝 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Qwen3.5 0.8B](/docs/registry#qwen3.5-0.8b) | 487–1.30&nbsp;GB | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [Qwen3.5 2B](/docs/registry#qwen3.5-2b) | 2.12–3.15&nbsp;GB | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [SmolLM3 3B](/docs/registry#smollm3-3b) | 2.00–3.13&nbsp;GB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;🕓 CPU&nbsp;🕓 NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [SmolVLM2 500M](/docs/registry#smolvlm2-500m) | 361&nbsp;MB | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;📝 CPU&nbsp;⚪ NVIDIA&nbsp;⚪ | GPU&nbsp;⚪ CPU&nbsp;⚪ |  | no |
| [TranslateGemma 4B](/docs/registry#translategemma-4b-it) | 2.01–3.92&nbsp;GB | GPU&nbsp;❌ CPU&nbsp;📝 | GPU&nbsp;❌ CPU&nbsp;📝 | GPU&nbsp;❌ CPU&nbsp;🕓 | GPU&nbsp;❌ CPU&nbsp;📝 | GPU&nbsp;❌ CPU&nbsp;📝 | GPU&nbsp;❌ CPU&nbsp;⚪ |  | no |

Builds that need a `litertlm_dart` user_define:

- [FastVLM 0.5B](/docs/registry#fastvlm-0.5b) `npu-sm8750`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [FastVLM 0.5B](/docs/registry#fastvlm-0.5b) `npu-sm8850`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [Gemma 3 1B](/docs/registry#gemma-3-1b-it) `npu-mt6989`: Needs `hooks: user_defines: litertlm_dart: mediatek_npu: true`
- [Gemma 3 1B](/docs/registry#gemma-3-1b-it) `npu-mt6991`: Needs `hooks: user_defines: litertlm_dart: mediatek_npu: true`
- [Gemma 3 1B](/docs/registry#gemma-3-1b-it) `npu-mt6993`: Needs `hooks: user_defines: litertlm_dart: mediatek_npu: true`
- [Gemma 3 1B](/docs/registry#gemma-3-1b-it) `npu-sm8850`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [Gemma 3 1B](/docs/registry#gemma-3-1b-it) `npu-tensor-g5`: Needs `hooks: user_defines: litertlm_dart: google_tensor_npu: true`
- [Gemma 3 1B](/docs/registry#gemma-3-1b-it) `npu-tensor-g6`: Needs `hooks: user_defines: litertlm_dart: google_tensor_npu: true`
- [Gemma 3 270M](/docs/registry#gemma-3-270m-it) `npu-mt6991`: Needs `hooks: user_defines: litertlm_dart: mediatek_npu: true`
- [Gemma 3 270M](/docs/registry#gemma-3-270m-it) `npu-mt6993`: Needs `hooks: user_defines: litertlm_dart: mediatek_npu: true`
- [Gemma 3n E2B](/docs/registry#gemma-3n-e2b-it) `npu-mt6993`: Needs `hooks: user_defines: litertlm_dart: mediatek_npu: true`
- [Gemma 4 26B A4B](/docs/registry#gemma-4-26b-a4b-it) `gpu`: Needs `hooks: user_defines: litertlm_dart: gpu_artisan: true`
- [Gemma 4 E2B](/docs/registry#gemma-4-e2b-it) `gpu`: Needs `hooks: user_defines: litertlm_dart: gpu_artisan: true`
- [Gemma 4 E2B](/docs/registry#gemma-4-e2b-it) `npu-tensor-g5`: Needs `hooks: user_defines: litertlm_dart: google_tensor_npu: true`
- [Gemma 4 E2B](/docs/registry#gemma-4-e2b-it) `npu-tensor-g6`: Needs `hooks: user_defines: litertlm_dart: google_tensor_npu: true`
- [Gemma 4 E2B](/docs/registry#gemma-4-e2b-it) `npu-qcs8275`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [Gemma 4 E2B](/docs/registry#gemma-4-e2b-it) `npu-sm8750`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [Gemma 4 E4B](/docs/registry#gemma-4-e4b-it) `gpu`: Needs `hooks: user_defines: litertlm_dart: gpu_artisan: true`
- [LFM2.5 1.2B JP 202606](/docs/registry#lfm2.5-1.2b-jp-202606) `npu-sm8850`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [LFM2.5-Audio 1.5B](/docs/registry#lfm2.5-audio-1.5b) `npu-sm8850`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [LFM2.5-VL 450M Extract](/docs/registry#lfm2.5-vl-450m-extract) `npu-tensor-g6`: Needs `hooks: user_defines: litertlm_dart: google_tensor_npu: true`
- [LFM2.5-VL 450M Extract](/docs/registry#lfm2.5-vl-450m-extract) `npu-sm8850`: Needs `hooks: user_defines: litertlm_dart: qualcomm_npu: true`
- [Qwen3 0.6B](/docs/registry#qwen3-0.6b) `npu-mt6993`: Needs `hooks: user_defines: litertlm_dart: mediatek_npu: true`
- Every generic build on the NVIDIA column (an NVIDIA RTX GPU through TensorRT-RTX, which compiles it on the device at its first load; Linux x64 and Windows x64): Needs `hooks: user_defines: litertlm_dart: nvidia_npu: true`
<!-- /registry:llm-platforms -->

`Qwen3-0.6B.litertlm` (614 MB): the repository replaced the file's tokenizer, and
a copy downloaded before that fails to load
([#659](https://github.com/DenisovAV/flutter_edge_ai/issues/659)). Uninstall it and
install it again, or install the catalog's build
(`LiteRtLmModels.qwen3_0_6b.dynamicInt4`, 345 MB).

### Other formats

Not in the registry: MediaPipe `.task` files, ONNX models, the OS models, and
VibeVoice.

| Model | Format | Size | Desktop | Mobile | Web | HF token |
|---|---|---|:---:|:---:|:---:|:---:|
| [Gemma 4 E2B](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm) | `.task` | 2.0GB | ❌ | ❌ | ✅ | no |
| [Gemma 4 E4B](https://huggingface.co/litert-community/gemma-4-E4B-it-litert-lm) | `.task` | 3.0GB | ❌ | ❌ | ✅ | no |
| [Gemma3n E2B](https://huggingface.co/google/gemma-3n-E2B-it-litert-preview) | `.task` | 3.1GB | ❌ | ✅ | ❌ | yes |
| [Gemma3n E4B](https://huggingface.co/google/gemma-3n-E4B-it-litert-preview) | `.task` | 4.4GB | ❌ | ✅ | ❌ | yes |
| [Gemma 3 1B](https://huggingface.co/litert-community/Gemma3-1B-IT) | `.task` | 0.5GB | ❌ | ✅ | ✅ | yes |
| [Gemma 3 270M](https://huggingface.co/litert-community/gemma-3-270m-it) | `.task` | 0.3GB | ❌ | ✅ | ✅ | yes |
| [DeepSeek R1 Distill Qwen 1.5B](https://huggingface.co/litert-community/DeepSeek-R1-Distill-Qwen-1.5B) | `.task` | 1.86GB | ❌ | ✅ | ❌ | no |
| [Qwen 2.5 1.5B](https://huggingface.co/litert-community/Qwen2.5-1.5B-Instruct) | `.task` | 1.6GB | ❌ | ✅ | ❌ | no |
| [Qwen 2.5 0.5B](https://huggingface.co/litert-community/Qwen2.5-0.5B-Instruct) | `.task` | 0.5GB | ❌ | ✅ | ❌ | no |
| [SmolLM 135M](https://huggingface.co/litert-community/SmolLM-135M-Instruct) | `.task` | 167MB | ❌ | ✅ | ❌ | no |
| [Phi-4 Mini](https://huggingface.co/litert-community/Phi-4-mini-instruct) | `.task` | 3.9GB | ❌ | ✅ | ❌ | no |
| [FunctionGemma 270M](https://huggingface.co/sasha-denisov/function-gemma-270M-it) | `.task` | 284MB | ❌ | ✅ | ❌ | no |
| [VibeVoice-ASR-BitNet](https://huggingface.co/litert-community/VibeVoice-ASR-BitNet) ⁹ | `.litertlm` | 2.0GB | ✅ macOS | ✅ Android | ❌ | no |
| [Phi-3.5 Mini](https://huggingface.co/microsoft/Phi-3.5-mini-instruct-onnx) ⁸ | ONNX | 2.8GB | ✅ | ✅ | — | no |
| [Qwen 2.5 0.5B](https://huggingface.co/onnx-community/Qwen2.5-0.5B-Instruct) ⁷ | ONNX | 0.5GB | ❌ | ❌ | ✅ | no |
| [Gemini Nano](/docs/builtin-ai) | built-in | system | ❌ | ✅ Android | ✅ Chrome | — |
| [Apple Foundation Models](/docs/builtin-ai) | built-in | system | ✅ macOS | ✅ iOS | ❌ | — |
| [Phi Silica](/docs/builtin-ai) | built-in | system | ✅ Windows | ❌ | ❌ | — |

`.task` files run through [MediaPipe](/docs/mediapipe), which has no desktop
engine.

⁷ On web, Qwen 2.5 0.5B runs as the ONNX build from `onnx-community`, through
Transformers.js ([`flutter_edge_ai_onnx`](/docs/onnx)). That build is web-only.

⁸ An ORT-GenAI model directory — `fromHuggingFace` installs its CPU folder,
`cpu_and_mobile/cpu-int4-awq-block-128-acc-level-4` — for macOS arm64,
Linux x64, Windows x64, Android arm64 and iOS arm64. It takes about 3.7 GB of
RAM, so plan for a phone with 6 GB or more.

⁹ Speech recognition, not chat: install it as `ModelType.general` (the
repo's `litertlm_manifest.json` sets `maxTokens: 2048` and audio — pass
`getActiveModel(defaults: r.runtime)`), send the clip as `audioBytes` with the
text `This is a X.XX seconds audio, please transcribe it.` (the clip's length),
and decode greedily (`topK: 1`). Leave `preferredAudioBackend` unset: the audio
encoder has to run on the CPU, and on a GPU delegate it returns an empty
transcript; the language model may run on the GPU. `ModelType.general` sends
the audio before the text, which this model needs
([multimodal order](/docs/multimodal#order-of-images-audio-and-text)).
It is less accurate on clips shorter than about 2.5 s, and takes about 10 s to the
first token on a phone whatever the length, because the audio encoder always
processes a 30 s window on the CPU.

The built-in models download nothing and need no token; availability is
decided by the device at run time, and Edge runs Phi-4-mini through the same
Prompt API — see [Built-in AI](/docs/builtin-ai).

## Installation sources

### From the model catalog

A [Model Registry](/docs/registry) build installs by name through the usual
installers.
Each build carries its model type, file type, Hugging Face commit, file size
and install file name, so there is no URL to copy and nothing to keep in step:

```dart
// A language model, an embedder, a speech model.
await FlutterEdgeAi.installModelFromCatalog(LiteRtLmModels.gemma4E2bIt.generic)
    .withProgress((percent) => print('downloading: $percent%'))
    .install();
await FlutterEdgeAi.installEmbedder()
    .fromCatalog(
      LiteRtEmbedders.embeddinggemma300m.seq256,
      token: huggingFaceToken, // the repository is gated
    )
    .install();
await FlutterEdgeAi.installStt().fromCatalog(LiteRtSpeechModels.whisperTiny.f32)
    .install();

// Every model the registered packages offer, and the build for this device.
for (final model in FlutterEdgeAi.catalog.models) {
  final variant = model.variantFor(backend: PreferredBackend.gpu);
  print('${model.id}: ${variant?.id ?? 'nothing for the GPU here'}');
}
```

**Picking a build.** `variantFor` leaves out a build this runtime cannot run, such
as a web export on a phone or a build for an NPU this platform has no stack for. A
build compiled for an NPU is picked only for the SoC the app names
(`variantFor(backend: PreferredBackend.npu, npu: …)`; without `npu:` it throws),
because the package does not read the device's SoC. Spell the target as the
compiler stamps it into the file, not as Android reports it:

- `LiteRtLmNpuTarget(vendor: 'Qualcomm', soc: 'SM8750')` (Android says `QTI`);
- `'Google'` with `'Tensor_G5'`;
- `'MediaTek'` with `'mt6993'` (any case);
- `'IntelOpenVINO'` with `'PTL'`.

Whether this device has that NPU, and whether the app set the vendor's flag
(`qualcomm_npu`, `google_tensor_npu`, `mediatek_npu`), is known only when the
model loads. Such a build names the context it was compiled for
(`requiredMaxTokens`); keep `maxTokens` at or below it.

**What an install refuses:**

- a build whose `backendsHere` is empty here, before anything is downloaded;
- a file of another size than the registry's (not on the web): it is deleted and
  `install()` throws `ModelValidationException`;
- writing over a file an active model reads, when it comes from another source,
  such as an earlier install from a `/resolve/main/` URL under the same name. It is
  a `StateError` whose message names the call that uninstalls the old model
  (`uninstallModel`, `uninstallEmbedder`, `uninstallStt` or `uninstallTts`);
- on the web, a file over 2 GiB, unless the app initializes with
  `webStorageMode: WebStorageMode.streaming`.

A network install outside the catalog gets the same checks from `expectedSize:`
(bytes) on `installModel().fromNetwork`,
`installEmbedder().modelFromNetwork`/`tokenizerFromNetwork` and
`installStt().modelFromNetwork`/`tokenizerFromNetwork`.

A language model is installed under the registry's install name (for example
`phi-4-mini-reasoning.litertlm`), which `isModelInstalled`, `getModelPath` and
`uninstallModel` take. `install(activate: false)` installs it without making it
active. A LoRA is not installed through the catalog.

The catalog pins every file to a Hugging Face commit. A model installed earlier
from a `/resolve/main/` URL is a different source, so its first install from the
catalog downloads the file again, once.

### From a URL, an asset or a file

```dart
// Network — .litertlm is the cross-platform default (Android/iOS/Desktop).
// For mobile-only or web-only apps you can substitute a .task URL — and drop
// the fileType, which defaults to ModelFileType.task. On iOS, run a .task
// model on PreferredBackend.cpu.
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.litertlm,
)
  .fromNetwork('https://example.com/model.litertlm', token: 'optional')
  .install();

// Flutter assets
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.litertlm,
)
  .fromAsset('assets/models/model.litertlm')
  .install();

// Native bundle
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.litertlm,
)
  .fromBundled('model.litertlm')
  .install();

// External file (native only)
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.litertlm,
)
  .fromFile('/path/to/model.litertlm')
  .install();
```

### Hugging Face

Install a model straight from a Hugging Face repo. The resolver that reads a repo's deployment manifest ships with the engine, so registering the engine is enough — there is no separate resolver list to maintain.

**One call (manifest-driven)** — omit `file`, and `fromHuggingFace(repo)` resolves the repo's manifest (e.g. `litertlm_manifest.json`) at install time, installs the right revision-pinned variant for the device, and returns the manifest's overridable runtime defaults on the result:

```dart
// The engine carries its resolver — nothing else to register.
await FlutterEdgeAi.initialize(inferenceEngines: [LiteRtLmEngine()]);

final install = await FlutterEdgeAi.installModel(
  modelType: ModelType.qwen,        // a specific type wins over the manifest's
  fileType: ModelFileType.litertlm, // selects the litertlm resolver
)
  // The manifest types this repo `qwen3`; 2507 is a `qwen` model (see the
  // ModelType table). `ModelType.general` would take the manifest's type.
  .fromHuggingFace('litert-community/Qwen3-4B-Thinking-2507')
  .install();

final model = await FlutterEdgeAi.getActiveModel(defaults: install.runtime);
// `minOutputTokens` is a FLOOR, not a cap — leave `maxOutputTokens` unset (or
// keep it >= `install.runtime?.minOutputTokens`). Passing the floor as the cap
// would truncate a reasoning model mid-thought.
final session = await model.openSession(
  enableThinking: install.runtime?.thinkingDeclared ?? false,
);
await session.close();
```

`.onnx` repos install the whole ORT-GenAI **directory** — the ONNX resolver (carried by `OnnxEngine`) lists the repo, picks a CPU execution-provider folder, or with `preferredBackend: PreferredBackend.gpu` a WebGPU export on macOS (WebGPU is off on Android, which gets the CPU folder) and downloads every file in it; loaded without a `preferredBackend`, even a CPU export is tried on WebGPU first, as a generic `.litertlm` is; see [ONNX](/docs/onnx). `.builtIn` repos surface that OS models have no Hugging Face file.

To ask for a backend's variant, pass `fromHuggingFace(repo, preferredBackend: PreferredBackend.gpu)`. It is a hint to the resolver. The `.litertlm` manifest resolver installs a variant that lists that backend, even one the manifest recommends for another platform; when none does, it keeps its own choice and says so in `install.notes`. The ONNX resolver installs the folder built for that backend (a WebGPU or generic GPU export for `gpu` on macOS; on Android, where its WebGPU is off, the CPU/mobile folder with a note); when it cannot, it installs the CPU/mobile folder and says why in `install.notes`. `install.runtime?.preferredBackend` is the backend the resolver reports for what it installed (null when it reports none). The hint cannot be combined with `file`.

**Explicit file** — pass `file`, and `fromHuggingFace(repo, file:)` resolves `…/resolve/<revision>/<file>` and installs it directly, for any `fileType` (no manifest needed; the HF token is applied to `huggingface.co` automatically):

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.litertlm,
)
  .fromHuggingFace('litert-community/Gemma3-1B-IT', file: 'gemma3-1b-it-int4.litertlm', token: 'optional')
  .install();
```

**Inspect first** — `resolveHuggingFace(repo, fileType:)` returns the resolved identity plus overridable runtime defaults WITHOUT installing, so you can inspect the variant, its notes, and defaults before committing:

```dart
final r = await FlutterEdgeAi.resolveHuggingFace(
  'litert-community/Qwen3-4B-Thinking-2507',
  fileType: ModelFileType.litertlm,
);
// … inspect r.file / r.notes / r.runtime …
await FlutterEdgeAi.installModel(
  // 2507 resolves to qwen3; ModelType.qwen is the right type for it.
  modelType: ModelType.qwen,
  fileType: r.fileType,
)
  .fromNetwork(r.url) // r.url pins the resolver's revision
  .install();
```

The resolver lives in the engine package — `LitertlmManifestResolver` in `flutter_edge_ai_litertlm` reads `litertlm_manifest.json` — and rides on the engine via `HuggingFaceResolverSource`, so `initialize(inferenceEngines: […])` auto-registers it. Pass `initialize(huggingFaceResolvers: [...])` only to override an engine's default (e.g. `LitertlmManifestResolver(revision: 'abc123')` to pin a commit).

`r.family` is the model family the resolver found: a `ModelType` for a language model (`r.family as ModelType? ?? ModelType.general`), null when it could not tell.

Each resolver serves one role — its `type`: `ModelManagementType.inference`, `embedding`, `stt` or `tts`. `resolveHuggingFace(repo, type: …, fileType: …)` asks only the resolvers of that role (inference by default), so an `.onnx` language model and an `.onnx` embedder each reach their own. A backend package carries its resolver the way an engine does: `initialize` registers the resolvers of `inferenceEngines`, `embeddingBackends`, `sttBackends` and `ttsBackends`, and refuses a provider whose resolver serves another role than its list. The explicit `huggingFaceResolvers:` list is registered first and wins a tie within its role.

The LiteRT-LM, ONNX and built-in AI resolvers serve the inference role only; no package ships an embedding resolver. With your own `HuggingFaceResolver` whose `type` is `ModelManagementType.embedding`, passed in `initialize(huggingFaceResolvers: [...])`, an embedder installs the same way:

```dart
final install = await FlutterEdgeAi.installEmbedder()
    .fromHuggingFace('org/embedder', fileType: ModelFileType.onnx)
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(
  defaults: install.runtime,
);
```

It installs the model file and, when the resolver names one (`r.tokenizerFile`), its tokenizer, and, on native platforms, checks the sizes the resolver gives before the model becomes active (on the web they only drive progress and the 2 GiB refusal outside streaming mode); a resolution that is a model directory is refused with `UnsupportedError`. `getActiveEmbedder`, `getActiveStt` and `getActiveTts` take `defaults:` like `getActiveModel` — an explicit argument wins over a default, which wins over the SDK's — and each reads only the fields of its role (`ModelRuntimeDefaults.language` for speech).

### Source capabilities

| Source Type | Platform | Progress | Resume | Authentication | Use Case |
|---|---|---|---|---|---|
| **NetworkSource** | All | ✅ Detailed | ⚠️ Server-dependent | ✅ Supported | HuggingFace, CDNs, private servers |
| **AssetSource** | All | ⚠️ End only | ❌ No | ❌ N/A | Models bundled in app assets |
| **BundledSource** | All | ⚠️ End only | ❌ No | ❌ N/A | Native platform resources |
| **FileSource** | Native (no Web) | ⚠️ End only | ❌ No | ❌ N/A | User-selected files (file picker) |

<Info>

Resume after interruption is server-dependent: it needs a strong ETag and range
requests, which the Hugging Face CDN serves. Where a server cannot resume,
flutter_edge_ai retries with exponential backoff from the start. See [Troubleshooting](/docs/troubleshooting).

</Info>

### Android foreground service (large downloads)

Android ends a background download worker after 9 minutes. The download is paused
there and continues from its partial data. A foreground service shows a
notification and exempts the download from battery-optimization kills, and you
have to ask for it — the default configures no notification, and the platform
will not start the service without one, so file size alone changes nothing:

```dart
// DEFAULT — no foreground service; pass foreground: true to get one
await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
  .fromNetwork(url)  // foreground: null
  .install();

// Force foreground mode
await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
  .fromNetwork(url, foreground: true)
  .install();
```

iOS uses native URLSession which handles long downloads automatically — no
foreground service needed.

### Cancelling downloads

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart'; // exports CancelToken

final cancelToken = CancelToken();

final future = FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
  .fromNetwork(url)
  .withCancelToken(cancelToken)
  .withProgress((progress) => print('Progress: $progress%'))
  .install();

// Cancel from elsewhere (e.g. user pressed a cancel button)
cancelToken.cancel('User cancelled download');

try {
  await future;
} catch (e) {
  if (CancelToken.isCancel(e)) {
    print('Download was cancelled by user');
  }
}
```

`CancelToken` cancels all files in multi-file downloads (e.g. embedding model +
tokenizer), works on mobile + web, and throws `DownloadCancelledException`.

## Speech models

On-device speech via the opt-in [`flutter_edge_ai_speech`](/docs/speech) package —
selectable, profile-driven pipelines (you pick the model with `SttModelType` /
`TtsModelType`). **moonshine-tiny**, **Whisper**, and **Parakeet** (STT) and
**Matcha**, **Qwen3-TTS** (multilingual), and **Inflect-Nano-v2** (fast) TTS work
end-to-end. `TtsModelType.kokoro` and `TtsModelType.supertonic` have no pipeline: using either throws `UnimplementedError`. Native only (no
Web). See [Speech](/docs/speech) for usage.
A `VoiceSession` also chains STT → LLM → TTS into a push-to-talk voice loop —
see [Speech](/docs/speech).

**Speech-to-text**

| Model | Input | Builds (size) | Auth |
|---|---|---|---|
| **[Moonshine Tiny](/docs/registry#moonshine-tiny)** | raw 16 kHz PCM | f32 109 MB, int8 52 MB | ❌ |
| **[Whisper Tiny](/docs/registry#whisper-tiny)** | log-mel | f32 151 MB, int8 41 MB | ❌ |
| **[Whisper Base](/docs/registry#whisper-base)** | log-mel | f32 290 MB, int8 77 MB | ❌ |
| **[Parakeet CTC 0.6B](/docs/registry#parakeet-ctc-0.6b)** | log-mel | f32 2.35 GB, int8 596 MB (phones) | ❌ |

Sizes are the model file; the tokenizer adds 0.4–2.5 MB. `flutter_edge_ai_speech`
refuses the per-SoC NPU builds the registry also lists. On a phone use Parakeet
int8 on the CPU; see [Speech](/docs/speech#models-on-phones).

Whisper is **multilingual** — the shipped checkpoints are the multilingual ones
(no `.en` suffix), so all 99 of Whisper's languages are available. Set a default
for the recognizer, override it per transcription, or both:

```dart
// Default for every transcription on this recognizer.
final stt = await FlutterEdgeAi.getActiveStt(language: 'de');
final german = await stt.transcribe(germanPcm);

// One call in another language — same recognizer, nothing reloaded.
final french = await stt.transcribe(frenchPcm, language: 'fr');
```

Both are free: the language is one token in the decoder's seed prompt, and that
prompt is rebuilt on every transcription. Switching languages never reloads the
model or invalidates the recognizer you are holding.

The value is Whisper's own language code without the delimiters, and it defaults
to `'en'`. It decides the OUTPUT language only — the weights understand the
audio either way, so asking for `'en'` on German speech returns an English
translation rather than an error.

Moonshine and Parakeet have no language token in their decoder prompt and
**reject** the parameter with an `ArgumentError` rather than ignoring it; both
are English-only.

**Text-to-speech**

| Model | Output | Size | Auth |
|---|---|---|---|
| **[Matcha-TTS](/docs/registry#matcha-tts)** | 16-bit PCM @ 22050 Hz | 94 MB | ❌ |
| **[Qwen3-TTS 0.6B](/docs/registry#qwen3-tts-0.6b)** (10 languages + `auto`) | 16-bit PCM @ 24 kHz | 1.89 GB | ❌ |
| **[Inflect-Nano-v2](/docs/registry#inflect-nano-v2)** (fast) | 16-bit PCM @ 24 kHz | 36 MB | ❌ |

## Embedding models

The LiteRT embedding models below generate **768-dimensional vectors**. The
numbers in names (64/256/512/1024/2048) indicate **maximum input sequence length
in tokens**, not embedding dimension. An ONNX model's dimension is its own —
all-MiniLM-L6-v2 is 384-dim. See
[Embeddings & RAG](/docs/embeddings-and-rag) for usage. An input longer than
the maximum is never truncated: it throws `EmbeddingInputTooLongException`.

| Model | Parameters | Dimensions | Max Seq Length | Size | Auth Required |
|---|---|---|---|---|---|
| **[EmbeddingGemma 2 text](/docs/registry#embeddinggemma-2-text-270m)** (`.litertlm`) | 270M | 768D | 1024 tokens | 165MB + 71MB weight cache (native) | ❌ |
| **[EmbeddingGemma 2 text + vision](/docs/registry#embeddinggemma-2-text-vision-440m)** (`.litertlm`, text and images) | 440M | 768D | 1024 tokens | 388MB + 71MB + 218MB weight caches (native) | ❌ |
| **[EmbeddingGemma 2 text + vision + audio](/docs/registry#embeddinggemma-2-740m)** (`.litertlm`, text, images and audio) | 740M | 768D | 1024 tokens | 485MB + 385MB weight caches (native) | ❌ |
| **[Gecko 64](/docs/registry#gecko-110m-en)** | 110M | 768D | 64 tokens | 112MB | ❌ |
| **[Gecko 256](/docs/registry#gecko-110m-en)** | 110M | 768D | 256 tokens | 114MB | ❌ |
| **[Gecko 512](/docs/registry#gecko-110m-en)** | 110M | 768D | 512 tokens | 120MB | ❌ |
| **[EmbeddingGemma 256](/docs/registry#embeddinggemma-300m)** | 300M | 768D | 256 tokens | 179MB | ✅ |
| **[EmbeddingGemma 512](/docs/registry#embeddinggemma-300m)** | 300M | 768D | 512 tokens | 179MB | ✅ |
| **[EmbeddingGemma 1024](/docs/registry#embeddinggemma-300m)** | 300M | 768D | 1024 tokens | 183MB | ✅ |
| **[EmbeddingGemma 2048](/docs/registry#embeddinggemma-300m)** | 300M | 768D | 2048 tokens | 196MB | ✅ |
| **[EmbeddingGemma 2 GGUF](https://huggingface.co/ggml-org/embeddinggemma-2-GGUF)** (`.gguf` Q8_0, text; through `flutter_edge_ai_llama`) | text tower of google/embeddinggemma-2 | 768D | 1024 tokens | 310MB | ❌ |
| **[all-MiniLM-L6-v2](https://huggingface.co/Xenova/all-MiniLM-L6-v2)** (ONNX; native and web) | 22M | 384D | the graph's | 90MB (`onnx/model.onnx`) | ❌ |
| **[EmbeddingGemma-300M ONNX](https://huggingface.co/onnx-community/embeddinggemma-300m-ONNX)** (ONNX; native only) | 300M | 768D | the graph's | 175MB–1.2GB by variant | ❌ |

EmbeddingGemma 2 is one `.litertlm` file with its own tokenizer (no
`tokenizerFrom…()`). It runs on Android, iOS, macOS, Linux and Windows, and in a
browser with WebGPU. All three bundles embed text, with the same vectors; the 440m
and the 740m also embed images, and the 740m audio of up to about 40 seconds. Keep
chunks at 512 tokens or fewer, and use the 270m when you embed only text. See
[Embeddings & RAG](/docs/embeddings-and-rag#embeddinggemma-2). The same
repositories hold each bundle compiled for one SoC's NPU (Qualcomm, Google Tensor,
MediaTek, Intel, Apple Core AI): see
[EmbeddingGemma 2 on an NPU](/docs/embeddings-and-rag#embeddinggemma-2-on-a-qualcomm-npu).

The Gecko and EmbeddingGemma 1 rows are a `.tflite` model plus a tokenizer
file; the ONNX rows are an `.onnx` model plus its tokenizer file, run by
`OnnxEmbeddingBackend` ([ONNX](/docs/onnx)). An ONNX model's input limit is its
graph's static sequence length, or none for a dynamic-shape graph.

Gecko 64 is the fastest of them, about 2.6× faster than EmbeddingGemma 256, which
is more accurate.

### SigLIP 2 text tower (ONNX, manual wiring)

`flutter_edge_ai_embeddings` ships a **SigLIP 2** text profile, for putting text
into the same space as SigLIP's vision tower — image↔text retrieval rather than
document RAG. It is the only embedding profile here that is **not** installed
through `installEmbedder()`.

**Text in, vectors out — flutter_edge_ai does not run the vision tower.** You embed
the image side elsewhere (or offline) and query it with vectors this profile
produces.

Its convention differs from every model above: no leading BOS, a single trailing
`<eos>`, lowercased text, and a fixed 64-token width that lives in the token ids
because the int8 export carries no `attention_mask`. It also ignores the
`TaskType` prefix — the vision tower encodes an image with no prefix, so adding
one moves the text vector off the space the two towers share.

SigLIP 2 reuses the Gemma BPE vocabulary, so a `tokenizer.json` cannot be told
apart by its vocabulary alone, and the embedding tokenizer router in
`flutter_edge_ai_embeddings` (`GemmaEmbeddingTokenizers`) **refuses** such a file rather than reading it with Gemma's convention and
returning a plausible but wrong vector.

To tell whether an export is the one this profile expects, look at two blocks of
its `tokenizer.json` — the same two the refusal keys on:

- `"padding"` declares a fixed width — `"strategy": {"Fixed": …}`, not `"BatchLongest"`
- `"post_processor"` appends `<eos>` and prepends **no** `<bos>`

The refusal needs **both**, so there are three outcomes rather than two. A file
matching both is SigLIP 2's convention. One that prepends `<bos>` is an
EmbeddingGemma-family file and belongs on the profiles above. A file failing
**either** check — no `padding` block, `"BatchLongest"`, or a `post_processor`
that is missing, empty, or does not end in a special token — is not classified
at all: it is read with Gemma's convention and nothing is raised.

So do not read the absence of an error as approval. A SigLIP 2 export that
declares both blocks is caught, but one that dropped either — a re-export, or a
tool that strips them — reaches the Gemma path and produces exactly the silently
wrong vector this section warns about.

Wire it yourself:

```dart
import 'package:flutter_edge_ai_embeddings/embedding_tokenizer.dart'
    show loadSiglipSentencePieceEmbeddingTokenizer;
```

and pass it as the `tokenizerFactory` of your own `TokenEmbeddingPass` (from
`package:flutter_edge_ai/engine.dart`), which your backend's `describe()`
returns in an `EmbeddingPassDescriptor`. That library is native-only. See the
[`flutter_edge_ai_embeddings` README](https://pub.dev/packages/flutter_edge_ai_embeddings)
for the full profile, and [Embeddings & RAG](/docs/embeddings-and-rag) for why
the tokenizer router declines to guess.
