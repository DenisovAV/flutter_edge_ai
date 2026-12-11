---
title: ONNX Runtime
description: Run ONNX models on-device — text generation via ORT-GenAI and embeddings via plain ONNX Runtime — across five native platforms (dart:ffi) and the web (Transformers.js / onnxruntime-web).
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

flutter_edge_ai's engines are **pluggable**: you register them in
`FlutterEdgeAi.initialize(...)`, and the registry picks one per model by its
declared `ModelFileType`. `flutter_edge_ai_onnx` adds two of them from the
[ONNX Runtime](https://onnxruntime.ai) family:

- **`OnnxEngine`** — text generation via **ORT-GenAI**.
- **`OnnxEmbeddingBackend`** — embeddings via **plain ONNX Runtime** (no
  generation).

On **native** platforms both are pure `dart:ffi` — no JVM, no gRPC — and each
drives the native library from a long-lived worker isolate, so no FFI pointer
crosses an isolate boundary. On **Web** there is no FFI: generation runs through
Transformers.js and embeddings through onnxruntime-web, behind the same public
API. Either arm can be registered on its own — they don't depend on each other.

## Platforms

Native support is **arm64/x64-gated**. Windows ARM64 generation, embeddings,
and the example build were verified on a GitHub-hosted Windows 11 ARM64 runner
(Azure Cobalt 100):

| Platform | Runtime | `OnnxEngine` / `OnnxEmbeddingBackend` |
|----------|---------|----------------------------------------|
| macOS (Apple Silicon) | ORT-GenAI + ORT via `dart:ffi` | ✅ ~54 tok/s (M4 Pro) |
| Linux x64 | ORT-GenAI + ORT via `dart:ffi` | ✅ ~5.3–5.8 tok/s |
| Windows x64 | ORT-GenAI + ORT via `dart:ffi` | ✅ ~3.3 tok/s |
| Windows ARM64 | ORT-GenAI + ORT via `dart:ffi` | ✅ 10.9 tok/s (Azure Cobalt 100) |
| Android (arm64) | ORT-GenAI + ORT via `dart:ffi` | ✅ ~10.4 tok/s (Pixel 8 Pro) |
| iOS (arm64) | ORT-GenAI + ORT via `dart:ffi` | ✅ device-verified |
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
  flutter_edge_ai: ^2.9.0
  flutter_edge_ai_onnx: ^0.10.2         # ONNX Runtime engines
  flutter_edge_ai_embeddings: ^2.3.3   # tokenizers, for embeddings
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
`preferredBackend: PreferredBackend.gpu` (core 2.9.0) to install its WebGPU (or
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

Text-only (v1): no vision, no audio. LoRA adapters: see [below](#lora-adapters). `openSession` / `openChat` open independent sessions on the
same loaded model, natively since 0.8.0 and on Web since 0.9.0. On Web each
keeps its own history on the one Transformers.js pipeline, holds no KV cache
and is not capped unless you set `maxConcurrentSessions`.
Natively each session has its own generator and so its own context; turns of different sessions run one at a time and nothing is
replayed. A generator allocates its whole KV cache at its first turn,
`maxTokens` × the cache size per token (2 × layers × KV heads × head size ×
dtype size; 0.75 MiB for Phi-3.5-mini int4, on Linux CPU 771 MiB at 1024, 3077
at 4096), so opening more than `maxConcurrentSessions` throws a `StateError`;
unset, that is 2 on Android and iOS and unlimited on desktop. Pass a larger
`maxConcurrentSessions` to allow more on a phone. Windows gives a closed
session's memory back (commit −383 MiB at 512, −768 MiB at 1024); on Linux the RSS did not
fall at 512 to 2048. Sampling
follows the model's own config (`genai_config.json` natively,
`generation_config.json` on Web), which is greedy unless it sets `do_sample`;
the `temperature`, `topK` and `topP` you pass override it, and `temperature: 0`
or `topK: 1` keeps decoding greedy. Natively, a temperature or `topP` without
`topK` over a config with `top_k: 1` also gets a top-k (the family's, else 40),
so it samples. On Web the seed is not applied yet and `topP` is ignored
(Transformers.js samples with top-k only); each is said once when set. Prompts use the model's own chat template
(ORT-GenAI's `OgaTokenizerApplyChatTemplate` natively; the model's
`chat_template` on Web) — the engine never builds turn markers itself.
On native, `preferredBackend` picks the inference model's execution provider:
`cpu` clears the providers of the model's `genai_config.json`, `gpu` runs it on
ONNX Runtime's WebGPU provider on macOS arm64 (Metal). Android arm64's build
has WebGPU too, but it is off until a GPU is measured: on 2026-12-09 a Galaxy
S24 (Adreno 750) crashed in its driver's shader compiler at the first real
turn (a SIGSEGV that kills the app) and a Pixel 8a (Mali-G715) decoded 3.5x
slower than its CPU, so on Android `gpu` runs on the CPU with a warning, or is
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
request. Whether a model runs on WebGPU depends on the model: on an M5 Pro a
Qwen2.5-0.5B int4 export runs there, a gemma-3-270m int4 CPU export is refused
(GroupQueryAttention with a sliding window) and falls back to the CPU.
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

This package does not make these files. [litetune](https://litetune.dev)'s
`convert onnx` exports ORT-GenAI folders, but its releases up to 0.11.1 write
neither LoRA inputs nor `.onnx_adapter` files. Microsoft's route is Olive
(`olive convert-adapters`, `olive generate-adapter`); its `ExtractAdapters`
pass writes zero defaults of rank 0 for float LoRA inputs, not for DoRA
magnitude or quantized scale and zero-point inputs (olive-ai 0.13.0 source);
no Olive base was run here. The model builder's `adapter_path`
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

## Structured JSON output

This section requires core 2.6.0 and `flutter_edge_ai_onnx` 0.9.0 (Windows
x64: 0.10.0, Linux x64: 0.10.1).

Native ORT-GenAI can apply llguidance to each independent generator opened by
`openSession(responseFormat: ...)` or `openChat(responseFormat: ...)`. It is
enabled on macOS arm64 (0.9.0), Windows x64 (0.10.0) and Linux x64
(0.10.1), after each host's run passed, and only when the model directory
contains `tokenizer.json`. Windows ARM64, Android, iOS and ONNX Web return a
reason from `structuredOutputSupport` and throw
`ResponseFormatUnsupportedException` if a format is requested; the Windows
ARM64 and Android arm64 archives contain guidance but stay disabled until
their own runs pass.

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
  WordPiece/BERT-style only in this release (a pure-Dart SentencePiece parser is
  pending).

A SigLIP 2 `tokenizer.json` is a third convention the provider does **not**
select yet, and it is BPE — so it would otherwise be read as Gemma and return a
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
The pass is `OnnxEmbeddingPass` (`OnnxEmbeddingForwardPass` before 0.5.8).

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
