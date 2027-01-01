# flutter_edge_ai_onnx

> **Renamed from [`flutter_gemma_onnx`](https://pub.dev/packages/flutter_gemma_onnx).** Same package, new name:
> swap the dependency and the `package:flutter_gemma_onnx/` imports; nothing on the device
> changes. See the [migration guide](https://flutteredge.ai/docs/migration).

ONNX Runtime engines for [flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai):
**text generation** via ORT-GenAI (`OnnxEngine`), **embeddings** via plain
ONNX Runtime (`OnnxEmbeddingBackend`) and, natively, **speech-to-text** for
Whisper ORT-GenAI folders (`OnnxSttBackend`, see
[Speech-to-text](#speech-to-text--onnxsttbackend)). On **native** platforms (macOS, Linux,
Windows, Android, iOS), both are pure `dart:ffi` — no JVM, no gRPC — and both
drive the native library from a long-lived worker isolate so no FFI pointer
ever has to cross an isolate boundary. On **Web** there is no FFI: generation
runs through Transformers.js and embeddings run through onnxruntime-web,
behind the same public API.

## Teach your AI assistant this package

```bash
dart run skills@ get --all
```

Installs the agent skills `flutter_edge_ai` bundles — this package depends on it, so they come with it. One of them, `flutter-edge-ai-onnx`, covers ORT-GenAI generation and ONNX embeddings, native and through Transformers.js.

## Register

```yaml
dependencies:
  flutter_edge_ai: ^2.9.7
  flutter_edge_ai_onnx: ^0.12.0
```

Embeddings also need `flutter_edge_ai_embeddings`, which supplies the tokenizers
this package asks core for:

```bash
flutter pub add flutter_edge_ai_embeddings
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: [OnnxEngine()],
  embeddingBackends: [OnnxEmbeddingBackend()],
  embeddingTokenizers: [GemmaEmbeddingTokenizers()],
);
```

Each arm can be registered on its own — none depends on another.

This release needs `flutter_edge_ai` 2.9.7 or a later 2.9.x (`>=2.9.7 <2.10.0`) and Flutter 3.47 or newer.

## Platform matrix

| Platform | Native archives | `OnnxEngine`/`OnnxEmbeddingBackend` enabled |
|---|---|---|
| macOS (Apple Silicon) | ✅ bundled | ✅ device-verified |
| macOS (Intel) | ❌ | ❌ |
| Linux x64 | ✅ bundled | ✅ device-verified |
| Windows x64 | ✅ bundled | ✅ device-verified |
| Windows ARM64 | ✅ bundled | ✅ verified on a Windows 11 ARM64 runner |
| Android (arm64) | ✅ bundled | ✅ device-verified |
| iOS (arm64) | ✅ bundled | ✅ device-verified |
| Web | N/A — Transformers.js + onnxruntime-web, no native archive | ✅ both arms |

`OnnxEngine.canHandle`/`OnnxEmbeddingBackend.describe` are gated to
macOS arm64, Linux x64, Windows x64 and ARM64, Android arm64, and iOS arm64 —
device-verified end-to-end (generation +
embeddings) on macOS (~54 tok/s, M4 Pro), Linux (~5.3-5.8 tok/s), Windows x64
(~3.3 tok/s), and Android (FTL Pixel 8 Pro, ~10.4 tok/s, ~3.74 GB RSS for a
3.8B int4 model). On iOS the framework-embedding/dlopen path builds, signs,
installs and launches on a real iPhone, and generation runs (the
`@executable_path`-anchored dlopen resolves the genai xcframework — the same
proven pattern as `flutter_edge_ai_litertlm`'s iOS path). iOS bundles two
frameworks: ORT-GenAI's, whose own ONNX Runtime is private since 0.18.0, and
`onnxruntime.framework` (ONNX Runtime 1.30.0, Microsoft's static library
linked into a framework by this repository, about 23 MB in an app) for
embeddings. Microsoft compiles that library for **iOS 15.1**, so an app using
this package on iOS needs a 15.1 deployment target. Windows ARM64 uses the same FFI path and checksum-pinned Microsoft
archives. On a GitHub-hosted Windows 11 ARM64 runner (Azure Cobalt 100), the
example built for ARM64, generation passed 2/2 (64 tokens at 10.9 tok/s), and
MiniLM embeddings passed (dimension 384). The bundled DLLs are ARM64 builds.
On an unsupported native host (macOS Intel, or any other native ABI)
`OnnxEngine` politely declines (logs why, lets another registered engine —
or core's own "no engine can handle this" error — take over) instead of
dlopen-ing a library the app may or may not have bundled. Web has no dlopen
step at all — `OnnxEngine`/`OnnxEmbeddingBackend` run there via the
Transformers.js/onnxruntime-web arms below instead.
`OnnxEmbeddingBackend.canHandle` stays extension-based on every platform for
a different reason (so a catch-all embedding backend like
`LiteRtEmbeddingBackend` never silently claims an `.onnx`/`.ort` file); its
platform gate lives in `describe` instead, as a loud `EmbeddingLoadException`.
The one spec it declines is one without a tokenizer file: an ONNX embedder
always needs `tokenizer.json` (or a SentencePiece model), so such an install is
refused before its download.

Android needs **`minSdk 24`** — ORT's Android AAR declares
`minSdkVersion=24`; raise your app's `android/app/build.gradle(.kts)`
`minSdk` to 24 or higher if it's lower today. The device-verified Android
model (Phi-3.5-mini 3.8B int4) peaks at ~3.74 GB RSS — plan for 6 GB+ RAM
devices; smaller models scale down.

### Which output the embedding path reads

A session's outputs are preferred in the order `sentence_embedding` >
`pooler_output` > `last_hidden_state` > first declared. The first two are
already-pooled `[1, dim]` sentence embeddings and are copied verbatim; only
`last_hidden_state` is per-token and gets mean-pooled. A graph exposing both
`pooler_output` and `last_hidden_state` — SigLIP2's text tower does — would
otherwise fall through to the per-token output and be pooled a second time.

This is a heuristic on a name, and it is worth knowing where it stops being one.
Optimum `feature-extraction` exports (`sentence-transformers/`, `Xenova/` MiniLM
and friends) declare no `pooler_output` at all, so they are unaffected. A graph
produced by exporting `BertModel` directly does declare one — BERT's tanh NSP
pooler — and this preference will now read that instead of mean-pooling the
hidden states. That head is not a sentence embedding and is not L2-normalized;
if you export a BERT encoder yourself, export it for feature extraction, or
strip the pooler. Which output to read is really a property of the model
profile, not of the output's name, and should move there.

## Inference — `OnnxEngine`

Text, and natively images and audio for an LFM2-VL or Gemma 4 folder,
audio for Gemma 4 only (see [Images and audio](#images-and-audio)); no video. LoRA adapters:
see [LoRA adapters](#lora-adapters) below. `openSession` / `openChat` open
independent sessions on the same loaded model (on web, see below). Each holds its own ORT-GenAI
generator, so its context
is its own and closing it frees it; turns of different sessions run one at a
time, and nothing is replayed. **Cost:** a generator allocates its whole KV
cache at its first turn, `maxTokens` × the cache size per token (2 × layers ×
KV heads × head size × dtype size; **0.75 MiB** for Phi-3.5-mini int4, which the
figures below are for), resident from then
on (Phi-3.5-mini int4 on Linux CPU: 771 MiB at 1024, 1539 at 2048, 3077 at
4096). On Windows closing a session gives the whole amount back (commit
-383 MiB at 512, -768 MiB at 1024). On Linux the process's RSS did not go down
at 512, 1024 and 2048 (it did at 4096), so there budget the peak, not the
count of open sessions. Opening more than `maxConcurrentSessions` throws a
`StateError`; unset, that is **2 on Android and iOS and unlimited on desktop**.
An unset cap cannot mean "unlimited" on a phone: pass a larger
`maxConcurrentSessions` to allow more. Sampling
follows the model's `genai_config.json` (greedy unless it sets `do_sample`);
the `temperature`, `topK`, `topP` and `randomSeed` you pass override it, and
`temperature: 0` or `topK: 1` keeps decoding greedy. Natively, a temperature
or `topP` without `topK` over a config with `top_k: 1` also gets a top-k (the
family's, else 40), so it samples. On web the seed is not applied yet and
`topP` is ignored (Transformers.js samples with top-k only); each is said once
when set. Models install as `ModelFileType.onnx` and use ORT-GenAI's own chat
template (`OgaTokenizerApplyChatTemplate`) — the engine never builds turn
markers itself.

**Response formats.** `openSession` / `openChat(responseFormat:)` are enforced
by ORT-GenAI's guidance (llguidance): the session's JSON schema is set on its
own generator, so every complete reply is a value of the format, and core
checks each one. The whole `ResponseFormat.dialect` is enforced on macOS arm64, Linux x64 and
Windows x64, for a model directory with a `tokenizer.json` (guidance reads it).
Windows ARM64 and Android arm64 (this repository's ORT-GenAI build, with
guidance since `native-onnx-genai-v0.20.0-b`) also ship guidance, and each is
enabled once its run has passed; until then it refuses a format, saying so.
iOS (Microsoft's build) and the web have no guidance and refuse it with
`ResponseFormatUnsupportedException`; read
`model.structuredOutputSupport` first.

**After a turn that does not end on its own**, the session stays usable with
its history, and a turn that streamed text stays in the model's context
exactly as core's `InferenceChat` keeps it in the chat. The worker settles the
turn before it serves the next one:
- **A stop and a guided turn at `maxOutputTokens`** keep the exchange: the
  prompt and the reply as far as the user saw it stay in the context, closed
  with the model's end-of-turn token, as if the reply had ended there
  (LiteRT-LM does the same). A stop before any text keeps nothing, as core's
  chat takes it back; a guided turn at its cap keeps its prompt even then.
- **A window filled during decode** has no room for that token and keeps the
  turn as it is. The window is then full, so **a session used directly refuses
  every later prompt** with `ContextLimitException`: close it and open a new
  one, or use `InferenceChat`, which rebuilds its session from its history.
- **A failure** and **a close** are rewound to where the generator was before
  the turn (`OgaGenerator_RewindTo`): the earlier turns stay, this one goes.
- An unguided turn at its cap is kept and continued, as before.

A guided session's grammar starts again after each of these. A prompt that
does not fit is refused and leaves the conversation as it was: on a plain and a
structured session alike the reply fails with core's `ContextLimitException`
and the turn ends `TurnEnd.contextLimit`, the signal for an input that was
refused.

Measured on Phi-3.5-mini (macOS, greedy):
- After a guided turn cut at its cap (a title, `{"answer": "Whispersings`),
  asked which title it had started, the model answers from a context that
  holds that turn — "Tempest's Symphony: Ode to the Storm's Fury and Grace",
  where the same conversation written in as text gives "…Odes to…", and the
  turn dropped gives an unrelated title.
- A story that fills the window ends `contextLimit`; the next question is
  refused with `ContextLimitException`, and again when asked twice.
- After a stop, asked for the story's first words, the model quotes the
  partial reply (`"Once upon"`), the same as from the conversation written as
  text with the partial reply in it; with the turn dropped it has no story to
  quote.
- Longer continuations of those two contexts can drift apart: ORT-GenAI never
  computes a finished turn's end token, and the chat template writes a newline
  after it, so they are not token-identical.

A model ORT-GenAI cannot rewind (phi3v, whisper, LFM2, decoder pipelines) gets
its context rebuilt from the session's own conversation text instead, at the
cost of a full prefill, with one printed warning per model.

### Images and audio

Native. Load with `supportImage: true` and/or `supportAudio: true` and send
`Message.withImage`, `Message.withImages` or `Message.withAudio`, as with a
`.litertlm` model:

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096, supportImage: true);
final chat = await model.openChat();
await chat.addQuery(
  Message.withImage(text: 'What is on the sign?', imageBytes: jpeg, isUser: true),
);
```

- **The folder decides**, as a `.litertlm` bundle does. Images go to an
  `lfm2_vl` or `gemma4` folder (`genai_config.json` `model.type`) with a
  vision encoder (`model.vision`), audio to a `gemma4` folder with a speech
  encoder (`model.speech`). Any other folder loads as text:
  `activeVisionBackend`/`activeAudioBackend` are null and a message with
  that medium is an `UnsupportedError`. On the web every message with media
  is.
- **Limits.** Images JPEG or PNG, audio WAV, MP3 or FLAC; at most
  `maxNumImages` (default 1) images a turn; one image in the context at a
  time on a folder whose vision encoder takes one (InternVL3) and on a
  Gemma 4 one on the GPU (below): another is taken in a new session, after
  `clearHistory()`, or once the chat has trimmed the first one's exchange
  out of the context; video refused; text
  holding the processor's media marker (`<image>`, `<|image|>`,
  `<|audio|>`, ...) refused. Bytes ORT-GenAI then fails to decode, like a
  second Gemma 4 clip in a conversation, are an `ArgumentError` on
  `message`.
- **Cost.** ORT-GenAI takes media only in a generator's first inputs, so a
  turn that brings an image or a clip prefills the whole conversation
  again, every earlier image and clip included. A text turn is appended.
- **Gemma 4 on the GPU holds one image in the context at a time** (ORT-GenAI 0.20.0,
  macOS, 2026-12-28, `justinchuby/gemma-4-e2b-it-onnx`). The published
  `f16/webgpu` export does not load: ORT refuses its graph capture. With
  graph capture off it answers one image and a clip, but a second image
  failed in ORT's WebGPU vision encoder (`Reshape_node_1734`), in the same
  message or on a later turn, since a media turn resends the conversation;
  it failed for the same image sent twice too, and once a second such turn
  aborted the process. So a `gemma4` folder whose vision encoder runs on
  the GPU refuses an image while its context holds one, with an
  `UnsupportedError` before it reaches ORT, whatever `maxNumImages` says.
  For several images load a CPU export on the CPU (`preferredBackend:
  PreferredBackend.cpu`, since an unset load may try WebGPU first on macOS; a
  folder whose vision encoder runs on the CPU):
  `Q4_K_M/default` answered two images in one message and one on a later
  turn. SmolVLM2's
  WebGPU export takes two images.
- **Encoders** run where their `genai_config.json` section says, else where
  the decoder runs: ORT-GenAI 0.20.0 sets only the decoder's providers. An
  explicit `preferredVisionBackend`/`preferredAudioBackend` that differs is
  an `UnsupportedError` before any load. A GPU load runs each encoder once,
  so an encoder the GPU cannot run falls back at load.

Run on 2026-12-27 with litetune exports, ORT-GenAI 0.20.0:

- macOS arm64, CPU and WebGPU: images with SmolVLM2-500M and InternVL3-1B
  (both `lfm2_vl` folders); on the CPU, audio with a Gemma 4 E2B test export.
- Linux x64, Windows x64, Android arm64 (Galaxy S24) and the iOS simulator,
  CPU: images with SmolVLM2-500M, audio with the Gemma 4 test export.

That Gemma 4 export has random weights: its replies equal Python
onnxruntime-genai's, which shows the path, not answer quality.

Run on 2026-12-28 on macOS arm64 with a real Gemma 4 E2B,
`justinchuby/gemma-4-e2b-it-onnx`:

- CPU (`Q4_K_M/default`): it reads the sign, names the circle, describes two
  images in one message and transcribes a clip word for word. ORT-GenAI
  refused to rewind its stopped turn ("Requested length of rewind is greater
  than the current length"), so the turn after it rebuilt the context from
  the conversation.
- WebGPU (`f16/webgpu`, with `enableGraphCapture` set to `"0"` in its
  `genai_config.json`): one image and a clip answer right; a
  second image is refused (above).

Not run: an LFM2-VL model itself (no ORT-GenAI export of one is published),
an iPhone, Windows ARM64.

### What a turn reports

After a turn, `chat.lastTurnEnd` and `chat.lastTurnMetrics` hold how it ended
and its numbers, and `contextTokens()` the length of the context. For a chat
that calls tools they describe the last round.

| | Native (ORT-GenAI) | Web (Transformers.js) |
|---|---|---|
| `lastTurnEnd` | exact | exact; null for a turn cut at its cap when neither `generation_config.json` nor `config.json` names an end token |
| `inputTokens` | the turn's rendered prompt; a first turn and a replay count the instruction and the history | null |
| `outputTokens` | every token generated, the end token included | the same |
| `timeToFirstToken` | from the send to the first text, a wait for another session's turn included | the same, to the first token |
| `tokensPerSecond` | the tokens after the first over the time they took; null for one token | the same |
| `contextTokens()` | what the session's generator holds; 0 before the first turn; null when the next turn has to rebuild it; the call waits for any running turn of the model | null: nothing is kept between calls |

A failed turn has neither; a stopped or closed one has its end and no numbers.
Natively a prompt that does not fit ends `contextLimit`, without numbers.

`repetitionPenalty` on `openSession` / `openChat` is the runtime's own
`repetition_penalty`, applied to every token already in the sequence, the
prompt included; unset keeps the model's config value. `chat.clone()` works on
the web, where a session is its history. Refused with `UnsupportedError`:
`chat.clone()` natively (ORT-GenAI copies no generator), and on both
`thinkingTokenBudget`, `visualTokenBudget`, video, and `toolChoice` or
`allowedTools` for one message.

### Backends: CPU and WebGPU

`preferredBackend` picks the model's ONNX Runtime execution provider, in
LiteRT-LM's order: the requested backend first, then gpu, then cpu. With
none requested, the first is what the model's `genai_config.json` declares
(its decoder's first execution provider: `webgpu`, `cuda` or `dml` → gpu,
`qnn` → npu, `cpu` → cpu), and a CPU export, which declares none, is tried on
the GPU first, as a generic `.litertlm` is. Every attempt sets its own
providers; the config's are never one. With no backend requested, a backend
this host cannot run (npu anywhere, gpu on Android, Linux, Windows and iOS) is left
out without a notice, as LiteRT-LM says "requested, but …" only for an
explicit request: there an unset load runs on the CPU, also with
`backendFallback: false`. An explicit `gpu` there keeps its warning and falls
back to the CPU, or is refused with `backendFallback: false`. A config
that declares `cpu` gives cpu, then gpu (LiteRT-LM's `cpu` is the CPU alone;
the model builder's configs declare no `cpu`).

A folder whose vision, speech or embedding section declares a provider other
than the CPU (litetune's `webgpu-*` folders) is never tried on the CPU, text
loads included: ORT-GenAI 0.20.0 creates those sessions with their own
providers whatever the decoder's are, so the model would run partly on the
GPU while reporting cpu. Load the `cpu-*` folder for the CPU.

On macOS an unset load of a CPU export therefore tries WebGPU first. That is
not always faster: Qwen2.5-0.5B int4's CPU export decoded at 286–348 tok/s on
WebGPU against 392 on the CPU (M5 Pro). A CPU export WebGPU refuses at create
(gemma-3-270m: GroupQueryAttention with a sliding window) pays a failed
WebGPU load and prints one `[flutter_edge_ai] WARNING` line on every unset
load; pass `PreferredBackend.cpu` for such a model.

What no backend can fix is refused at load, not fallen back from: a
`maxTokens` above `genai_config.json`'s `model.context_length` is an
`ArgumentError` before any load (ORT-GenAI refuses that window at every
turn), a `maxTokens` too small for even a one-word turn is an
`ArgumentError` too, and a model no turn could run on (no chat template) is
an `UnsupportedError` — Errors, not `BackendInitException` — both found at
the first attempt by rendering and encoding the probe prompt, which every
load does without running the model. A base whose adapter inputs have no
zero defaults is an `UnsupportedError` before any load too (see
[LoRA adapters](#lora-adapters)).

| `preferredBackend` | macOS arm64 | Android arm64, Linux, Windows, iOS |
|---|---|---|
| unset | the backend the model's `genai_config.json` declares, then WebGPU, then CPU; a CPU export: WebGPU, then CPU | CPU, no warning |
| `cpu` | CPU | CPU |
| `gpu` | WebGPU (Metal), then CPU | CPU, with a warning |
| `npu` | WebGPU, then CPU, with a warning | CPU, with a warning |

WebGPU is built into the ONNX Runtime this package bundles for macOS arm64 and
Android arm64 (Dawn over Metal and over Vulkan), and is used on macOS only.
**On Android it is off** until a GPU is measured stable and faster than the
CPU (`onnxWebGpuMeasuredAndroid`, keyed by GPU family, empty): on Google's
Developer Device Platform (2026-12-09, ONNX Runtime 1.32.0, Qwen2.5-0.5B-Instruct
int4) a Galaxy S24 (Adreno 750, driver 0744.18, Android 14) loaded the model on
WebGPU and then, at the first 36-token turn, crashed in the driver's shader
compiler (`libllvm-qgl.so`, a SIGSEGV on a Dawn pipeline-compile thread that
kills the app and that no Dart code can catch) on ONNX Runtime's
Qualcomm-only shaders; a Pixel 8a (Mali-G715) ran it but decoded at
23–26 tok/s against 74–98 on its CPU. So on Android an explicit `gpu` says why
and runs on the CPU, `backendFallback: false` refuses it, and an unset load
runs on the CPU with no notice. The Linux and Windows builds
have no GPU execution provider. The iOS build has CoreML and XNNPACK, which
this package does not use: CoreML runs none of the contrib operators an
ORT-GenAI model is made of, and ORT-GenAI reports no device for it. No build
has an NPU provider. A load on a backend that fails (or
has no provider here) is tried on the next, through core's
`initializeWithBackendFallback`: each skipped backend and each failed
attempt is said in a `[flutter_edge_ai] WARNING: [OnnxEngine] …` line, also
in release builds (a failed attempt with `backendFallback: false` too, before
the exception). A backend with no provider here is skipped, not a failed
attempt, as LiteRT-LM skips an accelerator it does not have; requested
alone (`backendFallback: false`) it is the load's one failed attempt.
Every GPU load (WebGPU) first runs the model on a probe: a user message rendered through
the model's own chat template, as a turn is, and grown to at least 32 tokens
(or as many as a smaller context window holds: no turn there is longer)
(ONNX Runtime's WebGPU provider compiles each shader at its first dispatch,
and the prompt length picks the shader: a tiled MatMulNBits from 4 tokens,
the dense flash-attention prefill from 32), prefilled, then one decode step
over the KV cache it wrote (skipped, with a warning, when the first token
already ends the reply) — so a model a provider creates
but cannot run at all (on WebGPU, an operator the GPU lacks, such as
GatherBlockQuantized without shader-f16) fails at load and falls back,
instead of failing every turn. A CPU load of a CPU export runs no probe (it
exists for GPU drivers and shaders), the CPU fallback after a failed GPU
attempt included; a CPU load of a model whose config declares an
accelerator (a WebGPU export on the CPU) is probed, as the CPU may lack a
kernel it uses (gemma-3-270m's WebGPU export loads on the CPU, then fails at
its first prefill: "GroupQueryAttention (CPU): q_norm_weight / k_norm_weight
inputs are not supported", now at load). A WebGPU
load's time includes that prefill and one decode step: on an M5 Pro about
0.5–1.2 s for Qwen2.5-0.5B int4, measured on a busy machine (2026-12-09).
Prompts of 128 tokens or more select one more MatMulNBits kernel on Qualcomm
GPUs, which the probe does not reach. A device that runs the model but computes wrong values is not
caught. A failed attempt's model is freed
before the next loads, and a release that fails ends the fallback. When every backend fails, or with
`OnnxEngine(backendFallback: false)` after its one attempt, the load throws
core's `BackendInitException` (from `flutter_edge_ai.dart`) with ORT-GenAI's
own reason; a backend with no provider here is in it only when it was the
request alone, refused without loading anything. A Dart error that is no backend's failure is
released and rethrown as it is.

`activeBackend` is the device ORT-GenAI reports for the loaded model
(`OgaModelGetDeviceType`): `gpu` for WebGPU, `cpu` for the CPU, `null` when
the runtime cannot say (with a warning). With `backendFallback: false` a
load whose device ORT-GenAI reports as another or cannot name is refused.
It is never the request echoed back. The client the engine drives, `GenAiClient` (exported natively; `GenAiFfiClient` is the bundled one), selects providers with `loadWithProviders(dir, providers: …)` (null: the config's, empty: CPU, else exactly these) and reports `deviceType`; a client of your own implements both. `gpu` means the WebGPU provider runs the
model; ONNX Runtime may still place operators WebGPU lacks on the CPU.
Clearing or replacing providers applies to the decoder's session: a
multimodal or pipeline model whose other sessions name their own providers
keeps those. A failed attempt's model is freed before the next attempt loads.
On the web `backendFallback` applies to a requested backend: see below.

`activationDataType` has no effect on ONNX models, natively or on the web: a
model runs in the precision it was exported in. Setting it prints one
`[flutter_edge_ai] WARNING` line, the first time a model is created with it.

Whether a model runs on WebGPU depends on the model. On an M5 Pro (macOS,
WebGPU over Metal): Qwen2.5-0.5B-Instruct int4 runs on WebGPU both as a
`-e webgpu` and as a `-e cpu` export of ORT-GenAI's model builder; a
gemma-3-270m-it int4 `-e cpu` export does not load there (its
GroupQueryAttention uses a sliding-window cache the WebGPU kernel does not
implement) and falls back to the CPU. A small model is not necessarily faster
on the GPU: in one run that Qwen 0.5B decoded at 363–381 tok/s on the CPU and
296–348 on WebGPU; a separate run of its CPU export gave the 392 against
286–348 above. On Android WebGPU is off (above).

On web `activeBackend` is `null` until the first `openSession` loads the
Transformers.js pipeline, then `gpu` (WebGPU) or `cpu` (WASM). The native
rule holds there — `gpu` is WebGPU, `cpu` WebAssembly, `npu` is skipped (a
browser has none), and no backend is gpu (the web reads no
`genai_config.json`); with the fallback npu → gpu → cpu, each move printed,
and with `backendFallback: false` one attempt whose failure is a
`BackendInitException`, thrown by the first call that loads the pipeline
(`openSession`, `openChat` or `createSession`). The web arm runs no load probe, as the LiteRT-LM web engine runs
none: Transformers.js loads the model without generating, so a model that
loads on WebGPU but cannot run there fails at its first turn, every turn,
and does not fall back to WASM. Pin `PreferredBackend.cpu` for such a model.

### Model layout: a directory, not a file

An ORT-GenAI model is a **directory**, not a single file:

```
my-model/
├── genai_config.json
├── model.onnx (+ model.onnx_data for the external-weights case)
└── tokenizer files (tokenizer.json, tokenizer_config.json, …)
```

`OnnxEngine.createModel` takes that directory's `genai_config.json` and loads
the **parent directory** as the model. There are two ways to get the directory
onto the device.

**From a Hugging Face repo (one call).** `OnnxHuggingFaceResolver` lists the
repo's file tree, picks an execution-provider folder, and installs every file
in it into a per-model subdirectory — so `fromHuggingFace(repo)` downloads the
whole ORT-GenAI bundle. The resolver rides on `OnnxEngine` via
`HuggingFaceResolverSource`, so registering the engine is enough:

```dart
await FlutterEdgeAi.initialize(inferenceEngines: [OnnxEngine()]);

final install = await FlutterEdgeAi.installModel(
  // ONNX repos declare no model family — the caller's modelType is used as-is.
  modelType: ModelType.general,
  fileType: ModelFileType.onnx, // selects the ONNX resolver
).fromHuggingFace('microsoft/Phi-3.5-mini-instruct-onnx').install();
```

A repo that ships several EP variants (`cpu_and_mobile/…`, `cuda/…`,
`webgpu/…`) resolves to a **CPU/mobile** folder. To install its GPU export,
pass the backend (core 2.9.0):

```dart
final install = await FlutterEdgeAi.installModel(
  modelType: ModelType.general,
  fileType: ModelFileType.onnx,
).fromHuggingFace(repo, preferredBackend: PreferredBackend.gpu).install();
```

On macOS the resolver then picks a `*webgpu*` folder, else a
generic `gpu/…` one, else the CPU one. `install.runtime?.preferredBackend` is
the backend the installed folder is built for (gpu, cpu, or null for a
foreign provider's export or an unlabeled folder, whose config decides). When the hint cannot be honoured (a host with no
GPU provider, a repo with no GPU folder, `npu`) the CPU/mobile folder is
installed and `install.notes` says why; on Android, where WebGPU is off, a
`gpu` hint installs the CPU/mobile folder with that note. An explicit
`OnnxHuggingFaceResolver(variant: …)` still pins a folder and wins over the
hint. A folder built for a provider no build of this package uses
(CUDA, DirectML, TensorRT, CoreML, QNN, OpenVINO) is never picked over
another, and when it is all a repo has it is flagged in `install.notes`, which
records the chosen folder either way; so is a GPU folder on a platform with no
GPU provider.

**From a local directory.** If you ship the bundle yourself (an asset, or a
directory you pre-populate), point `fromFile` at its `genai_config.json`:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.general,
  fileType: ModelFileType.onnx,
).fromFile('/path/to/my-model/genai_config.json').install();
```

Either way, pointing `modelPath` at a directory missing `genai_config.json`
fails loudly with a `StateError` naming the gap, rather than a confusing native
error.

### `ORT_LIB_PATH` — you don't need to configure anything

ORT-GenAI resolves the plain ONNX Runtime library at its own native
`InitApi()` time via a **bare-name `dlopen("libonnxruntime.dylib")`**, with a
`dladdr`-based "look next to my own binary" fallback. Under Flutter's Native
Assets `.framework` wrapping, `onnxruntime` and `onnxruntime-genai` land in
two *separate* `.framework` bundles, so that fallback can't find it. Before
opening the GenAI library, `GenAiFfiClient` `dladdr`-resolves the already-open
ORT library's real on-disk path and exports it as the `ORT_LIB_PATH`
environment variable — GenAI's own sanctioned override, checked first inside
`InitApi()`. This needs no Podfile step, no packaging change, no app-level
configuration; it just works.

For host tests / local dev, `FLUTTER_GEMMA_ORT_GENAI_LIBS` (a directory
containing both platform-default-named dylibs) bypasses the CodeAsset bundle
entirely — see `test/onnx_generation_host_smoke_test.dart`.

### Telemetry is off, and the Windows runtime

ORT-GenAI ships Microsoft's usage telemetry on every native host since 0.17.0,
and ONNX Runtime's official builds do since 1.28 on Linux, macOS, Android and
iOS, on by default (ORT-GenAI 0.14.0 and ONNX Runtime 1.27.0 had none).
`GenAiFfiClient` and the embedding client set `ORT_DISABLE_TELEMETRY=1` in the
process before they open their library, and keep a value your app already
set; to turn it on, set `ORT_DISABLE_TELEMETRY=0` before the first model loads.

The ORT-GenAI Windows DLLs import `MSVCP140_ATOMIC_WAIT.dll`, which the Visual C++
2015-2022 redistributable provides. An app that ships the CRT app-local has to
include that file too.

### On web (Transformers.js)

On Web, `OnnxEngine` doesn't drive native ORT-GenAI at all — it runs the model
through [Transformers.js](https://huggingface.co/docs/transformers.js) v4 in
the browser. The model identity is a **Hugging Face repo id**
(e.g. `onnx-community/Qwen2.5-0.5B-Instruct`), not a directory, and install is
**fileless**: `ModelFileType.onnx` just marks the repo id active — core never
downloads model bytes — and Transformers.js fetches and caches the repo
itself the first time you run inference. Each call runs a stateless
`pipeline()` and resends the full chat history (Transformers.js has no
persistent session), formatted with the model's own `chat_template`.
`PreferredBackend.cpu` is WASM and `gpu` WebGPU, with the order, fallback
and `backendFallback` of the native arm; unset is gpu: WebGPU first, then
WASM. Text only: a message with an image or audio is an
`UnsupportedError` on the web, and so is `loraPath` when a session opens. `openSession` /
`openChat` sessions each keep their own history on the one pipeline, and
their turns run one at a time. An open session holds no KV
cache, only its history, so `maxConcurrentSessions` is unlimited unless you
set it. See [Web setup](#web-setup) for the required `web/index.html` shim.

### LoRA adapters

A session's `loraPath` (`createSession`, `openSession`, `openChat`) loads an
ORT-GenAI LoRA adapter on native hosts. Two files are needed, both made for the
same base model:

- **A base exported with LoRA inputs**: an ORT-GenAI model directory whose
  `model.onnx` takes every LoRA matrix as a graph input (named as the model
  builder names them, e.g. `model.layers.0.attn.q_proj.lora_A.MatMul.weight`),
  each of which **must** have a zero default value, so the base also runs
  without an adapter.
  In an int4/int8 export the LoRA MatMuls must stay unquantized.
- **An `.onnx_adapter`** with exactly those inputs, written with onnxruntime's
  `AdapterFormat`.

This package does not make these files. [litetune](https://litetune.dev)'s
`convert onnx` exports ORT-GenAI folders from whole checkpoints: it writes
neither LoRA inputs nor `.onnx_adapter` files. Microsoft's route is Olive
(`olive convert-adapters`, `olive generate-adapter`); its `ExtractAdapters`
pass writes zero defaults of rank 0 for float LoRA inputs, not for DoRA
magnitude or quantized scale and zero-point inputs. The model builder's `adapter_path`
only bakes a LoRA into the weights.

```dart
final pirate = await model.openSession(
  loraPath: '/path/to/pirate.onnx_adapter',
);
final plain = await model.openSession(); // the base, beside it
```

- `loraPath` is a file path: on Android and iOS a file in the app's storage
  (for example under `getApplicationDocumentsDirectory()`), not a Flutter
  asset key or a `content://` URI.
- Each path is loaded once per model and checked with one token through a
  generator that has it active. That generator is as large as a session's
  (`maxTokens`), so for that moment it costs one session's KV cache (see the
  cost above); it is freed before the session's own generator is created.
  Then the adapter is set on every generator the session creates, and stays
  the session's for its lifetime. It is unloaded when the last session using
  it is closed, so a legacy `createSession` that closes the previous session
  with the same adapter loads and checks it again, unless another session
  still holds it. Other sessions of the
  model may use another adapter, or none.
- Opening a session with an adapter waits for a turn another session is
  running, as `sizeInTokens` does: the model serves one call at a time.
- Errors, all `ArgumentError` on `loraPath`:
  - a path that does not end in `.onnx_adapter`, or has no file: checked
    first, so on the legacy `createSession` lane it does not cost the live
    session;
  - a file ORT-GenAI cannot read as an adapter;
  - an adapter that does not fit the base: names, dtype or shapes of its LoRA
    inputs, a base without LoRA inputs, or an adapter covering only some of
    the inputs at a rank the defaults do not share. This is found when the
    session opens; ORT-GenAI itself would take the adapter and fail at the
    first turn.
  Any other failure of the load or the check (out of memory, say) keeps its
  own error.
- A base whose adapter inputs (LoRA, DoRA, LoHa) have no default values is
  refused when it loads, on every backend, before any is tried, with an
  `UnsupportedError` naming the input. Adapter inputs are those whose names contain `lora_`,
  `dora_` or `hada_` (LoRA, and Olive's DoRA and LoHa). The decoder graph's
  input and initializer names are read from each decoder file named in
  `genai_config.json` (names only: tensor bytes are skipped and external data
  is never opened; an ORT-format `.ort` decoder is not read). Measured on
  macOS with the files cached: Phi-3.5-mini int4 (49 MiB `model.onnx`,
  weights in external data) 0.28 MB read in 6-7 ms; gemma-3-270m with all
  weights inline (1.1 GB `model.onnx`) 2.1 MB read in 2-28 ms over four runs.
- Because of that read, a decoder file (not `.ort`) whose graph cannot be read
  (truncated, not ONNX) is a `StateError` naming the file at load, for every
  ONNX model, LoRA or not.
- Measured on macOS arm64 CPU with gemma-3-270m-it and a 15.2 MB rank-16
  adapter, fp32 and int4 bases:
  - Opening a session that loads the adapter took 35–86 ms (fp32) and 9 ms
    (int4); opening one whose adapter is already loaded took 0 ms.
  - Decode speed with and without the adapter was the same.
  - On WebGPU (Metal; the client loaded with the WebGPU provider, as
    `preferredBackend: gpu` does, without the engine's fallback), with a
    Qwen2.5-0.5B-Instruct
    int4 WebGPU export whose LoRA inputs are fp16 (rank-16 adapter, 17.6 MB):
    the adapter's answer and the base's answer side by side, 74–80 tok/s
    with the adapter and 87–90 tok/s without. gemma-3-270m CPU exports do
    not load on WebGPU (its sliding-window attention), with or without LoRA.
  - The adapter's LoRA inputs must have the base's dtype: an fp32 adapter on
    an fp16 base is refused at open.
  - Not run on Linux, Windows, Android or iOS.
- On the web (Transformers.js) `loraPath` throws `UnsupportedError`.

## Embeddings — `OnnxEmbeddingBackend`

A plain ONNX Runtime forward pass (no ORT-GenAI, no text generation) over one
`.onnx`/`.ort` embedding model file and its tokenizer — not a directory, unlike
the generation arm. One factory handles both:

- **WordPiece / BERT-style** models (e.g. all-MiniLM-L6-v2) — `tokenLevel`
  output contract, mean-pooled + normalized client-side.
- **SentencePiece** models (e.g. EmbeddingGemma-300M-ONNX) — `pooledFinal`
  output contract (the model's own `sentence_embedding` output).

The output contract and mask/`token_type_ids` requirements are discovered
from the session's actual graph once it opens — no per-model configuration
needed. Priority 10 (above `LiteRtEmbeddingBackend`'s catch-all priority 0),
so registering both and installing an `.onnx`/`.ort` model (any letter case)
routes here.

Limits:

- **Text only.** `getActiveEmbedder(supportImage: true)` or
  `supportAudio: true` fails with `EmbeddingLoadException`.
- **Input length.** `maxInputTokens` is the graph's static sequence length, or
  null for a dynamic-shape graph. A static graph is padded, never truncated: a
  longer input — task prefix and special tokens included — fails with
  `EmbeddingInputTooLongException`.
- **Task prefixes.** `embed(…, taskType:)` prefixes the text exactly as the
  LiteRT backend does; `TaskType.none` adds no prefix.

The pass itself is `OnnxEmbeddingPass` (with `OnnxEmbeddingConfig`), exported
on native for tests and device gates that drive it directly; apps get it
through `FlutterEdgeAi.getActiveEmbedder()`.

On native the embedder reports `activeBackend == cpu`: no execution provider is
appended, so plain ORT runs on CPU and `preferredBackend` is not applied (the
GPU path above is the inference arm's only). On web it is `null`.

For host tests / local dev, `FLUTTER_GEMMA_ORT_LIBRARY` overrides the
resolved ORT library path directly (mirrors the inference arm's
`FLUTTER_GEMMA_ORT_GENAI_LIBS`).

`OnnxEmbeddingBackend` also runs on **Web**, via
[onnxruntime-web](https://github.com/microsoft/onnxruntime) (WebGPU/WASM)
instead of the native FFI client. This release supports WordPiece/BERT-style
embedding models such as
[all-MiniLM-L6-v2](https://huggingface.co/sentence-transformers/all-MiniLM-L6-v2)
on Web; SentencePiece models such as
[EmbeddingGemma-300M-ONNX](https://huggingface.co/onnx-community/embeddinggemma-300m-ONNX)
are native-only. See [Web setup](#web-setup).

## Speech-to-text — `OnnxSttBackend`

Whisper as an ORT-GenAI folder (`genai_config.json` with `model.type`
`whisper`, the encoder and decoder `.onnx` files, `audio_processor_config.json`
and `tokenizer.json`), such as litetune's `stt` exports, transcribed through
core's speech-to-text role:

```dart
await FlutterEdgeAi.initialize(
  sttBackends: [OnnxSttBackend(), LiteRtSttBackend()],
);
await FlutterEdgeAi.installStt()
    .modelFromFile('$folder/genai_config.json')
    .tokenizerFromFile('$folder/tokenizer.json')
    .ofType(SttModelType.whisper)
    .install();
final stt = await FlutterEdgeAi.getActiveStt(language: 'sw');
final text = await stt.transcribe(pcm16kMono);
```

The backend claims a Whisper spec whose model file is `genai_config.json`, at
priority 10, above `LiteRtSttBackend` (flutter_edge_ai_speech), which claims
every spec. Without it registered, LiteRT refuses such a folder by name.

- **Decoding** is the one flutter_edge_ai_speech runs over LiteRT: greedy, the
  prompt `<|startoftranscript|><|lang|><|transcribe|><|notimestamps|>`, no
  token above `<|endoftext|>`, no leading space or end at the first step, at
  most 128 tokens with the prompt; a transcript that reaches them is cut
  there, said once per recognizer with a WARNING, and a character the cut
  splits becomes U+FFFD, as on LiteRT. A clip is cut to its first 30 s and
  never padded (ORT-GenAI's audio processor pads; padding it in Dart changed
  6 of 40 transcripts). Scores with a NaN or +infinity, or -infinity on
  every token, fail the transcription with `StateError` instead of
  returning a made-up transcript.
- **Language**: the `language` setter refuses a code that is not bare
  lowercase (`de`, `yue`; never `de-DE`); a well-formed code the tokenizer
  lacks fails that `transcribe` call with `ArgumentError`. An English-only
  (`.en`) checkpoint, whose tokenizer gives `<|startoftranscript|>` an id
  other than 50258, is refused at load with `UnsupportedError`, before the
  load probe, and no other backend is tried.
- **Backends**: the folder's own. A `cpu-*` export runs on the CPU, a
  `webgpu-*` export on WebGPU, where a load also runs a two-token transcription
  of a test clip, so a GPU that cannot run the model fails at load. ORT-GenAI
  0.20 sets the decoder's providers only, so an export never moves between
  backends: `gpu` on a CPU export whose encoder declares the CPU (an empty
  provider list, as litetune writes) runs the CPU (refused with
  `backendFallback: false`), `cpu` on a WebGPU export is refused, and a folder
  whose encoder and decoder declare different providers is refused. An
  encoder with no `session_options` follows the decoder, so on macOS a CPU
  folder whose encoder declares none is tried on WebGPU first for `gpu`, and
  for an unset backend when its decoder names no provider either, and the load
  probe decides. Linux and Android run CPU
  exports only: unset is the CPU, and so is `gpu`, with a warning (refused with
  `backendFallback: false`).
- **Hosts**: macOS arm64 (CPU and WebGPU), where 40 Swahili clips gave the
  transcripts of Python onnxruntime-genai with litetune's decode, token for
  token, for fp32, int8 and int4 exports on both; Linux x64 and Android arm64
  (CPU), where 20 English clips gave the transcripts of Python
  onnxruntime-genai with the same decode for `openai/whisper-tiny` exported
  by ORT-GenAI 0.20.0's builder (Linux: fp32, int8 and int4; Android: fp32,
  on a Snapdragon 712). An int8 or int4 export can differ by a word between
  CPUs: on the Snapdragon 712 each differed from Linux x64 on one of the 20
  clips, at a near-tie between two tokens, while fp32 gave the same 20
  transcripts there, on Linux x64 and in Python on an Apple arm64 CPU. Every
  other host is refused with `UnsupportedError` until it has been run; the web
  always is (onnxruntime-web has no ORT-GenAI).
- **Calls** run one at a time, in order. `close()` lets the running
  transcription finish and fails those still queued with `StateError`.

## What v1 does not do

- No video; no images or audio on the web.
- No LoRA on the web.
- `openSession` / `openChat` sessions are independent and must be closed by
  their caller (see Inference above).

## Web setup

Web needs a small `web/index.html` shim before `FlutterEdgeAi.initialize()`
runs — the same readiness-handshake pattern `flutter_edge_ai_litertlm` uses for
`@litert-lm/core`. Add the shim for whichever arm(s) you register:

```
<!-- Transformers.js v4 (OnnxEngine web generation). -->
<script type="module">
window.transformersReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@huggingface/transformers@4.3.1');
  window.transformers = m;
  return m;
})();
</script>

<!-- onnxruntime-web (OnnxEmbeddingBackend web embeddings). -->
<script type="module">
window.ortReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/ort.bundle.min.mjs');
  m.env.wasm.wasmPaths = 'https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/';
  window.ort = m;
  return m;
})();
</script>
```

Dart awaits `window.transformersReady` / `window.ortReady` before touching
either module's `dart:js_interop` bindings, so the shim must run before the
Flutter app boots (i.e. in `<head>`, ahead of `flutter_bootstrap.js`).

## See also

- [`flutter_edge_ai`](https://pub.dev/packages/flutter_edge_ai) — the core
  package this engine plugs into.
- [`flutter_edge_ai_litertlm`](https://pub.dev/packages/flutter_edge_ai_litertlm) —
  the LiteRT-LM equivalent, with broader platform support today; its
  `LiteRtEmbeddingBackend` is the LiteRT counterpart of `OnnxEmbeddingBackend`.
- [`flutter_edge_ai_embeddings`](https://pub.dev/packages/flutter_edge_ai_embeddings) —
  the tokenizers this package's embedding arm also needs (see [Register](#register)).
