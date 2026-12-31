# litertlm_dart

[LiteRT-LM](https://github.com/google-ai-edge/LiteRT-LM) in pure Dart, with
no Flutter dependency: `dart:ffi` over LiteRT-LM's C API, with the native
libraries fetched and bundled by a build hook, and on the web the same API over
the page's [`@litert-lm/core`](https://www.npmjs.com/package/@litert-lm/core)
(see [On the web](#on-the-web)). The API follows LiteRT-LM's
[Kotlin](https://developers.google.com/edge/litert-lm/android) and
[Swift](https://developers.google.com/edge/litert-lm/swift) APIs: an `Engine`
loads a `.litertlm` model, a `Conversation` sends it messages, an
`EmbeddingEngine` embeds with EmbeddingGemma 2.

It runs inside Flutter apps, in plain Dart programs (`dart run`, `dart
test`, `dart build cli`), and in a browser (see
[Where it runs today](#where-it-runs-today)).

```dart
import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation();
await for (final piece in conversation.sendMessageStream(
  Message.user('What is the capital of France?'),
)) {
  stdout.write(piece.text);
}
await conversation.close();
await engine.close();
```

## Add the dependency

```yaml
dependencies:
  litertlm_dart: ^0.21.0
```

The version is the upstream LiteRT-LM version this package is built from:
the first release on an upstream version carries it as is (`0.21.0`), and
each later one adds its number (`0.21.0+1`, `0.21.0+2`). Within one released
line (0.21.x) the Dart API does not break; a breaking change waits for the
next upstream version.
This release runs:

| | |
|---|---|
| Native | LiteRT-LM `v0.21.0` (C API 1.2), our build `native-v0.21.0` |
| Web | `@litert-lm/core` 0.21.0 |

The build hook downloads our patched LiteRT-LM build (the `native-v*`
releases of this repository, SHA256-verified) for Android arm64, iOS, macOS
arm64, Linux x64/arm64 and Windows x64. `ModelSync`, video frames and the NPUs
are native only.

`Message`, `Tool`, `ResponseFormat` and `ActivationDataType` have the names
of LiteRT-LM's Kotlin and Swift types. In code that also imports a library
with types of those names, import this package with a prefix:
`import 'package:litertlm_dart/litertlm_dart.dart' as lm;`.

**Upgrading to 0.21.0:**

- The first GPU load of each model rebuilds its
  [GPU caches](#where-it-runs-today) once.
- The sealed `Content` has a new subtype, `VideoFramesContent`: an exhaustive
  `switch` needs a case for it.
- `benchmark()` with speculative decoding needs `prefillTokens: 0,
  decodeTokens: 0`.
- A stream ends with a message without text that carries `finishReason` and
  `executorStats`.
- JPEG EXIF orientation is honoured: answers and embeddings of rotated photos
  change.
- FunctionGemma's tool arguments come in alphabetical order.

## Initialize the Engine

`Engine.create` loads the model on an isolate of its own: one attempt on the
backend you name, with no fallback to another.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(
  EngineConfig(
    modelPath: modelPath,
    // Or Backend.cpu(), the default but on the web (the GPU), Backend.npu().
    backend: const Backend.gpu(),
    maxNumTokens: 4096, // the context window, not the reply length
    cacheDir: cacheDir, // optional: compiled programs, weight caches
  ),
);
// ... create conversations ...
await engine.close();
```

- **`maxNumTokens`** is the context window: the prompt, the history and every
  reply. On the CPU and the GPU a value below 1024 is raised to 1024. Unset, it
  is the bundle's `max_num_tokens`, else 4096 (at most 4096 on a GPU other than
  Apple's).
- **`ConversationConfig.maxOutputTokens`** caps the reply. It counts the
  thinking too: a thinking turn with a small cap can end with no answer.
- **`Backend.cpu(threadCount:)`**, **`Backend.gpu()`**, **`Backend.npu()`**.
  The NPU vendor is read from the bundle, which must be compiled for that NPU;
  NVIDIA TensorRT-RTX takes a generic bundle instead (see
  [NPU vendors](#npu-vendors)).
- **`Backend.npu(dispatchDir:)`** names a directory holding one vendor's
  dispatch libraries and no other's. Android needs it (see
  [Where it runs today](#where-it-runs-today)); elsewhere leave it unset.
  NVIDIA does not accept one.
- **`activationDataType`** sets the GPU's activation type. Unset, the engine
  keeps the bundle's, except that Gemma 4 above a 2,048-token context and a
  FunctionGemma bundle that declares no type get float32: at float16 Gemma 4
  loses accuracy on long prompts. Float32 is slower and takes more memory.
  `int16` and `int8` are an `ArgumentError` on the GPU for Gemma 4 and
  FunctionGemma bundles.
- `engine.bundleInfo` is what the file says about itself;
  `readBundleInfo(path)` reads it without loading the model.

Set the log levels before the engine is created:

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

LiteRtLmLog.nativeLevel = LiteRtLmLogLevel.error;
LiteRtLmLog.level = LiteRtLmLogLevel.warning; // this package's own lines
```

## Create a Conversation

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation(
  ConversationConfig(
    systemInstruction: 'You are a helpful assistant.',
    initialMessages: [
      Message.user('What is the capital city of the United States?'),
      Message.model('Washington, D.C.'),
    ],
    samplerConfig: SamplerConfig(topK: 10, topP: 0.95, temperature: 0.8),
    maxOutputTokens: 512,
  ),
);
// ...
await conversation.close();
```

An engine holds several conversations at once, and generates for one of them at
a time. Each has its own native conversation on:

- the CPU of macOS, Linux and Windows;
- the GPU of macOS, and Adreno and Mali GPUs on Android;
- the Qualcomm and Google Tensor NPUs on Android, and the Intel NPU on Windows.

On every other native backend they share one native conversation and replay
their messages when they take it over; a conversation with a LoRA adapter
always has its own.

## Send messages

`sendMessage` returns the whole reply. `sendMessageStream` streams it as
`Message` pieces: text, a thought in `channels['thought']`, tool calls in
`toolCalls`.

The last piece of a stream has no text. It carries, as `sendMessage`'s reply
does:

- `finishReason`: `'stop'` (the model finished, or the reply reached
  `maxOutputTokens`) or `'max_tokens'` (the context window filled);
- `executorStats`: the runtime's timings and metrics for the turn, or null when
  it reports none.

```dart
import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation();

final reply = await conversation.sendMessage(
  Message.user('What is the capital of France?'),
);
print(reply.text);

await for (final piece in conversation.sendMessageStream(
  Message.user('Tell me a long story.'),
)) {
  stdout.write(piece.text);
}
```

One message at a time: a send while another reply is still being listened to
is a `StateError`.

**Stopping a reply.** `conversation.cancel()` stops it and keeps what was
generated: the stream ends normally (Swift's `cancel()`). Cancelling the
subscription stops it too and drops what has not reached you. Either way the
next message waits for the stopped turn to end. The conversation keeps the
message and the partial reply as a finished exchange; a turn stopped before
any output is taken back, message included.

```dart
import 'dart:async';

import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation();
final text = StringBuffer();
final done = Completer<void>();
conversation
    .sendMessageStream(Message.user('Count to one thousand.'))
    .listen((piece) => text.write(piece.text), onDone: done.complete);
await Future<void>.delayed(const Duration(seconds: 2));
conversation.cancel();
await done.future;
```

**Template variables.** `extraContext` on `ConversationConfig`, and per
message on `sendMessage`/`sendMessageStream`, feeds the model's prompt
template; per-message keys win.

**Output cap per message.** `maxOutputTokens` on
`sendMessage`/`sendMessageStream` caps that message's reply in place of
`ConversationConfig.maxOutputTokens`.

**A conversation's own state.**

- `getTokenCount()` is what its KV cache holds.
- `renderMessageIntoString` and `renderPrefaceIntoString` show what its
  template makes of a message and of its preface.
- `clone()` copies it, history and KV cache, into a new conversation.
- `ConversationConfig.chatTemplate` replaces the model's Jinja template.
- `ConversationConfig.enableToolCallStreaming` streams the tokens of a tool
  call as `channels['tool_call']` before the call itself arrives.

Where conversations share one native conversation
([Create a Conversation](#create-a-conversation)) the count and the rendering
are an `UnsupportedError`, and a clone replays the history when it first sends.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation();
await conversation.sendMessage(
  Message.user('My name is Ada.'),
  maxOutputTokens: 16,
);
final branch = await conversation.clone();
print(await branch.getTokenCount());
print(await branch.renderMessageIntoString(Message.user('Who am I?')));
```

**A low-level session.** `Engine.createSession(SessionConfig)` is LiteRT-LM's
low-level `Session`: `runPrefill` and `runDecode`, `generateContent` and
`generateContentStream`, `cancelProcess` and `clone`, with no history or tool
calls.

- LiteRT-LM puts the turn markers the bundle declares around the input, unless
  `SessionConfig(applyPromptTemplate: false)`. A bundle with only a Jinja
  template declares none, and the text must then hold them: Gemma 4 E2B answers
  nothing without them.
- It takes text only. An image or audio input is an `UnsupportedError`: send
  media through a conversation.
- `cancelProcess` ends the call in flight normally, with the text it had, and
  ends the session: every later call but `close()` is a `StateError`.
- Closing the engine stops a call in flight, which fails with a `StateError`.
- Sessions are refused with an `UnsupportedError` on the PowerVR GPU and the
  MediaTek NPU.
- Natively, `clone()` is refused with an `UnsupportedError` on a model with
  linear attention state (for example Qwen3.5, LFM2): LiteRT-LM 0.21.0's
  session clone shares that state with the source. On such a model, and on
  one whose file could not be read to tell, `Conversation.clone()` copies a
  conversation by replaying its messages; `Session.clone()` on the latter is
  the native clone, and the load prints a warning.
- On the web there is no `generateContentStream`.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final session = await engine.createSession();
// Gemma 4 E2B's turn markers.
await session.runPrefill([
  const InputData.text(
    '<|turn>user\nWhat is 2 + 2?<turn|>\n<|turn>model\n',
  ),
]);
print(await session.runDecode());
await session.close();
```

## Speculative decoding

Multi-token prediction is an engine setting here, not an experimental flag:

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(
  EngineConfig(
    modelPath: modelPath,
    backend: const Backend.gpu(),
    speculativeDecoding: SpeculativeDecodingConfig(
      mode: SpeculativeDecodingMode.on, // or .adaptive, .off
      lenience: 0.1, // optional, in [0, 1]; null is LiteRT-LM's (exact)
    ),
  ),
);
```

A conversation can override it with `ConversationConfig.speculativeDecoding`.
A field left null inherits the engine's value, so
`SpeculativeDecodingConfig(lenience: 0.5)` changes only the lenience. On the
engine a null mode is off. The drafter is loaded with the engine only: turning
speculation on in a conversation whose engine has it off is an `ArgumentError`.
A lenience above 0 gives up exactness; the NPU ignores it.

## Selected signatures

`EngineConfig.selectedSignatures` compiles and runs only the main model's
signatures named, for example `['prefill_128', 'decode']` (keep a prefill
signature and `decode`, and `verify` with speculative decoding). A name the
model does not have is an `ArgumentError`. Refused on the web.

## LoRA

A conversation takes LoRA adapters: `.tflite` LoRA weights for the text model
and, on a bundle with an audio encoder, for the audio encoder. The model must
be exported with LoRA input signatures; a conversation without an adapter on
such a model runs the base weights.

```dart
final engine = await Engine.create(
  EngineConfig(modelPath: '/path/functiongemma_270m_dynamic_lora.litertlm'),
);
final tuned = await engine.createConversation(
  ConversationConfig(loraConfig: LoraConfig(loraPath: '/path/task_lora.tflite')),
);
final base = await engine.createConversation(); // the same engine, no adapter
```

Checked before the conversation is created:

- an adapter file that is not there, or a model without LoRA inputs, is an
  `ArgumentError`;
- an NPU engine, a GPU_ARTISAN engine and the web take no adapter
  (`UnsupportedError`);
- an adapter whose activation fails is an `ArgumentError` with LiteRT-LM's
  error at the first conversation or session of an engine that uses the file,
  and at every later one: LiteRT-LM can crash on its next use. A text adapter
  whose conversation LiteRT-LM cannot create gets LiteRT-LM's own error and is
  tried again;
- a file that changes while the engine activates or opens it is an
  `ArgumentError` for that call; one rewritten with the same size within the
  second after it activated (on Windows: in place, with the same size) is
  refused on that engine, which would run the old weights, and so is a file
  that changes while the engine opens it and whose create fails (by its path
  when it is gone after that failure). A change
  between the last check and LiteRT-LM's own open of the file, or a
  same-second rewrite of a file renamed after it activated, is not seen. On
  Windows a file is told apart as LiteRT-LM does (volume, file index, size);
  elsewhere by size and modification second, so another file of the same
  size modified in the same second is refused with a refused one. On Windows
  a file whose identity cannot be read is a `FileSystemException` before its
  activation (one it cannot even stat is not a file); after LiteRT-LM failed
  on it, its path is refused on that engine.

LoRA on the CPU and the GPU needs no `EngineConfig.loraRank` or
`audioLoraRank`. LiteRT-LM's own source refuses text LoRA; the native libraries
this package fetches carry a backport of LiteRT-LM PR #2508 that loads it.

[litetune](https://litetune.dev) fine-tunes a small model and writes both
files: a `.litertlm` base with LoRA inputs and `.lora.tflite` adapters for it.

## Multimodality

A multimodal model (Gemma 4, Gemma 3n) takes images and audio once their
encoders are loaded. An encoder loads only when you name its backend;
`BundleInfo.declaredVisionBackend` and `declaredAudioBackend` are where the
file wants them.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(
  EngineConfig(
    modelPath: modelPath,
    backend: const Backend.gpu(),
    visionBackend: const Backend.gpu(),
    audioBackend: const Backend.cpu(),
  ),
);
final conversation = await engine.createConversation();
final reply = await conversation.sendMessage(
  Message(
    role: Role.user,
    contents: [
      Content.imageFile(imagePath),
      Content.audioBytes(audioBytes),
      Content.text('Describe this image and audio.'),
    ],
  ),
);
```

- `Content.imageBytes` and `Content.imageFile` take encoded images (JPEG,
  PNG, …); `Content.audioBytes` and `Content.audioFile` take encoded audio
  (WAV, MP3, FLAC, …).
- `EngineConfig.maxNumImages` is how many images one message may carry (1 when
  unset).
- The Gemma 4 and Gemma 3n audio encoders declare the CPU.
- An image on an engine created without a `visionBackend`, or audio without an
  `audioBackend`, is an `UnsupportedError` before the message is sent.

**Video.** `Content.videoFrames` takes frames your app decoded
(`VideoFrame.imageBytes`, `.imageFile`, `.pixels`), native only. Only Qwen4
bundles exported with temporal vision inputs take it; Gemma 4 answers "Video
input is not supported by this model". All frames must have one size. Without
timestamps or `fps` they count as 2 per second.

**Visual token budget.** Gemma 4 looks at an image with 70, 140, 280, 560 or
1120 tokens, as far as its vision encoder has signatures for them (Gemma 4
E2B: 70, 140, 280).

- `EngineConfig.visualTokenBudget` is the most the engine prepares (unset: the
  bundle's largest).
- `ConversationConfig.visualTokenBudget` is what each image of a conversation's
  messages takes, at most the engine's. Refused on the web.
- A budget without a vision encoder, or one the bundle does not have, is an
  `ArgumentError`.

## Function calling

Declare a tool with its parameters as a JSON Schema object. Give it an
`execute` function and the conversation runs the model's calls itself
(`automaticToolCalling: true`, the default): it runs every call of a reply in
order, sends the results back as one `Message.tool`, and streams the model's
next reply as part of the same message, until a reply calls no tool.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final weather = Tool(
  name: 'get_current_weather',
  description: 'Get the current weather for a city.',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string', 'description': 'The city name.'},
    },
    'required': ['city'],
  },
  execute: (arguments) =>
      {'city': arguments['city'], 'temperature': 25, 'condition': 'sunny'},
);
final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation(
  ConversationConfig(tools: [weather]),
);

final reply = await conversation.sendMessage(
  Message.user("What's the weather like in London?"),
);
print(reply.text);
```

- `execute` may be `async` and returns any JSON value.
- If it throws, or returns something that is not JSON, the model gets the error
  as text (`Error: …`) and answers on. A call to a name no tool declares gets
  `Error: Tool not found: <name>`. Both are also printed as warnings.
- After 25 rounds of calls in one message the send fails with a
  `TurnFailedException`.
- `sendMessageStream` streams the text and thought of every round, not the
  calls it ran; `sendMessage` returns the last answer.
- A stop (`cancel()` or a cancelled subscription) also stops the loop. A stop
  while the tools run ends the reply with their calls: they have run, only
  their results were not sent to the model, so do not run them again blindly.
- A close while the tools run ends the reply with
  `ConversationClosedException`; the calls after the one running are not run.
- With a `responseFormat`, a message goes without it while a tool has
  `execute`, so the model can call it; the replies to tool results keep it.
- A tool response on a conversation that declares no tools is an
  `ArgumentError`.

To run the calls yourself, leave `execute` out (a reply calling such a tool is
returned to you with nothing run, even beside calls that have it) or set
`automaticToolCalling: false`. The calls arrive as `ToolCall`s; answer them
with `Message.tool`:

```dart
final weather = Tool(
  name: 'get_current_weather',
  description: 'Get the current weather for a city.',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string', 'description': 'The city name.'},
    },
    'required': ['city'],
  },
);
final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation(
  // A tool without execute is the caller's already; automaticToolCalling:
  // false makes every tool the caller's.
  ConversationConfig(tools: [weather], automaticToolCalling: false),
);
var reply = await conversation.sendMessage(
  Message.user("What's the weather like in London?"),
);
while (reply.toolCalls.isNotEmpty) {
  reply = await conversation.sendMessage(
    Message.tool([
      for (final call in reply.toolCalls)
        Content.toolResponse(call.name, {
          'city': call.arguments['city'],
          'temperature': 25,
          'condition': 'sunny',
        }),
    ]),
  );
}
print(reply.text);
```

### Tool choice

`sendMessage` and `sendMessageStream` take a `toolChoice` for one message:

| Choice | Effect |
|---|---|
| `ToolChoice.auto` | text, calls or both |
| `ToolChoice.none` | no call; the model may still write one as text |
| `ToolChoice.required` | at least one call |
| `ToolChoice.forcedFunction(name)` | a call of that tool |
| `ToolChoice.allowedTools(names, required: ...)` | only those tools; with `required: true`, at least one call |

It applies to the message's first round only. The rounds that answer tool
results go with no choice, so `required` cannot loop.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

Future<Message> askWeather(Conversation conversation) =>
    conversation.sendMessage(
      Message.user("What's the weather like in London?"),
      toolChoice: const ToolChoice.forcedFunction('get_weather'),
    );
```

- A choice needs [constrained decoding](#sampling-and-constrained-decoding).
  Natively any choice, `auto` included, is a `ConstraintUnsupportedException`
  where that is not enabled; send none there.
- A choice other than `auto` needs a conversation with tools, names of tools it
  has, and a send that does not carry the response format; otherwise it is an
  `ArgumentError`.
- Only Gemma 3, Gemma 3n, Gemma 4 and FunctionGemma bundles apply a choice other
  than `auto`; on any other family it is an `UnsupportedError`.
- On the web and on a GPU_ARTISAN bundle only `auto` is accepted.

### Gemma 4 and tool results

After an action tool's result (a `{'status': 'success'}`, say) Gemma 4 E2B can
end its reply with no text. Tools that return data, and thinking turned on,
make that rare. Two things differ from the Kotlin and Swift APIs to the same
end, natively:

- The Gemma 4 E2B and E4B files on litert-community embed an older chat
  template. Conversations on them use LiteRT-LM's canonical Gemma 4 template
  instead; a `chatTemplate` you set wins.
- A conversation with tools keeps the model's thoughts in its context, so the
  model sees the thought behind a call when it reads the result. The thoughts
  take context: `getTokenCount()` shows how much. A conversation rebuilt from
  its history replays no thoughts.

## Thinking

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation(
  ConversationConfig(
    thinkingConfig: ThinkingConfig(thinkingTokenBudget: 1024),
    maxOutputTokens: 2048,
  ),
);
final reply = await conversation.sendMessage(
  Message.user('Solve this logic puzzle step by step.'),
);
print('Thought: ${reply.channels['thought']}');
print('Answer: ${reply.text}');

// Per message:
final quick = await conversation.sendMessage(
  Message.user('Give a concise answer.'),
  thinkingConfig: ThinkingConfig(enableThinking: false),
);
```

`ThinkingConfig()` turns thinking on with no budget; `enableThinking: false`
turns it off. A budget is 1 to 2,147,483,647, caps the first channel the bundle
declares (`thought` on Gemma 4), and counts towards `maxOutputTokens`.

## Sampling and constrained decoding

- **`SamplerConfig(topK:, topP:, temperature:, seed:)`** (`seed` is 0 when
  not given). Without one, a conversation uses the sampler the model file
  carries, field by field, then 0.8 / 40 / 0.95 / seed 1 (temperature, top-k,
  top-p). The NPU decodes greedily whatever is sent, and an explicit sampler
  there prints a warning.
- **`ResponseFormat.json(schema)`** and **`ResponseFormat.regex(pattern)`**
  constrain every reply while it is decoded.

Constrained decoding is enabled on the CPU and the GPU of macOS, iOS, Linux x64
and Windows x64, and on Android's CPU and its Adreno, Mali and PowerVR GPUs.
Elsewhere (Linux arm64, the NPUs, the web) a response format is a
`ConstraintUnsupportedException`, as is a schema that cannot be compiled and a
response format combined with a thinking budget.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation(
  ConversationConfig(
    responseFormat: ResponseFormat.json({
      'type': 'object',
      'properties': {
        'city': {'type': 'string'},
        'population': {'type': 'integer'},
      },
      'required': ['city', 'population'],
    }),
  ),
);
```

Per message, `sendMessage` and `sendMessageStream` also take
`repetitionPenaltyConfig`, `noRepeatNgramConfig` and `suppressTokens`.

## Embeddings

`EmbeddingEngine` runs EmbeddingGemma 2 `.litertlm` bundles: text, and on the
bundles with those towers images and audio, one vector for all the parts of
one input. The text carries its task prefix, written by you as the model
card gives it.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final embedder = await EmbeddingEngine.create(
  EmbeddingEngineConfig(
    modelPath: embeddingModelPath,
    cacheDir: cacheDir, // required natively: one weight cache per bundle,
    // in a directory that is not backed up; refused on the web
    visionBackend: const Backend.cpu(), // takes images; null: text only
  ),
);
print(
  '${embedder.info.dimension} dimensions, '
  '${embedder.info.maxInputTokens} tokens at most',
);
final vector = await embedder.computeEmbedding([
  Content.text('A photo of a red apple'),
  Content.imageBytes(imageBytes),
]);
await embedder.close();
```

- **Input:** at most one text, any number of images (JPEG, PNG, GIF, BMP) and
  at most one audio clip (WAV, MP3, FLAC), as bytes; a file part is an
  `ArgumentError`. Every bundle takes text, the 440m and 740m images, the 740m
  audio.
- **`cacheDir`** is required natively (a null one is an `ArgumentError`) and
  refused on the web.
- **Text tower:** the CPU, or the NPU for a per-SoC bundle (and only there).
  The GPU takes it on Linux x64 (270m, 440m, 740m), macOS arm64 (270m, 740m)
  and Windows x64 (270m); elsewhere it is an `EmbedderLoadException`.
- **Vision tower:** the CPU, the NPU beside an NPU text tower, or on macOS the
  GPU beside a GPU text tower.
- **Audio tower:** the CPU, except on the Apple Core AI 740m, which needs
  `audioBackend: Backend.npu()`.
- An NPU bundle's vectors and the generic bundle's are in different spaces:
  keep one index per bundle.
- An input over `info.maxInputTokens` is an `EmbedderInputTooLongException`;
  it is never truncated.
- Unlike `Engine`, an `EmbeddingEngine` runs on the isolate that creates it:
  the load and every `computeEmbedding` block that isolate. In an app with a
  UI, create and use it on a worker isolate.

Per request, `computeEmbedding` takes `EmbeddingOptions`; unset fields keep the
engine's defaults:

```dart
final embedder = await EmbeddingEngine.create(
  EmbeddingEngineConfig(
    modelPath: embeddingModelPath,
    cacheDir: cacheDir,
    maxInputLength: 512, // the 512-token text signature
  ),
);
final short = await embedder.computeEmbedding(
  [Content.text('task: search result | query: red apples')],
  // Matryoshka: the first 256 values, L2-normalised again.
  options: const EmbeddingOptions(outputSize: 256),
);
```

- `outputSize` (1 to the dimension) keeps the first values and normalises them
  again; `normalize: false` returns the vector as the model computed it.
- `insertSpecialTokens: false` leaves out BOS, EOS and the media boundary
  tokens, which gives another vector: compare it only with vectors computed the
  same way.
- `visionTokensPerImage` is 70 or 140, at most the engine's own (140 when
  unset). On the NPU and on the web it must be the engine's own, unless
  `EmbeddingEngineConfig.minVisionTokensPerImage` prepares the smaller ones down
  to it (0: all of them). A request below that minimum is refused.

On the engine:

- `EmbeddingEngineConfig.maxInputLength` picks the text signature: the engine
  takes inputs up to the smallest one at or above it, and that is
  `info.maxInputTokens` (300 gives 512 on the 270m). Null is 1024. A length
  above the bundle's largest signature is refused at load.
- `EmbeddingEngineConfig.activationDataType` sets the text and vision towers'
  activation type on the GPU; null keeps the bundle's. `int16` and `int8` are
  an `ArgumentError` there. Refused on the web.

## Errors and closing

The exceptions below all extend `LiteRtLmException`, one type to catch.
Programming errors stay `ArgumentError`, `StateError` (a send on a closed
conversation, a second send while a reply streams) and `UnsupportedError`
(something this backend or platform does not do).

| Exception | When |
|---|---|
| `LiteRtLmBundleException` | the file is not a `.litertlm` this release reads, is incomplete, or cannot run as asked; before any engine exists |
| `NpuDispatchUnavailableException` | the NPU cannot be reached |
| `LiteRtLmEngineCreateException` | LiteRT-LM refused the engine |
| `LiteRtLmLibraryException` | libLiteRtLm did not load, or is not a build this release drives |
| `ContextFullException` | a message did not fit what the context window had left |
| `ConversationClosedException` | the conversation or its engine closed while a reply streamed |
| `HttpRangeStatusException` | a server answered `ModelSync`'s range request with a status or a range it cannot use |
| `TurnFailedException` | native failed the turn; or a reply chunk could not be read, and the stream goes on |
| `ConstraintUnsupportedException` | a response format or a tool choice is not supported on this host and backend, its schema does not compile, or it is combined with a thinking budget |
| `LiteRtLmNativeException` | another native call failed |
| `ScoringCancelledException` | `Engine.scoreTargets` was cancelled |
| `EmbedderLoadException`, `EmbedderInputTooLongException`, `EmbedderEngineException` | the embedding engine's |

A failed turn ends its stream with the exception; the next message recovers
the conversation first (a turn that produced nothing, failed or did not fit
is taken back).

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation();
try {
  await conversation.sendMessage(Message.user('Hello!'));
} on ContextFullException {
  // Start a new conversation, or send less.
} on LiteRtLmException catch (e) {
  print(e.message);
} finally {
  await conversation.close();
  await engine.close(); // closes every conversation it still holds
}
```

## Benchmark

`benchmark()` (experimental) loads the model in LiteRT-LM's benchmark mode,
sends one message and closes the engine. The prompt is cut or padded to exactly
`prefillTokens` and the reply runs exactly `decodeTokens` (256 each by default).

```dart
final run = await benchmark(
  modelPath: modelPath,
  backend: const Backend.gpu(),
  cacheDir: cacheDir, // a new empty directory: the first run is a cold load
);
print('${run.prefillTokensPerSecond} / ${run.decodeTokensPerSecond} tok/s, '
    'first token ${run.timeToFirstToken}, init ${run.initTime}, '
    'context ${run.maxNumTokens}');
```

- With `speculativeDecoding` `on` or `adaptive` pass `prefillTokens: 0,
  decodeTokens: 0`; other counts are an `ArgumentError`.
- Each call loads the model again, and the cache files decide whether a load is
  cold. Unset, `cacheDir` is the model's directory, and its caches outlive the
  process: pass a new empty directory, or `':nocache'`, for a cold run.
- `maxNumTokens` changes the speeds: compare runs with the same
  `run.maxNumTokens`.
- It also takes `loraConfig` and `repetitionPenaltyConfig`.

## Updating a model

`ModelSync` (native only) brings a `.litertlm` file up to date by downloading
only the sections that changed, over HTTP `Range` requests:

```dart
final remote = ModelSync.createHttpRangeFetcher(
  Uri.parse('https://example.com/model.litertlm'),
);
final plan = await ModelSync.planSync(modelPath, remote);
print('${plan.bytesToDownload} of ${plan.totalRemoteSize} bytes to download');
// The same path twice: replaced once the new file is complete.
await ModelSync.updateModel(modelPath, modelPath, remote);
```

- A section is reused when both files state the same `sha256` for it in their
  headers. A file whose sections have none is downloaded in full, and so is one
  with 80% or more of its bytes changed (`SyncOptions.fullDownloadThreshold`).
- `ModelSync.cacheSync(cacheDir, modelId, remote)` keeps one file per model
  and returns its path. When the remote cannot be reached and the cached file
  is valid, it returns that file and prints a warning; a failed TLS handshake
  or a 4xx status other than 408 is thrown.
- A server that ignores `Range` is asked once more for the whole file, once the
  header has been read. A file whose header is longer than the first request
  (16 KB) cannot be read from such a server: it fails with an
  `UnsupportedError`.
- Do not run two updates of the same output file at once: both write the same
  temporary file (`<output>.tmp_updating`) without a lock, and the result can be
  damaged.
- On Windows the paths must be ASCII unless the process code page is UTF-8
  (an `ArgumentError` otherwise).

## Differences from the Kotlin and Swift APIs

| | Kotlin / Swift | litertlm_dart |
|---|---|---|
| Load | `Engine(config)`, then `initialize()` | `await Engine.create(config)` |
| Streaming | `sendMessageAsync` (Kotlin), `sendMessageStream` (Swift) | `sendMessageStream`, a `Stream<Message>` |
| System prompt | `systemInstruction` (Kotlin), `systemMessage` (Swift) | `systemInstruction`, a `String` |
| Tools | Kotlin functions or `OpenApiTool`, called automatically by default | `Tool` with a JSON Schema; with `execute` called automatically |
| Tool choice | `ToolChoice` per message, first round only | the same; refused for a model family that drops it |
| Tool call streaming | `ConversationConfig.enableToolCallStreaming` (Swift) | the same, into `channels['tool_call']` |
| Tool call ids | `ToolCall.id`, `Content.toolResponse(name:response:id:)` (Swift) | `ToolCall.id`, `Content.toolResponse(name, response, id: ...)` |
| Speculative decoding | `SpeculativeDecodingConfig` on the engine, conversation, session and `benchmark()` | the same, as `speculativeDecoding` |
| Thinking budget | -1 and 0 both mean no cap | unset, or 1 to 2,147,483,647 |
| Thoughts in a conversation with tools | stripped from the KV cache after each reply; `ExperimentalFlags.filterChannelContentFromKvCache` (Kotlin) changes it | [kept](#gemma-4-and-tool-results) |
| Prompt template | the bundle's, or `ConversationConfig.chatTemplate` | the same, except for [Gemma 4 E2B and E4B](#gemma-4-and-tool-results) |
| Constrained decoding | `ResponseFormat` per message, after `ConversationConfig.enableResponseFormat` | `ConversationConfig.responseFormat`, for every message |
| Output cap per message | `maxOutputToken` (Kotlin), `maxOutputTokens` (Swift) | `maxOutputTokens` |
| Several conversations per engine | yes, and `Conversation.clone()` | the same |
| Conversation state | `getTokenCount()`, `renderMessageIntoString`, `renderPrefaceIntoString` | the same names; an `UnsupportedError` where conversations share one native conversation |
| Low-level session | `Session`; the stop is `cancelProcess()` (Kotlin), `cancel()` (Swift) | `Session` with `cancelProcess`, text only; no `runDecodeStream`, `runTextScoring`, `getBenchmarkInfo` or `isAlive` |
| Option scoring | `Session.runTextScoring` | `Engine.scoreTargets`: the exact log-probability of each target as a continuation. `sessionPerTarget: true` scores each in a session of its own; LFM2, Qwen 3.5 and a model whose file could not be read to tell need it (an `UnsupportedError` without it), the NPU is refused either way |
| Tokenizer | — | `Engine.tokenize`, `detokenize` |
| LoRA | `LoraConfig` (Kotlin); `loraPath`, `audioLoraPath` and `loraRank` (Swift) | `LoraConfig` on the conversation, the session and `benchmark()`; `EngineConfig.loraRank` |
| Visual token budget | `ExperimentalFlags.visualTokenBudget`; `ConversationConfig.visualTokenBudget` (Swift) | `EngineConfig.visualTokenBudget`, `ConversationConfig.visualTokenBudget`, checked against the bundle |
| Activation types | `FLOAT32`, `FLOAT16`, `INT16`, `INT8` | the same four; int16 and int8 refused on the GPU for Gemma 4, FunctionGemma and EmbeddingGemma 2 |
| `Backend.GOOGLE_TENSOR` (Kotlin) | the `GOOGLE_TENSOR_ARTISAN` executor | refused: it is not in the open-source LiteRT-LM; the Tensor NPU is `Backend.npu()` |
| Reading a bundle without loading it | `ModelInfo` | `readBundleInfo`, `readBundleGenericData` |
| `benchmark()` | `BenchmarkInfo`, with mark durations in Kotlin's | `LlmBenchmarkResult`, plus the whole create's time, the backend and the GPU activation type; no mark durations |
| `ModelSync` | the remote is a fetcher, a URL or a path; a fetcher takes an inclusive `startByte`-`endByte` | the remote is always a fetcher, from `createHttpRangeFetcher` or `createFileRangeFetcher`; a fetcher takes `offset` and `length` |
| `EmbeddingEngineConfig` | `maxInputLength`; `activationDataType` and `modelFd` (Kotlin) | `maxInputLength`, `activationDataType`; no `modelFd` |
| `computeEmbeddingBatch` | yes | no: one `computeEmbedding` per input |
| Custom `channels`, `prefillPrefaceOnInit` | Kotlin | not offered |

## Where it runs today

litertlm_dart runs in Flutter apps (Android, iOS, macOS, Linux, Windows), in
plain Dart programs (`dart run`, `dart test`, `dart build cli`) on macOS,
Linux (x64 and arm64) and Windows, and on the web. What an app does itself:

- **Android:** arm64-v8a only, API 30 and later (`minSdk = 30`); the x86_64
  emulator has no build. The GPU and the NPU load vendor libraries Android
  hands out only when the app's manifest declares them, inside
  `<application>`, as `<uses-native-library android:required="false">`:
  - GPU: `libOpenCL.so`, `libOpenCL-car.so`, `libOpenCL-pixel.so` and
    `libvndksupport.so`;
  - Qualcomm NPU: `libcdsprpc.so`;
  - Google Tensor NPU: `libedgetpu_litert.so` and `libedgetpu_util.so`;
  - MediaTek NPU: MediaTek's NeuroPilot libraries.
- **Android NPU:** pass `Backend.npu(dispatchDir:)` with a directory holding
  one vendor's libraries only, which the app copies with its own platform
  code from `lib/arm64-v8a/` of its base APK or its ABI config split:
  - Qualcomm: `libLiteRtDispatch_Qualcomm.so`, `libQnnHtp.so`,
    `libQnnSystem.so` and the `libQnnHtpV73`/`V75`/`V79`/`V81` `Stub` and
    `Skel` pairs;
  - Google Tensor: `libLiteRtDispatch_GoogleTensor.so`;
  - MediaTek: `libLiteRtDispatch_MediaTek.so` and
    `libmtk_litert_dispatch_legacy.so`.

  The app's `nativeLibraryDir` holds them only with
  `extractNativeLibs="true"`, and then holds every vendor the app ships: pass
  it only when the build sets a single NPU option.
- **Android GPU work-group limit:** on some Adreno GPUs (Galaxy S25 Ultra at
  float32, Galaxy A05s) LiteRT-LM creates the engine again with smaller OpenCL
  work groups, which costs one extra load on every cold start. The limit then
  holds for every GPU model the process builds. Only the native log says so
  (`OpenCL work groups are now limited to N work items`).
- **GPU caches after an upgrade:** the first GPU load of a model after an
  upgrade that changes the native GPU code (0.21.0 does) rebuilds its program
  and weight caches once. The cache files keep the old build's entries, so they
  grow: a weight cache can double, by gigabytes. To reclaim the space, delete a
  model's `*_mldrift_*_cache.bin` files in `cacheDir` while no engine has it
  loaded.
- **iOS:** an app that loads an LLM declares the
  `com.apple.developer.kernel.increased-memory-limit` and
  `com.apple.developer.kernel.extended-virtual-addressing` entitlements
  (macOS has neither). The iOS Simulator's Metal caps one allocation at
  256 MB: a model that needs a larger one fails at create on
  `Backend.gpu()`; use `Backend.cpu()` for it.
- **macOS:** nothing. If your Podfile has a
  `[flutter_gemma] Setup LiteRT-LM macOS` block from an earlier release,
  remove it, and its build phase in the Runner target: no companion library is
  needed any more.
- **One `libLiteRtLm` per app:** another package that bundles its own
  `libLiteRtLm` through a build hook leaves which build runs undefined.

### NPU vendors

`Backend.npu()` runs on the vendor the bundle names. A vendor that cannot run
is refused by name; nothing is moved to the CPU or the GPU. One process uses one
NPU vendor.

| Vendor | Where | Bundles | Build |
|---|---|---|---|
| Qualcomm | Android arm64, Linux arm64 | `…_qualcomm_<SoC>` | `qualcomm_npu: true` |
| Google Tensor | Android arm64 (G5, G6) | `…_Google_Tensor_G5/G6` | `google_tensor_npu: true` |
| MediaTek | Android arm64 | `…_MediaTek_<SoC>` | `mediatek_npu: true` |
| Intel | Windows x64 (Lunar Lake, Panther Lake) | `…_Intel_PTL` | every build |
| Apple Core AI (experimental) | macOS 27 and later on Apple silicon | compiled for Core AI (`Apple` / `APPLE_SILICON`) | every macOS arm64 build |
| NVIDIA TensorRT-RTX (experimental) | Linux x64, Windows x64 | generic bundles, compiled on the device | `nvidia_npu: true` |

**Qualcomm.** `qualcomm_npu: true` downloads Qualcomm's QNN runtime at build
time, so you accept Qualcomm's licence for it, which allows redistribution only
inside an application.

**MediaTek.** Every turn runs in a fresh native conversation that replays the
history, because a conversation there answers its second message empty
([LiteRT-LM #4256](https://github.com/google-ai-edge/LiteRT-LM/issues/4256)).
Keep the context short: once the prompt is longer than one prefill chunk (128
tokens for Gemma 3 1B `…_mt6989`) the answer may ignore the question, and a
WARNING is printed.

**Apple Core AI** needs macOS 27 and a bundle compiled for Core AI, for example
litert-community's `embeddinggemma-2-740m_coreai.litertlm` (text, images and
audio). An LLM runs slower there than on the CPU and can get tokens wrong. There
is no Core AI on iOS. Core AI keeps its own cache, about 1 GB or more per model,
in `~/Library/Caches/coreai-cache`, whatever `cacheDir` says.

**NVIDIA TensorRT-RTX** compiles a generic bundle on the GPU when it loads. LLMs
only: it takes no embedding model.

- **Needs** CUDA 12.9 or later (driver 575.57.08 on Linux, 576.57 on Windows)
  and an RTX 30, 40 or 50, L4 or L40; not a T4, A100 or H100. On Windows also
  the Visual C++ 2015-2022 runtime, 14.40 or later. A load that lacks one of
  these is refused and says which.
- **Compare its speed with `Backend.cpu()`.** LiteRT-LM may run the model on the
  CPU and still report `npu` when the compiler fails.
- **Size and licence.** `nvidia_npu: true` adds about 390 MB to the app. The
  build downloads NVIDIA's TensorRT for RTX and CUDA runtime from PyPI, so you
  accept NVIDIA's terms: the
  [TensorRT for RTX SLA](https://docs.nvidia.com/deeplearning/tensorrt-rtx/latest/reference/sla.html)
  and the [CUDA Toolkit EULA](https://docs.nvidia.com/cuda/eula/index.html).
  The SLA also forbids publishing performance results without NVIDIA's
  permission. Ship the libraries unmodified: exclude them from `strip` and
  `patchelf` in Flatpak, Debian and AppImage packages.
- **Caches** go under `EngineConfig.cacheDir`, or next to the model file without
  one; `':nocache'` keeps none of NVIDIA's engine caches. LiteRT-LM also
  keeps each model it compiled, one file each in `cacheDir` itself, with no
  size limit: delete old ones yourself. The last load's `cacheDir` holds for
  every NVIDIA engine of the process, so do not load NVIDIA models in several
  isolates at once. On Windows use an ASCII path.
- On Windows one process runs either Intel's or NVIDIA's NPU stack, not both.
- After turning `nvidia_npu` off, run `flutter clean`.

### In a plain Dart program

`dart run`, `dart test` and `dart build cli` bundle the native libraries
through the build hook, as a Flutter build does; the library lookup follows
the program's code assets. [`example/cli`](example/cli) is a command-line
chat:

```sh
cd example/cli
dart run bin/litertlm_chat.dart gemma-4-E2B-it.litertlm
dart run bin/litertlm_chat.dart --backend gpu gemma-4-E2B-it.litertlm
dart build cli    # build/cli/<os>_<arch>/bundle/: bin/ + lib/, movable
```

The bundle's `lib/` holds the native libraries beside the program (on
Linux the program itself is `lib/libdartaot*.so`, run by the executable in
`bin/`); move the whole `bundle/` directory, not `bin/` alone.

- The CPU, the GPU and the NPU run as in an app, for the engine, its encoders
  and EmbeddingGemma 2. `Backend.npu()` needs no `dispatchDir`.
- No platform needs a `hooks: user_defines` entry; the opt-in NPUs take theirs
  in the program's pubspec.yaml ([Build options](#build-options)).
- Each `dart run` and `dart test` copies the libraries into the temporary
  directory (Dart 3.14 and later): about 48 MB on macOS, 80 MB on Linux x64 and
  213 MB on Windows, whose libraries include the Intel NPU stack. A
  `dart build cli` bundle carries the same.
- `dart compile exe` runs no build hooks, so it cannot bundle LiteRT-LM; use
  `dart build cli`.

## Build options

Set under `hooks: user_defines: litertlm_dart:` in the pubspec of the app or
program you build (the workspace root's, if it is a workspace member):

```yaml
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true       # bundle Qualcomm's QNN runtime (Android, Linux arm64)
      google_tensor_npu: true  # Google Tensor G5/G6
      mediatek_npu: true       # MediaTek Dimensity
      gpu_artisan: true        # Google's prebuilt LiteRT-LM, for GPU_ARTISAN bundles
      nvidia_npu: true         # NVIDIA TensorRT-RTX (Linux x64, Windows x64)
```

**`qualcomm_npu`, `mediatek_npu`.** The runtimes come from Maven Central (on
Linux arm64 from Qualcomm's own SDK download).

- Mirror: `qualcomm_npu_maven_url: <url>`, `mediatek_npu_maven_url: <url>`.
- Offline, from a downloaded file: `qualcomm_npu_aar: <path>`,
  `qualcomm_npu_qairt_zip: <path>` (Linux arm64), `mediatek_npu_aar: <path>`.

**`nvidia_npu`.** LiteRT's NVIDIA libraries come from our release and NVIDIA's
from PyPI (see [NPU vendors](#npu-vendors)).

- Mirror of files.pythonhosted.org: `nvidia_npu_pypi_url: <url>`.
- Offline: `nvidia_npu_wheels: <directory>` and
  `nvidia_npu_archives: <directory>`.
- The pre-release name `nvidia_tensorrt_rtx` fails the build: rename it.

**`gpu_artisan`.** Some bundles (litert-community's `*-gpu.litertlm`, Gemma 4
26B A4B among them) run only on LiteRT-LM's GPU artisan executor, which is not
in its open source. The define bundles Google's prebuilt LiteRT-LM 0.21.0 for
them, on Android arm64, iOS, macOS arm64, Linux x64 and arm64 and Windows x64.
Every other bundle stays on this package's build. Without the define such a
bundle is refused with the line to add.

- It runs on `Backend.gpu()` only.
- A tool choice other than `auto` and a LoRA adapter are refused.
- Its conversations share one native conversation by replay, and a stopped turn
  is rebuilt from the history.
- Gemma 4 keeps the bundle's activation type above 2,048 tokens.
- It reports no turn end: a reply cut short by the context window cannot be told
  from a complete one.
- On Android it adds 20.2 MB (uncompressed) to each arm64 APK.
- Google's library is Apache-2.0. Its licence and third-party notices are in
  this package's `NOTICES`, which Flutter puts on every app's licence page.
- Offline: `gpu_artisan_zip: <path>` (`litert_lm_c_api-1.2.0.zip`) and
  `gpu_artisan_ios_zip: <path>` (`CLiteRTLM.xcframework.zip`).
- On macOS a host `flutter test` (no `-d`) fails with "install_name_tool: …
  larger updated load commands do not fit" when the app's directory path is
  longer than 36 bytes. The fix, flutter/flutter#194802, is in Flutter's beta
  channel and not yet in stable. Until then keep the path short, or run those
  tests with `gpu_artisan: false`. Builds and `-d macos` runs are not affected.

Every download is checked against a pinned sha256, a mirror's or a local file's
too.

**Old keys.** `macos_companions` is ignored with a warning: delete it. A define
under the key `flutter_edge_ai_litertlm:` fails the build: move it under
`litertlm_dart:`.

The native libraries are cached per release under
`~/Library/Caches/litertlm_dart/native/` (macOS), `~/.cache/litertlm_dart/native/`
(Linux) or `%LOCALAPPDATA%\litertlm_dart\native\` (Windows). The patches over
upstream are in `native/litert_lm/patch_c_api.sh`.

## On the web

The same `Engine`, `Conversation` and `EmbeddingEngine` run in a browser over
`@litert-lm/core` 0.21.0, which the page loads itself. Add to
`web/index.html`:

```html
<script type="module">
window.litertLmReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.21.0/+esm');
  window.litertLm = m;
  return m;
})();
</script>
```

`EngineConfig.modelPath` is then a URL the page can fetch (`blob:`, `https:`).
The backend defaults to `Backend.gpu()`.

- **Model:** for Gemma 4 E2B use its GPU export, `gemma-4-E2B-it-gpu.litertlm`
  (2.34 GB). Pass it as an `https:` URL: a `blob:` URL of more than 2 GB fails
  in Chrome. It does not run on `Backend.cpu()`.
- **Runtime version:** import exactly the version above. Another one is noted
  once with `print` when the page fetched it by a versioned URL.
- **Self-hosted runtime:** hand over a bundled copy (`import * as m from
  '@litert-lm/core';` in the app's own module) with the same lines.
- A page that does not set `window.litertLm`, or a module without a member this
  release calls, is refused with a `StateError` naming what is missing (an
  `EmbedderLoadException` for an embedding engine).

What differs on the web:

- **Images and audio** run with a `visionBackend` and an `audioBackend` (GPU or
  CPU). Pass bytes (`Content.imageBytes`, `Content.audioBytes`); a file path is
  refused. `maxNumImages` counts the images of a whole conversation, not of a
  message: unset is 1, and an image past it is refused before it is sent.
- **A stop mid-reply, or a failed turn,** makes the next message open a new
  runtime conversation and replay the history, so that message takes longer.
  What the conversation keeps is the same as natively. A history that cannot be
  replayed ends the conversation with a `TurnFailedException` that says to open
  a new one.
- **A message that does not fit** fails with `ContextFullException` and is left
  out; a shorter one is answered. When nothing fits beside the history any more,
  every later turn fails the same way.
- **A stuck stop.** In a browser without WebAssembly JSPI (Chrome before 137,
  Firefox before 153, Safari before 27) a stop or close mid-reply never ends,
  because of a bug in `@litert-lm/core`. After 30 s the turn, `close()` and
  every later call fail and say so. Reload the page to go on.
- **Tool results** go to the model as user text, `Tool <name> returned: <JSON>`
  (with a call id, `Tool <name> (call <id>) returned: <JSON>`): Gemma 4's GPU
  export often answers a `role: 'tool'` message with nothing.
- **Per conversation, not per message:** the template variables
  (`extraContext`) and `maxOutputTokens`. `thinkingConfig` works for both, but
  on Gemma 4 thinking cannot be turned on in the middle of a conversation.
- **The sampler** of the model file cannot be read: a conversation without a
  `samplerConfig` samples with 0.8 / 40 / 0.95 / seed 1, said once per engine.
- **The context window** (`maxNumTokens`) is passed through as given (unset:
  the bundle's, 8192 for the GPU export). The native 1024-token floor and the
  float32 rule for Gemma 4 do not apply.
- **`EngineConfig.visualTokenBudget`** is not checked against the bundle;
  unset, it is 280.
- **One module per page.** An LLM and an embedder share the page's WebAssembly
  module (4 GB) and WebGPU device: their calls take turns, and their memory
  adds up.

Refused on the web:

- on the engine: the NPU, `cacheDir` (except `':nocache'`),
  `activationDataType`, `speculativeDecoding`, `selectedSignatures` and the LoRA
  ranks;
- on a conversation: `responseFormat`, `chatTemplate`, `loraConfig`,
  `visualTokenBudget`, `enableToolCallStreaming`, the rendering calls and
  `getBenchmarkInfo()`;
- on a message: repetition penalties, no-repeat n-grams, suppressed tokens,
  a tool choice other than `auto` and `Content.videoFrames`;
- `Engine.tokenize`, `detokenize` and `scoreTargets`, `benchmark()`,
  `readBundleInfo`, `readBundleGenericData` and `ModelSync`.

**EmbeddingGemma 2** runs on WebGPU only. `Backend.cpu()` is refused: it takes
minutes to load, then about 10 s per short text. A page without WebGPU is
refused before anything loads, as are `cacheDir` and `requireWeightCache`. The
vision tower runs on the GPU; the audio tower on the GPU or the CPU.

On Chrome, reloading a page while an embedding runs keeps the old page's
WebAssembly memory, about 440 MB per reload (a Chrome bug in WebAssembly JSPI).
A page that only computes embeddings can load the runtime's Asyncify build, with
`if (navigator.userAgentData?.brands?.some((b) => b.brand === 'Google Chrome')) await m.loadLiteRtLm('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.21.0/wasm/litertlm_wasm_asyncify_internal.js');`
before `window.litertLm = m;`. Only on Chrome: elsewhere the runtime picks the build
the browser can run. Not on a page that runs the LLM: on that build a
stop or close mid-reply never ends (see "A stuck stop" above).

## Teach your AI assistant this package

`litertlm_dart` ships agent skills that teach Claude Code, Codex, Cursor and
other coding assistants this API: inference, function calling, embeddings,
setup and the web. From your app's or program's root:

```bash
dart run skills@ get --all
```

## Libraries

- `package:litertlm_dart/litertlm_dart.dart`: the API above, native and web.
- `package:litertlm_dart/bindings.dart`, `litert_bindings.dart`: the raw
  ffigen bindings to LiteRT-LM's and LiteRT's C APIs, outside the
  compatibility promise; native only.
- `package:litertlm_dart/internal.dart` (no `dart:io`, `dart:ffi` or
  `dart:js_interop`), `internal_io.dart` (native) and `internal_web.dart`
  (web): internals for the packages of this repository built on this one,
  not for apps. They promise nothing to anyone else.
