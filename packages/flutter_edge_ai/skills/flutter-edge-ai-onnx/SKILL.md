---
name: flutter-edge-ai-onnx
description: Use when running ONNX models with flutter_edge_ai_onnx (ModelFileType.onnx) — ORT-GenAI text generation (e.g. Phi-3.5-mini) or ONNX embeddings — on macOS arm64, Linux x64, Windows x64 and ARM64, Android arm64, iOS arm64, or in the browser through Transformers.js. Also use when an ONNX install is routed to the wrong engine, genai_config.json is missing, or getActiveModel throws "No inference engine can handle this model" on another platform. For .litertlm models use flutter-edge-ai-inference.
---

# The ONNX engine

## Rules

1. Depend on `flutter_edge_ai` and `flutter_edge_ai_onnx`, and import both. The engine package does not re-export core.
2. Declare `fileType: ModelFileType.onnx`. Without it the install defaults to `task` and never reaches `OnnxEngine`.
3. An ORT-GenAI model is a directory — `genai_config.json`, the `.onnx` graph, its weights and a tokenizer. Install it with `fromHuggingFace(repo)`, which downloads the whole folder, or point `fromFile` at a local `genai_config.json`. A single-file download or a Flutter asset cannot produce it.
4. Native generation runs on macOS arm64, Linux x64, Windows x64, Windows ARM64, Android arm64 and iOS arm64. On any other native host no engine accepts the model and `getActiveModel` throws `No inference engine can handle this model`. Web is a separate arm with its own rules (below). On iOS the app needs a 15.1 deployment target: Microsoft compiles ONNX Runtime for iOS 15.1.
5. Android needs `minSdk 24` — the build hook fails the build below it. Phi-3.5-mini peaks near 3.7 GB of RAM, so target devices with 6 GB of RAM or more.
6. Text, and natively images and audio (`supportImage`/`supportAudio`, `Message.withImage(s)`/`withAudio`) for a folder whose `genai_config.json` `model.type` is `lfm2_vl` or `gemma4` with a vision encoder, audio for `gemma4` with a speech encoder; any other folder loads as text and a message with that medium is an `UnsupportedError`, as is every media message on the web; no video; a turn that brings media prefills the whole conversation again. A Gemma 4 folder whose vision encoder runs on the GPU holds one image in a session's context at a time: another is an `UnsupportedError` while the first is there (start a new session or `clearHistory()`, or load a CPU export on the CPU, `preferredBackend: PreferredBackend.cpu`): with native ORT-GenAI 0.20.0 (macOS, 2026-12-28, `justinchuby/gemma-4-e2b-it-onnx` `f16/webgpu`) two images in one prompt, in the same message or on a later turn, failed in the vision encoder on WebGPU, and the published export does not load (ORT refuses its graph capture). Natively a session's `loraPath` loads an ORT-GenAI `.onnx_adapter` for a base exported with adapter inputs that carry zero defaults (a base whose LoRA, DoRA or LoHa inputs lack them is refused at load) (one adapter per session; see the package README, LoRA adapters); on web `loraPath` throws `UnsupportedError`.
7. Sampling follows the model's own config — `genai_config.json` natively, `generation_config.json` on web — which is greedy unless it sets `do_sample`. A `temperature`, `topK` or `topP` you pass overrides it and switches sampling on; `temperature: 0` or `topK: 1` keeps it greedy, natively, a `temperature` or `topP` without `topK` over a config with `top_k: 1` also gets a top-k (the family's, else 40); on web the seed is not applied and `topP` is ignored (Transformers.js samples with top-k only). Natively `preferredBackend` picks the execution provider: `cpu` the CPU, `gpu` WebGPU on macOS arm64 (on Android it is off, and other hosts have no GPU provider), `npu` none; unset follows LiteRT-LM's order: the backend `genai_config.json` declares, then gpu, then cpu (a CPU export: gpu, then cpu), keeping only what the host runs. A backend that fails or is missing here falls back npu → gpu → cpu with a `[flutter_edge_ai] WARNING: [OnnxEngine]` line; `OnnxEngine(backendFallback: false)` throws core's `BackendInitException` instead. `activeBackend` is the device ORT-GenAI reports for the loaded model, never the request; on web it reports the backend that loaded.
8. Response formats are enabled on native macOS arm64, Linux x64 and Windows x64, and only when the model directory has `tokenizer.json`. Every other host refuses them: Windows ARM64, Android, iOS and Web.

## Setup

```sh
flutter pub add flutter_edge_ai flutter_edge_ai_onnx flutter_edge_ai_embeddings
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

await FlutterEdgeAi.installModel(
  modelType: ModelType.phi,
  fileType: ModelFileType.onnx,
).fromHuggingFace('microsoft/Phi-3.5-mini-instruct-onnx').install();

final InferenceModel model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
```

A repo with several execution-provider folders resolves to its CPU/mobile folder; `installModel(modelType: …, fileType: ModelFileType.onnx).fromHuggingFace(repo, preferredBackend: PreferredBackend.gpu)` installs its WebGPU (or generic GPU) export on macOS (on Android its CPU/mobile folder, WebGPU being off there), and `install.runtime?.preferredBackend` reports the backend the installed folder is built for. When the hint cannot be honoured, the CPU/mobile folder is installed and `install.notes` says why. Loading follows LiteRT-LM's order: the requested backend, then gpu, then cpu; with no `preferredBackend`, the backend `genai_config.json` declares comes first, and a CPU export (which declares none) is tried on WebGPU first, falling back to the CPU with one WARNING when WebGPU cannot run it; a backend the host cannot run (gpu on Android, Linux, Windows and iOS, npu anywhere) is left out of an unset load without a notice. A `maxTokens` above `genai_config.json`'s `context_length` is an `ArgumentError`, and a model no turn could run on (no chat template) an `UnsupportedError`, both at load. `activeBackend` says where it runs.

A bundle shipped with the app:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.phi,
  fileType: ModelFileType.onnx,
).fromFile('$path/genai_config.json').install();
```

Sessions, chats and streaming work as in the flutter-edge-ai-inference skill. `openSession` / `openChat` are available natively and on Web. On web, each session keeps its own history on the shared Transformers.js pipeline, holds no KV cache and is uncapped unless `maxConcurrentSessions` is set. Natively, each opened session has its own generator, whose KV cache is `maxTokens` × 2 × layers × KV heads × head size × dtype size once it has had a turn (0.75 MiB per token for Phi-3.5-mini int4); exceeding `maxConcurrentSessions` throws `StateError` (unset: 2 on Android and iOS, unlimited on desktop). `FlutterEdgeAi.openModel` remains unsupported (`UnsupportedError` on a supported host; `StateError` where no ONNX engine claims the spec), so use `getActiveModel`.

Core's optional calls on ONNX (since `flutter_edge_ai_onnx` 0.11.0):

- `repetitionPenalty` on `openSession` / `openChat`: native and web.
- `chat.lastTurnEnd` and `chat.lastTurnMetrics`: native and web; a stopped or closed turn has no metrics, and on web `inputTokens` is null.
- `chat.contextTokens()`: native, waits for any running turn of the model, null when the next turn has to rebuild the context; null on web.
- `chat.clone()`: web only; natively `UnsupportedError`.
- `thinkingTokenBudget`, `visualTokenBudget`, `toolChoice` / `allowedTools` for one message: `UnsupportedError` on both.

## Structured output

Call `model.refusalFor(format)` before
`openSession(responseFormat: format)` or `openChat(responseFormat: format)`. A
supported ONNX model advertises the whole core dialect and
`StructuredDelivery.incremental`; generated chunks arrive before an
`IncompleteStructuredOutputException` or
`NonConformingStructuredOutputException`. A prompt that does not fit fails with
`ContextLimitException` and is not kept. Never put the format on `createSession`
/ `createChat`, and never combine it with tools or thinking.

## Web

On web `OnnxEngine` runs the model through Transformers.js. Install it by Hugging Face repo URL; the browser downloads and caches the files on first use:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.qwen,
  fileType: ModelFileType.onnx,
).fromNetwork('https://huggingface.co/onnx-community/Qwen2.5-0.5B-Instruct').install();
```

The repo must be in Transformers.js layout, as the `onnx-community` ones are. ORT-GenAI repos such as `microsoft/Phi-3.5-mini-instruct-onnx` do not run in the browser. `fromFile` and `fromAsset` install on web without complaint and then throw `UnsupportedError` from the first `openSession` — on web the model identity has to be a repo, not a file. `fromBundled('<id>')` serves one from the app's own origin. `PreferredBackend.cpu` forces WASM; anything else tries WebGPU first.

Add to `web/index.html` `<head>`, before Flutter boots — the first script for generation, the second for embeddings:

```html
<script type="module">
window.transformersReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@huggingface/transformers@4.3.1');
  window.transformers = m;
  return m;
})();
</script>
<script type="module">
window.ortReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/ort.bundle.min.mjs');
  m.env.wasm.wasmPaths = 'https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/';
  window.ort = m;
  return m;
})();
</script>
```

## Speech-to-text

`OnnxSttBackend` (`initialize(sttBackends:)`) transcribes with a Whisper ORT-GenAI folder, on macOS arm64 (CPU and WebGPU), Linux x64 and Android arm64 (CPU); see the flutter-edge-ai-speech skill.

## Embeddings

`OnnxEmbeddingBackend` handles single-file `.onnx` or `.ort` embedding models, installed with `FlutterEdgeAi.installEmbedder()` like any other — see the flutter-edge-ai-rag skill for the indexing flow.

On native it takes WordPiece (BERT-style, e.g. all-MiniLM-L6-v2) and SentencePiece (e.g. EmbeddingGemma-300M-ONNX) models and runs on CPU: `activeBackend` is `PreferredBackend.cpu` and `preferredBackend` is not applied. On web it takes WordPiece models only — all-MiniLM-L6-v2 works there, EmbeddingGemma-300M-ONNX is native-only.

ONNX embeddings are text-only: `getActiveEmbedder(supportImage: true)` or `supportAudio: true` throws `EmbeddingLoadException`. A graph with a fixed sequence length reports it as `maxInputTokens`, and a longer input — special tokens and task prefix included — throws `EmbeddingInputTooLongException` instead of being truncated. A dynamic-shape graph declares no limit: `maxInputTokens` is `null`.
