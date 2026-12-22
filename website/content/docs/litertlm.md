---
title: LiteRT-LM
description: The primary .litertlm engine — on-device inference over dart:ffi (LiteRT-LM C API) on Android, iOS, macOS, Windows and Linux plus a web preview, with CPU / GPU / NPU acceleration and a LiteRT embedding backend.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

`flutter_edge_ai_litertlm` is the **primary `.litertlm` engine**. Core registers
no engine by default: you opt in by registering `LiteRtLmEngine()`. It runs
`.litertlm` models through `dart:ffi` on the LiteRT-LM C API, with no JVM and no
gRPC, and it is the primary desktop engine (macOS, Windows, Linux).
[ONNX Runtime](/docs/onnx) also runs on desktop, and macOS and Windows can use
[Built-in AI](/docs/builtin-ai). The native library (LiteRT-LM 0.21.0) is
downloaded at build time and checked against a pinned SHA-256, so there is no
manual native setup. The runtime and the native build live in
[litertlm_dart](https://pub.dev/packages/litertlm_dart).

The same package ships **`LiteRtEmbeddingBackend`**: EmbeddingGemma 2 (text,
images, audio) from one `.litertlm` bundle, and EmbeddingGemma 1 / Gecko
`.tflite` models. See
[Embeddings & RAG](/docs/embeddings-and-rag#embeddinggemma-2).

## Platforms

| Platform | CPU | GPU | NPU |
|----------|-----|-----|-----|
| Android arm64 | yes | OpenCL | Qualcomm, Google Tensor G5/G6, MediaTek (each opt-in) |
| iOS arm64 | yes | Metal, on a device | no |
| macOS arm64 | yes | Metal | Apple Core AI (macOS 27, experimental) |
| Linux x64 | yes | Vulkan | NVIDIA TensorRT-RTX (opt-in, experimental) |
| Linux arm64 | yes | Vulkan | Qualcomm (opt-in) |
| Windows x64 | yes | DirectX 12 | Intel; NVIDIA TensorRT-RTX (opt-in, experimental) |
| Windows arm64 | no native library | | |
| Web (early preview) | no | WebGPU | no |

> **Web is a preview.** It runs through `@litert-lm/core` 0.21.0 (WebGPU) and
> supports function calling and thinking. For Gemma 4 E2B install its GPU export,
> `LiteRtLmModels.gemma4E2bIt.webGpu` (2.34 GB), with
> `WebStorageMode.streaming`; it takes images and audio when the model loads with
> `supportImage` / `supportAudio`, and `maxNumImages` counts a whole
> conversation's images there. Gemma 4's older `-web.litertlm` exports are
> withheld, and a native `.litertlm` does not run on the web. You also need the
> script in `web/index.html` (see [Web setup](#web-setup)).

**LoRA.** Natively a session's `loraPath` applies a `.tflite` LoRA adapter to a
`.litertlm` exported with LoRA input signatures. A model without them is refused,
and so are the NPU, GPU_ARTISAN bundles and the web. An adapter installed with
`withLora…` is not applied by itself: pass its path.

## Setup

Add the package and register `LiteRtLmEngine()` at startup, alongside any other
engines your app uses:

```
dependencies:
  flutter_edge_ai: ^2.9.5
  flutter_edge_ai_litertlm: ^1.25.0   # .litertlm inference engine
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: const [LiteRtLmEngine()],
);
```

`LiteRtLmEngine` claims models whose declared `ModelFileType` is `litertlm`; pass
it alongside other engines (ONNX, GGUF, built-in AI) if your app also uses their
models.

## Install a `.litertlm` model

> **Declare the file type.** `installModel` defaults `fileType` to
> `ModelFileType.task`, so a `.litertlm` model **must** set
> `fileType: ModelFileType.litertlm` explicitly — otherwise no engine claims it
> (none runs `ModelFileType.task` since `flutter_edge_ai_mediapipe` 2.0.0).

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm,
).fromNetwork(
  'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/b3ca0d2f076785a8f4b2219ddbd2bdb99954eae1/gemma-4-E2B-it.litertlm',
).install();

// Create the model once and keep it for the app's lifetime.
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  preferredBackend: PreferredBackend.gpu,
);

final session = await model.openSession();
await session.addQueryChunk(const Message(text: 'Hello!', isUser: true));
await for (final chunk in session.getResponseAsync()) {
  print(chunk);
}
await session.close();
```

## Backends & acceleration

Pick the accelerator with `preferredBackend:` on `getActiveModel`:

| Backend | Where |
|---------|-------|
| `cpu` | All native platforms |
| `gpu` | OpenCL (Android), Metal (Apple), DirectX 12 (Windows), Vulkan (Linux). On the web the engine always runs on WebGPU and `preferredBackend` is not applied |
| `npu` | See [NPU](#npu) |

The GPU is the right default, but it is not faster in every part: on Android the
win is in reading the prompt, and generation can be slower than on the CPU
([LiteRT-LM#1748](https://github.com/google-ai-edge/LiteRT-LM/issues/1748#issuecomment-5549035313)).
If your app writes long replies from short prompts, measure both.

**Half precision on the GPU.** The GPU runs at half precision unless you or the
model file ask otherwise. Two cases get `ActivationDataType.float32` by
themselves on native platforms:

- a model installed as `ModelType.gemma4` and loaded with `maxTokens` above
  2,048, because at half precision it copies numbers wrongly from long prompts
  ([LiteRT-LM #4001](https://github.com/google-ai-edge/LiteRT-LM/issues/4001));
- a FunctionGemma bundle that declares no activation type, because at half
  precision it answers with nothing.

`activationDataType` on `getActiveModel` overrides it. `float32` is slower and
takes more memory: apps for low-RAM phones should pass
`ActivationDataType.float16`. It applies to the text decoder only, not to the
vision or audio encoders, and not on the web. A GPU engine that cannot be created
falls back to the CPU with a WARNING in the log, so read `model.activeBackend`
afterwards, or turn the fallback off with
`LiteRtLmEngine(backendFallback: false)`. See
[Troubleshooting → Wrong numbers on GPU](/docs/troubleshooting#wrong-numbers-on-gpu).

### NPU

A bundle compiled for an NPU runs only on that NPU. Anywhere else it is refused,
never moved to another backend. Every build and its NPU:
[Model Registry](/docs/registry).

| NPU | Platform | Needs | Flag |
|---|---|---|---|
| Qualcomm | Android arm64, Linux arm64 | a device with that SoC | `qualcomm_npu` |
| Google Tensor | Android arm64 | a Pixel with that Tensor generation (G5, G6), Android 16 or later, not a `BP2A` build | `google_tensor_npu` |
| MediaTek | Android arm64 | a phone with that SoC, Android 12 or later, whose NeuroPilot libraries apps can open | `mediatek_npu` |
| Intel | Windows x64 | Lunar Lake or Panther Lake | none |
| Apple Core AI (experimental) | macOS 27 or later, Apple silicon | a bundle compiled for Core AI, such as EmbeddingGemma 2 740m `_coreai` | none |
| NVIDIA TensorRT-RTX (experimental) | Linux x64, Windows x64 | an RTX 30, 40 or 50, L4 or L40; takes **generic** bundles and compiles them at the first load | `nvidia_npu` |

Set a flag to `true` in the `pubspec.yaml` of the app you build (the workspace
root's, if the app is a pub workspace member). An app can set several: the bundle
picks the vendor.

```
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true
```

**Qualcomm on Android.** Qualcomm licenses its QNN runtime for redistribution
inside an application only, so the build downloads it for your app:
`com.qualcomm.qti:qnn-runtime:2.53.0` from Maven Central, checked by SHA-256 and
aligned to the 16 KB pages Google Play requires.

- About 23 MB more to download and 90 MB more installed, plus a copy of the same
  size made on the first NPU run.
- Setting the flag accepts Qualcomm's AI Stack License; the build prints where
  its `LICENSE.pdf` is.
- Offline or behind a mirror, add `qualcomm_npu_maven_url: <maven base URL>` or
  `qualcomm_npu_aar: <path to the same AAR>`.

**Qualcomm on Linux arm64.** The same flag bundles the stack for boards with a
Hexagon V68 to V81 DSP. The build reads the libraries it needs from Qualcomm's
public QAIRT 2.53 SDK zip (about 35 MB of 3.1 GB, 92 MB installed). Offline,
download the zip yourself and add `qualcomm_npu_qairt_zip: <path>`. On the board,
install Qualcomm's FastRPC library (`qcom-fastrpc1` on Ubuntu; Qualcomm's images
ship it) and add the user to group `fastrpc`
(`sudo usermod -aG fastrpc $USER`, then log in again). When either is missing the
load is refused and names it. Use the model compiled for your SoC, such as
`LiteRtLmModels.gemma4E2bIt.npuQcs8275` from the catalog.

**Google Tensor.** The runtime is part of the Pixel's system image, so the app
adds nothing else. Google's Tensor SDK terms cover the dispatch library the build
adds.

**MediaTek.** The build downloads Google's `litert-npu-runtime-mediatek` 2.3.0
from Google Maven; `mediatek_npu_maven_url` names a mirror, `mediatek_npu_aar` a
downloaded copy. Keep the context short: every turn replays the history in a
fresh conversation
([LiteRT-LM #4256](https://github.com/google-ai-edge/LiteRT-LM/issues/4256)), and
once the prompt is longer than one prefill chunk (128 tokens for Gemma 3 1B
`…_mt6989`) the answer may ignore the question, with a WARNING. For longer
prompts use a generic build on the GPU or the CPU. There is no Gemma 4 build for
MediaTek.

**Intel.** Every Windows x64 build carries the stack. See
[Desktop → Windows NPU](/docs/desktop#windows-npu).

**NVIDIA TensorRT-RTX.** The driver and runtime requirements, the size and
NVIDIA's licence terms are in
[litertlm_dart's README](https://pub.dev/packages/litertlm_dart#npu-vendors).
Compare its speed with the CPU: if NVIDIA's compiler fails, LiteRT-LM may run the
model on the CPU and still report `npu`.

<Warning>

**On the NPU prefer a Gemma 4 bundle.** Most Gemma 3 bundles for Qualcomm read
only the start of a long prompt (the first prefill chunk), and answer fluently
with no error ([LiteRT-LM#3508](https://github.com/google-ai-edge/LiteRT-LM/issues/3508)).
Of the published 1B files only `…_sm8850` reads all of it. If you build your own
with litert-torch's `npu_export`, keep `cache_length` at 896 or less at prefill
128, and calibrate with prompts as long as the ones it will get
([litert-torch#1344](https://github.com/google-ai-edge/litert-torch/issues/1344)).

</Warning>

**Context size.** An NPU bundle is compiled for one context length: the catalog's
`requiredMaxTokens`, also shown in the [Model Registry](/docs/registry). Pass it
as `maxTokens`. It is not raised to 1024 as on the CPU and the GPU.

**Embeddings.** EmbeddingGemma 2 has per-SoC bundles of its own, with the same
flags: see
[Embeddings & RAG](/docs/embeddings-and-rag#embeddinggemma-2-on-a-qualcomm-npu).

### GPU_ARTISAN bundles (`*-gpu.litertlm`, opt-in)

litert-community's `*-gpu.litertlm` builds (`LiteRtLmModels.gemma4E2bIt.gpu`,
`gemma4E4bIt.gpu`, `gemma4_26bA4bIt.gpu`) run only on a GPU executor that is not
in LiteRT-LM's open source. Google ships it in its prebuilt LiteRT-LM library. An
app opts in to bundling that library in its own `pubspec.yaml` (the workspace
root's, if the app is a workspace member):

```
hooks:
  user_defines:
    litertlm_dart:
      gpu_artisan: true
```

Such a bundle then loads on `PreferredBackend.gpu` only, on Android arm64, iOS,
macOS arm64, Linux x64 and arm64, and Windows x64. Every other bundle stays on
this package's build, and both can be open in one process. Without the define the
load is refused with the line to add.

- `ToolChoice.required` on Gemma 4, response formats, `createDecider` and
  `loraPath` are refused.
- A stopped turn is rebuilt from the history instead of rewound.
- Gemma 4 keeps the file's half precision above 2,048 tokens.
- The E2B and E4B `.gpu` files are text only. The 26B takes images and is
  16.4 GB.
- The web needs no define: `gemma4E2bIt.webGpu` runs on `@litert-lm/core`.
- On macOS a host `flutter test` (no `-d`) of an app with the define fails with
  an `install_name_tool` error when the app's directory path is longer than
  36 bytes ([flutter/flutter#194802](https://github.com/flutter/flutter/pull/194802)).
  Use a shorter path, or run host tests without the define.

Google's licence and notices are in `litertlm_dart`'s `NOTICES`. Size and offline
builds:
[litertlm_dart's build options](https://pub.dev/packages/litertlm_dart#build-options).

### Where a model runs

Before it creates an engine, the native engine reads the bundle's header and
decides from it:

| The file | No `preferredBackend` | `preferredBackend` given |
|---|---|---|
| A generic bundle | GPU, then CPU | `gpu` / `cpu`: that backend, then the next. `npu`: the NPU, then GPU, then CPU where NVIDIA TensorRT-RTX compiles it; elsewhere GPU, then CPU, with a notice |
| A text model declaring `backend_constraint` | the first of GPU, CPU it allows | only the backends it declares |
| A bundle compiled for an NPU (e.g. `…_qualcomm_sm8750.litertlm`) | the NPU | `npu`: the NPU; `gpu` / `cpu`: refused |
| A GPU_ARTISAN bundle | the GPU | `gpu`: the GPU; `cpu` / `npu`: refused |
| An incomplete download | refused | refused |
| A file the reader does not understand | GPU, then CPU | the request, then the fallback order |

**Encoders.** An encoder you leave unset (`preferredVisionBackend`,
`preferredAudioBackend`) runs where the file says: its `backend_constraint` (the
CPU when that allows it), the NPU when it is compiled for one, else the CPU.

- Asking for a backend the file excludes is refused: the GPU for the Gemma 4 and
  Gemma 3n audio encoders, the CPU for the Gemma 3n vision encoder, the NPU for
  an encoder not compiled for it.
- An encoder compiled for the NPU runs only beside a text model on the NPU.
- `model.activeVisionBackend` and `model.activeAudioBackend` report what was
  chosen; null for a bundle without that encoder. Encoders never fall back.
- Which backends to pick with the text model on the NPU:
  [Multimodal](/docs/multimodal#vision-and-audio-with-the-text-model-on-the-npu).

**Refusals.** A bundle that cannot run as asked is a `LiteRtLmBundleException`
with a `problem` (`incomplete`, `wrongBackend`, `unsupportedNpu`) and a message
that says what to do, before any engine is created. A bundle for another SoC of
the same vendor fails when the engine is created, and the error names the SoC it
was compiled for. Windows does not check for an Intel NPU before the load, so on
a PC without one the error comes from the engine.

### One attempt, with the reason

By default a load that fails on its backend tries the next one.
`LiteRtLmEngine(backendFallback: false)` makes one attempt: on
`preferredBackend`, or without one on the GPU (the NPU for a bundle compiled for
one, the first backend a constrained text model allows). It throws a
`BackendInitException` whose one attempt carries LiteRT-LM's own reason:

```dart
await FlutterEdgeAi.initialize(
  inferenceEngines: [const LiteRtLmEngine(backendFallback: false)],
);
try {
  await FlutterEdgeAi.getActiveModel(preferredBackend: PreferredBackend.gpu);
} on BackendInitException catch (e) {
  final error = e.lastAttempt.error;
  print('did not load on ${e.lastAttempt.backend.name}: '
      '${error is LiteRtLmEngineCreateException ? error.nativeMessage : error}');
}
```

### Native log level

`LiteRtLmEngine(nativeLogLevel: LiteRtLmLogLevel.verbose)` sets the minimum
severity of LiteRT-LM's own native log (`silent` turns it off). The level is
process-wide; null leaves it as it is. The GPU accelerator, the NPU libraries and
the drivers keep their own logs. Above `info`, debug builds lose the lines from
which a failed load names the backend a model requires. The web ignores it.

### Thinking budget

`LiteRtLmEngine(thinkingTokenBudget: 512)` caps how many tokens each generation
with thinking on spends thinking, in every model the engine builds; null, the
default, sets none. Keep it below `maxOutputTokens` and below what the context
has left, or it is never reached. `openChat(thinkingTokenBudget:)` sets it for
one chat. Both work on the web too. On the GPU it slows decoding. See [Thinking mode → Thinking budget](/docs/thinking-mode#thinking-budget).

### Inspecting a model file

`readLiteRtLmBundleInfo(path)` (native only) returns what the engine reads:

```dart
final info = await readLiteRtLmBundleInfo(path);
info.isComplete;               // false for a download that stopped early
info.isCompiledForNpu;         // runs on the NPU only
info.npuTarget;                // e.g. Qualcomm SM8750, or null
info.visionEncoder?.npuTarget; // null: the encoder is not compiled
info.audioEncoder?.backendConstraint; // e.g. ['cpu']
info.hasMtpDrafter;            // can decode speculatively
```

## Response formats

`openSession(responseFormat:)` and `openChat(responseFormat:)` constrain decoding
to your JSON schema, and core validates the finished reply too. Call
`model.refusalFor(format)` before opening the session: where the format cannot be
enforced it returns a `ResponseFormatUnsupportedException`. A schema LiteRT-LM
rejects at the first send throws the same exception. A format cannot be combined
with tools, with thinking, or with an engine that has a `thinkingTokenBudget`.

| Platform | CPU | GPU |
|---|---|---|
| macOS arm64 | ✅ | ✅ |
| iOS arm64 | ✅ | ✅ |
| Linux x64 | ✅ | ✅ |
| Windows x64 | ✅ | ✅ |
| Android arm64 | ✅ | ✅ Adreno, Mali, PowerVR |
| Linux arm64, web | ❌ | ❌ |

The NPU and GPU_ARTISAN bundles refuse it too. Nothing falls back to
unconstrained decoding.

## Options and reports per chat, message and request

| Core API | Native | Web |
|---|---|---|
| `openChat(thinkingTokenBudget:)` | yes | yes |
| `openChat(repetitionPenalty:)` | 1 or more; refused on GPU_ARTISAN | refused |
| `openChat(visualTokenBudget:)` | Gemma 4 | refused |
| `toolChoice:` / `allowedTools:` for one message | Gemma 4 and FunctionGemma | `ToolChoice.auto` on Gemma 4 and FunctionGemma |
| `Message.withVideo` | Qwen4 exported with temporal vision inputs, loaded with image support | refused |
| `chat.clone()` | yes | yes |
| `chat.lastTurnEnd` | yes; null for a finished GPU_ARTISAN turn with `maxOutputTokens` | a full context, a stop, or a reply without `maxOutputTokens`; else null |
| `chat.lastTurnMetrics` | all four numbers | no input tokens |
| `chat.contextTokens()` | null on sessions that replay | yes |
| `EmbeddingInput(visionTokensPerImage:)` | EmbeddingGemma 2 440m and 740m | the same |

Refused means `UnsupportedError`, before anything is sent. A copy counts towards
`maxConcurrentSessions`. One embedding request takes 70 or 140 vision tokens per
image, up to the embedder's own budget; on an NPU only the embedder's own.

A video's frames have one size; without `fps` they count as 2 per second.

`lastTurnMetrics` is null after a stopped or failed turn. `timeToFirstToken` runs
from the send to the first chunk, image and audio encoding and a wait for another
chat's reply included; it is null for a reply that starts with a tool call.
`inputTokens` is what the turn read: a first turn and a replayed history count the
system instruction, the tools and the history too. It can be null after a reply
that thinks or after a stop. After a stop
`contextTokens()` can be null until the next reply: LiteRT-LM reads the history
again with the next message. It can also be null right after a reply that thinks.

After `ToolChoice.none` for one message the model calls no tool, but it still knows
them and may write the call as text. Open the chat with `ToolChoice.none` to keep
them from it.

## `maxTokens` is the CONTEXT window, not the reply length

`maxTokens` (on `getActiveModel`) sizes the whole **context window**: system
prompt, history, message **and** the generated reply. On the CPU and the GPU a
value below 1024 is raised to 1024, with a warning in the log. On the NPU it is
passed through: use the bundle's own context size.

To cap **generation length**, use `maxOutputTokens` on the session:

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096); // context
final session = await model.openSession(maxOutputTokens: 100);  // reply cap
```

## Open sessions

`openSession()` and `openChat()` share the loaded model but keep independent
contexts. One of them generates at a time. Where LiteRT-LM supports it, each
session is a native conversation of its own; elsewhere it keeps its history in
Dart and replays it, images and audio included, when sessions take turns. The
model decides this when it loads.

| Backend | Own conversation per session |
|---|---|
| CPU | macOS, Linux, Windows |
| GPU | macOS, Android Adreno and Mali |
| NPU | Qualcomm and Google Tensor on Android, Intel on Windows |

On the web each session has its own runtime conversation, rebuilt from its
history after a reply is stopped midway.

Each idle native session keeps a copy of its KV cache: for Gemma 4 E2B about
10 MB at `maxTokens: 1024` and 37 MB at 4096. Set `maxConcurrentSessions` on
`getActiveModel` or `openModel` to bound the count.

## Web setup

`.litertlm` web inference runs via `@litert-lm/core` 0.21.0. Import exactly this
version. Add this to your `web/index.html` `<head>`:

```
<script type="module">
window.litertLmReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.21.0/+esm');
  window.litertLm = m;
  return m;
})();
</script>
```

The same script serves EmbeddingGemma 2 embedders, on WebGPU. A page without
`window.litertLm`, or a browser without WebGPU, fails the embedder's load with an
`EmbeddingLoadException`: there is no CPU fallback.

A language model and an embedder on one page share one WebAssembly module (4 GB
of memory) and one WebGPU device, and take turns: an embedding waits while a
reply is being generated, and the other way round. When the embedder does not
fit, its `EmbeddingLoadException` says to close the language model first.

In a browser without WebAssembly JSPI (Chrome before 137, Firefox before 153,
Safari before 27) stopping a reply midway locks the engine until the page is
reloaded.

Native platforms need no web setup.

## See also

- [Desktop Support](/docs/desktop) — the FFI path on macOS / Windows / Linux.
- [Embeddings & RAG](/docs/embeddings-and-rag) — the `LiteRtEmbeddingBackend` this package ships.
- [Packages](/docs/packages) — the full opt-in package matrix and APIs.
