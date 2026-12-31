# flutter_edge_ai_litertlm

> **Renamed from [`flutter_gemma_litertlm`](https://pub.dev/packages/flutter_gemma_litertlm).** Same package, new name:
> swap the dependency and the `package:flutter_gemma_litertlm/` imports; nothing on the device
> changes. See the [migration guide](https://flutteredge.ai/docs/migration).

LiteRT-LM on-device engine for [flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai):
runs `.litertlm` models, EmbeddingGemma 2 `.litertlm` embeddings and LiteRT
`.tflite` embeddings. Opt-in package: add it only if you run one of them.
Android, iOS, macOS, Linux and Windows via `dart:ffi`; Web (early preview) via
`@litert-lm/core` and LiteRT.js.

- The runtime, native and web, is
  [litertlm_dart](https://pub.dev/packages/litertlm_dart). It owns the native
  library (`libLiteRtLm`) and its build hook;
  [flutter_edge_ai_speech](https://pub.dev/packages/flutter_edge_ai_speech)
  shares it.
- This package maps flutter_edge_ai's API onto it and re-exports the LiteRT C
  API bindings (`LiteRtBindings`).
- `LiteRtEmbeddingBackend` runs the [embeddings](#embeddings). Tokenizers for
  `.tflite` models come from
  [flutter_edge_ai_embeddings](https://pub.dev/packages/flutter_edge_ai_embeddings),
  which the app adds and registers.

## Teach your AI assistant this package

```bash
dart run skills@ get --all
```

Installs the agent skills `flutter_edge_ai` bundles; they come with this
package. `flutter-edge-ai-inference` covers the `.litertlm` engine, installing
a model from Hugging Face, sessions, streaming, and the platform setup.

## Usage

```yaml
dependencies:
  flutter_edge_ai: ^2.9.7
  flutter_edge_ai_litertlm: ^1.26.0
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: [LiteRtLmEngine()],
);
```

`LiteRtLmEngine` handles `ModelFileType.litertlm` models. Pass it alongside
other engines (e.g. `OnnxEngine` from `flutter_edge_ai_onnx`) if your app uses
other formats too. Flutter 3.47 or later.

Install `.litertlm` files with `fileType: ModelFileType.litertlm`:
`installModel` defaults to `ModelFileType.task`, which no engine opens since
`flutter_edge_ai_mediapipe` 2.0.0 removed its `.task` engine (its 1.4.x line
keeps it).

**The model catalog.** `LiteRtLmModels` (language models) and `LiteRtEmbedders`
list every LiteRT build this package offers, each pinned to a Hugging Face
commit with its size and file name. A build installs by name, with its model
type and file type:

```dart
await FlutterEdgeAi.installModelFromCatalog(LiteRtLmModels.gemma4E2bIt.generic)
    .withProgress((percent) => print('downloading: $percent%'))
    .install();
```

`FlutterEdgeAi.catalog` lists them once `LiteRtLmEngine` and
`LiteRtEmbeddingBackend` are registered, and `variantFor` picks a build this
runtime runs (by platform and processor; for an NPU build the app names the
SoC). Every build and where it runs:
[Model Registry](https://flutteredge.ai/docs/registry).

## Structured output

Pass a `ResponseFormat` to `openSession` or `openChat` to enforce JSON with
LiteRT-LM's constrained decoding. The schema applies to every reply, and core
validates the final reply too.

```dart
final format = ResponseFormat.jsonSchema({
  'type': 'object',
  'properties': {
    'answer': {'type': 'string', 'enum': ['yes', 'no']},
  },
  'required': ['answer'],
  'additionalProperties': false,
});
final refusal = model.refusalFor(format);
if (refusal != null) throw refusal;
final session = await model.openSession(responseFormat: format);
try {
  // Generate structured replies with session.
} finally {
  await session.close();
}
```

It works on the CPU and the GPU of macOS, iOS, Linux x64 and Windows x64, and
on Android's CPU and its Adreno, Mali and PowerVR GPUs. It is refused on the
NPU, on Linux arm64, on the web, for [GPU_ARTISAN
bundles](#gpu_artisan-bundles--gpulitertlm-opt-in), and on an engine with a
`thinkingTokenBudget`.

## Sampling

Leave `temperature`, `topK`, `topP` and `randomSeed` unset on `openSession`
or `openChat` and each comes from the sampler the `.litertlm` file ships,
else from the model family's defaults (`SamplingParams.forModelType`), else
`temperature: 0.8, topK: 40, topP: 0.95, randomSeed: 1`. A value you pass wins,
field by field. `topK: 1` or `temperature: 0` decodes greedily. Each session
has its own sampler.

- On the web the file's sampler is not read: unset values come from the family
  defaults.
- On the NPU decoding is greedy whatever you pass; a one-time warning says so
  when you set any value.

## Context and reply length

`maxTokens` on `getActiveModel` is the whole context window (prompt, history
and reply), not the reply length.

- On the CPU and the GPU a value below 1024 is raised to 1024.
- On the NPU it is passed through: use the context size the bundle was compiled
  for.
- `openSession(maxOutputTokens:)` caps the reply. The cap counts the thinking
  too, so a thinking turn with a small cap can end with no answer. A
  `thinkingTokenBudget` below the cap leaves room for one.

### The usable window

On the CPU and the GPU, LiteRT-LM reads an input in blocks of the sizes the
bundle was exported with (its prefill signatures). Once the window has less
room left than the smallest block, any input is refused, however short. So a
new message fits only in the first `maxTokens` minus that block; a reply can
still run into the rest.

| Smallest block (tokens) | Bundles |
|---|---|
| 1 | LFM2 and LFM2.5, Qwen3.5 2B, Qwen3.5 0.8B `vl-int8` |
| 16 | Gemma 3n E2B and E4B, SmolLM3 3B |
| 32 | Gemma 3 1B and 270M, Qwen2.5 1.5B, DeepSeek R1 Distill 1.5B, Phi-4 mini |
| 128 | Gemma 4 E2B and E4B, Qwen3 0.6B, the other Qwen3.5 0.8B builds, TranslateGemma 4B `int4-multimodal`, Phi-4 mini reasoning, FastVLM 0.5B, SmolVLM2 500M, LLaVA-OneVision 0.5B, Qwen2-VL 2B |
| 256 | FunctionGemma 270M |
| 1024 | TranslateGemma 4B `int4` and `int8` |

With `maxTokens: 1024`, Gemma 4 takes input up to 896 tokens, and TranslateGemma
`int4` and `int8` take only the first message of a conversation.

A message that does not fit what the window has left:

- fails with `ContextLimitException`, and the turn ends with
  `TurnEnd.contextLimit`, before the model has seen the input;
- is taken back out of the conversation and of an `InferenceChat`'s history, so
  a shorter one can follow;
- when even a short message is refused, the window is full: close the session
  and open a new one (`InferenceChat.clearHistory()` for a chat).

A session never drops history by itself. An `InferenceChat` drops its oldest
exchanges when its token count reaches `maxTokens - tokenBuffer`.

## Vision tokens per image

On a native Gemma 4 model loaded with image support, choose a budget for
one session or chat: 70, 140 or 280 with Gemma 4 E2B.

```dart
final session = await model.openSession(visualTokenBudget: 140);
try {
  await session.addQueryChunk(
    Message.withImage(text: prompt, imageBytes: jpeg, isUser: true),
  );
  print(await session.getResponse());
} finally {
  await session.close();
}
```

- A smaller budget is faster and loses fine detail. Unset, the model's default
  applies.
- `model.openChat(visualTokenBudget: 140)` keeps the budget when the chat is
  rebuilt. Each session has its own.
- A budget the file's vision encoder does not have, or one on a session without
  images, is an `ArgumentError` when the session opens.
- The web and other model families refuse a budget with `UnsupportedError`.

## Tool calls run by LiteRT-LM

On these models LiteRT-LM renders the tools with the model's own template and
parses the calls itself; the chat reads them from the runtime's reply:

- Gemma 4 and FunctionGemma, by `modelType`.
- Natively, these builds, recognised from the file (its model type, prompt
  template and container header are on a list of the builds measured on
  macOS CPU and Metal): Qwen3.5 0.8B (`mixed48-h1024`, `dynamic-wi8`), Qwen2.5 1.5B
  Instruct, LFM2.5 1.2B Instruct and Thinking, LFM2.5 350M, LFM2 700M and
  LFM2.5 2.6B (the `int4_v0200` builds). Another build of these models keeps
  core's prompt until it is measured.

Every other model, Qwen3 0.6B included, and these bundles on the web get core's
JSON tools prompt. On the bundles above:

- A call the runtime cannot parse fails the turn (`Stream error:
  INVALID_ARGUMENT: Failed to parse tool calls …`); the chat takes the user
  message back out of its history, and the next message works.
- The runtime does not check arguments against the tool's schema: a value of
  another type can reach `onToolCall`.
- A call the model writes inside its thought is not parsed.
- `ToolChoice.required` on the chat keeps core's JSON tools prompt, because
  LiteRT-LM constrains no other family; a tool choice for one message is
  refused.

## Tool choice

`openChat(toolChoice:)` (and the legacy `createChat`) reaches LiteRT-LM on the
models whose tools it renders: Gemma 4 and FunctionGemma, and `none` on the
bundles above. For the others core's own tools prompt carries it. On Gemma 4
and FunctionGemma:

- **`ToolChoice.required`** goes with each user message, so the model calls a
  tool; the message that answers a tool call goes without it.
- **`ToolChoice.none`** opens the conversation without the tools: the model
  never sees them.
- `required` without tools is an `ArgumentError`.
- `required` is refused at open (`UnsupportedError`) where constrained decoding
  is not available: every NPU, Linux arm64, an Android GPU that is not Adreno,
  Mali or PowerVR, and GPU_ARTISAN bundles.
- On the web `none` works the same way, and `required` behaves as `auto`.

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

Refused means `UnsupportedError`, before anything is sent.

- `thinkingTokenBudget` of a session wins over the one of `LiteRtLmEngine`.
- With `ToolChoice.required`, one name in `allowedTools` forces that tool. The
  choice for one message is refused where `required` is (see
  [Tool choice](#tool-choice)), except `auto` on a chat that is `auto` itself,
  and on a chat opened with `ToolChoice.none`.
- `ToolChoice.none` for one message keeps the model from calling a tool, but the
  model still knows the tools and may write the call as text. For a reply
  without them, open the chat with `ToolChoice.none`.
- A copy counts towards `maxConcurrentSessions`.
- A video's frames have one size; without `fps` they count as 2 per second.
- `lastTurnMetrics` is null after a stopped or failed turn. `timeToFirstToken`
  runs from the send to the first chunk, image and audio encoding and a wait for
  another chat's reply included; it is null for a reply that starts with a tool
  call. `inputTokens` is what the turn read: a first turn and a replayed history
  count the system instruction, the tools and the history too. It can be null
  after a reply that thinks or after a stop.
- After a stop `contextTokens()` can be null until the next reply: LiteRT-LM
  reads the history again with the next message. It can also be null right
  after a reply that thinks.
- One embedding request takes 70 or 140 vision tokens per image, up to the
  embedder's own budget. On an NPU it takes the embedder's own only.

## LoRA

A session's `loraPath` (`openSession`, `openChat`) is a `.tflite` LoRA adapter
for a `.litertlm` exported with LoRA input signatures. Sessions without it on
the same model run the base weights.

- A file that is not there, or a model without LoRA inputs, is an
  `ArgumentError` before the session opens.
- The NPU, GPU_ARTISAN bundles and the web take no adapter
  (`UnsupportedError`).
- An adapter installed with `withLora…` is not applied by itself: pass its path.

## Replayed histories

A session that starts from a history (core's rebuild after a context trim,
`clearHistory(replayHistory:)`, a Genkit request) gives it to LiteRT-LM by
role: user turns, model turns with their tool calls, and tool results.

- A history that starts or ends with a model turn goes as one user message
  instead. When it holds tool calls, a `print` says so.
- If the conversation cannot be opened from the history, that turn and every
  later one of the session fail with that error: open a new session.
- On the web the images of a replayed history count against `maxNumImages`.

## Open sessions

`openSession()` sessions share the model's engine, and one of them generates
at a time. Where LiteRT-LM supports it, each session is a conversation of its
own. Elsewhere each session keeps its history in Dart and replays it, images
and audio included, when the sessions take turns. The model decides this when
it loads; there is no setting.

| Backend | Own conversation per session |
|---|---|
| CPU | macOS, Linux, Windows |
| GPU | macOS, Android Adreno and Mali |
| NPU | Qualcomm and Google Tensor on Android, Intel on Windows |

Everywhere else the sessions replay. On the MediaTek NPU every turn does, see
[MediaTek NPU](#mediatek-npu-on-android-opt-in).

**After a stopped turn** the session keeps the message and the partial reply,
media included. A turn stopped before any output, one that failed, and one that
did not fit the window are left out. Natively the next turn rewinds the
conversation in place; on the NPU and on hybrid models (such as LFM2.5) it
rebuilds the conversation from the history, so that turn takes longer.

**Thoughts.** Without tools, a reply's thought leaves the context when the
reply ends. With tools, on the NPU and on hybrid models it stays: a long chat
then fills its context faster than its history suggests.

**Memory.** Each idle session with its own conversation keeps a copy of its KV
cache: for Gemma 4 E2B about 10 MB at `maxTokens: 1024` and 37 MB at 4096.
There is no default cap on the number of sessions; `maxConcurrentSessions` on
`getActiveModel` sets one, and a session past it is a `StateError`. Switching
between sessions copies the cache on a background isolate, which delays that
turn's first token, not the UI.

## Multimodal order

A user message with an image or audio reaches the model as parts, in an order
chosen by the model type:

| Model type | Order |
|---|---|
| `ModelType.gemma4` | images, text, audio, as the [Gemma 4 model card](https://huggingface.co/google/gemma-4-E2B-it) asks |
| every other type | images, audio, text |

Pass another order with `getActiveModel(multimodalOrder:)` when your model's
template expects one:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  supportAudio: true,
  multimodalOrder: MultimodalOrder.imagesAudioText,
);
```

`MultimodalOrder(images:, audio:)` places each medium before or after the text
(`MediaPosition.beforeText` / `afterText`). Media on the same side keep images
before audio, and several images keep their order. Changing the order rebuilds
the model. It applies on the web too.

The order matters. Gemma 4 refuses spoken requests or picks the wrong tool more
often with the audio first. A speech model such as
[VibeVoice-ASR](https://huggingface.co/litert-community/VibeVoice-ASR-BitNet)
needs its audio first.

## Deciders from a model trained on the decision

A `.litertlm` tuned by [LiteTune](https://pypi.org/project/litetune/) for one
decision (a Choice, Noul (yes/no) or Score (a level) question) carries that
decision in a `litetune.decision` section, and `InferenceModel.createDecider`
reads it (core's experimental Decider API):

```dart
final model = await FlutterEdgeAi.getActiveModel(
  preferredBackend: PreferredBackend.cpu, // or PreferredBackend.gpu
);
final decider = await model.createDecider(
  question: 'Which emotion does the text express?',
  options: [DeciderOption('sadness'), DeciderOption('joy'), /* … */],
  calibration: const InferenceDeciderCalibration.fromModel(),
);
```

- `fromModel()` takes the temperature, threshold and none option from the file.
  Another question or option set than the trained one is an `ArgumentError`.
- It scores each option as the model's reply, on a background isolate and in
  turn with any chat on the same engine. A cancel, or closing the model, stops
  it between two options.
- It scores the options as LiteTune did (the section's `method`): `rewind`
  prefills the prompt once and rewinds to it after each option;
  `fresh_engine`, LiteTune's method for LFM2 and Qwen 3.5, scores each option
  in a fresh session with a prefill of its own. A `rewind` decision on a model
  with linear attention state, such as those two, makes `createDecider` throw
  `DeciderUnsupportedException`: re-export the decision with LiteTune. So does
  one on a model whose file could not be read to tell; the log says why.
- It runs natively on the CPU or the GPU. The web, the NPU, a GPU_ARTISAN
  bundle and a file without the section are a `DeciderUnsupportedException`.
- An input whose prompt does not fit `maxTokens` is a
  `DeciderInputTooLongException`.
- **CPU or GPU.** The file's temperature and threshold were fitted on CPU
  probabilities, and the GPU's scores differ a little, so a near-tie can come
  out differently. A model loaded without `preferredBackend` tries the GPU
  first: for the calibration as fitted, load with
  `preferredBackend: PreferredBackend.cpu`.
- In debug and profile builds the first `createDecider` with each method checks
  that scores repeat exactly, and refuses a device where they do not. A release build skips
  the check: run the decider once in debug on the hardware you ship to.

More: [Decisions](https://flutteredge.ai/docs/decisions#deciders-from-a-language-model).

## Install from a Hugging Face repo (`litertlm_manifest.json`)

Repos that ship a
[`litertlm_manifest.json`](https://github.com/john-rocky/hf-to-litertlm/blob/main/manifest/SCHEMA.md)
describe every `.litertlm` file they contain: the backends it runs on, the file
each platform should pick, its size and sha256, and session guidance.
`LitertlmManifestResolver` reads it, so an app installs the right file for the
device without hardcoding file names:

```dart
import 'dart:math' show max;

// LiteRtLmEngine carries this resolver, so registering the engine registers
// it too. Pass huggingFaceResolvers: only to override, e.g.
// [LitertlmManifestResolver(revision: 'abc123')] to pin a commit.
await FlutterEdgeAi.initialize(inferenceEngines: [LiteRtLmEngine()]);

final r = await FlutterEdgeAi.resolveHuggingFace(
    'litert-community/Qwen3-4B-Thinking-2507',
    fileType: ModelFileType.litertlm);
await FlutterEdgeAi.installModel(
      // The manifest types 2507 as qwen3; ModelType.qwen is right for it.
      // For other repos, r.family as ModelType? ?? ModelType.general.
      modelType: ModelType.qwen,
      fileType: r.fileType,
    )
    .fromNetwork(r.url) // authoritative: carries the resolver's revision pin
    .install();
final model = await FlutterEdgeAi.getActiveModel(defaults: r.runtime);
final session = await model.openSession(
  enableThinking: r.runtime.thinkingDeclared ?? false,
  // minOutputTokens is a floor, not a cap: keep the app's own budget unless
  // the manifest asks for more.
  maxOutputTokens: max(1024, r.runtime.minOutputTokens ?? 0),
);
await session.close();
```

- What the manifest returns is a default: explicit argument > manifest > SDK
  default. `r.notes` carries platform caveats and known issues.
- To resolve and install in one step, omit `file`: `fromHuggingFace(repo)`
  reads the manifest, installs the variant it picks and returns the same
  defaults on `InferenceInstallation.runtime` (plus `notes`). It needs the
  network on every install.
- Repos without a manifest install with
  `installModel(...).fromHuggingFace(repo, file: ...)`.

## Embeddings

`LiteRtEmbeddingBackend` runs two kinds of embedding model:

| Model file | Platforms | Tokenizer | Longest input |
|---|---|---|---|
| EmbeddingGemma 2 (text, images, audio), one `.litertlm` | Android, iOS, macOS, Linux, Windows; Web (WebGPU); per-SoC bundles on NPUs | inside the bundle | 1024 tokens |
| EmbeddingGemma 1, Gecko: `.tflite` + a tokenizer file | Android, iOS, macOS, Linux, Windows; Web via LiteRT.js | `flutter_edge_ai_embeddings` | the model's sequence length (256 for a `seq256` file) |

```dart
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

await FlutterEdgeAi.initialize(
  embeddingBackends: [LiteRtEmbeddingBackend()],
  embeddingTokenizers: [GemmaEmbeddingTokenizers()], // .tflite models only
);

final embedder = await FlutterEdgeAi.getActiveEmbedder();
final vector = await embedder.embed(
  EmbeddingInput.text('How do I reset the device?'),
  taskType: TaskType.retrievalQuery,
);
```

- A `.tflite` model needs both lists and both packages. On the web the
  tokenizer list is not used, and the app needs four files and a `<script>`
  tag: see [Embeddings on web](#embeddings-on-web).
- `taskType` is required and prefixes the text: `retrievalQuery` and
  `retrievalDocument` for search, `none` for no prefix, and
  `questionAnswering`, `factChecking`, `codeRetrieval`, `classification`,
  `clustering`, `sentenceSimilarity`. The prefixes are the same for every model
  and platform.
- An input longer than `embedder.maxInputTokens` (task prefix, BOS and EOS
  included) is never truncated: `embed` fails with
  `EmbeddingInputTooLongException`.
- Every embedding error arrives as a failed future (`EmbeddingException` and
  its subclasses).

### EmbeddingGemma 2

EmbeddingGemma 2 ships as one `.litertlm` bundle with its own tokenizer, so it
installs without `tokenizerFrom…()` and needs neither
`flutter_edge_ai_embeddings` nor `embeddingTokenizers:`. The repositories are
not gated.

| Bundle | Takes | Download | Caches on disk |
|---|---|---|---|
| 270m | text | 165 MB | 71 MB |
| 440m | text, [images](#embeddinggemma-2-images) | 388 MB | 289 MB |
| 740m | text, images, [audio](#embeddinggemma-2-audio-and-combined-inputs) | 485 MB | 385 MB |

```dart
const revision = '9be6e8b90982095dc05c2bd162e4b954ee4dbac7';

await FlutterEdgeAi.initialize(
  embeddingBackends: const [LiteRtEmbeddingBackend()],
);
await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-text-270m-litert-lm/resolve/$revision/'
      'embeddinggemma-2-text-270m.litertlm',
    )
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder();
final vector = await embedder.embed(
  EmbeddingInput.text(chunk), // core adds the task prefix
  taskType: TaskType.retrievalDocument,
);
```

- **Pick the smallest bundle that takes your input.** A larger one loads all its
  encoders and writes all its caches for text alone too. `supportImage: true` on
  the 270m, or `supportAudio: true` on the 270m or the 440m, is an
  `EmbeddingLoadException` that names the bundle to use.
- **At most 1024 tokens per input.** Keep chunks at 512 tokens or fewer: memory
  grows with the input length, by about 340 MB at 512 tokens and 560 MB at
  1024. `EmbeddingInputTooLongException.actualTokens` is the exact count. An
  over-long input costs a full embedding before it is refused, so split first.
- **EmbeddingGemma 1 and 2** both give 768-dimensional vectors, in different
  spaces: never mix them in one vector store.
- **On the web** it runs on WebGPU and needs the module script in
  [Web setup](#web-setup-early-preview). A browser without WebGPU fails
  `getActiveEmbedder()` with an `EmbeddingLoadException`; there is no CPU path.
  Web vectors are close to the native CPU ones, not identical.

**Backend.** Natively the CPU, unless you ask for the GPU or the NPU.
`preferredBackend: PreferredBackend.gpu` runs the text tower of a generic bundle
on the GPU:

| Platform | Bundles on the GPU |
|---|---|
| Linux x64 | 270m, 440m, 740m |
| macOS | 270m, 740m |
| Windows x64 | 270m |

- Another bundle on these platforms is an `EmbeddingLoadException`. On Android,
  iOS and Linux arm64 `gpu` is not applied: the CPU runs, with a notice.
- The vision and audio towers stay on the CPU.
- There is no fallback: a GPU that cannot run the bundle fails the load. Ask
  for it only where a real GPU driver is installed; on Linux a software Vulkan
  driver is accepted and very slow.
- GPU vectors are close to the CPU ones, not identical: give each its own
  index. Speeds: [flutteredge.ai](https://flutteredge.ai/docs/embeddings-and-rag).
- `npu` is refused for a generic bundle: the NPU runs the per-SoC bundles
  ([below](#embeddinggemma-2-on-a-qualcomm-npu)).
- Without `preferredBackend`, an embedder that is already loaded is reused, on
  whatever backend it runs.

`EmbeddingModel.activeBackend` is the backend that runs: `cpu`, `gpu` or `npu`.
For a `.tflite` model on the web it is null
([Embeddings on web](#embeddings-on-web)).

**Weight caches.** The engine writes its caches at the first load into the app's
cache directory. They are never backed up, and are written again if the OS
clears them. The web has none and rebuilds the weights at every load.

- When a cache file cannot be created (a path too long, such as past Windows'
  260 characters, or a directory the app cannot write to), the model still runs,
  loads slower and takes about 290 MB more memory. The package prints a warning.
- A disk that fills while a cache is being written ends the process in native
  code; no flag catches that.
- `LiteRtEmbeddingBackend(requireWeightCache: true)` turns a load that wrote no
  cache into an `EmbeddingLoadException` with the directory and the likely
  causes. One tower's cache missing beside the others stays a warning.
- Use it in Windows desktop apps: the warning is a `print`, and a release build
  started from Explorer has no console.
- Such a refusal comes after core has closed the previous embedder, so that one
  is gone too.
- For a `.tflite` embedder and on the web the flag is ignored. On the NPU it
  covers only an audio tower that runs on the CPU.

### EmbeddingGemma 2 images

The 440m and the 740m embed text and images into one space, so a text can find
a photo. Their text vectors are the 270m's. Declare images when you get the
embedder:

```dart
const visionRevision = 'e301f74d5551b0c2641bd5cb4652a76239d5c5f8';

await FlutterEdgeAi.initialize(
  embeddingBackends: const [LiteRtEmbeddingBackend()],
);
await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-text-vision-440m-litert-lm/resolve/$visionRevision/'
      'embeddinggemma-2-text-vision-440m.litertlm',
    )
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(supportImage: true);
final photo = await embedder.embed(
  EmbeddingInput.image(await uprightAndSmall(photoBytes)), // below
  taskType: TaskType.retrievalDocument, // prefixes reach text only
);
final query = await embedder.embed(
  EmbeddingInput.text('a red bicycle'),
  taskType: TaskType.none, // a text query over images works best raw
);
```

**Pass downscaled images.** The engine decodes a photo at full size, which
costs time and memory, and then scales it down to its vision budget anyway.
Flutter's codec downscales straight to the target size:

```dart
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// [photo] upright (Flutter applies the EXIF orientation) and at most
/// 1024 px on its long side, as PNG.
Future<Uint8List> uprightAndSmall(Uint8List photo) async {
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(photo),
    getTargetSize: (w, h) => math.max(w, h) <= 1024
        ? const ui.TargetImageSize()
        : w >= h
        ? const ui.TargetImageSize(width: 1024)
        : const ui.TargetImageSize(height: 1024),
  );
  final image = (await codec.getNextFrame()).image;
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  codec.dispose();
  return png!.buffer.asUint8List();
}
```

It also converts what Flutter decodes and the engine does not (WebP; HEIC on
Android), and works on the web.

- **Formats:** JPEG (its EXIF orientation is honoured natively), PNG, GIF and
  BMP. HEIC, WebP, TIFF and AVIF fail with
  `EmbeddingFormatNotSupportedException`. A corrupt file fails with
  `EmbeddingEngineException`, and the embedder keeps working.
- **Vision budget:** 140 tokens per image by default.
  `LiteRtEmbeddingBackend(visionTokensPerImage: 70)` is about twice as fast with
  slightly lower fidelity. Any other value is an `EmbeddingLoadException`.
- **Index id:** image vectors depend on the budget, text vectors do not. Give
  an image store an id that names it: the text profile id plus `-vis140` (or
  `-vis70`).
- **Cost on the CPU:** the first image adds 400 to 500 MB of memory. An image
  takes about 0.35 s on an Apple-silicon Mac and about 2 s on a flagship phone.
- The example app's **Image Search** screen indexes photos and searches them by
  text and by photo.

### EmbeddingGemma 2 audio and combined inputs

The 740m adds audio, so a text can find a spoken sentence or a sound, and one
vector can hold several parts: a photo with its caption, a clip with a note.
Declare what you send when you get the embedder:

```dart
const audioRevision = '24d962e906c7d332c6428e71c9676855024569e2';

await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-740m-litert-lm/resolve/$audioRevision/'
      'embeddinggemma-2-740m.litertlm',
    )
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(supportAudio: true);
final clip = await embedder.embed(
  EmbeddingInput.audio(wavBytes),
  taskType: TaskType.retrievalDocument, // prefixes reach text only
);
final query = await embedder.embed(
  EmbeddingInput.text('turn off the kitchen lights'),
  taskType: TaskType.none, // a text query over media, as rag sends it
);

// Several parts, one vector:
final note = await embedder.embed(
  EmbeddingInput(text: 'kitchen', audio: wavBytes),
  taskType: TaskType.retrievalDocument,
);
```

- **Formats:** WAV, MP3 and FLAC, any sample rate and channel count. Ogg and
  M4A fail with `EmbeddingFormatNotSupportedException`; a corrupt file fails
  with `EmbeddingEngineException`, and the embedder keeps working. One clip per
  vector.
- **Length:** about 25 tokens per second, so a clip of up to about 40 seconds
  fits. A longer one fails with `EmbeddingInputTooLongException`: split long
  recordings.
- **Combined inputs:** `EmbeddingInput(text:, images:, audio:)` always puts the
  text (with its task prefix) first, then the images in order, then the audio.
  Declare every medium you send (`supportImage: true, supportAudio: true`). The
  1024-token cap counts all parts together.
- **Cost:** 0.2 to 0.3 s per 3-second clip on an Apple-silicon Mac's CPU. On the
  web the first clip takes a few seconds while WebGPU compiles.
- **Index ids:** audio vectors do not depend on the vision budget, so an audio
  store keeps the text profile id.
- **Audio vectors vary between builds and platforms** more than text and image
  vectors do (by up to 0.05 in cosine). Searching still works across them; do
  not compare audio vectors for equality.

### EmbeddingGemma 2 on a Qualcomm NPU

The same repositories hold every bundle a second time, compiled for one SoC's
NPU. Such a bundle runs only on that SoC's NPU:

| NPU | Platform | Bundles | Opt-in |
|---|---|---|---|
| Qualcomm | Android arm64, Linux arm64 | `…_Qualcomm_<SoC>`: SM8550, SM8650, SM8750, SM8850, QCS8275 | [`qualcomm_npu`](#qualcomm-npu-on-android-and-linux-arm64-opt-in) |
| Google Tensor | Android arm64 | Tensor G5, G6 | [`google_tensor_npu`](#google-tensor-npu-on-android-opt-in) |
| MediaTek | Android arm64 | `…_MediaTek_<SoC>`: MT6991, MT6993 | [`mediatek_npu`](#mediatek-npu-on-android-opt-in) |
| Intel Panther Lake | Windows x64 | `…_Intel_PTL` ([below](#embeddinggemma-2-on-an-intel-npu-windows)) | none |
| Apple Core AI (experimental) | macOS 27 and later on Apple silicon | `embeddinggemma-2-740m_coreai` | none |

```dart
const revision = '9be6e8b90982095dc05c2bd162e4b954ee4dbac7';
await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-text-270m-litert-lm/resolve/$revision/'
      'embeddinggemma-2-text-270m_Qualcomm_SM8850.litertlm',
    )
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(
  preferredBackend: PreferredBackend.npu,
);
assert(embedder.activeBackend == PreferredBackend.npu);
```

- **Pick the bundle for the device's SoC.** What a bundle is compiled for is
  read from the bundle itself, not from its name. Each build:
  [Model Registry](https://flutteredge.ai/docs/registry).
- **Nothing switches backend.** NPU and CPU vectors are not interchangeable, so
  every mismatch is an `EmbeddingLoadException` that says what to do: a per-SoC
  bundle without `PreferredBackend.npu`, the generic bundle with it, another
  platform or SoC, an app built without the opt-in, an NPU that cannot be
  reached. The load embeds one test text to find out.
- **Give an NPU index its own profile id.** The example app uses the CPU text
  id plus `-npu-<soc>` (and `…-vis140` for an image index). The bundles of one
  SoC share it: their text towers are the same.
  `FlutterEdgeAiActiveEmbedder.forActiveModel` separates them by itself.
- Text, images and audio as on the CPU. The 740m's audio encoder runs on the
  CPU, except on Core AI.

### EmbeddingGemma 2 on an Intel NPU (Windows)

The `…_Intel_PTL.litertlm` bundles run on the Intel Panther Lake NPU, through
the Intel stack every Windows x64 build already carries. No opt-in flag:

```dart
const revision = '9be6e8b90982095dc05c2bd162e4b954ee4dbac7';
await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-text-270m-litert-lm/resolve/$revision/'
      'embeddinggemma-2-text-270m_Intel_PTL.litertlm',
    )
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(
  preferredBackend: PreferredBackend.npu,
);
```

- The rules are those of [the other NPUs](#embeddinggemma-2-on-a-qualcomm-npu):
  a PC without that NPU gets an `EmbeddingLoadException`, never the CPU.
- The load copies the bundle's weights to `%TEMP%\litert_ov_bank_<hex>.bin`
  (75 MB for the 270m), and the close deletes them. The next Intel NPU load
  deletes a file that an app left behind.
- The example app's profile id is the CPU text id plus `-npu-ptl`.

## Embeddings on web

EmbeddingGemma 2 (`.litertlm`) on the web needs no files from this package,
only the module script in [Web setup](#web-setup-early-preview). The rest of
this section is about EmbeddingGemma 1 and Gecko (`.tflite`), which run via
LiteRT.js.

Copy all four files from this package's `web/` into your app's `web/`, next to
`index.html`:

```
litert_embeddings.js  sentencepiece.js  litert.js  tensorflow.js
```

Find this package's directory with
`grep -A1 '"name": "flutter_edge_ai_litertlm"' .dart_tool/package_config.json`,
then load the entry module from `web/index.html`:

```html
<script type="module" src="litert_embeddings.js"></script>
```

- The four files are one bundle: `litert_embeddings.js` imports the other three
  by relative path, so it cannot be loaded from a CDN on its own.
- **After an upgrade** of this package copy all four again. A copy too old for
  this version fails `getActiveEmbedder()` with an `EmbeddingLoadException` that
  names `litert_embeddings.js`.
- **Copies from 1.20.0 to 1.22.2** still load, but return NaN or zero vectors on
  WebGPU. Replace them, and rebuild any index made with them.

LiteRT.js picks the backend, so `activeBackend` is null. After the first
embedding `window.getLiteRtEmbeddingAccelerator()` names it, and
`window.getLiteRtEmbeddingFullyAccelerated()` says whether the whole model runs
there.

### The WASM runtime

LiteRT.js loads its WASM runtime (about 9 MB) when the embedder loads, by
default from jsDelivr. To serve it yourself (offline, or a CSP that forbids
third-party scripts), run `npm i @litertjs/core@2.6.0` in a scratch directory,
copy its `wasm/` into your app's `web/wasm/`, and set the path before the first
`getActiveEmbedder()`:

```dart
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

LiteRtWebRuntime.wasmPath = '/wasm/';
```

- Use exactly the version in `LiteRtWebRuntime.pinnedVersion`. Another one fails
  when the embedder loads, with an error that does not mention versions (such as
  `Cannot read properties of undefined (reading 'create')`).
- The path is read once; a later assignment is ignored. An app served under a
  base href other than `/` needs `/my-app/wasm/` or a full URL.
- The host must send `Access-Control-Allow-Origin` and serve `.wasm` as
  `application/wasm`.
- The CDN copy carries no Subresource-Integrity hash, because LiteRT.js adds
  the `<script>` itself.

## Web setup (early preview)

`.litertlm` runs on the web via `@litert-lm/core` 0.21.0 on WebGPU. Add this to
your app's `web/index.html` `<head>`:

```html
<script type="module">
window.litertLmReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.21.0/+esm');
  window.litertLm = m;
  return m;
})();
</script>
```

It serves language models and EmbeddingGemma 2 embedders. Import exactly this
version. A page without `window.litertLm`, or with a module that lacks a call
this package makes, fails the load with an error that names what is missing.

**Model.** For Gemma 4 E2B install its GPU export,
`LiteRtLmModels.gemma4E2bIt.webGpu` (2.34 GB), with
`FlutterEdgeAi.initialize(webStorageMode: WebStorageMode.streaming)`: a
`cacheApi` install takes at most 2 GiB. The older web exports of Gemma 4 E2B and
E4B (`.web`) are withheld from the catalog; an app that installed one moves as
[the migration guide](https://flutteredge.ai/docs/migration) says. A native
bundle does not run on the web.

What differs on the web:

- **Images and audio** work with `supportImage` and `supportAudio`; without them
  such a message is an `UnsupportedError`. `maxNumImages` counts a whole
  conversation's images, not a message's: unset it is 1, and an image past it is
  refused.
- **A stopped reply** is kept as on native. The next message goes to a
  conversation rebuilt from the history, so it takes longer.
- **A full context window** behaves as on native. `maxOutputTokens` is
  honoured.
- **`maxTokens`** is passed on as given, without the native 1024-token floor.
- **`ToolChoice.required`** behaves as `auto`.
- **Backend:** a language model always runs on the GPU, whatever
  `preferredBackend` says, and its `activeBackend` is null. An embedder refuses
  `PreferredBackend.npu`.
- **Refused:** `loraPath`, `responseFormat`, `visualTokenBudget`,
  `repetitionPenalty`, video, and for one message `allowedTools` and any tool
  choice other than `auto`. `ToolChoice.required` of a chat behaves as `auto`
  on Gemma 4 and FunctionGemma.
- **Ignored:** `backendFallback` and `nativeLogLevel` on `LiteRtLmEngine`.

More: "On the web" in
[litertlm_dart's README](https://pub.dev/packages/litertlm_dart#on-the-web).

**An LLM and an embedder on one page** share one WebAssembly module (4 GB of
memory) and one WebGPU device. They take turns: an embedding waits while a reply
is being generated, and the other way round. Their memory adds up; when the
embedder does not fit, its `EmbeddingLoadException` says to close the LLM first.
Do not load a second copy of `@litert-lm/core` in the page.

Native platforms need no web setup.

## Platforms

| Platform | CPU | GPU | NPU |
|----------|-----|-----|-----|
| Android arm64 | yes | OpenCL | Qualcomm, Google Tensor G5/G6, MediaTek (each opt-in) |
| iOS arm64 | yes | Metal, on a device | no |
| macOS arm64 | yes | Metal | Apple Core AI (macOS 27, experimental) |
| Linux x64 | yes | Vulkan | NVIDIA TensorRT-RTX (opt-in, experimental) |
| Linux arm64 | yes | Vulkan | Qualcomm (opt-in) |
| Windows x64 | yes | DirectX 12 | Intel; NVIDIA TensorRT-RTX (opt-in, experimental) |
| Windows arm64 | [no native library](#windows-arm64-litert-lm-inference-is-not-available) | | |
| Web (early preview) | no | WebGPU | no |

The native library (LiteRT-LM v0.21.0) is downloaded at build time and checked
against a pinned SHA-256. The app still needs its
[platform setup](https://flutteredge.ai/docs/installation#3-platform-specific-setup):
Android `minSdk 30`, iOS 15.0 and the memory entitlements, macOS 14.0. On macOS
no companion library is needed: a `macos/Podfile` block from an earlier release
can be removed ([Desktop → macOS](https://flutteredge.ai/docs/desktop#macos)).

**NPU.** A bundle compiled for an NPU runs only there:

- **Google Tensor:** a Pixel with that Tensor generation, Android 16 or later;
- **MediaTek:** a phone with that SoC, Android 12 or later, whose NeuroPilot
  libraries apps can open;
- **Qualcomm:** a device with that SoC, on Android or on a Linux arm64 board;
- **Intel:** Windows x64 on Lunar Lake or Panther Lake. Windows does not check
  for the NPU before the load, so on a PC without one the error comes from the
  engine;
- **Apple Core AI:** macOS 27 or later on Apple silicon.

Anywhere else it is refused ([Where a model runs](#where-a-model-runs)). A
generic bundle runs on the NPU only where
[NVIDIA TensorRT-RTX](#nvidia-tensorrt-rtx-on-linux-x64-and-windows-x64-opt-in)
compiles it on the device; elsewhere it falls back to the GPU, then the CPU, and
prints why.

On the NPU prefer a Gemma 4 bundle. Most Gemma 3 bundles for Qualcomm read only
the start of a long prompt, with no error
([LiteRT-LM #3508](https://github.com/google-ai-edge/LiteRT-LM/issues/3508)); of
the 1B files only `…_sm8850` reads all of it.

On Windows a large Intel NPU bundle may copy its weights to
`%TEMP%\litert_ov_bank_<hex>.bin` at every load (5.55 GB for Gemma 4 12B), so
keep that much disk free. The close deletes the copy, and the next Intel NPU
load deletes what an app left behind
([Desktop → Windows NPU](https://flutteredge.ai/docs/desktop#windows-npu)).

On macOS, App Nap makes an app in the background generate and embed several
times slower. To work in the background, hold an activity for the duration:
`ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: …)` in
Swift, ended with `endActivity`.

### Where a model runs

Before it creates an engine, the native engine reads the bundle's header and
decides from it:

| The file | No `preferredBackend` | `preferredBackend` given |
|---|---|---|
| A generic bundle | GPU, then CPU | `gpu` / `cpu`: that backend, then the next. `npu`: the NPU, then GPU, then CPU where [NVIDIA TensorRT-RTX](#nvidia-tensorrt-rtx-on-linux-x64-and-windows-x64-opt-in) compiles it; elsewhere GPU, then CPU, with a notice |
| A text model declaring `backend_constraint` | the first of GPU, CPU it allows | only the backends it declares |
| A bundle compiled for an NPU (e.g. `…_qualcomm_sm8750.litertlm`) | the NPU | `npu`: the NPU; `gpu` / `cpu`: refused |
| A GPU_ARTISAN bundle ([below](#gpu_artisan-bundles--gpulitertlm-opt-in)) | the GPU | `gpu`: the GPU; `cpu` / `npu`: refused |
| An incomplete download | refused | refused |
| A file the reader does not understand | GPU, then CPU | the request, then the fallback order |

**Encoders.** An encoder you leave unset (`preferredVisionBackend`,
`preferredAudioBackend`) runs where the file says: its `backend_constraint` (the
CPU when that allows it), the NPU when it is compiled for one, else the CPU.

- Asking for a backend the file excludes is refused: the GPU for the Gemma 4 and
  Gemma 3n audio encoders, the CPU for the Gemma 3n vision encoder, the NPU for
  an encoder not compiled for it.
- An encoder compiled for the NPU runs only beside a text model on the NPU.
- `InferenceModel.activeVisionBackend` and `activeAudioBackend` report what was
  chosen; null for a bundle without that encoder. Encoders never fall back.

**Refusals.** A bundle that cannot run as asked is a `LiteRtLmBundleException`
with a `problem` (`incomplete`, `wrongBackend`, `unsupportedNpu`) and a message
that says what to do, before any engine is created. A bundle for another SoC of
the same vendor fails when the engine is created, and the error names the SoC it
was compiled for.

**Strict backend.** By default a load that fails on its backend tries the next
one, and `activeBackend` names what ran. `LiteRtLmEngine(backendFallback: false)`
makes exactly one attempt: on `preferredBackend`, or without one on the GPU (the
NPU for a bundle compiled for one, the first backend a constrained text model
allows). It throws a `BackendInitException` that names that backend and carries
LiteRT-LM's own reason:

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

Use it when another backend would be wrong rather than slow: a benchmark, an
NPU demo, or an app that would rather say so than load gigabytes again on the
CPU.

**Several models at once.** Natively `FlutterEdgeAi.openModel(spec, …)` keeps
several models open, such as one file on the CPU and the GPU. Each holds its own
weights and KV cache, and the app closes it. Not on the web. See
[Desktop → Several models at once](https://flutteredge.ai/docs/desktop#several-models-at-once).

**Thinking budget.** `LiteRtLmEngine(thinkingTokenBudget: 512)` caps how many
tokens each generation with `enableThinking: true` spends thinking, in every
model the engine builds, natively and on the web; null (the default) sets none.
`openChat(thinkingTokenBudget:)` sets it for one chat. At the budget the model
goes on to the answer or the tool call. Without one, a model can think until
`maxOutputTokens` and end the turn with an empty answer; Qwen3.5 needs one.

```dart
await FlutterEdgeAi.initialize(
  inferenceEngines: const [LiteRtLmEngine(thinkingTokenBudget: 512)],
);
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
try {
  final chat = await model.openChat(
    enableThinking: true,
    maxOutputTokens: 2048,
    modelType: ModelType.gemma4,
  );
  try {
    // Use the thinking chat.
  } finally {
    await chat.close();
  }
} finally {
  await model.close();
}
```

- The thinking counts towards `maxOutputTokens` and the context. Keep the budget
  below both, with room for the answer.
- It is per generation: in a tool loop, the generation after a tool result has
  its own budget.
- It applies only with thinking on. A model that reasons with thinking off too
  (Qwen3 4B Thinking 2507) is not capped then.
- A bundle that declares no thought channel is not capped. Natively the first
  message with thinking on prints a warning.
- A response format cannot be combined with it.
- On the GPU it slows decoding by about 20 to 40%.
- It is fixed when the engine is registered; `openChat(thinkingTokenBudget:)`
  overrides it for one chat. To change it, close the model, call
  `FlutterEdgeAi.reset()` (it drops every registration), and `initialize` again
  with every provider the app uses.
- A value outside 1..0x7fffffff is an `ArgumentError` when a model loads.

**Native log level.** `LiteRtLmEngine(nativeLogLevel: LiteRtLmLogLevel.verbose)`
sets the minimum severity of LiteRT-LM's own native log (`silent` turns it
off). The level is process-wide; null leaves it as it is. The GPU accelerator,
the NPU libraries and the drivers keep their own logs. Above `info`, debug
builds lose the lines from which a failed load names the backend a model
requires. The web ignores it.

### Inspecting a model file

`readLiteRtLmBundleInfo(path)` reads what a file says about itself, without its
weights (native only; `UnsupportedError` on the web):

```dart
final info = await readLiteRtLmBundleInfo(path);
info.isComplete;               // false for a download that stopped early
info.isCompiledForNpu;         // runs on the NPU only
info.npuTarget;                // e.g. Qualcomm SM8750 / Google Tensor_G5
info.visionEncoder?.npuTarget; // null: the encoder is not compiled
info.audioEncoder?.backendConstraint; // e.g. ['cpu']
info.hasMtpDrafter;            // can decode speculatively
for (final section in info.sections) {
  print('${section.dataType} ${section.modelType} ${section.items}');
}
```

A file that is not a `.litertlm` container, of another container version, or
with an unreadable header throws `LiteRtLmBundleException`.

### GPU_ARTISAN bundles (`*-gpu.litertlm`, opt-in)

litert-community's `*-gpu.litertlm` builds (`LiteRtLmModels.gemma4E2bIt.gpu`,
`gemma4E4bIt.gpu`, `gemma4_26bA4bIt.gpu`) run only on a GPU executor that is not
in LiteRT-LM's open source. Google ships it in its prebuilt LiteRT-LM library.
An app opts in to bundling that library in its own `pubspec.yaml` (the workspace
root's, if the app is a workspace member):

```yaml
hooks:
  user_defines:
    litertlm_dart:
      gpu_artisan: true
```

Such a bundle then loads on `PreferredBackend.gpu` only, on Android arm64, iOS,
macOS arm64, Linux x64 and arm64, and Windows x64. Every other bundle stays on
this package's build, and both can be open in one process. Without the define
the load is refused with the line to add.

- `ToolChoice.required` on Gemma 4, response formats, `createDecider` and
  `loraPath` are refused.
- A stopped turn is rebuilt from the history instead of rewound.
- Gemma 4 keeps the file's half precision above 2,048 tokens
  ([below](#wrong-digits-from-a-long-prompt-on-gpu)).
- The E2B and E4B `.gpu` files are text only. The 26B takes images and is
  16.4 GB.
- The web needs no define: `gemma4E2bIt.webGpu` runs on `@litert-lm/core`.
- On macOS a host `flutter test` (no `-d`) of an app with the define fails with
  an `install_name_tool` error when the app's directory path is longer than
  36 bytes ([flutter/flutter#194802](https://github.com/flutter/flutter/pull/194802)).
  Use a shorter path, or run host tests without the define.

Google's licence and notices are in `litertlm_dart`'s `NOTICES`. Size and
offline builds:
[litertlm_dart's build options](https://pub.dev/packages/litertlm_dart#build-options).

### Google Tensor NPU on Android (opt-in)

A bundle compiled for a Tensor NPU (`…_Google_Tensor_G5.litertlm`,
`…_Google_Tensor_G6.litertlm`) runs on a Pixel with that Tensor generation and
Android 16 or later (not a `BP2A` build). Opt in from the app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    litertlm_dart:
      google_tensor_npu: true
```

- A device that cannot run the bundle refuses it; nothing moves to the GPU or
  the CPU.
- The runtime is part of the Pixel's system image. Core's manifest declares it
  as an optional library, so the app adds nothing.
- Google's Tensor SDK terms cover the dispatch library the build adds
  (`litert/vendors/google_tensor/dispatch/TERMS_OF_USE.md` in LiteRT).
- An app can set several NPU opt-ins: the bundle picks the vendor.

### MediaTek NPU on Android (opt-in)

A bundle compiled for a MediaTek SoC (`…_mt6991.litertlm`,
`…_MediaTek_MT6991.litertlm`) runs on a phone with that SoC and Android 12 or
later. Opt in from the app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    litertlm_dart:
      mediatek_npu: true
```

- **Keep the context short.** Every turn replays the whole history in a fresh
  conversation
  ([LiteRT-LM #4256](https://github.com/google-ai-edge/LiteRT-LM/issues/4256)),
  so a long chat gets slower with every turn. Once the prompt is longer than one
  prefill chunk (128 tokens for Gemma 3 1B `…_mt6989`) the answer may ignore the
  question, and a WARNING is printed. For longer prompts use a generic build on
  the GPU or the CPU.
- A device that cannot run the bundle (another SoC, or a vendor that does not
  open its NeuroPilot libraries to apps) refuses it; nothing moves to the GPU or
  the CPU.
- The build downloads Google's `litert-npu-runtime-mediatek` 2.3.0 from Google
  Maven. `mediatek_npu_maven_url` names a mirror, `mediatek_npu_aar` a
  downloaded copy. Its `LICENSE` and `THIRD_PARTY_NOTICE.txt` stay in the hook's
  cache (the build prints where): add them to your app's licences.
- The NeuroPilot runtime is part of the phone's system. Core's manifest declares
  its libraries as optional, so the app adds nothing.

### Qualcomm NPU on Android and Linux arm64 (opt-in)

Qualcomm licenses its QNN runtime for redistribution inside an application only,
so this package does not ship it. Opt in from your app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true
```

Put it in the pubspec of the app you build, or in the workspace root's if that
app is a member of a pub workspace; pub ignores `user_defines` anywhere else.

The build then downloads `com.qualcomm.qti:qnn-runtime:2.53.0` from Maven
Central, checks its SHA-256, aligns the libraries to the 16 KB pages Google Play
requires, and bundles them into the Android app.

- **Size:** about 23 MB more to download and 90 MB more installed. The first NPU
  run copies the libraries out of the APK, so a phone that uses the NPU holds
  about 180 MB of them.
- **Licence:** setting the flag means accepting Qualcomm's AI Stack License (the
  hook prints the path of its `LICENSE.pdf`). Its notices reach your app's
  licence page.
- Without the flag, a bundle compiled for a Qualcomm NPU is refused with a
  message that says how to enable it.

Behind a proxy, the hook honours `HTTPS_PROXY`. Without access to Maven Central,
point it at a mirror or at the AAR itself:

```yaml
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true
      qualcomm_npu_maven_url: https://maven.example.com/maven2
      # or: qualcomm_npu_aar: third_party/qnn-runtime-2.53.0.aar
```

`qualcomm_npu_aar` is resolved against the pubspec that declares it and must be
the same file as Maven's.

**Linux arm64.** The same flag bundles the stack for Qualcomm Linux boards with
a Hexagon V68 to V81 DSP. The hook reads the libraries it needs from Qualcomm's
public QAIRT 2.53 SDK (about 35 MB of a 3.1 GB zip, 92 MB installed). Offline,
download `v2.53.0.261127.zip` yourself and point the hook at it:

```yaml
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true
      qualcomm_npu_qairt_zip: third_party/v2.53.0.261127.zip
```

- On the board, install Qualcomm's FastRPC library (`qcom-fastrpc1` on Ubuntu;
  Qualcomm's images ship it) and add the user to group `fastrpc`
  (`sudo usermod -aG fastrpc $USER`, then log in again). When either is missing,
  the load is refused with what to fix.
- Use the model compiled for your SoC, e.g.
  `LiteRtLmModels.gemma4E2bIt.npuQcs8275` from the catalog.
- A Linux x64 build ignores the flag.

**Embeddings.** The same flag runs the
[EmbeddingGemma 2 per-SoC bundles](#embeddinggemma-2-on-a-qualcomm-npu).

### NVIDIA TensorRT-RTX on Linux x64 and Windows x64 (opt-in)

With `nvidia_npu: true` in the app's `pubspec.yaml` (under
`hooks: user_defines: litertlm_dart:`), `PreferredBackend.npu` on Linux x64 and
Windows x64 is an NVIDIA RTX GPU (RTX 30, 40, 50, L4, L40) through NVIDIA's
TensorRT for RTX. It takes a **generic** `.litertlm`, compiled for the GPU on
the device at its first load. The driver and runtime requirements, the size and
NVIDIA's licence terms are in
[litertlm_dart's README](https://pub.dev/packages/litertlm_dart#npu-vendors).

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  preferredBackend: PreferredBackend.npu, // NVIDIA RTX, with nvidia_npu
);
```

- **Experimental.** Compare the speed with `PreferredBackend.cpu`: if NVIDIA's
  compiler fails, LiteRT-LM may run the model on the CPU and still report `npu`.
- Without the define, without an NVIDIA driver or on another GPU, the load
  prints why and tries the GPU, then the CPU
  (`LiteRtLmEngine(backendFallback: false)` refuses instead).
- It takes no embedding model.
- On a Windows PC with both an Intel NPU and an RTX GPU, `npu` is the RTX for a
  generic bundle and the Intel NPU for an `…_Intel_PTL` one. One process uses
  only one of them, whichever loads first. After Intel's, a generic bundle falls
  back to the GPU with a warning; after NVIDIA's, an `…_Intel_PTL` bundle is
  refused.

## Troubleshooting

### Windows ARM64: LiteRT-LM inference is not available

Symptom: a native Windows ARM64 build (a Snapdragon X laptop) succeeds, then
the first `.litertlm` model fails with `Failed to load dynamic library
'StreamProxy.dll'` (error 126). The build prints why.

Cause: LiteRT-LM has no Windows ARM64 build.

Fix: build the app for x64, which runs under Windows' x64 emulation, or use the
ONNX engine (`flutter_edge_ai_onnx`, with ONNX models), which supports Windows
ARM64. See [#326](https://github.com/DenisovAV/flutter_edge_ai/issues/326).

### FunctionGemma answers with nothing, or only `<pad>`, on the GPU

The GPU runs at half precision by default, and these weights do not survive it
when the file declares no activation type.

- `ModelType.functionGemma` needs nothing: on native platforms the engine gives
  such a file `ActivationDataType.float32` on the GPU.
- Gemma 3 270M (`ModelType.gemmaIt`) has the same problem, and the engine does
  not change it: pass `activationDataType: ActivationDataType.float32` to
  `getActiveModel`, or use the CPU.

### Wrong digits from a long prompt on GPU

At half precision Gemma 4 loses track of positions past about 2,048 tokens: it
copies numbers wrongly and misses tool calls
([LiteRT-LM #4001](https://github.com/google-ai-edge/LiteRT-LM/issues/4001)). So
a Gemma 4 model (`ModelType.gemma4`) loaded with `maxTokens` above 2,048 and no
`activationDataType` runs its GPU attempt at `ActivationDataType.float32`. The
CPU, the NPU and the web are not changed, and a value you pass wins.

What `float32` costs:

- **Speed:** a later first token, and slower decoding: from a few percent on a
  flagship phone to about 40% on a low-end one.
- **Memory:** a 4 GB phone can run out of it on a long prompt. Set
  `activationDataType: ActivationDataType.float16` in apps for low-RAM phones,
  or keep `maxTokens` at 2,048 or less.
- **Loading:** on some Adreno GPUs every cold start creates the engine twice,
  which adds a few seconds.

### The first GPU load is slow

The first GPU load of a model compiles its GPU programs, which can take tens of
seconds on a phone. Later loads read them from the cache. They are compiled
again after an upgrade of this package that changes the native GPU code (1.25.0
does), and for another `activationDataType`.

### `Qwen3-0.6B.litertlm` fails to load

Symptom: the engine fails to create with `piece must not include null
character` in the native error.

Cause: the repository
[litert-community/Qwen3-0.6B](https://huggingface.co/litert-community/Qwen3-0.6B)
replaced the file's tokenizer, and a copy downloaded before that keeps the old
one under the same name.

Fix: uninstall the model and install it again, or install the catalog's build
(`LiteRtLmModels.qwen3_0_6b.dynamicInt4`). See
[#659](https://github.com/DenisovAV/flutter_edge_ai/issues/659).

### `dlopen` / "library not found" (`libLiteRtLm`)

A stale Native Assets cache can leave the library out of the build, which shows
as a `dlopen` "no such file" on the first inference. Fix it with a clean
rebuild:

```bash
flutter clean
rm -rf ~/Library/Caches/litertlm_dart/native        # macOS
rm -rf ~/.cache/litertlm_dart/native                # Linux
# Windows: rmdir /s /q "%LOCALAPPDATA%\litertlm_dart\native"
flutter pub get
```

### Android: a `StateError` about `libLiteRtLm` when a model loads

The app, or another package, loaded `libLiteRtLm` itself before flutter_edge_ai
did, without `RTLD_GLOBAL` (as `System.loadLibrary` does). Android cannot repair
that afterwards. Load it with `RTLD_GLOBAL`, or leave the loading to this
package. See [#447](https://github.com/DenisovAV/flutter_edge_ai/issues/447).
