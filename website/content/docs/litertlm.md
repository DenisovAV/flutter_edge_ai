---
title: LiteRT-LM
description: The primary .litertlm engine — on-device inference over dart:ffi (LiteRT-LM C API) on all five native platforms plus a web preview (text, images and audio with Gemma 4 E2B's GPU export), with CPU / GPU / NPU acceleration and a LiteRT embedding backend.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

`flutter_edge_ai_litertlm` is the **primary `.litertlm` engine**. (Core registers
no engine by default — you opt in by registering `LiteRtLmEngine()`.) It runs
`.litertlm` models through `dart:ffi` straight onto the **LiteRT-LM C API** — no
JVM, no gRPC — and it is the **primary desktop engine** (macOS, Windows, Linux);
[ONNX Runtime](/docs/onnx) also runs on desktop, and macOS and Windows can additionally
use [Built-in AI](/docs/builtin-ai). The native library is fetched at build time via
**Native Assets** (SHA256-verified, from the `native-v0.21.0` GitHub release,
containing LiteRT-LM 0.21.0), so there is no manual native setup.

From 1.21.0 the runtime and the native build live in
[litertlm_dart](https://pub.dev/packages/litertlm_dart), which this package
builds on.

The same package also ships **`LiteRtEmbeddingBackend`**: EmbeddingGemma 2 from
one `.litertlm` bundle (native: text since 1.13.0, images from the 440m and
740m bundles since 1.13.1, audio and combined inputs from the 740m bundle;
Web, on WebGPU: text and images since 1.13.1, audio and combined inputs since 1.13.2) and
EmbeddingGemma 1 / Gecko
`.tflite` models through the LiteRT C API (and LiteRT.js on web) — see
[Embeddings & RAG](/docs/embeddings-and-rag#embeddinggemma-2).

## Platforms

| Platform | Support |
|----------|---------|
| Android | ✅ FFI (GPU via OpenCL; NPU on Qualcomm, Google Tensor G5/G6 or MediaTek — opt-in via `qualcomm_npu` / `google_tensor_npu` / `mediatek_npu`) |
| iOS | ✅ FFI (GPU via Metal on device; CPU on simulator) |
| macOS / Linux | ✅ FFI (GPU via Metal / Vulkan; NPU on Qualcomm Linux arm64 — opt-in via `qualcomm_npu`) |
| Windows | ✅ FFI (CPU + GPU via DirectX 12 + Intel NPU) |
| Web | ⚠️ early preview via `@litert-lm/core` 0.21.0 (images and audio with Gemma 4 E2B's GPU export) |

> **Web is a preview.** It runs through `@litert-lm/core` 0.21.0 (WebGPU) and
> supports function calling and thinking; core parses `<think>` tags from any
> model that emits them. Gemma 4 E2B runs from its GPU export
> (`LiteRtLmModels.gemma4E2bIt.webGpu`, 2.34 GB, installed with
> `WebStorageMode.streaming`), with images and audio when the model loads with
> `supportImage`/`supportAudio`; `maxNumImages` counts a whole conversation's
> images there. Gemma 4's older `-web.litertlm` exports are withheld (the E2B
> one answers a tool result with an empty reply on 0.19.0). A native
> `.litertlm` installs on web and then fails at the first generation. Natively
> a session's `loraPath` applies a `.tflite` LoRA adapter to a `.litertlm`
> exported with LoRA input signatures (LiteRT-LM's LoRA Colab, step 3); a
> model without them is refused, and so are the NPU, GPU_ARTISAN bundles
> (litert-community's native `*-gpu.litertlm`) and the web, where `loraPath`
> throws `UnsupportedError`. An adapter installed with `withLora…` is not
> applied by itself. On web you
> also need the JS handshake in `web/index.html` (see [Web setup](#web-setup)).

## Setup

Add the package and register `LiteRtLmEngine()` at startup, alongside any other
engines your app uses:

```
dependencies:
  flutter_edge_ai: ^2.9.4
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
it alongside `MediaPipeEngine` (from `flutter_edge_ai_mediapipe`) if your app also
uses `.task` models.

## Install a `.litertlm` model

> **Declare the file type.** `installModel` defaults `fileType` to
> `ModelFileType.task`, so a `.litertlm` model **must** set
> `fileType: ModelFileType.litertlm` explicitly — otherwise it is routed to
> MediaPipe instead of this engine.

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
| `gpu` | OpenCL (Android), Metal (Apple), DirectX 12 / WebGPU (Windows), Vulkan / WebGPU (Linux); on web the engine always asks `@litert-lm/core` for WebGPU (images on WebGPU, audio encoder on the CPU) and `preferredBackend` is not applied |
| `npu` | Qualcomm on Android and on Linux arm64, Google Tensor G5/G6 and MediaTek on Android (each opt-in, `.litertlm`), and Windows (Intel LunarLake / PantherLake); on Linux x64 and Windows x64 with `nvidia_npu: true`, an NVIDIA RTX GPU (compute capability 8.6–8.9, 12.x) through TensorRT-RTX: a generic `.litertlm` is compiled on the device at its first load, and LiteRT drives it as an NPU vendor; on macOS 27 and later on Apple silicon, Apple Core AI (experimental): EmbeddingGemma 2's `_coreai` 740m |

GPU is the right default, but it is not uniformly faster: on Android the win is
in **prefill**, and decode can be slower than CPU. One measured pair — Galaxy S26,
the official int8 Qwen2.5-1.5B bundle — has GPU prefill at 2.8× CPU while GPU
decode runs *below* it, 21.8 against 27.8 tok/s
([LiteRT-LM#1748](https://github.com/google-ai-edge/LiteRT-LM/issues/1748#issuecomment-5549035313)).
That is one device and one bundle, not a rule — but if your app is dominated by
long replies rather than long prompts, measure both before assuming.

The GPU runs the model at half precision unless you ask otherwise, and the
published Gemma 4 files ask for it. From about 2,000 prompt tokens, Gemma 4 then
copies digits wrongly on some GPUs (seen on Adreno and Metal). `activationDataType: ActivationDataType.float32` on
`getActiveModel` fixes it at the cost of a slower prefill; left unset, the model
file decides, except that a FunctionGemma bundle declaring no
`prefer_activation_type` gets `float32` on its GPU attempt (litertlm 1.14.0),
because at half precision it answers with nothing, and so does a model installed
as `ModelType.gemma4` and loaded with `maxTokens` above 2,048 (litertlm 1.20.1,
[LiteRT-LM #4001](https://github.com/google-ai-edge/LiteRT-LM/issues/4001)); pass
`ActivationDataType.float16` to keep half precision. Android is no exception
since `flutter_edge_ai_litertlm` 1.22.2 (`litertlm_dart` 0.20.0+4): on a Galaxy S25 Ultra, Gemma 4 copied 1
of 8 records right from a 3,459-token prompt at half precision and 8 of 8 at
`float32`. On Android `float32` costs decode speed (about 2% on that phone, 25%
on a Pixel 8a, 42% on a Galaxy A05s), first-token time (5.1–6.1 s against
4.2–4.9 s on that 3,459-token prompt), a slower first load on an Adreno 830
and memory: on a 4 GB Galaxy A05s the system killed the app during a 3,649-token
prompt at `float32`, which completed at `float16` (with the wrong digits in both
answers). Apps for low-RAM phones should
pass `ActivationDataType.float16`; see
[Troubleshooting](/docs/troubleshooting#wrong-numbers-on-gpu) for the numbers, and pass
`ActivationDataType.float16` where they matter. It applies to the text decoder of `.litertlm` models on Android,
iOS and desktop — not on web, and not to the vision or audio encoders, which
keep what the model file asks for. `float32` also needs more GPU memory, and a
GPU engine that cannot be created falls back to CPU with only a WARNING line in
the log, so read `model.activeBackend` afterwards, or turn the fallback off with
`LiteRtLmEngine(backendFallback: false)`. Every `flutter_edge_ai_litertlm` release
applies it (it arrived in `flutter_gemma_litertlm` 1.8.3; older versions ignore it). See [Troubleshooting → Wrong numbers on
GPU](/docs/troubleshooting#wrong-numbers-on-gpu).

Windows NPU ships the Intel dispatch stack — `LiteRtDispatch.dll` + the OpenVino
runtime + TBB — inside the Windows native archive. LLMs load on it from
`flutter_edge_ai_litertlm` 1.15.0; 1.7.0 through 1.14.0 failed the load or ended
the process (`0xC0000409`, LiteRT-LM#4023). Intel's Gemma 4 12B for Panther Lake
needs 1.17.0 (OpenVINO 2026.4.1); from 1.23.0 (`native-v0.20.1`) the stack is
OpenVINO 2026.5.0 rc1. See [Desktop → Windows NPU](/docs/desktop).

**Android NPU is opt-in.** Qualcomm licenses its QNN runtime for redistribution
inside an application only, so the package carries just LiteRT's dispatch
library and your app asks for the rest in its `pubspec.yaml` (the workspace
root's, if the app is a pub workspace member):

```
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true
```

The `litertlm_dart:` key is read from `flutter_edge_ai_litertlm` 1.21.0;
earlier versions read the same flags under `flutter_edge_ai_litertlm:`.
The build hook then fetches `com.qualcomm.qti:qnn-runtime:2.53.0` from Maven
Central once, verifies its SHA-256, raises the Hexagon libraries to the 16 KB
page alignment Google Play requires, and bundles them: about 23 MB more to
download and 90 MB more installed, plus a copy of the same size made on the
first NPU run, because the DSP loads them from files. Setting the flag accepts Qualcomm's AI
Stack License; the hook prints where its `LICENSE.pdf` is. Offline or behind a
mirror, add `qualcomm_npu_maven_url: <maven base URL>` or
`qualcomm_npu_aar: <path to the same AAR>`. Without the flag, a bundle
compiled for an NPU is refused with a `BackendInitException` that says how to
enable it; a generic bundle never runs on a Qualcomm NPU, flag or not.

**Google Tensor has its own flag.** A bundle compiled for a Tensor NPU
(`…_Google_Tensor_G5.litertlm`, `…_Google_Tensor_G6.litertlm`) runs on a Pixel
with that Tensor generation and Android 16 or later (not a `BP2A` build,
which LiteRT does not run the NPU on) when the app sets
`google_tensor_npu: true` in the same `user_defines` block. The build then
bundles `libLiteRtDispatch_GoogleTensor.so`, which we build from the pinned
LiteRT source; Google's Tensor SDK terms cover that directory too. The runtime
it drives, `libedgetpu_litert.so`, is part of the Pixel system image. Run so
far on Tensor G6 Pixels with debug builds (Gemma 4 E2B text, images and audio;
EmbeddingGemma 2 270m and 440m); a Tensor G5 and a release-signed build are not
run yet.

**MediaTek has its own flag too.** A bundle compiled ahead of time for a
MediaTek SoC (Google publishes Gemma 3 1B for MT6989/MT6991/MT6993, Gemma 3
270M for MT6991/MT6993, Gemma 3n E2B and Qwen3 0.6B for MT6993 and
EmbeddingGemma 2 for MT6991/MT6993; nothing for Gemma 4) runs on a phone with that SoC and Android
12 or later when the app sets `mediatek_npu: true` in the same `user_defines`
block (from flutter_edge_ai_litertlm 1.17.0). The build then fetches Google's
`litert-npu-runtime-mediatek` 2.3.0 AAR from Google Maven, checks its pinned
checksum and bundles its `libLiteRtDispatch_MediaTek.so` (Apache 2.0, about
330 KB) as `libmtk_litert_dispatch_legacy.so`. It is not in our release
because building it needs MediaTek's NeuroPilot SDK, whose licence lets it
reach users only inside an app. In front of it sits our own
`libLiteRtDispatch_MediaTek.so` (8 KB, since native-v0.19.1-c): the LiteRT of
LiteRT-LM 0.19 loads a dispatch only through `LiteRtDispatchQueryInterface`,
which Google's build does not export, so ours exports it and hands LiteRT
Google's tables. The
NeuroPilot runtime it drives is part of the phone; a phone whose vendor does
not expose it to apps is refused with that reason. Offline, download the AAR
and add `mediatek_npu_aar: <path>`; `mediatek_npu_maven_url` names a mirror.
Run on a Galaxy Tab S10+ (Dimensity 9300+, MT6989, Android 16) with a debug
build: Gemma 3 1B (`…_mt6989`) generates on the NPU (load 6.6 s, about 5 s of
it waiting for NeuroPilot's `INeuronService`, absent on that tablet; first token
115 ms); Gemma 3 1B `…_mt6991` and
EmbeddingGemma 2 `…_MT6991`/`…_MT6993` bundles are refused when the engine is
created. The Qwen3 0.6B MT6993 bundle fails on its tokenizer
([LiteRT-LM#3865](https://github.com/google-ai-edge/LiteRT-LM/issues/3865))
before the NPU. Not run on an MT6991/MT6993 phone yet. On that tablet a
conversation answers its second message empty (LiteRT-LM #4256), so on the
MediaTek NPU every chat turn runs in a fresh conversation that replays the
history: each turn pays the history's prefill again. That helps only while
the whole prompt fits one prefill chunk (128 tokens for Gemma 3 1B
`…_mt6989`): past it the answer may ignore the question, and a WARNING is
printed after the first such turn; keep the context short, or use a generic
(non-NPU) build of the model on the CPU or the GPU.

**Linux arm64 NPU takes the same flag.** On a Qualcomm Linux board with a
Hexagon V68–V81 compute DSP (Dragonwing QCS6490, QCS8275 — the Arduino
VENTUNO Q — QCS9075, …), `qualcomm_npu: true` bundles the stack into the
Linux arm64 build. Qualcomm publishes no Maven artifact for Linux, so the hook
reads the 14 libraries it needs out of Qualcomm's public QAIRT 2.53 SDK zip with
HTTP range requests — about 35 MB of the 3.1 GB archive — checks each one
against a pinned SHA-256, and caches them; about 92 MB more installed. Offline,
download the zip yourself and add `qualcomm_npu_qairt_zip: <path>`. On the
board, Qualcomm's FastRPC library has to be present (`qcom-fastrpc1` on Ubuntu;
Qualcomm's images ship it) and the user has to be in group `fastrpc`
(`sudo usermod -aG fastrpc $USER`, then log in again). Without either, a bundle
compiled for an NPU is refused with a `BackendInitException` that names what is
missing. Use the bundle compiled for your SoC. Google publishes Linux-board bundles for the QCS8275 only (Gemma 4 E2B, EmbeddingGemma 2; see the [Model Registry](/docs/registry)): install `LiteRtLmModels.gemma4E2bIt.npuQcs8275` from the catalog, since the file is no longer on the repository's `main`. The QCS6490 and QCS9075 have the stack but no bundle to run. A Linux
x64 build ignores the flag.

<Warning>

**EmbeddingGemma 2 on the NPU** uses the same flag on Qualcomm Android and
Linux arm64, with the per-SoC bundles, and never falls back: see
[Embeddings & RAG](/docs/embeddings-and-rag#embeddinggemma-2-on-a-qualcomm-npu).
Google Tensor G5/G6 bundles (270m, 440m, 740m) take `google_tensor_npu: true` instead
(from 1.15.0): see
[EmbeddingGemma 2 on a Google Tensor NPU](/docs/embeddings-and-rag#embeddinggemma-2-on-a-google-tensor-npu).
MediaTek MT6991/MT6993 bundles take `mediatek_npu: true` (from 1.17.0; not run
on such a phone yet).
On Windows x64 the Intel Panther Lake bundles need no flag (from 1.13.2): see
[EmbeddingGemma 2 on an Intel NPU](/docs/embeddings-and-rag#embeddinggemma-2-on-an-intel-npu).

**For LLMs, NPU is a Gemma 4 story today.** Our NPU verification runs Gemma 4 bundles, and
those work on Qualcomm, Intel and Google Tensor G6 (per build: the
[Model Registry](/docs/registry#gemma-4-e2b-it)). Google publishes no Gemma 4
bundle for MediaTek: Gemma 3 1B `…_mt6989` generates on a Dimensity 9300+, and past
one prefill chunk of 128 tokens its answer may ignore the question (measured on
MT6989 2026-12-11, LiteRT-LM #4256). Most **Gemma 3** bundles
do not on Qualcomm or Intel (Tensor not measured), and they fail
silently — the model answers from the first prefill chunk alone, fluently,
with no error and nothing in the log:

- **Qualcomm.** The published 270M bundles for SM8750 and SM8850 lose every
  chunk after the first, and so do the 1B `…_ekv1280_sm8750` and `…_sm8550`;
  the 1B `…_sm8850` kept its chunks on a Galaxy S26. In a bundle built with
  litert-torch's `npu_export`, the loss follows the prefill mask the compiled
  graph carries,
  `2 B × (attention heads ÷ KV heads) × prefill × (cache_length + prefill)`:
  above ~1 MiB every chunk after the first is dropped. For Gemma 3 (4 attention
  heads per KV head) that makes **896** the largest working `cache_length` at
  prefill 128. Such a build also needs calibration prompts as long as the
  prompts it will get: with the default calibration a Gemma 3 1B build lost
  everything past ~450 tokens
  ([litert-torch#1344](https://github.com/google-ai-edge/litert-torch/issues/1344)).
  Garbled Qwen3 output on the NPU is a different bug
  ([LiteRT-LM#3846](https://github.com/google-ai-edge/LiteRT-LM/issues/3846)).
- **Intel.** The second chunk is lost regardless of mask size — a different
  defect on the OpenVINO path, which Gemma 4 bundles do not hit (measured on a
  Gemma 3 270M built for Lunar Lake; no Gemma 3 Intel bundle is published).

Both are tracked upstream in
[LiteRT-LM#3508](https://github.com/google-ai-edge/LiteRT-LM/issues/3508).
An NPU bundle is compiled for one KV-cache length: 4096 for every Gemma 4 E2B
NPU build, 1280 for Gemma 3 1B and FastVLM, 4096 for Gemma 3 270M and
Qwen3 0.6B, 2048 for Gemma 3n E2B (the
catalog's `requiredMaxTokens`, and the context the
[Model Registry](/docs/registry) gives each NPU build). `maxTokens` is **not**
clamped up to 1024 on the NPU attempt (it is on CPU and GPU — see below); keep
it at or below that length. A generic bundle
runs on the NPU only where NVIDIA TensorRT-RTX compiles it on the device
(`nvidia_npu: true`, Linux x64 and Windows x64), and the 1024 floor applies to
it there too. Elsewhere it is never tried on the NPU: it has no NPU graph, and
without a compiler plugin LiteRT would run it on the CPU while reporting `npu`
(measured on a Galaxy S24), so `npu` falls back to GPU and then CPU for it, and
the floor applies to
those attempts. A bundle compiled for an NPU runs only on Windows, on macOS 27
and later on Apple silicon when it is compiled for Apple Core AI
(experimental), on Android
phones with Qualcomm FastRPC, on Qualcomm Linux arm64 boards that pass the
FastRPC checks above, on Google Tensor G5/G6 Pixels with Android 16 or
later, not a `BP2A` build, and on MediaTek phones with Android 12 or later whose
NeuroPilot adapters open in the app — the Qualcomm, Tensor and MediaTek ones only when the app sets
`qualcomm_npu`, `google_tensor_npu` or `mediatek_npu`;
anywhere else it is refused, because nothing there can run it. On Windows the check is per
OS, so a PC without an Intel NPU still attempts it.

</Warning>

### GPU_ARTISAN bundles (`*-gpu.litertlm`, opt-in)

litert-community's `*-gpu.litertlm` builds (Gemma 4 E2B, E4B and 26B A4B:
`LiteRtLmModels.gemma4E2bIt.gpu`, `gemma4E4bIt.gpu`, `gemma4_26bA4bIt.gpu`)
carry a `tf_lite_artisan_text_decoder`, which only LiteRT-LM's GPU artisan
executor runs. That executor is not in LiteRT-LM's open source; Google ships it
in the prebuilt LiteRT-LM library of each release. An app opts in to bundling
that library in its own `pubspec.yaml` (the workspace root's if the app is a
workspace member):

```
hooks:
  user_defines:
    litertlm_dart:
      gpu_artisan: true
```

Such a bundle then loads through Google's library, on `PreferredBackend.gpu`
only (CPU and NPU are refused by name), on Android arm64, iOS, macOS arm64,
Linux x64/arm64 (not run on Linux yet) and Windows x64; every other bundle
stays on this package's build, and both can be open in one process. Without the
define the load is refused with the line to add. On it:

- a tool choice other than `auto` is refused;
- response formats (structured output) are refused: Google's library reports
  no turn end, so a reply cut short cannot be told from a complete one;
- `createDecider` is refused (its option scoring is not checked there);
- a LoRA adapter is refused;
- a stopped turn is rebuilt from the history instead of rewound, and Gemma 4's
  float32 rule above 2,048 tokens is not applied.

The native E2B and E4B `.gpu` files have no vision or audio encoder; the 26B is
16.4 GB, a desktop model in practice. On the web none of this applies:
`@litert-lm/core` runs Gemma 4's GPU exports itself, with no define, and the
web E2B export (`gemma4E2bIt.webGpu`, 2.34 GB) has images and audio. On macOS a
host `flutter test` (no `-d`) of an app with the define fails at the
native-assets build (`install_name_tool`) when the app's directory path is
longer than 36 bytes (characters, for an ASCII path), until a Flutter release carries
[flutter/flutter#194802](https://github.com/flutter/flutter/pull/194802) (on
master since 2026-11-16, in no stable or beta yet): use a shorter path, a Linux
host, or run host tests without the define. Google's
licence and notices ship in `litertlm_dart`'s `NOTICES`. Details:
[`litertlm_dart`'s README](https://pub.dev/packages/litertlm_dart#build-options),
"Build options".

### Where a model runs

Before it creates an engine, the native engine reads the bundle's header and
the compiler stamp of each compiled section — a few hundred bytes each, tens of
milliseconds for a 3 GB file — and decides from them:

| The file | No `preferredBackend` | `preferredBackend` given |
|---|---|---|
| A generic bundle | GPU, then CPU | `gpu` / `cpu`: that backend, then the next; `npu`: where NVIDIA TensorRT-RTX (`nvidia_npu: true`, Linux x64 and Windows x64) compiles it on the device, the NPU, then GPU, then CPU; elsewhere not tried, since the bundle has no NPU graph (GPU, then CPU, with a notice; refused with `backendFallback: false`) |
| A text model declaring `backend_constraint` | the first of GPU, CPU it allows | only the backends it declares; the NPU only when the bundle is compiled for one, or where NVIDIA TensorRT-RTX compiles it and the file declares the GPU or the NPU (elsewhere a file that declares only the NPU is refused) |
| A bundle compiled for an NPU (`…_qualcomm_sm8750.litertlm`, …) | the NPU | `npu`: the NPU; `gpu` / `cpu`: refused |
| A file shorter than its sections | refused: the download is incomplete | refused |
| A `.litertlm` the reader cannot read (a newer container version, a malformed header) | GPU, then CPU | the request, then the fallback order, `npu` included: the rules from before the reader |

An encoder left unset (`preferredVisionBackend`, `preferredAudioBackend`) runs
where the file says: its declared `backend_constraint` (CPU when that allows
it), the NPU when its section is compiled for one, else CPU. The official
`…_qualcomm_sm8750` and `…_qualcomm_qcs8275` bundles, whose encoders are not
compiled for the NPU, run them on the CPU; a bundle with compiled encoders runs
them on the NPU, and only with its text model on the NPU too: an NPU encoder
next to a text model on the GPU or the CPU is refused when it is on
(`unsupportedNpu`). Asking an encoder for a backend its `backend_constraint`
excludes — the GPU for the published Gemma 4 and Gemma 3n audio encoders,
which declare cpu — is refused. `model.activeVisionBackend` and
`model.activeAudioBackend` report the choice (null for a bundle without that
encoder). Which encoder backends to pick with the text model on the NPU, with
measurements, is in
[Multimodal](/docs/multimodal#vision-and-audio-with-the-text-model-on-the-npu). A refusal is a `LiteRtLmBundleException` whose `problem`
says why (`incomplete`, `wrongBackend`, `unsupportedNpu` for a bundle of an NPU
vendor this package does not know, a Qualcomm one on Windows or a Google Tensor
or MediaTek one off Android), thrown before any engine exists. The device's SoC is not read up front: a bundle built for another
Qualcomm SoC fails at engine create, and the error names the SoC it was built
for.

### One attempt, with the reason

By default a load that fails on its backend tries the next one.
`LiteRtLmEngine(backendFallback: false)` makes one attempt — on
`preferredBackend`, or, when none is given, on the GPU (the NPU for a bundle
compiled for one, the first backend a constrained text model allows) — and
throws a
`BackendInitException` (core's since 2.9.0, re-exported by this package)
whose one attempt carries LiteRT-LM's own reason, read from its C API on every
platform and in release builds:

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

An NPU the device cannot reach is refused before any engine exists, and so is a
bundle compiled for an NPU there, with or without the flag.

### Native log level

`LiteRtLmEngine(nativeLogLevel: LiteRtLmLogLevel.verbose)` (1.16.0) sets the
minimum severity of LiteRT-LM's own native log before each engine is created
(`litert_lm_set_min_log_level`). The level is process-wide; null leaves the
level the process has, LiteRT-LM's default until an engine sets one. `silent`
silences LiteRT-LM's library, its absl, LiteRT and TFLite logging included
(upstream `SetMinLogSeverity`); other native libraries keep their own logs (the
GPU accelerator, the NPU dispatch, drivers, the separately loaded `LiteRt`
library). Native platforms only: the web engine accepts it and ignores it.
Above `info`, debug builds lose the INFO lines from which a failed create names
the backend a model requires. On Windows,
when the app's output is redirected (`app.exe 2> err.log`), the lines follow
the redirect from 1.17.0; before that the Flutter runner's `AttachConsole` sent
them to the parent's console.

### Thinking budget

`LiteRtLmEngine(thinkingTokenBudget: 512)` (1.18.0) caps how many tokens each
generation with thinking on spends thinking, in every model the engine builds;
null, the default, sets none. Keep it below `maxOutputTokens` and below what
the context (`maxTokens`) has left after the prompt and the history, or it is
never reached. On the GPU it slows decoding; the web engine ignores it. See
[Thinking mode → Thinking budget](/docs/thinking-mode#thinking-budget).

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

`openSession(responseFormat:)` and `openChat(responseFormat:)` install
LiteRT-LM's LLGuidance provider on that conversation and apply the JSON
schema to every structured send. Decoding is constrained to core's full
`ResponseFormat` dialect, and core validates the completed reply as a second
check. Call `model.refusalFor(format)` before opening the session; an unsupported
row returns a `ResponseFormatUnsupportedException`. If LLGuidance rejects an
otherwise dialect-valid schema at the first send, that send throws the same
exception. Formats cannot be combined with tools or thinking.

| Native row | Structured output |
|---|---|
| macOS arm64 CPU / Metal | ✅ |
| Linux x64 CPU / Vulkan | ✅ |
| Windows x64 CPU / D3D12 | ✅ |
| Android arm64 CPU | ✅ |
| Android arm64 Adreno / Mali / PowerVR GPU | ✅ |
| iOS arm64 CPU / Metal | ✅ |
| NPU, Web, and every unlisted row | ❌ refused |

The Web `.litertlm` runtime (`@litert-lm/core` 0.21.0) has no constraint
API. NPU support is refused per vendor until that exact row passes a
discriminating device run; support never silently falls back to unconstrained
decoding.

## `maxTokens` is the CONTEXT window, not the reply length

`maxTokens` (on `getActiveModel` / `createModel`) sizes the whole **context
window** — system prompt + history + message **plus** the generated output (the
KV-cache budget), not the response length. CPU/GPU `.litertlm` bundles bake a
minimum `kv_cache_max_len` (1024 for the supported bundles), so this engine
**clamps `maxTokens` up to 1024** (with
a log warning) to avoid a native KV-cache crash — on every backend attempt except
the NPU one, where the bundle's own compiled `cache_length` governs instead (see
the NPU warning above).

To cap **generation length**, use `maxOutputTokens` on the session:

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096); // context
final session = await model.openSession(maxOutputTokens: 100);  // reply cap
```

## Open sessions

`openSession()` and `openChat()` share the loaded model but keep independent
contexts. Each session has a native conversation and KV cache on macOS
CPU/Metal, Linux and Windows CPU, Android Adreno/Mali, Qualcomm or Google Tensor
NPUs on Android, and Intel NPUs on Windows. Linux Vulkan, Windows D3D12, iOS,
Android CPU/PowerVR/MediaTek, and unverified Linux arm64 accelerators use virtual
sessions that replay full messages, including image and audio parts, into one
shared conversation. On the web each session has its own runtime
conversation, rebuilt from its history after a stop mid-reply.
Generation remains serialized on every backing.

Hybrid models such as LFM2 rebuild from full messages when recovery is needed
and never rewind. Native sessions cost memory while idle: Gemma 4 E2B on an
M5 Pro added 36.8 MiB of RSS per idle session at `maxTokens: 4096`, from the
third session onward (the first two reused freed memory). Set
`maxConcurrentSessions` on `getActiveModel` or `openModel` to bound the count.

## Web setup

`.litertlm` web inference runs via `@litert-lm/core` 0.21.0 (0.18.0 refuses
the GPU export: "Unsupported backend: 2"). The ESM doesn't assign
window globals, so add this handshake to your `web/index.html` `<head>` — Dart
awaits `window.litertLmReady` and reads the module from `window.litertLm`:

```
<script type="module">
window.litertLmReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.21.0/+esm');
  window.litertLm = m;
  return m;
})();
</script>
```

The module's `EmbeddingEngine` is what EmbeddingGemma 2 embedders run on in
the browser, on WebGPU — text, images, audio and combined inputs. A page
without `window.litertLm` fails the embedder's load with an
`EmbeddingLoadException` naming the line, and so does a browser without
WebGPU: there is no CPU fallback, because the CPU (WebAssembly) path takes
110–225 s to load these bundles and 9–12 s per short text (measured on
`@litert-lm/core` 0.20.0).
An LLM and an embedder on the same page share one WebAssembly module and one
WebGPU device, and take turns: an embedding waits while a reply is being
generated, and a reply waits for an embedding in progress. The module has 4 GB
of memory; on 0.19.0 the 440m with its vision encoder loads next to Gemma 4
E2B's GPU export and embeds while a reply streams (measured 2026-11-23).
Should a load not fit, the embedder's `EmbeddingLoadException` says to close
the LLM first.

Native platforms need no web setup.

## See also

- [Desktop Support](/docs/desktop) — the FFI path on macOS / Windows / Linux.
- [Embeddings & RAG](/docs/embeddings-and-rag) — the `LiteRtEmbeddingBackend` this package ships.
- [Packages](/docs/packages) — the full opt-in package matrix and APIs.
