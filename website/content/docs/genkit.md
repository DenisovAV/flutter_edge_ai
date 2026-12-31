---
title: Genkit
description: Use flutter_edge_ai through Genkit — on-device model/embedder provider and hybrid on-device/cloud routing.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

[Genkit](https://pub.dev/packages/genkit) is Google's open-source framework
for building AI-powered features in Dart and Flutter. Two packages bridge
flutter_edge_ai into Genkit — one wraps the on-device runtime as a standard
Genkit provider, the other adds hybrid routing so you can combine on-device
and cloud models behind a single `ai.generate` call.

## genkit_flutter_edge_ai

Wraps flutter_edge_ai as a Genkit model and embedder provider. Once registered,
streaming, tool use, embeddings and prompt templates go through the standard
Genkit API; what a request can use depends on the installed model (see the
notes below).

### Add to pubspec.yaml

```
dependencies:
  genkit: ^1.0.1                  # the framework itself — every snippet below uses it
  genkit_flutter_edge_ai: ^0.14.3
  flutter_edge_ai: ^2.9.7
  # Add the inference engine(s) you need:
  flutter_edge_ai_litertlm: ^1.26.0   # .litertlm models (mobile + desktop + web) + LiteRtEmbeddingBackend
  # Optional — tokenizers for .tflite / .onnx embedding models (an EmbeddingGemma 2
  # .litertlm needs none; the backend is flutter_edge_ai_litertlm above):
  flutter_edge_ai_embeddings: ^2.3.4
```

### Setup

Register the engine packages in `FlutterEdgeAi.initialize()`, install your
model, then create a `Genkit` instance with the plugin:

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

// 1. Register providers (call once in main).
await FlutterEdgeAi.initialize(
  inferenceEngines: const [LiteRtLmEngine()],
  embeddingBackends: const [LiteRtEmbeddingBackend()], // flutter_edge_ai_litertlm
  embeddingTokenizers: const [GemmaEmbeddingTokenizers()], // flutter_edge_ai_embeddings
);

// 2. Install the model (host app responsibility).
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm, // the default, .task, runs only on flutter_edge_ai_mediapipe 1.4.x
).fromNetwork(
  // On web, install gemma-4-E2B-it-gpu.litertlm from the same repository
  // (LiteRtLmModels.gemma4E2bIt.webGpu), with WebStorageMode.streaming.
  'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/main/gemma-4-E2B-it.litertlm',
).install();

// 3. Create a Genkit instance with the plugin: one action per role, each
//    running the model its loader returns (by default the role's active
//    model). Load-time settings go in the loader.
final edge = flutterEdgeAi(
  model: () => FlutterEdgeAi.getActiveModel(maxTokens: 4096),
);
final ai = Genkit(plugins: [edge]);
```

The actions are `flutter-edge-ai/model`, `flutter-edge-ai/embedder`,
`flutter-edge-ai/image-generator`, `flutter-edge-ai/speech-to-text`,
`flutter-edge-ai/text-to-speech` and `flutter-edge-ai/decider/<name>`, built by
`flutterEdgeAi.model()`, `.embedder()`, `.imageGenerator()`, `.speechToText()`,
`.textToSpeech()` and `.decider(name)`.

### Generate text

```dart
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

In genkit 1.0 `ai.generate` does not throw when the generation fails. It
returns a result whose `finishReason` is `failed` (or `aborted` for a cancel),
with the error in `error` and the original exception in `cause`. An engine you
forgot to register, an invalid option and a cancel all arrive this way, so check
the result before you show its text: without the check a failure prints an
empty line.

A finished reply is `stop` when the model ended it, `length` when
`maxOutputTokens` or a full context cut it, `aborted` when the turn was
stopped, and `unknown` when the engine cannot say exactly, as for every
built-in AI reply (always `stop` in 0.13). `response.usage`
carries the turn's token counts, a count the turn lacks taken from the
request's session, with time to first token and tokens/s under
`usage.custom`.

### Stream text

```dart
final stream = ai.generateStream(
  model: flutterEdgeAi.model(),
  prompt: 'Write a short story.',
);

final reply = StringBuffer();
await for (final chunk in stream) {
  reply.write(chunk.text); // update your UI as the reply grows
}
// A failure ends the stream normally; the result says what happened.
final result = await stream.onResult; // check finishReason as above
```

### Embeddings

```dart
final embeddings = await ai.embed(
  embedder: flutterEdgeAi.embedder(),
  documents: [
    DocumentData(content: [TextPart(text: 'Flutter is a UI toolkit.')]),
  ],
);
```

Texts are embedded as search queries. EmbeddingGemma prefixes queries and
documents differently, so embed what you index as documents:

```dart
final documentVectors = await ai.embed(
  embedder: flutterEdgeAi.embedder(),
  documents: chunks,
  options: FlutterEdgeAiEmbedderOptions(taskType: 'retrievalDocument'),
);
```

Index with `retrievalDocument` and search with the default `retrievalQuery`;
`taskType` takes all nine of flutter_edge_ai's `TaskType` names. The embedder
runs the model the embedder loader returns (by default the one
`installEmbedder()` made active), EmbeddingGemma 2 included; see
[Embeddings & RAG](/docs/embeddings-and-rag). Each document becomes one
`EmbeddingInput` and one vector: its text, its images and one audio clip, a
combined input when it has more than one part. Load the embedder with the
modalities you send (`embedder: () => FlutterEdgeAi.getActiveEmbedder(
supportImage: true)`): a modality it was loaded without is
`FAILED_PRECONDITION`. A document with no text, image or audio, a second audio
clip, or another media type is `INVALID_ARGUMENT`. The loader is asked on every
request, so the embedder follows a model core replaced in between, and a
request that finds it closed asks once more.
`FlutterEdgeAiEmbedderOptions(visionTokensPerImage: 70)` sets the image budget
of one request, on the documents with an image; store and compare only vectors
of one budget. An embedder without per-request budgets is `UNIMPLEMENTED`;
EmbeddingGemma 2 takes values up to the budget it was loaded with.

### Image generation (experimental)

```dart
final result = await ai.generate(
  model: flutterEdgeAi.imageGenerator(),
  prompt: 'a red fox, watercolor',
  config: FlutterEdgeAiImageOptions(width: 512, height: 512, steps: 4),
);
final png = result.media!.url; // data:image/png;base64,...
```

The reply holds one `image/png` media part per image (`count`);
`usage.outputImages` counts them and `usage.custom` carries the seeds. With
`generateStream`, progress arrives as chunks with no content and
`custom: {progress: {phase, step, steps}}`. A Genkit cancel cancels the
generation; a model that does not fit in memory is `RESOURCE_EXHAUSTED`.

### Speech

`flutterEdgeAi.speechToText()` takes one audio part, a WAV of 16-bit PCM, mono,
16 kHz, or `audio/L16;rate=16000`, and replies with the transcript; anything
else is `INVALID_ARGUMENT` (the plugin does not resample).
`flutterEdgeAi.textToSpeech()` takes text and replies with one `audio/wav` part
at the model's sample rate; streamed, a synthesizer that streams sends
`audio/L16` chunks. Its language is the loader's
(`getActiveTts(language:)`).

### Deciders (experimental)

`flutterEdgeAi(deciders: {'route': () => ...})` registers a decider of any
kind (an embedding decider, `InferenceModel.createDecider`,
`DecisionModel.createDecider`) as `flutterEdgeAi.decider('route')`. Its loader
runs on the first request and the decider is kept; the last user message is
chosen on, and the reply is the answer as Jev JSON, which
`outputFormat: 'json'` parses. An abstain is an answer with `choice: null`.

### Loaders and options

Load-time settings belong to the model, not to a request: each role has a
**loader** that returns its model before every request, by default core's
active model (`FlutterEdgeAi.getActiveModel()`, `getActiveEmbedder()`,
`getActiveImageGenerator()`, `getActiveStt()`, `getActiveTts()`). Core reuses
the loaded model while nothing changed. Pass your own loader for other
settings, or to hand over a model you opened and own; the plugin never closes
what a loader returns. A loader must pass the same arguments as the app's other
`getActive*` calls: core keeps one model per role and rebuilds it on other
arguments, so a default loader beside your own `getActiveModel(maxTokens:
4096)` would rebuild your model on every request (the embedder is reused when
it covers the request):

```dart
final edge = flutterEdgeAi(
  model: () => FlutterEdgeAi.getActiveModel(
    maxTokens: 2048,                // context window (input + output), not reply length
    supportImage: true,
    supportAudio: true,             // audio input
    preferredBackend: PreferredBackend.gpu, // text decoder
    // preferredVisionBackend / preferredAudioBackend: unset, each encoder
    // follows the bundle (its backend_constraint, else the NPU it is compiled
    // for, else CPU); set one only where the section allows it.
  ),
);
```

Per-request values are `FlutterEdgeAiModelOptions`:

```dart
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'Hello!',
  config: FlutterEdgeAiModelOptions(
    maxOutputTokens: 256,           // cap on the reply (not built-in AI on Windows and web)
    temperature: 0.5,
    topK: 40,
    enableThinking: true,           // reasoning arrives as a ReasoningPart when streamed
    // Engine-specific: set them only where the loaded model takes them.
    thinkingTokenBudget: 512,       // needs enableThinking: true
    repetitionPenalty: 1.1,         // 1.0 is none
    visualTokenBudget: 70,          // sent only when the request has an image
  ),
);
```

With `enableThinking: true` the reasoning reaches you only with
`generateStream`: it comes before the reply as a `ReasoningPart` in each
streamed `chunk.content`; read it with `part.reasoning`. A blocking `generate`
returns the reply alone, and `response.text` holds the reply alone either way.

Where each option works:

- `thinkingTokenBudget`: `.litertlm` (native and web), llama.
- `repetitionPenalty`: native `.litertlm` (1.0 or more), ONNX, llama.
- `visualTokenBudget`: native `.litertlm` Gemma 4.

A model or engine without `thinkingTokenBudget`, `repetitionPenalty` or
`visualTokenBudget` refuses it with `UNIMPLEMENTED`; a value the model does not
take is `INVALID_ARGUMENT`. Under `genkit_hybrid` an `UNIMPLEMENTED` request
moves to the cloud target, so set these options only where the local model
takes them.

Leave `temperature`, `topK` and `topP` unset to get the model's own sampler: the
one a `.litertlm` file ships, else the defaults its family publishes. Native
`.litertlm` takes each request's own values on the CPU and the GPU, web
`.litertlm` does too, and the NPU decodes greedily.

The tool choice is Genkit's own: `ai.generate(toolChoice: .none)`. Write
`.none`, not `ToolChoice.none`: genkit 1.0 and `flutter_edge_ai` both export a
`ToolChoice`, so with both imported unprefixed the full name is an
`ambiguous_import` error. `'auto'` lets the model decide, `'required'` forces a
tool call, `'none'` forbids one; an unrecognized value is an
`INVALID_ARGUMENT` error rather than a quiet fallback to `'auto'`. The system
instruction is Genkit's `system:` or a system message.

<Info>

The plugin does **not** manage model installation. Call
`FlutterEdgeAi.installModel()` (and the other installers for the other roles)
after `FlutterEdgeAi.initialize()`; without an active model a request of that
role fails with `UNAVAILABLE`, which a `genkit_hybrid` router treats as a
reason to fall back. See [Getting Started](/docs/getting-started).

Options are checked before anything loads: a bad value, or a key the options
do not list, is an `INVALID_ARGUMENT`, and a 0.12 option (`maxTokens`,
`supportImage`, a backend, `toolChoice`, `systemInstruction`) names where it
moved. A `maxOutputTokens` larger than the loaded context window is an
`INVALID_ARGUMENT` once the model is loaded. An image or audio part on a model
loaded without that encoder is `FAILED_PRECONDITION`. An engine that cannot do
what was asked on this platform is `UNIMPLEMENTED`, which a `genkit_hybrid`
router falls back on. An installed model the app cannot run (no engine
registered for it) is `FAILED_PRECONDITION`, which no router hides. Errors of
a turn already running take the same statuses: an engine failure (`INTERNAL`)
or a model closed under the turn stays on the device. To route
on capabilities, declare them on the target:
`HybridTarget.onDevice(ref, supports: {...})`.

</Info>

### Tool calls

Pass Genkit tools as usual; the model calls them through the engine's function
calling (a tool-capable model, see [Function calling](/docs/function-calling)):

```dart
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'What is the weather in Paris?',
  tools: [weatherTool],
);
```

Tool `ref`s travel as call ids both ways. A tool request's `ref` is the call's
`FunctionCallResponse.id`, or `call_0`, `call_1`, … when the engine gives none
(only `flutter_edge_ai_llama` does), and never repeats within a turn. In the history
the plugin sends back, a request's `ref` becomes its call's id
(`Message.toolCall(calls:)`) and a tool response's `ref` its `toolCallId`.
What the model writes before its calls comes back as a `TextPart` before the
tool requests it precedes, where the engine's chat records it, and goes back to
the model as those calls' `narration`.

### Structured (JSON) output

Eligible Genkit output schemas are sent both
as prompt guidance and as the engine's `responseFormat`; schemas outside the
dialect, or requests with tools, thinking, or an engine refusal, remain
prompt-only.

The plugin advertises `output: ['text', 'json']`. Genkit asks for constrained
output whenever you pass an `outputSchema`. The plugin always writes the schema
into the prompt as instructions, the way Genkit's
`simulateConstrainedGeneration()` middleware does (adding the middleware as
well is harmless: the schema is written once, and the middleware turns the
native path below off). Pass `outputConstrained: false` to leave the prompt
alone.

When the request has no tools and no `enableThinking`, and the loaded model
accepts the schema (`InferenceModel.refusalFor` returns null), the schema is
also sent as the chat's `responseFormat`: the engine constrains decoding to it
and flutter_edge_ai checks the model's reply text. Whether a model enforces a
format, and which keywords, is its `structuredOutputSupport`. A schema the
model refuses, one outside flutter_edge_ai's dialect (a type union, a
recursive type, `format`, `oneOf`/`anyOf`), or one the engine rejects at the
first send, is not an error: the request runs prompt-only. Genkit's `$ref`s to
a type's definitions are inlined first. A structured request opens a session
of its own, which counts against `maxConcurrentSessions`.

This native path is available for LiteRT-LM on macOS and iOS arm64 CPU/Metal,
Linux x64 CPU/Vulkan, Windows x64 CPU/D3D12, and Android arm64 CPU plus
Adreno/Mali/PowerVR GPU; for a GGUF model on macOS arm64 CPU/Metal, or in Chrome
on macOS with dart2wasm + WebGPU; and for native ONNX on macOS arm64, Linux x64
and Windows x64 when the model directory contains `tokenizer.json`. LiteRT-LM on
the NPU and on the Web refuses formats, and so do
ONNX Web, and every built-in AI
platform. There the example below is prompt-only: its schema is added to the prompt and Genkit parses
`response.output`, but decoding is not constrained and core does not validate
the reply. Always inspect the loaded model's `structuredOutputSupport` when the
distinction matters; `refusalFor(format)` can still reject an individual schema.

```dart
final response = await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'Give me a pancake recipe.',
  outputSchema: Recipe.$schema, // any @Schema()-annotated type
);

final Recipe? recipe = response.output;
```

A structured turn that ends without a value of the schema fails with a
`GenkitException` whose `cause` is flutter_edge_ai's exception: `OUT_OF_RANGE`
when `maxOutputTokens` or the context window cut the value, or the input did
not fit the window (`ContextLimitException`, on any request), `ABORTED` when it
was stopped or the model was closed mid-turn, `FAILED_PRECONDITION` for a
non-conforming reply (an engine bug). None of them sends the request to another
model through `genkit_hybrid`'s router. A cancel is Genkit's
`CancelledException`.

Core checks the model's text, not `response.output`: Genkit's `json` format
reads the value with `extractJson`, which prefers a fenced block inside the
text: a checked object whose string field holds a Markdown code block
printing 42 comes back as the number `42`. Validate `response.output` on this
path too, or decode `response.text` yourself.

On the prompt-only path Genkit does not check the reply against the schema, so
validate `response.output` yourself. What you get depends on the reply:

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

### Context-window trimming

On-device models run with a fixed, small context window (the model loader's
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
well, since it is written into the prompt after the trimmer runs. If the
required messages exceed the budget, they are forwarded and a warning is
printed.

## genkit_hybrid

Hybrid on-device/cloud routing for Genkit. A router sends each generate call to
one of its targets — a model on the device or in the cloud — once, at the first
turn of the tool loop, and keeps it there for the whole loop. Deterministic
rules decide first; a classifier, such as an on-device decider, decides the
rest.

`genkit_hybrid` depends only on `genkit` (and `schemantic`, which Genkit itself
is built on) — it has no dependency on flutter_edge_ai and works with any
Genkit models.

### Add to pubspec.yaml

```
dependencies:
  genkit_hybrid: ^0.5.3
  genkit: ^1.0.0
```

### Basic usage

```dart
import 'package:genkit/genkit.dart';
import 'package:genkit_hybrid/genkit_hybrid.dart';

// The on-device plugin only, and no `model:`: a call that forgets the router
// must have nowhere to go.
final edge = flutterEdgeAi(); // genkit_flutter_edge_ai
final ai = Genkit(plugins: [edge]);

final router = defineHybridRouter(
  ai,
  targets: {
    kOnDevice: HybridTarget.onDevice(
      flutterEdgeAi.model(),
      warmUp: edge.warmUp, // loads the model through the plugin's loader
    ),
    kCloud: HybridTarget.cloud(googleAI.gemini('gemini-2.5-flash')),
  },
  cloudPlugins: [googleAI(apiKey: apiKey)], // given to the router only
  policies: {
    'smart': RoutePolicy(
      // A rule that decides skips the classifier: no label applies.
      rules: [
        RouteRule.offline(isOnline: () => net.isOnline),
      ],
      classifier: myClassifier,
      labels: {
        'private': RouteDecision.only(kOnDevice), // never leaves the device
        'smalltalk': RouteDecision.prefer(kOnDevice),
        'code': RouteDecision.prefer(kCloud),
      },
      fallback: [kOnDevice],
    ),
  },
  defaultPolicy: 'smart',
);
await router.warmUp(); // at app start: the classifier and the model load now

final response = await router.generate(prompt: 'Hello!');
print(response.route); // target, model, source, label, score, routeTime
```

`router.generate` and `router.generateStream` take what `ai.generate` takes
except `model` and `config` — each target carries its own config on its
`ModelRef` — plus `policy:` and `pin:`. `router.definePrompt` defines a prompt
routed with a fixed policy.

`router.warmUp()` warms every policy's classifier and every on-device target
given a `warmUp` at once, so the first request waits for none of them; it
completes when all have ended, with the first failure if one failed.

### The cloud is reachable only through the router

The cloud plugins go to the router, which keeps them in a Genkit instance of
its own. The app's `ai` gets one proxy model per cloud target, which serves a
request only when the router chose that target for that call: a direct call to
it, or an app middleware that switches a device decision to it, fails with
`PERMISSION_DENIED`. The decision ends with its attempt, so a zone kept from it
no longer reaches the cloud, and the caller's `onChunk` runs outside it.
`defineHybridRouter` refuses a Genkit created with a default `model:`, and on
every cloud call the router checks that the app's `ai` cannot resolve the cloud
model itself. Define one router per Genkit: Genkit cannot unregister it, and its
name cannot be reused.

### Policies, rules and decisions

| `RoutePolicy` field | Meaning |
|---|---|
| `rules` | synchronous rules, in order; the first decision wins |
| `classifier` | asked only when no rule decided |
| `labels` | classifier label → `RouteDecision`; an unknown label fails the call |
| `onAbstain` | the decision for an abstain; default `RouteDecision.only(kOnDevice)` |
| `onUnavailable` | the decision while the classifier is unavailable (not ready yet, or its decider closed); default: the call fails; `route.reason` keeps why |
| `fallback` | targets a `prefer` decision may move to: after a transient failure, for a missing capability, after a rejected cascade |
| `cascade` | a check on the result; false escalates along `fallback` |

Built-in rules: `RouteRule.custom(name, fn)`, `RouteRule.offline(isOnline:)`,
`RouteRule.inputSize(maxChars:, small:, large:)` and
`RouteRule.budget(available:, premium:, cheap:)`. A decision is
`RouteDecision.prefer(target)`, which may move to another target, or
`RouteDecision.only(target)`, which never does; `pin:` on a call is `only`. Map
a label that must stay on the device to `only(kOnDevice)`.
`HybridTarget.onDevice(…, supports: {ModelCapability.vision, …})` (or `.cloud`)
declares what a target can do, and a request that needs more moves a `prefer`
decision to the first capable fallback target. `RouteClassifier` and
`RouteRule` are abstract base classes: extend them, as `final` classes.

Rules run before the classifier, and the first rule that decides skips it: no
label applies. A rule that sends a request to the cloud does so whatever label
the classifier would have given it, `private` included. `RouteRule.inputSize`
decides every request, so a policy with it never asks its classifier; to decide
only some requests, use `RouteRule.custom` and return null for the rest.

### Fallback, cascade and consent

Fallback and cascade happen only at the first turn, for a `prefer` decision,
never on a resume, and only while nothing ran: no chunk reached the caller and
no tool ran, since re-running a tool loop would re-run its tools. A failure
moves the call to a device target when it is transient (`UNAVAILABLE`,
`DEADLINE_EXCEEDED`, `RESOURCE_EXHAUSTED`, `INTERNAL`, `UNIMPLEMENTED`, or an
error without a Genkit status), and to a cloud target only on `UNAVAILABLE`,
`DEADLINE_EXCEEDED`, `RESOURCE_EXHAUSTED` or `UNIMPLEMENTED`: `INTERNAL` and
errors without a status are what a device bug or an over-long input raises on
every request. `route.reason` says why the call moved. A streamed cascade
attempt holds its chunks until the verdict, or until a tool runs.

`confirmCloud: (request) => …` is asked once per call for each cloud target it
is about to use; a cancel ends the wait. False on the decided target keeps a
`prefer` call on the device, and fails a pin, an `only` decision and a router
without a `kOnDevice` target; false on a fallback target skips it.

### Decide on the device with a Decider

`genkit_flutter_edge_ai`'s `DeciderRouteClassifier.load` turns an EmbeddingGemma 2
decider (or a language model's, or a decision model's) into the router's classifier; its options
are the labels. The decider must answer a Choice question:

```dart
final intents = DeciderRouteClassifier.load(() async {
  final embedder = await FlutterEdgeAi.getActiveEmbedder();
  return embedder.createDecider(options: intentOptions);
}); // loading starts now; router.warmUp() waits for it

// In the policy:
classifier: intents,
labels: {
  'smalltalk': RouteDecision.prefer(kOnDevice),
  'code': RouteDecision.prefer(kCloud),
},
```

`DeciderRouteClassifier.load` keeps the decider; a failed load fails the
requests waiting for it and runs again at the next one, and `reload()` refits,
closing the old decider once the new one is ready. To keep the decider
yourself, `deciderRouteClassifier(() => decider)` asks your provider per
request. A decider error fails the call, never an abstain, an input over the
embedder's or the model's limit included. To route such a request instead, put a
`RouteRule.custom` before the classifier that decides only when
`request.lastUserText` is too long and returns null otherwise (the limit is in
tokens, so a character count is an estimate). It skips the classifier: no label
applies to that request, so in a policy with a label that must stay on the
device make it `RouteDecision.only(kOnDevice)`, not the cloud.
`RouteRule.inputSize` does not fit here: it decides every request, so the
classifier is never asked, and it counts the system prompt and the history too.

With a Noul or a Score decider the call and the warm-up fail. To route on a
Noul decider, compare its probability of `yes` with your own threshold in a
classifier of your own (a `RouteRule` cannot: rules are synchronous):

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

Map `yes` and `no` in the policy's `labels`. See [Decisions](/docs/decisions).

### Errors

`router.generate`, `generateStream` and a routed prompt's `call`/`stream` throw
`HybridRoutingException` when the router refuses; a sub-agent's refusal inside
a tool fails the outer call as a tool failure instead. Other failures stay what
Genkit makes of them: a result with `finishReason: FinishReason.failed`, the
error in `error` and the original exception in `cause`; a cancel or a
`maxTurns` overrun ends with `FinishReason.aborted`. A cloud model can also
stop on its own terms: `genkit_google_genai` reports a safety block as
`FinishReason.blocked`. Treat every finish other than `stop`, `length` and
`unknown` as a failure, after handling `FinishReason.interrupted`:

```dart
final result = await router.generate(prompt: 'Hi');
final reason = result.finishReason;
if (reason == FinishReason.interrupted) {
  // Answer with router.generate(messages: result.messages, interruptRespond: ...):
  // the router resumes on the target that was interrupted.
} else if (reason != FinishReason.stop &&
    reason != FinishReason.length &&
    reason != FinishReason.unknown) {
  throw result.cause ??
      StateError(result.finishMessage ?? 'The model stopped: $reason');
}
```

<Info>

Genkit's tracing records the full prompt on every span. An exporter with
content capture on sends the text of every request off the device, the
on-device ones included: in a hybrid app keep content capture off, or redact.

</Info>

### Migrating from 0.3

`hybridModel`, `hybridModelOnDeviceCloud`, `cascadeModel` and the
`RoutingStrategy` family are removed. They
routed per model call, so inside a tool loop a fallback or a network change
could switch models between turns.

| 0.3 | 0.4 |
|---|---|
| `hybridModel` / `hybridModelOnDeviceCloud` | `defineHybridRouter` + `router.generate` |
| `PreRoutingStrategy(fn)` | `RouteRule.custom(name, fn)` |
| `ConnectivityStrategy(...)` | `RouteRule.offline(isOnline:)` |
| `InputSizeStrategy(threshold:, ...)` | `RouteRule.inputSize(maxChars:, ...)` |
| `CostStrategy(...)` | `RouteRule.budget(...)` |
| `FirstMatch([...])` | `RoutePolicy.rules` |
| `FallbackStrategy(order)` / `WithFallback` | a rule's `prefer` + `RoutePolicy.fallback` |
| `CapabilityStrategy(supports:)` | `HybridTarget.onDevice/.cloud(…, supports:)` |
| `cascadeModel(accept:)` | `RoutePolicy.cascade` |
