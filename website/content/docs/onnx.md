---
title: ONNX Runtime
description: Run ONNX models on-device — text generation via ORT-GenAI and embeddings via plain ONNX Runtime — across five native platforms (dart:ffi) and the web (Transformers.js / onnxruntime-web), and Whisper speech-to-text on macOS.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

flutter_edge_ai's engines are **pluggable**: you register them in
`FlutterEdgeAi.initialize(...)`, and the registry picks one per model by its
declared `ModelFileType`. `flutter_edge_ai_onnx` adds three of them from the
[ONNX Runtime](https://onnxruntime.ai) family:

- **`OnnxEngine`** — text generation via **ORT-GenAI**.
- **`OnnxEmbeddingBackend`** — embeddings via **plain ONNX Runtime** (no
  generation).
- **`OnnxSttBackend`** — speech-to-text for Whisper ORT-GenAI folders, on macOS
  arm64, Linux x64 and Android arm64 so far: see
  [Speech-to-text](#speech-to-text--onnxsttbackend).

On **native** platforms they are pure `dart:ffi` — no JVM, no gRPC — and each
drives the native library from a long-lived worker isolate, so no FFI pointer
crosses an isolate boundary. On **Web** there is no FFI: generation runs through
Transformers.js and embeddings through onnxruntime-web, behind the same public
API; there is no speech-to-text there. Each can be registered on its own — they
don't depend on each other.

## Platforms

Native support is limited to these hosts:

| Platform | Runtime | `OnnxEngine` / `OnnxEmbeddingBackend` |
|----------|---------|----------------------------------------|
| macOS (Apple Silicon) | ORT-GenAI + ORT via `dart:ffi` | ✅ |
| Linux x64 | ORT-GenAI + ORT via `dart:ffi` | ✅ |
| Windows x64 | ORT-GenAI + ORT via `dart:ffi` | ✅ |
| Windows ARM64 | ORT-GenAI + ORT via `dart:ffi` | ✅ |
| Android (arm64) | ORT-GenAI + ORT via `dart:ffi` | ✅ |
| iOS (arm64) | ORT-GenAI + ORT via `dart:ffi` | ✅ |
| Web | Transformers.js + onnxruntime-web (WebGPU/WASM) | ✅ both arms |

> On an unsupported native host (macOS Intel, or any other native ABI)
> `OnnxEngine` politely declines and logs why, letting another registered engine
> take over. Android needs **`minSdk 24`** (ORT's AAR declares
> `minSdkVersion=24`, and the bundled ORT-GenAI is built for API 24; the build
> fails below it). The native library co-location — ORT loaded next to
> ORT-GenAI — is handled for you: the build hook bundles the two libraries side
> by side (on iOS ORT-GenAI's framework keeps its own ORT private, and
> embeddings use a separate `onnxruntime.framework`), and on macOS and Linux
> the package points ORT-GenAI at the bundled ORT at run time. You don't
> configure anything. On iOS the package needs a **15.1** deployment target:
> Microsoft compiles ONNX Runtime for iOS 15.1.

## Setup

Add the package and register whichever arm(s) you use at startup:

```
dependencies:
  flutter_edge_ai: ^2.9.7
  flutter_edge_ai_onnx: ^0.12.0         # ONNX Runtime engines
  flutter_edge_ai_embeddings: ^2.3.4   # tokenizers, for embeddings
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: [OnnxEngine()],            // text generation
  embeddingBackends: [OnnxEmbeddingBackend()], // embeddings
  embeddingTokenizers: [GemmaEmbeddingTokenizers()], // flutter_edge_ai_embeddings
);
```

## Install a model

ONNX models install with `fileType: ModelFileType.onnx`. What that means differs
by platform.

**Native — a directory, not a file.** An ORT-GenAI model is a **directory**:
`genai_config.json`, `model.onnx` (plus `model.onnx_data` for external weights),
and tokenizer files. `OnnxEngine` takes the tracked `genai_config.json`'s
**parent directory** as the model directory.

`fromHuggingFace(repo)` installs that whole directory for you: the ONNX resolver
(carried by `OnnxEngine`, so registering the engine is enough) lists the repo,
picks an execution-provider folder, and downloads every file in it. A repo with
several EP variants resolves to a **CPU/mobile** folder; pass
`preferredBackend: PreferredBackend.gpu` to install its WebGPU (or
generic GPU) export on macOS (on Android, where WebGPU is off, it installs
the CPU/mobile folder and says why):

```dart
final install = await FlutterEdgeAi.installModel(
  // ONNX repos declare no family — the caller's modelType is used as-is.
  modelType: ModelType.general,
  fileType: ModelFileType.onnx,
).fromHuggingFace(
  'microsoft/Phi-3.5-mini-instruct-onnx',
  preferredBackend: PreferredBackend.gpu,
).install();
```

`install.runtime?.preferredBackend` is the backend the installed folder is
built for. When the hint cannot be honoured (no GPU provider on the host, no
GPU folder in the repo), the CPU/mobile folder is installed and
`install.notes` says why. `OnnxHuggingFaceResolver(variant: …)` still pins a
folder and wins over the hint.

Or ship the bundle yourself and point `fromFile` at its `genai_config.json`:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.general,
  fileType: ModelFileType.onnx,
).fromFile('/path/to/my-model/genai_config.json').install();
```

**Web — fileless.** The model identity is a **Hugging Face repo id**;
Transformers.js resolves, fetches, and caches it the first time you run
inference. Install just marks the repo id active — core never downloads model
bytes:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.general,
  fileType: ModelFileType.onnx,
).fromNetwork('https://huggingface.co/onnx-community/Qwen2.5-0.5B-Instruct').install();
```

From here the code is identical to any other engine:

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
final session = await model.openSession();
await session.addQueryChunk(const Message(text: 'Hello!', isUser: true));
final response = await session.getResponse();
await session.close();
```

## Generation — `OnnxEngine`

Text, and natively images and audio for an LFM2-VL or Gemma 4 folder, audio for Gemma 4 only (see [Images and audio](#images-and-audio)); no video. LoRA adapters: see [below](#lora-adapters). `openSession` / `openChat` open independent sessions on the
same loaded model, natively and on Web. On Web each
keeps its own history on the one Transformers.js pipeline, holds no KV cache
and is not capped unless you set `maxConcurrentSessions`.
Natively each session has its own generator and so its own context; turns of different sessions run one at a time and nothing is
replayed. A generator allocates its whole KV cache at its first turn,
`maxTokens` × the cache size per token (2 × layers × KV heads × head size ×
dtype size; 0.75 MiB for Phi-3.5-mini int4, on Linux CPU 771 MiB at 1024, 3077
at 4096), so opening more than `maxConcurrentSessions` throws a `StateError`;
unset, that is 2 on Android and iOS and unlimited on desktop. Pass a larger
`maxConcurrentSessions` to allow more on a phone. Windows gives a closed
session's memory back; on Linux the process may keep it. Sampling
follows the model's own config (`genai_config.json` natively,
`generation_config.json` on Web), which is greedy unless it sets `do_sample`;
the `temperature`, `topK` and `topP` you pass override it, and `temperature: 0`
or `topK: 1` keeps decoding greedy. Natively, a temperature or `topP` without
`topK` over a config with `top_k: 1` also gets a top-k (the family's, else 40),
so it samples. On Web the seed is not applied and `topP` is ignored
(Transformers.js samples with top-k only); each is said once when set. Prompts use the model's own chat template
(ORT-GenAI's `OgaTokenizerApplyChatTemplate` natively; the model's
`chat_template` on Web) — the engine never builds turn markers itself.
On native, `preferredBackend` picks the inference model's execution provider:
`cpu` clears the providers of the model's `genai_config.json`, `gpu` runs it on
ONNX Runtime's WebGPU provider on macOS arm64 (Metal). On Android WebGPU is off:
`gpu` runs on the CPU with a warning, or is
refused with `backendFallback: false`. As in LiteRT-LM, the
requested backend is tried first, then gpu, then cpu; unset, the first is the
backend the model's `genai_config.json` declares (its decoder's first
execution provider), and a CPU export, which declares none, is tried on the
GPU first; a backend the host cannot run is left out of an unset load with
no notice (so Android, Linux, Windows and iOS run it on the CPU, also with
`backendFallback: false`). Every attempt sets its own providers. The Linux, Windows and iOS builds have no GPU provider this package
uses, and no build has an NPU one. A backend that fails, or has no provider
here, falls back npu → gpu → cpu with a `[flutter_edge_ai] WARNING` line, also
in release builds (a backend with no provider here is skipped, not a failed
attempt); every GPU load first prefills a probe of at least 32 tokens through
the model's chat template and runs one decode step, so a model the GPU cannot
run falls back at load (a CPU load is probed only when the config declares
an accelerator; a `maxTokens` above the config's `context_length`, a model
no turn could run on and a base whose adapter inputs have no zero defaults are
refused at load, not fallen back from); `OnnxEngine(backendFallback: false)` instead makes one
attempt and throws core's `BackendInitException`. `activeBackend` is the device
ORT-GenAI reports for the loaded model (`OgaModelGetDeviceType`), never the
request. Whether a model runs on WebGPU depends on the model: a Qwen2.5-0.5B int4
export does, a gemma-3-270m int4 CPU export is refused (sliding-window attention)
and falls back to the CPU.
Embeddings run on plain ORT with no provider appended, which is CPU, and the
embedder reports `cpu`.

On Web `gpu` is WebGPU and `cpu` WASM; `npu` is skipped, as a browser has
none, and unset is gpu. A backend falls back npu → gpu → cpu with a
`[flutter_edge_ai] WARNING` line, also in release builds, or with
`backendFallback: false` makes one attempt whose failure is a
`BackendInitException`, thrown by the first session call (`openSession`,
`openChat` or `createSession`: the pipeline loads then). Nothing runs the
model at load on Web (as with `.litertlm` there): a model that loads on WebGPU
but cannot run there fails at its first turn and does not fall back; pin
`cpu` for it. `activationDataType` has no effect on ONNX models anywhere: a model
runs in the precision it was exported in, and setting it prints one warning
the first time.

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

## LoRA adapters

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

This package does not make these files, and neither does
[litetune](https://litetune.dev): its `convert onnx` exports ORT-GenAI folders
without LoRA inputs. Microsoft's route is Olive (`olive convert-adapters`,
`olive generate-adapter`); its `ExtractAdapters` pass writes zero defaults for
float LoRA inputs, not for DoRA magnitude or quantized scale and zero-point
inputs. The model builder's `adapter_path` only bakes a LoRA into the weights.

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
  `genai_config.json` (names only; an ORT-format `.ort` decoder is not read).
- Because of that read, a decoder file (not `.ort`) whose graph cannot be read
  (truncated, not ONNX) is a `StateError` naming the file at load, for every
  ONNX model, LoRA or not.
- The adapter's LoRA inputs must have the base's dtype: an fp32 adapter on an fp16
  base is refused at open.
- An adapter does not change the decode speed on the CPU, and costs about 15% on
  WebGPU.
- On the web (Transformers.js) `loraPath` throws `UnsupportedError`.

## Structured JSON output

On native hosts `openSession(responseFormat: ...)` and
`openChat(responseFormat: ...)` constrain decoding to the format. It works on
macOS arm64, Windows x64 and Linux x64, and only when the model directory contains
`tokenizer.json`. Windows ARM64, Android, iOS and ONNX Web return a reason from
`structuredOutputSupport` and throw `ResponseFormatUnsupportedException` if a
format is requested.

```dart
final format = ResponseFormat.jsonSchema({
  'type': 'object',
  'properties': {'answer': {'type': 'string'}},
  'required': ['answer'],
  'additionalProperties': false,
});
final refusal = model.refusalFor(format);
if (refusal != null) throw refusal;
final session = await model.openSession(responseFormat: format);
try {
  // Use the structured session.
} finally {
  await session.close();
}
```

ONNX advertises the whole core dialect and delivers structured text
incrementally. Core validates the completed reply. A turn cut during generation
therefore emits any generated chunks and then throws
`IncompleteStructuredOutputException`; a normally completed non-matching value
throws `NonConformingStructuredOutputException`. A prompt that does not fit the
remaining context fails with `ContextLimitException` and is not kept.

## Embeddings — `OnnxEmbeddingBackend`

A plain ONNX Runtime forward pass over an `.onnx`/`.ort` embedding model. The
tokenizer provider you register (`GemmaEmbeddingTokenizers` from
`flutter_edge_ai_embeddings`) handles both tokenizer families, and the **output
dimension is model-dependent** (not a fixed 768):

- **WordPiece / BERT-style** models (e.g. all-MiniLM-L6-v2, 384-dim) —
  mean-pooled + normalized client-side.
- **SentencePiece** models (e.g. EmbeddingGemma-300M-ONNX) — the model's own
  pooled `sentence_embedding` output. **Native only** — on Web, embeddings are
  WordPiece/BERT-style only.

A SigLIP 2 `tokenizer.json` is a third convention the provider does **not**
select, and it is BPE — so it would otherwise be read as Gemma and return a
plausible but wrong vector. The provider refuses it instead, with a message
pointing at `loadSiglipSentencePieceEmbeddingTokenizer`, which you can wire into
your own `TokenEmbeddingPass` (from `package:flutter_edge_ai/engine.dart`) — see
[SigLIP 2 text tower](/docs/models#siglip-2-text-tower-onnx-manual-wiring) for
the profile and how to recognise a matching export.

The output contract and mask requirements are discovered from the session's
actual graph once it opens — no per-model configuration. It registers at
priority 10 (above `LiteRtEmbeddingBackend`'s catch-all priority 0), so with
both registered an `.onnx`/`.ort` model (any letter case) routes here. See
[Embeddings & RAG](/docs/embeddings-and-rag) for the shared embedding API.

ONNX embeddings are **text only** (`getActiveEmbedder(supportImage: true)`
throws `EmbeddingLoadException`). `maxInputTokens` is the graph's static
sequence length, or null for a dynamic-shape graph; a static graph is padded,
never truncated, so a longer input throws `EmbeddingInputTooLongException`.
The pass is `OnnxEmbeddingPass`.

## Speech-to-text — `OnnxSttBackend`

Transcribes with a Whisper exported as an ORT-GenAI folder, such as LiteTune's
`stt` exports: `genai_config.json` with `model.type` `whisper`, the encoder and
decoder `.onnx` files, `audio_processor_config.json` and `tokenizer.json`. The
folder is installed from disk by two of its files, and the rest is the
[speech API](/docs/speech#audio-format):

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';

await FlutterEdgeAi.initialize(sttBackends: const [OnnxSttBackend()]);
await FlutterEdgeAi.installStt()
    .modelFromFile('$folder/genai_config.json')
    .tokenizerFromFile('$folder/tokenizer.json')
    .ofType(SttModelType.whisper)
    .install();

final recognizer = await FlutterEdgeAi.getActiveStt(language: 'sw');
final transcript = await recognizer.transcribe(pcm); // 16 kHz mono 16-bit PCM
await recognizer.close();
```

- **macOS arm64** (CPU and WebGPU), **Linux x64** and **Android arm64** (CPU):
  the hosts it has been run on. Every other platform, the web included, is
  refused with `UnsupportedError`. An int8 or int4 export can differ by a word
  between CPUs: on a Snapdragon 712 each differed from Linux x64 on one of 20
  clips, at a near-tie between two tokens, while fp32 gave the same 20
  transcripts there, on Linux x64 and in Python on an Apple arm64 CPU.
- **Beside `LiteRtSttBackend`** register both, in any order: this backend claims
  a Whisper model whose file is `genai_config.json`, and LiteRT takes the rest.
- **The folder decides the backend.** LiteTune's CPU export runs on the CPU. Asking
  for the GPU there gives a warning and the CPU, or a failed load with
  `backendFallback: false`. Its WebGPU export runs on the GPU, on macOS only, and
  fails to load when you ask for the CPU. On macOS a CPU folder whose encoder has
  no `session_options` is tried on the GPU first when you ask for it, or when you
  ask for nothing and its decoder names no provider either.
- **One clip at a time, up to 30 seconds**; a longer one is cut to its first 30
  seconds. A transcript stops at 128 tokens, prompt included, with a warning in
  the log. There is no live transcription (`recognizer.streaming` is null).
- An English-only (`.en`) checkpoint is refused at load.

The package's
[README](https://pub.dev/packages/flutter_edge_ai_onnx) has the details of the
decoding and of each refusal.

## Web setup

Web needs a small `web/index.html` shim before `FlutterEdgeAi.initialize()` runs
(the same readiness-handshake pattern the other web arms use). Add the shim for
whichever arm(s) you register, in `<head>`, ahead of `flutter_bootstrap.js`:

```
<!-- Transformers.js v4 — OnnxEngine web generation. -->
<script type="module">
window.transformersReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@huggingface/transformers@4.3.1');
  window.transformers = m;
  return m;
})();
</script>

<!-- onnxruntime-web — OnnxEmbeddingBackend web embeddings. -->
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
either module, so the shim must run before the Flutter app boots.

## See also

- [Embeddings & RAG](/docs/embeddings-and-rag) — the shared embedding API this
  backend plugs into.
- [Models](/docs/models) — the full supported-model matrix.
- [Packages](/docs/packages) — every opt-in engine and backend, including
  `flutter_edge_ai_onnx`.

**Writing this with a coding assistant?** `dart run skills@ get --all` installs [`flutter-edge-ai-onnx`](/docs/package-skills), the skill that teaches it ORT-GenAI generation and ONNX embeddings, native and through Transformers.js.
