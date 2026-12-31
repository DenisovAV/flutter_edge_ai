# genkit_flutter_edge_ai

Genkit Dart plugin for [flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai): on-device chat, embeddings, image generation, speech and decisions as Genkit models, with any model a registered flutter_edge_ai engine runs ([models](https://flutteredge.ai/docs/models)), fully offline.

<p align="center">
  <img src="https://raw.githubusercontent.com/DenisovAV/flutter_edge_ai/main/packages/genkit_flutter_edge_ai/assets/cover.jpeg" alt="genkit_flutter_edge_ai_cover">
</p>

> **0.13.0 has one action per role** (`flutter-edge-ai/model`,
> `flutter-edge-ai/embedder`, …) built by `flutterEdgeAi(...)`; load-time
> settings moved from the request options to the role's loader. See the
> [migration guide](https://flutteredge.ai/docs/migration). The package was
> renamed from [`genkit_flutter_gemma`](https://pub.dev/packages/genkit_flutter_gemma)
> in 0.7.0.

## Features

One Genkit action per flutter_edge_ai role, each running the model that role has
active (or the one your loader returns):

| Action | Ref | What it does |
|---|---|---|
| `flutter-edge-ai/model` | `flutterEdgeAi.model()` | chat: text, images and audio in, streaming, tools, JSON output, thinking |
| `flutter-edge-ai/embedder` | `flutterEdgeAi.embedder()` | one vector per document: text, images, audio or all of them combined |
| `flutter-edge-ai/image-generator` | `flutterEdgeAi.imageGenerator()` | a prompt to PNG images, with progress chunks (experimental) |
| `flutter-edge-ai/speech-to-text` | `flutterEdgeAi.speechToText()` | 16 kHz mono 16-bit audio to text |
| `flutter-edge-ai/text-to-speech` | `flutterEdgeAi.textToSpeech()` | text to a WAV; streamed as `audio/L16` chunks |
| `flutter-edge-ai/decider/<name>` | `flutterEdgeAi.decider(name)` | a Decider's answer as Jev JSON (experimental) |

- Multimodal input: several images and one audio clip per user message, from `data:` URIs, `file://` paths, absolute paths or `http(s)://` URLs (each download at most 20 MiB, 30 s for all of a request's downloads; a cancel aborts them). A part without a `contentType` is typed from its URI, the served Content-Type, its extension or its bytes; a part the model cannot take is refused with `INVALID_ARGUMENT`, never dropped
- Tool use with Genkit's `toolChoice` (`auto`, `required`, `none`), parallel calls, each with a `ref` that no other call of the turn has
- Structured JSON output: the schema goes into the prompt, and to flutter_edge_ai's `responseFormat` when the loaded model enforces it
- Context-window trimmer middleware (`trimContext`)
- On-device routing decisions for `genkit_hybrid`: `DeciderRouteClassifier.load` and `deciderRouteClassifier`
- `finishReason` from how the engine says the turn ended: `stop`, `length` (the `maxOutputTokens` cap or a full context), `aborted` (a stopped turn), or `unknown` when the engine cannot say exactly, as for every built-in AI reply (always `stop` in 0.13)
- `latencyMs`, and token usage in `response.usage`: the turn's counts, a count the turn lacks taken from the request's session, with time to first token and tokens/s under `usage.custom`
- One error table for every role, with statuses a `genkit_hybrid` router can act on ([Errors](#errors))

## Supported Models

Any model a registered engine runs: the plugin uses the loaded model's own type
(chat template, tool format). Which models run where:
[models](https://flutteredge.ai/docs/models).

## Setup

`genkit_flutter_edge_ai` depends only on the **core** `flutter_edge_ai` package — it
stays engine-agnostic. Since the 1.0.0 architecture split (released under the
old `flutter_gemma` name), the inference engines and
embedding backends ship as **separate, opt-in packages**, and the core
registers none of them by default. Your app must add the packages it needs and
register their providers in `await FlutterEdgeAi.initialize()`.

| Package | Provider | Add it when you use… |
|---|---|---|
| `flutter_edge_ai_litertlm` | `LiteRtLmEngine()`, `LiteRtEmbeddingBackend()` | `.litertlm` models (every platform, incl. desktop) and LiteRT embeddings (EmbeddingGemma 1 and 2, Gecko) |
| `flutter_edge_ai_onnx` | `OnnxEngine()`, `OnnxEmbeddingBackend()` | ONNX models and embeddings |
| `flutter_edge_ai_llama` | `LlamaEngineProvider()` | `.gguf` models through llama.cpp |
| `flutter_edge_ai_builtin_ai` | `BuiltInAiEngine()` | the OS's own model (Gemini Nano, Apple Foundation Models, Phi Silica) or the browser's Prompt API (Chrome, Edge) |
| `flutter_edge_ai_embeddings` | `GemmaEmbeddingTokenizers()` | tokenizers for `.tflite` and `.onnx` text embeddings (on the web, `.onnx` only; an EmbeddingGemma 2 `.litertlm` needs none) |

```yaml
# pubspec.yaml (your app)
dependencies:
  genkit: ^1.0.1
  genkit_flutter_edge_ai: ^0.14.3
  flutter_edge_ai: ^2.9.7
  flutter_edge_ai_litertlm: ^1.26.0  # only the engines/backends you actually use
  flutter_edge_ai_embeddings: ^2.3.4  # the tokenizers an embedding backend needs
```

```dart
// main() — register the providers from the packages you added above.
await FlutterEdgeAi.initialize(
  inferenceEngines: const [LiteRtLmEngine()],
  embeddingBackends: const [LiteRtEmbeddingBackend()],
  embeddingTokenizers: const [GemmaEmbeddingTokenizers()],
);
```

> If you skip registration, `getActiveModel` throws a `StateError` naming the
> model's `ModelFileType` and the engines that are registered. Through Genkit
> that error comes back in the result of `ai.generate`, not as an exception —
> see the check in the Quick Start.

## Quick Start

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
// Engines/backends are opt-in (see Setup) — register the ones you need.
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

// Initialize and install model (host app responsibility)
await FlutterEdgeAi.initialize(
  inferenceEngines: const [LiteRtLmEngine()],
  embeddingBackends: const [LiteRtEmbeddingBackend()],
  embeddingTokenizers: const [GemmaEmbeddingTokenizers()],
);
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm, // the default, .task, runs only on flutter_edge_ai_mediapipe 1.4.x
).fromNetwork(
  // On web, install gemma-4-E2B-it-gpu.litertlm from the same repository
  // (LiteRtLmModels.gemma4E2bIt.webGpu), with WebStorageMode.streaming.
  'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/main/gemma-4-E2B-it.litertlm',
).install();

// Create Genkit with the plugin. Each role runs the model it has active;
// load-time settings (context window, backends, media encoders) go in the
// role's loader.
final ai = Genkit(plugins: [
  flutterEdgeAi(
    model: () => FlutterEdgeAi.getActiveModel(maxTokens: 4096),
  ),
]);

// Generate
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'Hello!',
);
final reason = response.finishReason;
if (reason != FinishReason.stop &&
    reason != FinishReason.length &&
    reason != FinishReason.unknown) {
  throw response.cause ??
      StateError(response.finishMessage ?? 'The model stopped: $reason');
}
print(response.text);
```

In genkit 1.0 `ai.generate` does not throw when the generation fails. It returns
a result whose `finishReason` is `failed` (or `aborted` for a cancel), with the
error in `error` and the original exception in `cause`. A missing engine, an
invalid option and a cancel all arrive this way, so check the result before you
show its text: without the check a failure prints an empty line.

## Loaders and options

Load-time settings belong to the model, not to a request: each role has a
**loader** that returns its model before every request, and the defaults are
core's active models (`FlutterEdgeAi.getActiveModel()`, `getActiveEmbedder()`,
`getActiveImageGenerator()`, `getActiveStt()`, `getActiveTts()`). Core reuses
the loaded model while nothing changed. Pass your own loader for other
settings, or to hand over a model you opened and own; the plugin never closes
what a loader returns.

**Pass the same arguments as every other `getActive*` call in your app.** Core
keeps one model per role and rebuilds it whenever a call asks for other
arguments: a default loader (`getActiveModel()`, a 1024-token window and no
encoders) next to your own `getActiveModel(maxTokens: 4096, supportImage:
true)` would close and rebuild your model on every Genkit request, and yours
again at your next call. The same holds for `getActiveStt`, `getActiveTts` and
`getActiveImageGenerator` (their backend, language and defaults); the embedder
is reused when it covers the request's modalities. So when the app loads a
role itself, give the plugin a loader with those arguments:

```dart
final edge = flutterEdgeAi(
  model: () => FlutterEdgeAi.getActiveModel(
    maxTokens: 4096, // the context window: input and output together
    supportImage: true,
    preferredBackend: PreferredBackend.gpu,
  ),
  embedder: () => FlutterEdgeAi.getActiveEmbedder(supportImage: true),
  textToSpeech: () => FlutterEdgeAi.getActiveTts(language: 'en'),
);
final ai = Genkit(plugins: [edge]);
```

Per-request values are `FlutterEdgeAiModelOptions`, as the request's `config`
or the ref's default (`flutterEdgeAi.model(config: ...)`):

```dart
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'Hello!',
  config: FlutterEdgeAiModelOptions(temperature: 0.5, topK: 40),
);
```

| Option | Type | Default | Description |
|---|---|---|---|
| `maxOutputTokens` | `int?` | null | Cap on the tokens generated for one reply (`openChat(maxOutputTokens:)`), at most the loaded context window. `.litertlm`, ONNX and GGUF honour it, and built-in AI on Android and Apple (Windows and the web ignore it). |
| `temperature` | `double?` | model's own | Sampling temperature |
| `topK` | `int?` | model's own | Top-K sampling; `1` is greedy |
| `topP` | `double?` | model's own | Top-P (nucleus) sampling |
| `randomSeed` | `int?` | 1 (ONNX, or a `.litertlm` that ships one: the model's own) | Random seed for sampling |
| `enableThinking` | `bool?` | false | Thinking mode on models that support it; the reasoning reaches you only with `generateStream` (a `ReasoningPart` per chunk): a blocking `generate` returns the reply alone, as core's blocking chat drops it |
| `maxFunctionBufferLength` | `int?` | null | Max token buffer for streaming tool-call arguments |
| `thinkingTokenBudget` | `int?` | engine's | Cap on the tokens spent thinking in one reply; needs `enableThinking: true`. `.litertlm` (native and web), llama |
| `repetitionPenalty` | `double?` | engine's | Penalty on tokens already in the context: finite and above 0, `1.0` is none. Native `.litertlm` (1.0 or more), ONNX, llama |
| `visualTokenBudget` | `int?` | model's | Vision tokens per image, sent only when the request carries an image; the model decides which values it takes (Gemma 4 E2B: 70, 140, 280). Native `.litertlm` Gemma 4 |

A model or engine without `thinkingTokenBudget`, `repetitionPenalty` or
`visualTokenBudget` refuses it with `UNIMPLEMENTED`; a value the model does not
take is `INVALID_ARGUMENT`. Under `genkit_hybrid` an `UNIMPLEMENTED` request
moves to the cloud target, so set these options only where the local model
takes them.

The tool choice is Genkit's own `toolChoice:`, the system instruction Genkit's
`system:` or a system message. Every option is checked before a model loads: a
value of the wrong type, a fraction for an integer, a value below its minimum,
or a key the table does not list is an `INVALID_ARGUMENT`; a 0.12 option
(`maxTokens`, `supportImage`, a backend, `toolChoice`, `systemInstruction`)
names where it moved. A `maxOutputTokens` larger than the loaded model's
context window is an `INVALID_ARGUMENT` once it is loaded.

Images and audio reach the chat when the request carries them; the model must
have been loaded with the matching encoder (`getActiveModel(supportImage:
true)`), or the request fails with `FAILED_PRECONDITION`.

"Model's own" is the sampler a native `.litertlm` file ships, else the defaults
its family publishes (`SamplingParams.forModelType` in `flutter_edge_ai`).
Native `.litertlm` takes each request's own values on the CPU and the GPU
(`flutter_edge_ai_litertlm` 1.22.0, LiteRT-LM 0.20), web `.litertlm` does too
(`@litert-lm/core` 0.20.0, measured on WebGPU with Gemma 4 E2B's GPU export),
and the NPU decodes greedily.

## Streaming

```dart
final stream = ai.generateStream(
  model: flutterEdgeAi.model(),
  prompt: 'Write a story.',
);

final reply = StringBuffer();
await for (final chunk in stream) {
  reply.write(chunk.text); // update your UI with reply.toString()
}
// A failure ends the stream normally; the result says what happened.
final result = await stream.onResult; // check finishReason as in Quick Start
```

## Tool Use

```dart
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'What is the weather in Paris?',
  tools: [weatherTool],
);
```

Tool `ref`s travel as call ids both ways (0.10.0, with `flutter_edge_ai`
2.4.0): a tool request's `ref` is the call's `FunctionCallResponse.id`, or
`call_0`, `call_1`, … when the engine gives none (`flutter_edge_ai_llama` gives its own),
and never repeats within a turn; in the history the plugin sends back, a
request's `ref` becomes its call's id (`Message.toolCall(calls:)`) and a tool
response's `ref` its `toolCallId`. What the model writes before its calls
("Let me check the weather.") comes back as a `TextPart` before the tool
requests it precedes, where the engine's chat records it; in the history a
model message's text before each run of tool requests becomes that run's
tool-call `narration`.

The model is offered the request's tools whatever it is: a model whose engine
has no tool path takes them with a warning from core, not an error. Route
tool requests away from such a model with genkit_hybrid's
`HybridTarget.onDevice(ref, supports: {...})`.

Write Genkit's `toolChoice:` as `toolChoice: .none`: genkit 1.0 and `flutter_edge_ai` both export a
`ToolChoice`, so in a file that imports both without a prefix,
`ToolChoice.none` is an `ambiguous_import` error.

## Structured Output

The plugin advertises `output: ['text', 'json']`. Genkit asks for constrained
output whenever you pass an `outputSchema` (a `schemantic` type). The plugin
always writes the schema into the prompt as instructions, the way Genkit's
`simulateConstrainedGeneration()` middleware does (adding the middleware as
well is harmless: the schema is written once, and the middleware turns the
native path below off). Pass `outputConstrained: false` to leave the prompt
alone.

When the request has no tools and no `enableThinking`, and the loaded model
accepts the schema (`InferenceModel.refusalFor` returns null), the schema is
also sent to flutter_edge_ai as the chat's `responseFormat`: the engine
constrains decoding to it and flutter_edge_ai checks the model's reply text.
Whether the loaded model enforces a format, and which schema keywords, is its
`structuredOutputSupport`. A schema the model refuses, one outside
flutter_edge_ai's dialect (a type union, a recursive type, `format`,
`oneOf`/`anyOf`, an `additionalProperties` schema), or one the engine rejects at
the first send, is not an error: the request runs prompt-only, as it did
before any engine could enforce a schema. Genkit's references to a type's
definitions (`$ref`, `$defs`, and the single `allOf` schemantic writes for a
field with a description) are inlined first. A structured request opens a
session of its own, so it counts against the model's `maxConcurrentSessions`;
a prompt-only one does not.

```dart
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'Give me a pancake recipe.',
  outputSchema: Recipe.$schema, // any @Schema()-annotated type
);

final Recipe? recipe = response.output;
```

A structured turn that does not end in a value of the schema fails with a
`GenkitException` (inside `ai.generate`, a result with
`FinishReason.failed`) whose `cause` is flutter_edge_ai's exception, carrying
the partial or non-conforming text. None of these statuses sends the request
to another model through `genkit_hybrid`'s router. A reply that failed its
schema would fail the same way again, and whether the prompt may go to the
cloud is the app's decision.

| flutter_edge_ai | Status |
|---|---|
| `IncompleteStructuredOutputException`, `end: outputLimit` (raise `maxOutputTokens`) or `end: contextLimit` (the context window) | `OUT_OF_RANGE` |
| `ContextLimitException`: the input did not fit what the context window had left (on any request, structured or not; the chat is as before the turn) | `OUT_OF_RANGE` |
| `… end: closed` (model closed or replaced mid-turn) or `end: stopped`, not by your cancel | `ABORTED` |
| your cancel | `CancelledException` |
| `NonConformingStructuredOutputException` (an engine bug), or an engine whose `structuredOutputSupport` lists keywords outside the dialect | `FAILED_PRECONDITION` |

Core's check covers the model's text, not `response.output`: Genkit's `json`
format reads the value with `extractJson`, which prefers a fenced block inside
the text and never parses the whole text first. A checked object whose string
field holds a Markdown code block printing 42 comes back as the number `42`.
So validate `response.output` on this path too, or decode the checked text in
`response.text` yourself.

On the prompt-only path Genkit does not check the reply against the schema,
so validate `response.output` yourself. What you get depends on the reply:

- **No JSON at all** (or an object cut off mid-way): the result still finishes
  with `FinishReason.stop`, `response.output` is null and `response.error` says
  why.
- **A JSON object with the wrong fields**: `response.output` is not null and
  `response.error` is null. A missing field reads as null, and reading a field
  of the wrong type throws.
- **A bare number, string or array** — prose such as "Serves 4 people" is
  enough, because the `4` is extracted: `ai.generate` throws a `TypeError`
  instead of returning a result.

The schema goes into the first system message, or into the last user message
when there is none.

## Context-Window Trimming

On-device models run with a fixed, small context window (the loader's
`maxTokens`, 1024 by default). A long multi-turn chat overflows it and the native
runtime fails to allocate the KV cache mid-generation.
`trimContext(maxInputTokens:)` keeps system messages, the latest user message
and its newest model/tool round together. Older rounds are kept whole,
newest first, while they fit. Older turns are considered only when the full
current turn fits. If there is no user message, an over-budget request keeps
the system messages and the latest non-system message.

```dart
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'Continue our conversation…',
  messages: longHistory,
  use: [trimContext(maxInputTokens: 800)],
);
```

`maxInputTokens` is required: the loader's window minus the room the reply
needs, e.g. `getActiveModel(maxTokens: 4096)` with up to 512 reply tokens →
`trimContext(maxInputTokens: 3584)`. The request's config is not read (it
carries no window). A requested output schema is held back from the budget as
well, since it is written into the prompt after the trimmer runs.
Token counts are estimated using characters divided by four and a flat cost
per media part. If the required messages exceed the budget, they are forwarded
and a warning is printed.

## Embeddings

```dart
// Install an embedder (host app responsibility); EmbeddingGemma 2 takes
// images and audio too.
await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork('https://huggingface.co/.../embeddinggemma-300M.tflite')
    .tokenizerFromNetwork('https://huggingface.co/.../sentencepiece.model')
    .install();

final embeddings = await ai.embed(
  embedder: flutterEdgeAi.embedder(),
  documents: [
    DocumentData(content: [TextPart(text: 'Flutter is a UI toolkit.')]),
    DocumentData(content: [TextPart(text: 'Dart is a programming language.')]),
  ],
);
```

Texts are embedded as search queries unless the options say otherwise;
EmbeddingGemma prefixes queries and documents differently, so embed what you
index as documents. `taskType` takes all nine of flutter_edge_ai's `TaskType`
names:

```dart
final documentVectors = await ai.embed(
  embedder: flutterEdgeAi.embedder(),
  documents: chunks,
  options: FlutterEdgeAiEmbedderOptions(taskType: 'retrievalDocument'),
);
```

`visionTokensPerImage` sets the image budget of one request, on the documents
that carry an image; unset, the embedder's. An embedder without per-request
budgets is `UNIMPLEMENTED`; EmbeddingGemma 2 takes values up to the budget it
was loaded with. Vectors of one image under
different budgets differ: store and compare only vectors of one budget.

Each document becomes one `EmbeddingInput` and one vector: its text parts
joined, its images in order and one audio clip, a combined input when it has
more than one part. Media load as a model request's do. Load the embedder with
the modalities you send (`embedder: () =>
FlutterEdgeAi.getActiveEmbedder(supportImage: true, supportAudio: true)`): a
modality it was loaded without is `FAILED_PRECONDITION`, and an engine that
embeds one part per vector refuses a combined input as `UNIMPLEMENTED`. A
document with no text, image or audio, a second audio clip, or another media
type (video, PDF) is `INVALID_ARGUMENT`. The loader is asked on every request,
so the embedder follows a model core replaced or closed in between.

## Image generation (experimental)

```dart
final result = await ai.generate(
  model: flutterEdgeAi.imageGenerator(),
  prompt: 'a red fox, watercolor',
  config: FlutterEdgeAiImageOptions(width: 512, height: 512, steps: 4, count: 2),
);
final pngs = [
  for (final part in result.message!.content)
    if (part.isMedia) part.media!.url, // data:image/png;base64,...
];
```

The user text becomes core's `TextToImageRequest`; `negativePrompt`, `width`,
`height`, `steps`, `guidanceScale`, `seed` and `count` are per request, and
unset ones are the generator's defaults. The reply holds one `image/png` media
part per image; `usage.outputImages` counts them and `usage.custom` carries
each image's `seeds` and `elapsedMs` and the `backend`. With `generateStream`,
each progress report arrives as a chunk with no content and
`custom: {progress: {phase, step, steps}}`; a chunk your consumer cannot take
cancels the generation and fails the request with that error. A Genkit cancel
cancels the generation, also while the PNGs are encoded. The request takes one user message of text: media, a history,
tools or an output schema are `INVALID_ARGUMENT`. A model that does not fit in
memory is `RESOURCE_EXHAUSTED`.

## Speech

```dart
// Speech to text: one audio part, WAV of 16-bit PCM, mono, 16 kHz.
// (Message is Genkit's: import flutter_edge_ai with `hide Message`.)
final transcript = await ai.generate(
  model: flutterEdgeAi.speechToText(
    config: FlutterEdgeAiSttOptions(language: 'en'),
  ),
  messages: [
    Message(role: Role.user, content: [
      MediaPart(media: Media(url: wavDataUri, contentType: 'audio/wav')),
    ]),
  ],
);

// Text to speech: one audio/wav part at the model's sample rate.
final speech = await ai.generate(
  model: flutterEdgeAi.textToSpeech(),
  prompt: 'Hello from the device.',
);
final wav = speech.media!.url; // data:audio/wav;base64,...
```

Speech-to-text takes exactly one audio part: a WAV of 16-bit PCM, mono, 16 kHz,
or `audio/L16;rate=16000` (headerless). The plugin does not resample: anything
else is `INVALID_ARGUMENT` naming the format (`audio/L16` is read as
little-endian, as Gemini writes it; add `endianness=big` for RFC 2586's
network order). Core cannot stop a transcription or a synthesis, so a Genkit
cancel drops the result at once, and the role's next request waits until the
dropped one has ended, at most 60 s (core's own close limit); past that the
role is released with a printed warning. Text-to-speech takes the
user text and no options: the language and voice are the loader's
(`getActiveTts(language:)`). With `generateStream`, a synthesizer that streams
sends each chunk as `audio/L16;rate=<rate>;channels=1` (little-endian), and
the reply still holds the whole WAV; a cancel stops the stream and the request
ends once it has stopped (at most 60 s). A chunk your stream consumer cannot take fails the
request with that error and stops the synthesis; output already sent is never
repeated on another model.

## Deciders (experimental)

```dart
final edge = flutterEdgeAi(
  deciders: {
    'route': () async {
      final embedder = await FlutterEdgeAi.getActiveEmbedder();
      return embedder.createDecider(options: [
        DeciderOption('billing', examples: [EmbeddingInput.text('refund my order')]),
        DeciderOption('support', examples: [EmbeddingInput.text('the app crashes')]),
      ]);
    },
  },
);
final ai = Genkit(plugins: [edge]);
final answer = await ai.generate(
  model: flutterEdgeAi.decider('route'),
  prompt: 'My card was charged twice',
  outputFormat: 'json',
);
print(answer.output); // {type: choice, choice: billing}
```

Each named loader runs on its decider's first request (or warm-up); the decider
is kept, and loaded again once it is closed. The last user message (its text,
images and audio) is chosen on; `FlutterEdgeAiDecideOptions(among:, topK:)` go
to `choose`. The reply is the answer as Jev JSON (`DeciderAnswer.toJevJson`):
an abstain is an answer with `choice: null`, not an error. Earlier messages are
context, which only a decider whose capabilities take it accepts
(`INVALID_ARGUMENT` otherwise); a system message is `INVALID_ARGUMENT`.
`topK` caps the options the decider ranks; the Jev JSON reply carries the
choice (and, when calibrated, every probability), not the ranking. A decider
of any kind works: an embedding decider, `InferenceModel.createDecider` or
`DecisionModel.createDecider`.

The reply has one of three Jev shapes, by the decider's question type:

| `type` | Fields |
|---|---|
| `choice` | `choice` (an option id, or `null` for an abstain); `probabilities` and `confidence` when calibrated |
| `noul` | `noul`: the probability of `yes` |
| `score` | `score` (the expected level), `legend`, `probabilities`, `confidence` |

The package exports no schema for it: the useful one names your decider's
labels, which only your app knows. Build it with schemantic, for example to
give a `genkit_hybrid` router's cloud fallback the same shape to fill:

```yaml
# pubspec.yaml (your app)
dependencies:
  schemantic: ^1.0.0
```

```dart
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:schemantic/schemantic.dart';

final routeSchema = SchemanticType.from<Map<String, Object?>>(
  jsonSchema: {
    'type': 'object',
    'properties': {
      'type': {'const': 'choice'},
      'choice': {'type': ['string', 'null'], 'enum': ['billing', 'support', null]},
    },
    'required': ['type', 'choice'],
  },
  parse: (json) => Map<String, Object?>.from(json as Map),
);

Future<Map<String, Object?>?> route(Genkit ai, String text) async {
  // The same outputSchema goes to a genkit_hybrid router.generate(...),
  // whose cloud fallback then answers in this shape.
  final r = await ai.generate(
    model: flutterEdgeAi.decider('route'),
    prompt: text,
    outputSchema: routeSchema,
  );
  return r.output;
}
```

## Warm-up

`edge.warmUp(ref)` loads the role behind a ref ahead of its first request,
which then reuses it; an image generator also compiles what a first generation
would (`ImageGenerator.warmUp()`). It is what `genkit_hybrid` takes:
`HybridTarget.onDevice(flutterEdgeAi.model(), warmUp: edge.warmUp)`.

## Errors

Every role maps what flutter_edge_ai throws through one table; the core error
is the `GenkitException`'s `cause`. Inside `ai.generate` an error comes back as
a result with `FinishReason.failed`.

| flutter_edge_ai | Status |
|---|---|
| no active model of the role, `BackendInitException` | `UNAVAILABLE` |
| no registered provider runs the model here, `UnsupportedError`, `ImageGenUnsupportedException`, `UnsupportedEmbeddingCombinationException`, `DeciderUnsupportedException` | `UNIMPLEMENTED` |
| `ImageGenMemoryException` | `RESOURCE_EXHAUSTED` |
| `ContextLimitException`, `EmbeddingInputTooLongException`, `DeciderInputTooLongException` | `OUT_OF_RANGE` |
| a bad request, `ArgumentError`, `EmbeddingFormatNotSupportedException` | `INVALID_ARGUMENT` |
| an embedder load the engine refused (`EmbeddingLoadException`), a modality or encoder the model was loaded without, `DeciderSpaceMismatchException`, another `StateError` (a model closed mid-turn among them) | `FAILED_PRECONDITION` |
| a model closed under the request, after one retry with the loader's next model | `ABORTED` |
| your cancel | `CancelledException` |
| an engine failure (`EmbeddingEngineException`, `DeciderEngineException`, another `ImageGenException`) | `INTERNAL` |

`genkit_hybrid` moves a call to a cloud target only on `UNAVAILABLE`,
`DEADLINE_EXCEEDED`, `RESOURCE_EXHAUSTED` and `UNIMPLEMENTED`. Every other
status, `INTERNAL` included, and an error without a Genkit status stay on the
device (they can move only to another on-device target): an engine failure or
a model closed under the request never takes the prompt to the cloud. Errors
of a turn that already started go through the same table. Structured
output has its own statuses ([Structured Output](#structured-output)).

## Routing with a Decider (experimental)

`DeciderRouteClassifier.load` lets a [genkit_hybrid](https://pub.dev/packages/genkit_hybrid) router
decide on the device, with an EmbeddingGemma 2 decider (or `InferenceModel.createDecider`, or a
decision model's `DecisionModel.createDecider`), which of its targets a request goes to. The
decider's options are the labels; the policy maps them to targets:

```dart
// ignore_for_file: experimental_member_use
final intents = DeciderRouteClassifier.load(() async {
  final embedder = await FlutterEdgeAi.getActiveEmbedder();
  return embedder.createDecider(options: [
    DeciderOption('smalltalk', examples: [
      EmbeddingInput.text('how are you today?'),
      EmbeddingInput.text('tell me something nice'),
    ]),
    DeciderOption('code', examples: [
      EmbeddingInput.text('write a parser in Rust'),
      EmbeddingInput.text('why does this SQL query time out?'),
    ]),
  ]);
}); // loading starts now

// The decider fails a call whose text is over its input limit, so a rule takes
// those first. It measures what the decider reads (the last user message) and
// decides nothing under the limit, so the classifier is still asked.
const maxClassifiedChars = 3000;
final tooLongToClassify = RouteRule.custom('tooLongToClassify', (request) {
  final text = request.lastUserText;
  if (text == null ||
      text.trim().isEmpty ||
      text.length <= maxClassifiedChars) {
    return null;
  }
  return const RouteDecision.prefer(kCloud, reason: 'too long to classify');
});

final router = defineHybridRouter(
  ai, // Genkit(plugins: [edge]), edge = flutterEdgeAi(...), no default model
  targets: {
    kOnDevice: HybridTarget.onDevice(
      flutterEdgeAi.model(),
      warmUp: edge.warmUp,
    ),
    kCloud: HybridTarget.cloud(googleAI.gemini('gemini-2.5-flash')),
  },
  cloudPlugins: [googleAI(apiKey: apiKey)],
  policies: {
    'smart': RoutePolicy(
      rules: [tooLongToClassify],
      classifier: intents,
      labels: {
        'smalltalk': RouteDecision.prefer(kOnDevice),
        'code': RouteDecision.prefer(kCloud),
      },
    ),
  },
  defaultPolicy: 'smart',
);
await router.warmUp(); // the decider and the on-device model, before the first request
```

- The decider must answer a Choice question. With a Noul or a Score one the call and the warm-up
  fail; see [Route on a Noul decider](#route-on-a-noul-decider).
- The last user message's text is classified (or what `text:` picks); none is an abstain
  (`noText`), which goes to the policy's `onAbstain` (default `RouteDecision.only(kOnDevice)`).
- `DeciderRouteClassifier.load` owns its decider: loading starts when it is created, and a load
  that fails fails the requests waiting for it (never routed around) and runs again at the next
  request. `reload()` refits: the old decider answers until the new one is ready, then is closed;
  a failed reload keeps it. `close()` closes the decider.
- To keep the decider yourself, `deciderRouteClassifier(() => decider)` asks your provider per
  request: return the pending Future while it loads (the request waits, with no limit unless the
  call has a Genkit cancel token), null when there is none (the classifier is unavailable — the
  call fails unless the policy sets `onUnavailable`). A Future that fails fails the call; drop it
  from your cache so the next request retries. This classifier never closes your decider.
- A decider closed by a refit is asked for once more; one whose embedder was replaced under it
  chooses once more. Still closed, the classifier is unavailable, and `route.reason` says why.
  A decision model that fails (`DeciderEngineException`) closes itself and its deciders: hand
  out a decider of the one `FlutterEdgeAi.getActiveDecisionModel()` builds next.
- `edge.warmUp(ref)` loads the model through its loader, so the first request reuses it.
- Every other decider error fails the call, never an abstain, an input over the embedder's or the
  model's limit included. To route such a request instead, put a `RouteRule.custom` before the
  classifier that decides only when `request.lastUserText` is too long and returns null otherwise
  (the limit is in tokens, so a character count is an estimate). It skips the classifier: no label
  applies to that request, so in a policy with a label that must stay on the device make it
  `RouteDecision.only(kOnDevice)`, not the cloud. `RouteRule.inputSize` does not fit here: it
  decides every request, so the classifier is never asked, and it counts the system prompt and the
  history too.
- The route info carries the label, the decider's abstain signal as `score`, the margin, and its
  method, calibration, space id and timings under `details`.

### Route on a Noul decider

A Noul decider answers with the probability of `yes`, and the threshold is the app's choice, so
the classifier is a few lines of your own. A `RouteRule` cannot do it: rules are synchronous.

```dart
/// `yes` when the probability of yes reaches [threshold], else `no`.
final class NoulRouteClassifier extends RouteClassifier {
  const NoulRouteClassifier(this.decider, {required this.threshold});

  /// From a model trained on a Noul question; the app keeps it open.
  final Decider decider;
  final double threshold;

  @override
  String get name => 'noul';

  @override
  Future<RouteVerdict> classify(
    RouteRequest request, {
    CancellationToken? cancel,
  }) async {
    final text = request.lastUserText;
    if (text == null || text.trim().isEmpty) {
      return const RouteVerdict.abstain('noText');
    }
    final token = CancelToken();
    final detach = cancel?.onCancel(() => token.cancel('Genkit cancelled'));
    try {
      final answer = await decider.choose(
        DeciderInput(EmbeddingInput.text(text)),
        cancelToken: token,
      );
      final yes = answer.noul!; // null when the decider is not a Noul one
      return RouteVerdict.label(yes >= threshold ? 'yes' : 'no');
    } finally {
      detach?.call();
    }
  }
}
```

Map its labels in the policy: `labels: {'yes': RouteDecision.prefer(kCloud), 'no':
RouteDecision.prefer(kOnDevice)}`.

## Known Limitations

- **Abandoned streams**: Genkit 1.0 does not tell a model action when a stream consumer goes away. Cancel through a `CancellationToken`, or cap the reply with `maxOutputTokens`; otherwise the generation finishes on its own and then closes its chat.
- **Engine registration**: In the current `flutter_edge_ai` architecture, inference engines and embedding backends are opt-in. The host app must add the relevant packages (`flutter_edge_ai_litertlm` for `.litertlm`, `flutter_edge_ai_onnx` for ONNX, `flutter_edge_ai_llama` for `.gguf`, `flutter_edge_ai_builtin_ai` for the OS's own model, `flutter_edge_ai_embeddings` plus a backend such as `flutter_edge_ai_litertlm`'s `LiteRtEmbeddingBackend` for embeddings) and register their providers in `await FlutterEdgeAi.initialize()` before using the plugin. This split first shipped as `flutter_gemma` 1.0.0.
- **Model installation**: The plugin does NOT manage model installation. The host app installs and activates models (`FlutterEdgeAi.installModel()`, `installEmbedder()`, `installImageGenerator()`, `installStt()`, `installTts()`, after `FlutterEdgeAi.initialize()`). Without an active model, a request of that role fails with `UNAVAILABLE`.
- **One model per role**: each role runs one model at a time, the one its loader returns; its requests share one queue and run in the order they arrive. Several models of one role at once (two LLMs) are out of scope: return the one you want from the loader. Running a chat model and an image generator side by side on a phone is a memory decision for the app.
- **Speech**: batch only; streaming speech-to-text and text streams into text-to-speech need Genkit's experimental bidi models.
- **System role**: System messages are passed natively via `openChat(systemInstruction:)`. Only text content is supported in system messages. The capability first shipped under the old package name in `flutter_gemma` 0.13.0.
- **Web**: media from `file://` URIs and paths is `UNIMPLEMENTED`, a `blob:` URL is refused, and `http(s)` media needs CORS headers on its server. On the web no `.litertlm` or ONNX turn counts the prompt's tokens, so `response.usage` has no `inputTokens` there: both count the reply's tokens with time to first token and tokens/s, and built-in AI reports only the time to first token.
- **Thinking mode**: the reasoning arrives only when streamed (`generateStream`); a blocking `generate` returns the reply without it. Gemma 4 exposes it through `.litertlm` engines, native and Web. Qwen3's emitted `<think>` tags are parsed by core platform-independently, including Web. ONNX Web ignores `enableThinking`.
