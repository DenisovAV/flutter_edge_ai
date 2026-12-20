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
| Native | LiteRT-LM `v0.21.0` (`a38b9962`, C API 1.2), our build `native-v0.21.0` |
| Web | `@litert-lm/core` 0.21.0 (Qwen4, `ModelSync`, video frames and the new NPU vendors are native only) |

The build hook downloads our patched LiteRT-LM build (the `native-v*`
releases of this repository, SHA256-verified) for Android arm64, iOS, macOS
arm64, Linux x64/arm64 and Windows x64.

`Message`, `Tool`, `ResponseFormat` and `ActivationDataType` have the names
of LiteRT-LM's Kotlin and Swift types. In code that also imports a library
with types of those names, import this package with a prefix:
`import 'package:litertlm_dart/litertlm_dart.dart' as lm;`.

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
  reply. The reply length is `ConversationConfig.maxOutputTokens`, which
  counts the thinking too: a thinking turn with a small cap can end with no
  answer. On the CPU
  and the GPU a value below 1024 is raised to 1024 (the cache length those
  bundles bake). Unset, LiteRT-LM chooses, as in its Kotlin API: the bundle's
  `max_num_tokens`, else 4096 (at most 4096 on a GPU other than Apple's).
- **`Backend.cpu(threadCount:)`**, **`Backend.gpu()`**, **`Backend.npu()`**.
  The NPU vendor (Qualcomm, Google Tensor, MediaTek, Intel, Apple Core AI) is
  read from the bundle, which must be compiled for that NPU. The exception is
  NVIDIA TensorRT-RTX (see [NPU vendors](#npu-vendors)), which compiles a
  generic bundle on the device; `Backend.npu(dispatchDir:)`
  names a directory holding that vendor's dispatch libraries, and only that
  vendor's (unset: where the build puts them on Linux and Windows, beside
  an app's executable or among a plain Dart program's code assets). On Android see [Where it runs today](#where-it-runs-today).
- **`activationDataType`** sets the GPU executor's activation type. Unset, the
  engine keeps the bundle's, except that Gemma 4 above a 2,048-token context
  and a FunctionGemma bundle that declares no type get float32 on the GPU,
  Android included (float16 copied 1 of 8 records right from a 3,459-token
  prompt on a Galaxy S25 Ultra, float32 8). `int16` and
  `int8` are refused on the GPU for Gemma 4 and FunctionGemma bundles: the
  engine loads, then decodes nonsense (measured on Metal).
- `engine.bundleInfo` is what the file says about itself;
  `readBundleInfo(path)` reads it without loading the model.

LiteRT-LM's native log level is set before the engine is created, as with
Kotlin's `Engine.setNativeMinLogSeverity`:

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

An engine holds several conversations at once. On the backends where several
native conversations were measured to work, each has its own; elsewhere they
share one and replay their messages when they take it over.

## Send messages

`sendMessage` returns the whole reply; `sendMessageStream` streams it as
`Message` pieces (text, a thought in `channels['thought']`, tool calls in
`toolCalls`; the calls of tools with `execute` are run for you, see
[Function calling](#function-calling)). `Message.finishReason`, on the last piece
of a stream and on `sendMessage`'s reply, says why the turn ended: `'stop'` (the
model finished, or the reply reached `maxOutputTokens`) or `'max_tokens'` (the
context window filled). `Message.executorStats` holds the runtime's timings and
metrics for the turn, or null when it reports none.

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

**Per message.** `maxOutputTokens` on `sendMessage`/`sendMessageStream` caps
that message's reply in place of `ConversationConfig.maxOutputTokens`, as
Kotlin's `maxOutputToken` and Swift's `maxOutputTokens` do.

**A conversation's own state.** As Kotlin and Swift: `getTokenCount()` is
what its KV cache holds, `renderMessageIntoString` and
`renderPrefaceIntoString` show what its template makes of a message and of
its preface, `clone()` copies it (history and KV cache) into a new
conversation that goes its own way. `ConversationConfig.chatTemplate`
replaces the model's Jinja template for one conversation;
`enableToolCallStreaming` streams the tokens of a tool call as
`channels['tool_call']` before the call itself arrives. Where conversations
share one native conversation by replay (iOS, Android CPU and PowerVR, Linux
and Windows GPUs) the count and the rendering are an `UnsupportedError`, and a
clone replays the history when it first sends.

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
low-level `Session`, under Kotlin's names: `runPrefill` and `runDecode`,
`generateContent` and `generateContentStream`, `cancelProcess` (Swift's
`cancel`) and `clone`, with no conversation's history or tool calls. Kotlin's
and Swift's `runDecodeStream`, `runTextScoring`, `getBenchmarkInfo` and
`isAlive` are not offered; `Engine.scoreTargets` scores targets. LiteRT-LM puts the turn markers the bundle
declares around the input, unless `SessionConfig(applyPromptTemplate: false)`.
A bundle with only a Jinja template declares none, and the text must then hold
them: Gemma 4 E2B answers nothing without them. It takes text only: LiteRT-LM refuses raw media in a
session ("Image must be preprocessed before being used in
SessionAdvanced", measured on macOS on LiteRT-LM 0.20.0), so an image or audio input is refused
before native; send media through a conversation. `cancelProcess` ends the
call in flight normally (a decode returns the text it had; the stream ends
with what came) and ends the session: LiteRT-LM does not support reusing a
cancelled session, so every later call but `close()` is a `StateError`.
Closing the engine stops a call in flight, which then fails with a
`StateError`.

A session is a native context beside the engine's others. Several were
measured to work on the CPU of macOS arm64, Linux and Windows x86_64, on
Metal, on Adreno and Mali GPUs, and on the Qualcomm and Google Tensor NPUs
(Android) and the Intel NPU (Windows). It is refused, by name, on the PowerVR
GPU (two greedy conversations diverged on a Pixel 11) and on the MediaTek NPU
(a context answers its second message empty, LiteRT-LM #4256; a conversation
there answers right only while its prompt fits one prefill chunk). Linux Vulkan,
Windows D3D12, iOS and the Android CPU are unmeasured for a session beside a
conversation.

On the web (`@litert-lm/core` 0.21.0) a session takes text only ("inputs_array[0]
must be a string"), decodes whole replies and does not stream;
`generateContent` holds the page lock across its prefill and decode.
`cancelProcess` ends a decode there as natively, with the text it had
(8-21 ms after the cancel on WebGPU, measured on 0.20.0).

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

A conversation can override it with `ConversationConfig.speculativeDecoding`,
and `benchmark()` takes one too. Each field left null inherits, as in Kotlin
and Swift: on a conversation the engine's value, so
`SpeculativeDecodingConfig(lenience: 0.5)` changes only the lenience; on the
engine LiteRT-LM's default (off). A conversation cannot speculate when its
engine's mode is off: the drafter is loaded at engine create only. The NPU
executor ignores the lenience and stays exact.

## Selected signatures

`EngineConfig.selectedSignatures` compiles and runs only the main model's
signatures named, for example `['prefill_128', 'decode']` (keep a prefill
signature and `decode`, and `verify` with speculative decoding). Each name is
checked against the model before the engine is created; one it does not have
is an `ArgumentError`. Refused on the web.

## LoRA

A conversation takes LoRA adapters, as Kotlin's `LoraConfig`: `.tflite` LoRA
weights for the text model and, on a bundle with an audio encoder, for the
audio encoder. The model must be exported with LoRA input signatures
(LiteRT-LM's LoRA Colab, step 3); a conversation without an adapter on such a
model runs the base weights.

```dart
final engine = await Engine.create(
  EngineConfig(modelPath: '/path/functiongemma_270m_dynamic_lora.litertlm'),
);
final tuned = await engine.createConversation(
  ConversationConfig(loraConfig: LoraConfig(loraPath: '/path/task_lora.tflite')),
);
final base = await engine.createConversation(); // the same engine, no adapter
```

Before the conversation is created, a file that is not there, a model whose
`decode` signature has no LoRA inputs (LiteRT-LM would take the adapter and
leave it without effect), an NPU engine and a GPU_ARTISAN engine (Google's
library does not carry this package's text LoRA support, section 33) are
refused; the web takes no
adapter. A conversation with an adapter always has its own native
conversation. `EngineConfig.loraRank` / `audioLoraRank` are Swift's: LoRA on
the CPU and the GPU needs no rank, and a rank above 0 is passed with
`set_supported_lora_ranks`, which LiteRT-LM keeps for GPU_ARTISAN only and
reports with an ERROR log line elsewhere.

LiteRT-LM's public source refuses every text LoRA ("Lora is not supported.");
the native libraries this package fetches carry a backport of LiteRT-LM PR
#2508 that loads it (`native/litert_lm/patch_c_api.sh` section 33). A
libLiteRtLm built without it is refused with an `UnsupportedError` that says
so.

[litetune](https://litetune.dev) fine-tunes a small model and writes both
files: a `.litertlm` base with LoRA inputs and `.lora.tflite` adapters for it.
Its LoRA files were measured through litertlm_dart 0.20.1 on a Mac's CPU and on
a Galaxy S25 Ultra's CPU and GPU.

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

`Content.imageBytes` and `Content.imageFile` take encoded images (JPEG,
PNG, …); `Content.audioBytes` and `Content.audioFile` take encoded audio
(WAV, MP3, FLAC, …). `EngineConfig.maxNumImages` is how many images one
message may carry (1 when unset). The Gemma 4 and Gemma 3n audio encoders
declare the CPU. An engine created without a `visionBackend` (or
`audioBackend`) loads no such encoder, and a message or initial message with
an image (or audio) is then refused with an `UnsupportedError` before it is
sent.

**Video.** `Content.videoFrames` takes frames your app decoded
(`VideoFrame.imageBytes`, `.imageFile`, `.pixels`), native only. In LiteRT-LM
0.21.0 only Qwen4 bundles exported with temporal vision inputs take it (run
on Qwen4-35B-A3B, macOS Metal); Gemma 4 E2B answers "Video input is not
supported by this model". All frames must have one size. Without timestamps
or `fps` they count as 2 per second.

**Visual token budget.** Gemma 4 looks at an image with 70, 140, 280, 560 or
1120 tokens, as many of them as its vision encoder has signatures for (Gemma
4 E2B: 70, 140, 280). `EngineConfig.visualTokenBudget` is the most the engine
prepares (unset: the bundle's largest), `ConversationConfig.visualTokenBudget`
what each image of a conversation's messages takes, as Swift's
`ConversationConfig.visualTokenBudget` and Kotlin's and Swift's
`ExperimentalFlags.visualTokenBudget`. Each is checked before anything native:
it needs a vision encoder and one of the bundle's budgets, and a
conversation's may not exceed the engine's. Measured on macOS (CPU and Metal)
with Gemma 4 E2B and one image: 112-118 tokens in the conversation at 70, 316
at 280. On the web the engine's is `@litert-lm/core`'s
`maxVisionTokensPerImage`, and a conversation's own is refused.

## Function calling

Declare a tool with its parameters as a JSON Schema object (the shape of
Kotlin's `OpenApiTool` description). Give it an `execute` function and the
conversation runs the model's calls itself, as Kotlin's and Swift's do by
default (`automaticToolCalling: true`): it runs every call of a reply in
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

`execute` may be `async` and returns any JSON value (a map, a list, a
string, a number, a bool or null). If it throws, or returns something that is
not JSON, the model gets the error as text (`Error: …`) and answers on; a
call to a name no tool declares gets `Error: Tool not found: <name>` and does
not stop the loop. Each of these is also printed as a warning. After 25
rounds of calls in one message (Kotlin's and Swift's limit) the send fails
with a `TurnFailedException`. `sendMessageStream` streams the text and thought
of every round, not the calls it ran; `sendMessage` returns the last answer.
A stop (`cancel()` or a cancelled subscription) also stops the loop. A stop
while the tools run ends the reply with their calls: they have run, only their
results were not sent to the model, so do not run them again blindly. A close
while the tools run ends the reply at once with `ConversationClosedException`,
and the calls after the one running are not run.
Natively, with a `responseFormat`, a message goes without it while a tool has
`execute`, so the model can call it; the replies to tool results keep it (the
web refuses a `responseFormat`).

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

`sendMessage` and `sendMessageStream` take a `toolChoice` for one message, as
Kotlin's and Swift's `ToolChoice`: `ToolChoice.auto` (text, calls or both),
`ToolChoice.none`, `ToolChoice.required`, `ToolChoice.forcedFunction(name)` and
`ToolChoice.allowedTools(names, required: ...)`. No choice leaves the model's
default; `ToolChoice.auto` is sent as an explicit auto choice, as Kotlin and
Swift send one. It applies to that message's first round only; the rounds that
answer tool results go with no choice (the model's default), as in Kotlin and
Swift, so `required` cannot loop.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

Future<Message> askWeather(Conversation conversation) =>
    conversation.sendMessage(
      Message.user("What's the weather like in London?"),
      toolChoice: const ToolChoice.forcedFunction('get_weather'),
    );
```

A choice other than `auto` needs a conversation with tools, a send that does
not carry the response format (with automatic tools pending the message's own
send goes without it, as in Kotlin and Swift, and the choice applies there),
and must name tools the conversation has; otherwise it is an `ArgumentError`.
With `ToolChoice.none` the model cannot call a tool, but may still write what
a call would look like as text. Only Gemma 3, Gemma 3n, Gemma 4 and
FunctionGemma bundles apply a choice other than `auto` (measured on LiteRT-LM
0.20.0);
every other model family drops it, so there it is refused with an
`UnsupportedError`, as is a bundle whose family cannot be read (measured: Qwen3
0.6B refused, Gemma 4 E2B calls the tool under `required`). A tool response
on a conversation that declares no tools is an `ArgumentError`. On the web `auto` is what its unconstrained
decoding already does; any other choice is refused, as its runtime has no
tool choice.

After an action tool's result (a `{'status': 'success'}`, say), Gemma 4 E2B
can end its reply with no text. On Hugging Face's prompt with thinking off
(a raw session, LiteRT-LM 0.20.0, CPU, 30 sampled runs each) it did so every time after a
`show_alert` and in 24 of 30 after a background-colour change; a tool that
returns data was answered every time. With thinking on it usually thinks first
and then answers. Natively, two things bring that about on the Gemma 4 E2B and
E4B `.litertlm` files on litert-community:

- These files embed an older chat template. It starts no thought after a tool
  result and puts `<|tool_response>` in the context twice, because decoding
  stops on that token and keeps it (LiteRT-LM's `models/gemma4/README.md`).
  The template was read from the generic, Google Tensor G5/G6, Qualcomm
  QCS8275 and Intel LNL/PTL E2B files and the generic E4B file. Conversations
  on them render LiteRT-LM's canonical Gemma 4 template instead; a
  `chatTemplate` you set wins, and every other file keeps its own.
- A conversation with tools keeps the model's thoughts in its context.
  LiteRT-LM strips a reply's thought as soon as the reply ends, a reply that
  only called a tool included, and without the thought behind the call the
  model called the same tool again. The cost is context: with thinking on,
  four tool turns of Gemma 4 E2B left 1,018 tokens in the KV cache instead of
  695 (`getTokenCount()` shows what a conversation of its own holds). A conversation
  rebuilt from its history (after a stop or a full context, or on a backend
  whose conversations share one native conversation) replays no thoughts.

Measured with Gemma 4 E2B on the CPU and on Metal (macOS): with thinking on,
replies to a tool result with no text fell from 18 of 54 to 2 (CPU) and from
21 of 54 to 1 (Metal) with the file's sampler, and from 10 and 7 of 18 to none
greedy. With `show_alert` as the only tool, the model still decided the
request was done and answered nothing on either template. E4B and the NPU
builds were not run. On the web the files keep their own template.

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
turns it off. A budget is 1 to 2,147,483,647 (upstream's -1 and 0 both mean no
cap: 0 skips the budget constraint while thinking stays on in the template;
both are an unset budget here), caps the first channel the bundle declares
(`thought` on Gemma 4), and counts towards `maxOutputTokens`.

## Sampling and constrained decoding

- **`SamplerConfig(topK:, topP:, temperature:, seed:)`** (`seed` is 0 when
  not given). With no `SamplerConfig`, a conversation uses the sampler the
  model file carries, field by field, then 0.8 / 40 / 0.95 / seed 1.
  Natively each conversation gets its own sampler on the CPU and the GPU
  (LiteRT-LM 0.20 fixed #2080; measured on macOS arm64 CPU and Metal, Linux
  x64 CPU and a Tesla T4, Windows x64 CPU and an Arc B390, and Android
  Adreno 830 and Mali-G715, GPU and CPU; not measured on iOS, Linux arm64 or
  PowerVR). On the web `@litert-lm/core` gives each
  conversation and each `Session` its own sampler too (on WebGPU on
  macOS with Gemma 4 E2B's GPU export: 0.20.0 in Chrome 158, 0.21.0 in
  Chrome 159; the WebAssembly backend not measured). On the NPU the executor decodes greedily
  whatever is sent, and an explicit sampler there prints a warning.
- **`ResponseFormat.json(schema)`** and **`ResponseFormat.regex(pattern)`**
  constrain every reply while it is decoded. They run on the hosts and
  backends where constrained decoding was qualified: elsewhere
  `createConversation` throws `ConstraintUnsupportedException`. A send ends
  with the same exception for a schema LLGuidance cannot compile, and for a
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

Per message, `sendMessage` also takes `repetitionPenaltyConfig`,
`noRepeatNgramConfig` and `suppressTokens`.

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

- `cacheDir` is a `String?` since 0.19.1+2 (it was a `String`): natively a
  null one is refused with an `ArgumentError`, on the web a set one.
- The text tower runs on the CPU, on the NPU for a per-SoC bundle (and only
  there), and on the GPU on Linux x64, Windows x64 and macOS arm64 for the
  bundles measured there; elsewhere the GPU is refused. Nothing moves to
  another backend on its own: an NPU bundle's vectors and the generic
  bundle's are in different spaces.
- The vision tower runs on the CPU, on the NPU beside an NPU text tower, or
  (macOS arm64) on the GPU beside a GPU text tower with `visionBackend:
  Backend.gpu()`; the audio tower on the CPU, except on the Apple Core AI
  740m, which compiles it for the NPU alone and runs it there
  (`audioBackend: Backend.npu()`).
- An input over `info.maxInputTokens` is an `EmbedderInputTooLongException`;
  it is never truncated.
- Unlike `Engine`, an `EmbeddingEngine` runs on the isolate that creates it:
  the load and every `computeEmbedding` block that isolate. In an app with a
  UI, create and use it on a worker isolate.

Per request, `computeEmbedding` takes Kotlin's and Swift's
`EmbeddingOptions`; unset fields keep the engine's defaults:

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

- `outputSize` (1 to the dimension) keeps the first values and normalises
  them, as LiteRT-LM does; `normalize: false` returns the vector as the
  model computed it (on the 270m: norm about 590, and the first 256 values
  of the normalised vector renormalised match `outputSize: 256` within
  6e-8).
- `insertSpecialTokens: false` leaves out BOS, EOS and the media boundary
  tokens; the vector then differs (cos 0.90 on the 270m).
- `visionTokensPerImage` per request: 70 or 140, at most the engine's own
  (LiteRT-LM answers a larger one with INVALID_ARGUMENT; measured on the
  440m). On the NPU and on the web only the engine's own, unless
  `EmbeddingEngineConfig.minVisionTokensPerImage` has LiteRT-LM prepare the
  smaller ones down to it (0: all of them); on every backend a request below that minimum is
  refused.
- `EmbeddingEngineConfig.maxInputLength` (Kotlin's and Swift's) picks the
  text signature: the engine takes inputs up to the smallest one at or above
  it, and that is `info.maxInputTokens` (300 gives 512 on the 270m). Null is
  1024. A length above the bundle's largest signature is refused at load.
- `EmbeddingEngineConfig.activationDataType` (Kotlin's) sets the text and
  vision towers' activation type; null keeps the bundle's. Only the GPU reads
  it. On Metal the 270m's minimum cosine to the CPU over the ten golden texts
  is 0.99937 at float32 and 0.99696 at float16; `int16` and `int8` ran as
  float16 there (the same vectors), so they are refused on the GPU. Refused on
  the web, whose `EmbeddingEngine` takes none.

## Errors and closing

The exceptions below all extend `LiteRtLmException`, one type to catch.
Programming errors stay `ArgumentError` and `StateError` (a send on a closed
conversation, a second send while a reply streams).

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
| `ConstraintUnsupportedException` | a response format is not supported on this host and backend, its schema does not compile, or it is combined with a thinking budget |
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

`benchmark()` is the Kotlin API's `benchmark()` (experimental): it loads the
model in LiteRT-LM's benchmark mode, where the prompt is cut or padded to
exactly `prefillTokens` and the reply runs exactly `decodeTokens` past its end,
sends one message and closes the engine. The defaults (`'How are you'`, 256
and 256) are Kotlin's; AI Edge Gallery's benchmark screen starts from the
same (`BenchmarkScreen.kt` and `BenchmarkViewModel.kt` in
google-ai-edge/gallery).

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

Each call loads the model again; the cache files decide whether a load is
cold. Unset, `cacheDir` is the model's directory, and its caches outlive the
process: pass a new empty directory, or `':nocache'`, for a cold run.
`maxNumTokens` unset leaves the context to the bundle; it changes the speeds,
so compare runs with the same `run.maxNumTokens`.

As Kotlin's, it takes `loraConfig` (the conversation runs with those LoRA
weights) and `repetitionPenaltyConfig` (the penalties on every decode step of
the message). Kotlin's `BenchmarkInfo.markDurationsInSecond` has no
counterpart: LiteRT-LM's C API has no getter for the runtime's mark
durations (Kotlin's JNI reads them from C++), so the result carries the C
API's numbers, as Swift's `BenchmarkInfo`.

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
| Tools | Kotlin functions or `OpenApiTool`, called automatically by default | `Tool` with a JSON Schema; with `execute` called automatically, as in Kotlin and Swift; limit 25 |
| Speculative decoding | `SpeculativeDecodingConfig` on `EngineConfig`, `ConversationConfig`, `SessionConfig` and `benchmark()`; fields nullable (inherit) | the same (`speculativeDecoding`), fields nullable (inherit), also on `SessionConfig` |
| Thinking budget | -1 and 0 both no cap (0 skips the budget constraint; thinking still reaches the template) | unset, or 1 to 2,147,483,647; `enableThinking: false` turns thinking off |
| Several conversations per engine | yes, and `Conversation.clone()` | the same, `Conversation.clone()` included; each recovered after a stopped, refused or failed turn |
| Reading a bundle without loading it | `ModelInfo` | `readBundleInfo`, `readBundleGenericData`, read in Dart: sections, NPU stamps, generic data |
| Tokenizer | — | `Engine.tokenize`, `detokenize` |
| Option scoring | `Session.runTextScoring` | `Engine.scoreTargets`: the exact log-probability of each target as a continuation |
| Constrained decoding | `ResponseFormat` per message, after `ConversationConfig.enableResponseFormat` | `ConversationConfig.responseFormat`, for every message |
| `ModelSync` | `planSync`, `updateModel`, `cacheSync`, the remote a fetcher or a URL or path string; `createRangeFetcher(source)`; a fetcher takes an inclusive `startByte`-`endByte` | the same three, the remote always a fetcher, from `createHttpRangeFetcher` or `createFileRangeFetcher`: no `createRangeFetcher`, no URL or path overloads; a fetcher takes `offset` and `length` |
| `benchmark()` | `BenchmarkInfo`, with mark durations in Kotlin's (Swift's has none); `loraConfig` and `repetitionPenaltyConfig` in Kotlin's | `LlmBenchmarkResult`, plus the whole create's time, the backend and the GPU activation type; `loraConfig` and `repetitionPenaltyConfig` as Kotlin's; no mark durations (no C API getter); no media contents |
| EmbeddingGemma 2 | text, images, audio | the same, text with images and audio in one vector, per-SoC NPU bundles |
| Embedding options | `EmbeddingOptions` per request: `normalize`, `insertSpecialTokens`, `outputSize`, `visionTokensPerImage` | the same; a request's vision budget is 70 or 140, at most the engine's, and on the web and the NPU the engine's own unless `minVisionTokensPerImage` is set |
| `EmbeddingEngineConfig` | `maxInputLength` (Kotlin and Swift), `activationDataType` and `modelFd` (Kotlin) | `maxInputLength`; `activationDataType` natively; no `modelFd`: LiteRT-LM's C API creates embedding settings from a path only, and the bundle is read by path before the engine exists |
| `computeEmbeddingBatch` | Kotlin and Swift | not bound: one `computeEmbedding` per input |
| LoRA | `LoraConfig` on the conversation and the session (Kotlin); `loraPath`, `audioLoraPath` and `loraRank` (Swift) | `ConversationConfig.loraConfig`, `SessionConfig.loraConfig` and `benchmark(loraConfig:)` (`LoraConfig`), `EngineConfig.loraRank`; the native libraries carry a text LoRA backport (LiteRT-LM PR #2508) |
| Tool choice | `ToolChoice` per message, first round only (Kotlin and Swift) | the same; `auto` sent as an explicit auto choice, as Kotlin and Swift send one; another choice refused for a model family that drops it (all but Gemma 3, 3n, 4 and FunctionGemma) |
| Output cap per message | `maxOutputToken` (Kotlin), `maxOutputTokens` (Swift) on `sendMessage` | the same, `maxOutputTokens` |
| Visual token budget | `ExperimentalFlags.visualTokenBudget` (both); `ConversationConfig.visualTokenBudget` (Swift) | `EngineConfig.visualTokenBudget`, `ConversationConfig.visualTokenBudget`, checked against the bundle's vision budgets |
| Chat template | `ConversationConfig.chatTemplate` | the same |
| Tool call streaming | `ConversationConfig.enableToolCallStreaming` (Swift) | the same, into `channels['tool_call']` |
| Tool call ids | `ToolCall.id`, `Content.toolResponse(name:response:id:)` (Swift) | the same, `ToolCall.id`, `Content.toolResponse(name, response, id: ...)` |
| Conversation state | `getTokenCount()`, `renderMessageIntoString`, `renderPrefaceIntoString` | the same names; where conversations share one native conversation by replay, an `UnsupportedError` |
| Low-level session | `Engine.createSession(SessionConfig)`, `Session`; the stop is `cancelProcess()` (Kotlin), `cancel()` (Swift); also `runDecodeStream`, `runTextScoring`, `getBenchmarkInfo`, `isAlive` | `runPrefill`, `runDecode`, `generateContent`, `generateContentStream`, `clone`, `close`, and Kotlin's `cancelProcess`; no `runDecodeStream`, `runTextScoring` (see Option scoring), `getBenchmarkInfo` or `isAlive`; text only (raw media in a session refused, measured on LiteRT-LM 0.20.0); a cancelled session refuses later calls; refused on the PowerVR GPU and the MediaTek NPU; on the web no streaming |
| Activation types | `FLOAT32`, `FLOAT16`, `INT16`, `INT8` | the same four; int16/int8 refused on the GPU for Gemma 4 and FunctionGemma (measured nonsense on Metal) and for EmbeddingGemma 2 (ran as float16) |
| `Backend.GOOGLE_TENSOR` (Kotlin) | the `GOOGLE_TENSOR_ARTISAN` executor | refused: the open-source LiteRT-LM registers none; the Tensor NPU is `Backend.npu()` |
| Custom `channels`, `prefillPrefaceOnInit` (Kotlin) | through Kotlin's JNI | not offered: LiteRT-LM's C API has no setter for either |
| Prompt template | the bundle's | the bundle's; natively, LiteRT-LM's canonical one on litert-community's Gemma 4 E2B and E4B files unless `chatTemplate` is set |
| Thoughts in a conversation with tools | stripped from the KV cache after each reply (LiteRT-LM's default; Kotlin's `ExperimentalFlags.filterChannelContentFromKvCache` changes it) | kept in a live native conversation, so the turn a tool result continues sees the thought behind the call; a conversation rebuilt from its history replays none |

## Where it runs today

litertlm_dart runs in Flutter apps (Android, iOS, macOS, Linux, Windows), in
plain Dart programs (`dart run`, `dart test`, `dart build cli`) on macOS,
Linux (x64 and arm64) and Windows, and on the web. What an app does itself:

- **Android:** arm64-v8a only, API 30 and later (`minSdk = 30`); the x86_64
  emulator has no build. The GPU and the NPU load vendor libraries Android
  hands out only when the app's manifest declares them, inside
  `<application>`, as `<uses-native-library android:required="false">`:
  `libOpenCL.so`, `libOpenCL-car.so`, `libOpenCL-pixel.so` and
  `libvndksupport.so` for the GPU, `libcdsprpc.so` for the Qualcomm NPU,
  `libedgetpu_litert.so` and `libedgetpu_util.so` for Google Tensor, and
  MediaTek's NeuroPilot libraries for MediaTek.
- **Android NPU:** pass `Backend.npu(dispatchDir:)` with a directory holding
  one vendor's libraries only, which the app copies with its own platform
  code from `lib/arm64-v8a/` of its base APK or its ABI config split:
  `libLiteRtDispatch_Qualcomm.so` and the QNN runtime (`libQnnHtp.so`,
  `libQnnSystem.so` and the `libQnnHtpV73`/`V75`/`V79`/`V81` `Stub` and
  `Skel` pairs) with `qualcomm_npu: true`;
  `libLiteRtDispatch_GoogleTensor.so` with `google_tensor_npu: true`;
  `libLiteRtDispatch_MediaTek.so` and `libmtk_litert_dispatch_legacy.so` with
  `mediatek_npu: true`. The app's `nativeLibraryDir` holds them only with
  `extractNativeLibs="true"`, and then holds every vendor the app ships: pass
  it only when the build sets a single NPU option.
- **Android GPU work-group limit:** on some Adreno GPUs a compiled GPU kernel
  allows fewer work items per work group than the device (Galaxy S25 Ultra
  at float32, Galaxy A05s). `Engine.create` then lowers an OpenCL
  work-group limit and creates the engine again, which costs one extra load
  on every cold start (8.3 s against 5.5–6.1 s cold at float16 on a Galaxy
  S25 Ultra at 4096 tokens). The limit is
  process-wide and stays lowered until the process ends: every GPU model
  built afterwards in the process, speech included, is built with it. Only
  the native log says so, one WARNING per retry
  (`Creating the engine again … OpenCL work groups are now limited to N work
  items`); no API reports it. A model loaded through the LiteRT C API
  (`litert_bindings.dart`, speech) gets the same retry from 0.20.1+1
  (`native-v0.20.1-a`), from `LiteRtCreateCompiledModel`, and kernels such as
  `flash_sdpa` keep a lower limit of their own: on an Adreno 610 (Galaxy
  A05s) a GPU speech model loads after one retry, with `flash_sdpa` at 32
  work items (one WARNING, `Compiled model create failed … Creating it
  again`). Up to 0.20.1 it was refused at load there.
- **GPU caches after an upgrade:** the GPU program and weight caches are
  keyed by a label of the native build, so the first GPU load of a model
  after an upgrade to a build with other pins or GPU code (such as 0.20.0 →
  0.20.1, or on Android 0.20.2 → 0.20.2+1) rebuilds them once; later loads
  restore them.
  The cache files keep the old build's entries: after such an upgrade
  `<model>_<mtime>_<size>_mldrift_weight_cache.bin` and
  `…_mldrift_program_cache.bin` in `cacheDir` hold both (Gemma 4 E2B on
  macOS Metal, 0.20.1+1 → 0.20.2: weight cache 1.56 → 3.11 GB, program cache
  60 → 120 MB; on a Linux Tesla T4: 778 → 1557 MB and 12.9 → 25.7 MB). To
  reclaim the space, delete a model's `*_mldrift_*_cache.bin` files while
  no engine has it loaded; the next GPU load writes them again once.
- **Memory when switching conversations (CPU):** up to 0.20.1+1
  (`native-v0.20.1-a`) each switch between conversations of one engine
  copied the whole KV cache and state, and freed the live one. On Linux
  glibc keeps the freed copies, so the process grows: Qwen3.5 0.8B at 4096
  tokens, 100 switches between two of four conversations, +931 to +2217 MiB
  of anonymous memory. From 0.20.2 (`native-v0.20.2`) a switch between
  conversations that have run hands the state over instead: on the same
  run +1.9 MiB on Linux x86_64 and +10.8 MiB on Linux arm64, and after the
  engine closes the process holds less than before it was created (−369 and
  −291 MiB; the unpublished `native-v0.20.1-b`, with the same change, kept
  235 to 394 MiB), against 1243 to 2563 MiB more up to 0.20.1+1. On an
  earlier release, start the process with
  `MALLOC_MMAP_THRESHOLD_=1048576` in its environment (glibc reads it at
  startup; setting it from Dart is too late): +25 MiB on the same run, but
  the extra copy still exists during each switch and a switch takes longer.
- **iOS:** an app that loads an LLM declares the
  `com.apple.developer.kernel.increased-memory-limit` and
  `com.apple.developer.kernel.extended-virtual-addressing` entitlements
  (macOS has neither). The iOS Simulator's Metal caps one allocation at
  256 MB: a model that needs a larger one fails at create on
  `Backend.gpu()` (Gemma 3 1B measured); use `Backend.cpu()` for it.
- **macOS and iOS:** nothing else. The hook bundles `LiteRtLm` and
  `StreamProxy` (plus `LiteRtLmArtisan` with `gpu_artisan: true`), and that
  is all there is: the tool-call constraints are
  built into `libLiteRtLm` (LLGuidance) and so is the Metal accelerator. A
  macOS Podfile whose `[flutter_gemma] Setup LiteRT-LM macOS` block runs the
  stager (`~/Library/Caches/flutter_gemma/native/macos_arm64/stage_macos_companions.sh`)
  keeps building: the hook replaces that stager (only when it is one of
  ours) with a no-op that says the block can be removed, and fails the build
  if an old stager is there and cannot be replaced. The older inline block
  of the same name, which copies `libGemmaModelConstraintProvider.dylib`
  itself and exits 1 without it, fails: remove that build phase (from the
  Podfile's `post_install` and the Runner target's build phases).
- **One `libLiteRtLm` per app:** another package that bundles its own
  `libLiteRtLm` through a build hook leaves which build runs undefined.

### NPU vendors

`Backend.npu()` runs on the vendor the bundle's `LiteRtStamp` names, after
that vendor's stack is found in the build and its device probe passes. A
vendor that cannot run is refused by name; nothing is moved to the CPU or the
GPU. LiteRT's NPU dispatch is process-wide: one process uses one NPU vendor.

| Vendor | Where | Bundles | Build |
|---|---|---|---|
| Qualcomm | Android arm64, Linux arm64 | `…_qualcomm_<SoC>` | `qualcomm_npu: true` |
| Google Tensor | Android arm64 (G5, G6) | `…_Google_Tensor_G5/G6` | `google_tensor_npu: true` |
| MediaTek | Android arm64 | `…_MediaTek_<SoC>` | `mediatek_npu: true` |
| Intel | Windows x64 (Lunar Lake, Panther Lake) | `…_Intel_PTL` | every build |
| Apple Core AI (experimental) | macOS 27 and later on Apple silicon | compiled for Core AI (`Apple` / `APPLE_SILICON`) | every macOS arm64 build |
| NVIDIA TensorRT-RTX | Linux x64, Windows x64 | generic bundles, compiled on the device | `nvidia_npu: true` |

**Apple Core AI is experimental.** The dispatch
(`libLiteRtDispatch_AppleCoreAI.dylib`, built from LiteRT's source) ships in
every macOS arm64 build; LiteRT-LM compiles its NPU backend out on iOS, so
there is no Core AI on iOS. It runs only bundles compiled for Core AI by
LiteRT's ahead-of-time compiler; no catalog model is one (litert-community's
`embeddinggemma-2-740m_coreai.litertlm` runs, installed by path: text, images
and audio on the Neural Engine, measured 2026-12-15), and a file the bundle
reader cannot read is never tried on it. The probe refuses macOS
before 27, Intel Macs and a macOS without `CoreAI.framework`. Measured
2026-12-07 on an M5 Pro (macOS 27.0.1) with Gemma 4 E2B compiled for Core
AI from Google's `NPU_Uncompiled` export: decode about 2 tokens/s, against
10–14 on the CPU; one of two answers had a wrong token; the first load took
50 s, a cached one 12 s. Apple's compiler runs parts of the decode graph off
the Neural Engine without saying so, and Core AI writes about 1 GB or more
per model to `~/Library/Caches/coreai-cache`, whatever cache directory the
engine is given.

**NVIDIA TensorRT-RTX** runs as an NPU vendor on an NVIDIA GPU. It is the one
vendor that takes a generic bundle: LiteRT's NVIDIA compiler plugin builds a
TensorRT engine for the model when it loads. So with its stack in the build
and its probe passed, `Backend.npu()` on a generic bundle runs there; without
them a generic bundle is refused on `npu` as everywhere else, with the
reason. The probe asks the CUDA driver (`libcuda.so.1`, `nvcuda.dll`): CUDA
12.9 or later (driver 575.57.08 on Linux, 576.57 on Windows) and a GPU of
compute capability 8.6–8.9 or 12.x (RTX 30, 40, 50, L4, L40; not a T4, A100
or H100: LiteRT's NVIDIA kernels are built for sm_86 and sm_120 only). On
Windows x64, NVIDIA's dispatch is kept apart from Intel's in a directory of
its own, and a process that already loaded Intel's dispatch (in any isolate)
refuses NVIDIA's, and the other way round; on Linux the two never meet
(NVIDIA is x64 only, Qualcomm arm64 only).
What has run: Gemma 4 E2B on an NVIDIA L4 on Linux x64, with the native
libraries of `0.21.0-dev.20261205.1`. The libraries of this release, the cache
placement below and Windows have not run on a GPU yet. LiteRT-LM allows the
CPU beside the NPU and does not report a compiler plugin that failed, so a
load can run on the CPU and still say `npu`: compare its speed with
`Backend.cpu()`.

NVIDIA's engine caches go under `EngineConfig.cacheDir`, in
`nvidia/tensorrt_aot` and `nvidia/dispatch_runtime`; without a cacheDir they go
next to the model file, and `':nocache'` keeps none. They are named through
process environment variables (`LITERT_NVIDIA_TENSORRT_AOT_MODEL_PATH`,
`LITERT_NVIDIA_TENSORRT_AOT_CACHE_DIR`,
`LITERT_NVIDIA_DISPATCH_RUNTIME_CACHE_DIR`), which every NVIDIA load sets: the
last load's cacheDir holds for every NVIDIA engine of the process, and the app
must not load NVIDIA models in several isolates at once. An app that sets any
of them (or the older `G4MODEL`, `LITERT_NVIDIA_TENSORRT_RUNTIME_CACHE_DIR`)
before its first NVIDIA load keeps its own. On Windows the paths must be ASCII:
one that is not goes as its 8.3 short form, and a cacheDir with none keeps no
engine cache, with a warning.
LiteRT-LM also keeps the model it compiled on the device: one new file per
entry in `EngineConfig.cacheDir` itself, or without a cacheDir in the model's
folder, with no size limit; delete old entries yourself.

With `nvidia_npu: true` the build bundles four libraries into a Linux x64 or
Windows x64 app, about 390 MB: LiteRT's NVIDIA dispatch and compiler plugin
(Apache-2.0, built from LiteRT's source, `LiteRtNvidiaDispatch` and
`LiteRtNvidiaCompiler`), and NVIDIA's
TensorRT for RTX 1.7.1.116 (`libtensorrt_rtx.so.1`, `tensorrt_rtx_1_7.dll`)
and CUDA runtime 12.9.79 (`libcudart.so.12`, `cudart64_12.dll`). LiteRT's two
are a separate asset of the native release, `litertlm-nvidia-<target>.tar.gz`
(sha256-pinned, cached per release), which the build downloads only with the
define, as `gpu_artisan` does Google's library: the base archives every build
downloads stay without them. NVIDIA's two are in no asset of this package. The
app's own build downloads them
from NVIDIA's publication on PyPI (the `tensorrt-rtx-cu12-libs` and
`nvidia-cuda-runtime-cu12` wheels on files.pythonhosted.org), checks each
wheel's sha256 and then each library's, and bundles the libraries unmodified
under NVIDIA's file names, which the dispatch imports them by; they are loaded
by full path, before the dispatch. Each wheel's licence is kept beside the
cached library (`tensorrt_rtx/LICENSE.txt`, `cuda_runtime/License.txt`), and
the build prints where.

Setting the define means the app's developer accepts NVIDIA's terms: the
NVIDIA TensorRT for RTX SLA
(https://docs.nvidia.com/deeplearning/tensorrt-rtx/latest/reference/sla.html)
and the CUDA Toolkit EULA (https://docs.nvidia.com/cuda/eula/index.html). The
SLA (§1.1) lets a developer "distribute the Software as incorporated into a
software application", provided "The distributable portions of the Software
shall only be accessed by your application", and licenses it "only for use in
systems with NVIDIA GPU". The EULA's Attachment A lists the CUDA Runtime
(`cudart.dll` on Windows, `libcudart.so` on Linux, "including certain
variations of these files that have version number or architecture specific
information embedded in the file name") among the files that "may be
distributed with applications developed by you", and its §2.3 allows Linux
files only if "the object code files are not modified in any way". Read
together: the runtimes are incorporated into the software application that
sets `nvidia_npu`, accessed only by that application, and for use in systems
with NVIDIA GPUs, which the probe enforces; they are downloaded by that
application's build from NVIDIA's own publication, not redistributed by this
package. The `tensorrt-rtx-cu12-libs` 1.7.1.116 wheel ships an older licence
text, the "Software License Agreement (SLA) for NVIDIA TensorRT", whose
distribution supplement names the `libnvinfer` libraries only; the TensorRT
for RTX SLA above is the product's own. NVIDIA's terms also say that the
app's own terms must be consistent with them, and the TensorRT for RTX SLA
(§2.13) forbids disclosing to third parties output that reveals performance
or benchmarking data relating to the Software or NVIDIA GPUs without NVIDIA's
prior written permission.

On Windows, LiteRT's NVIDIA libraries are a /MD build (the CUDA archives they
link are): they need the Visual C++ 2015-2022 runtime (`MSVCP140.dll`,
`VCRUNTIME140.dll`, `VCRUNTIME140_1.dll`), as the Intel NPU stack does,
installed or shipped beside the executable, and as they are linked with MSVC
14.44, an `MSVCP140.dll` of version 14.40 or later (older ones crash in
`_Mtx_lock` under code built with Visual Studio 17.10 and later). A load is
refused naming the DLL that is missing, or the loaded `MSVCP140.dll`'s path
and version when it is older than 14.40; an old copy shipped beside the
executable, which Windows loads before the system's, is the likely cause. `tensorrt_rtx_1_7.dll` does not load without the
NVIDIA driver's `nvcuda.dll`. LiteRT opens the dispatch through the ANSI code
page, so the staging directory under `%LOCALAPPDATA%` is passed in its 8.3
short form when its path is not ASCII, and refused when it has none and the
code page is not UTF-8.

Packaging: ship NVIDIA's libraries as the build put them. Do not strip them
or rewrite them with `patchelf` (the CUDA EULA allows Linux files only
unmodified, and the TensorRT-RTX library is signed on Windows): in Flatpak set
`strip: false` (or `no-debuginfo: true`) for the app's module, in a Debian
package exclude them from `dh_strip` (`dh_strip -X libtensorrt_rtx -X
libcudart -X libLiteRtNvidia`), and with linuxdeploy or an AppImage tool keep
them out of its dependency rewriting. After turning `nvidia_npu` off, run
`flutter clean`, so that no library of an earlier build is left in the
build directory or the bundle.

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

- **The backends of an app, under its rules:** the CPU, the GPU and the NPU,
  for the engine, its encoders and EmbeddingGemma 2. A backend that cannot
  run is refused by name, never moved to the CPU. `Backend.npu()` without a
  `dispatchDir` loads the dispatch from the program's code assets: Intel's
  on Windows x64, Qualcomm's on Linux arm64 with `qualcomm_npu: true` in the
  program's pubspec.yaml (Build options below). The raw LiteRT bindings
  (`litert_bindings.dart`) open the same libraries and reach the GPU
  accelerator the same way as in an app.
- **No define on any platform:** a plain Dart program on macOS needs no
  `hooks: user_defines` entry. `macos_companions`, which litertlm_dart
  0.19.1+4 needed there, is obsolete: the build hook ignores it and prints a
  warning naming it.
- **Copies:** each `dart run` and `dart test` copies the libraries into the
  temporary directory (Dart 3.14 and later): about 40 MB on macOS; 96 MB on
  Linux and 243 MB on Windows, whose libraries include the Intel NPU stack
  (OpenVINO and TBB, 120 MB) and the DirectX shader compiler, measured with
  native-v0.19.1-c, which also carried the constraint provider (22 MB on
  Linux, 13 MB under each of two names on Windows) that no longer ships. A
  `dart build cli` bundle carries the same.
- **Linux and Windows:** the GPU accelerator and Dawn (on Windows also the
  DirectX shader compiler) load with LiteRT-LM whatever the backend; they
  need no GPU to load, and nothing runs on them until a GPU engine does.
- **Windows, Intel GPU:** prefill takes about twice as long as with 0.19
  (Gemma 4 12B; E2B 1.1-1.4x), decode is unchanged. LiteRT-LM 0.20 dropped
  the guard that keeps Intel GPUs off the int8 dot-product path, on which
  Gemma 4 12B answers with empty text (LiteRT-LM #4083); this build restores it.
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

`gpu_artisan` bundles Google's prebuilt LiteRT-LM 0.21.0 library from the
LiteRT-LM release, sha256-pinned, Apache-2.0 with its third-party notices,
which the hook keeps beside the cached library: from
`litert_lm_c_api-1.2.0.zip` on Android arm64, Linux x64 and arm64, macOS
arm64 and Windows x64, and from `CLiteRTLM.xcframework.zip` on iOS (device
and Apple-silicon simulator, relabelled to minos 13.0 as this package's other
iOS libraries are; the Swift runtime it links is the system's, and the
hook binds the framework's own weak definitions, its Abseil among them, to
itself, so it loads beside another Abseil in the app such as MediaPipe
GenAI's). A bundle whose text model is a `tf_lite_artisan_text_decoder`
(litert-community's `*-gpu.litertlm`, Gemma 4 26B A4B among them) runs only
on LiteRT-LM's GPU artisan executor, which is not in LiteRT-LM's open source;
such a bundle loads through that library, on `Backend.gpu()` only, and every
other bundle stays on this package's build. Without the define it is refused
with the line to add. On it a tool choice other than auto and a LoRA adapter
are refused, a stopped turn is rebuilt from the history instead of rewound,
and Gemma 4's float32 rule above 2,048 tokens is not applied. It keeps no
turn-end record (a reply cut short by the context window cannot be told from a
complete one), and its conversations share one native conversation by replay. `gpu_artisan_zip: <path>`
and `gpu_artisan_ios_zip: <path>` build offline from local copies of the
zips.

Google's library ships in the app: its licence and the third-party notices it
carries are in this package's `NOTICES` under "LiteRtLmArtisan (gpu_artisan
only)", which Flutter puts on every app's licence page. On iOS its floor is iOS
15 (its device slice links Swift Concurrency strongly), the plugins' own floor.
On Android `libLiteRtLmArtisan.so` adds 17.6 MB (uncompressed) to each arm64
APK. On Windows it is `LiteRtLmArtisan.dll` (Google names it `litert-lm.dll`)
and uses the DirectX shader compiler this package's Windows archive bundles,
Google's own copy. Measured on macOS (Metal), Windows (Arc B390, D3D12), the iOS
simulator (Gemma 4 E2B and 26B A4B `-gpu` on its GPU), an iPhone 17 Pro on iOS
26.5 beside MediaPipe GenAI, and Android (Galaxy S25 Ultra, Adreno 830, beside
this package's own Gemma 4 E2B on the GPU in one process). Not run: Linux
through this package, and iOS 27, where the framework takes another path (its
device slice weak-links Core AI).

On macOS a host `flutter test` (unit and widget tests, no `-d`) of an app with
the define fails at the native-assets build when the app's directory path is
longer than 36 bytes (characters, for an ASCII path): Flutter rewrites each
library's install name to its absolute path,
`<app>/build/native_assets/macos/libLiteRtLmArtisan.dylib`, and Google's
library has 64 bytes free in its header, which an install name longer than 87
bytes does not fit ("install_name_tool: … larger updated load
commands do not fit"). Flutter's fix, flutter/flutter#194802, keeps the install
name when the new one does not fit; it is on Flutter's master since
2026-11-16 and in no stable or beta release yet (stable 3.50.2, beta
3.51.0-0.3.pre). Until it ships: keep the app's path short, run the tests with
`dart test` where they need no Flutter, run them on Linux, or run them without
the define (`gpu_artisan: false`). `flutter run`, `flutter build macos`,
`flutter test integration_test/… -d macos` and plain Dart programs are not
affected.

`nvidia_npu` fetches the release's `litertlm-nvidia-<target>.tar.gz` and
NVIDIA's two wheels for the target from files.pythonhosted.org (see
[NPU vendors](#npu-vendors)) on Linux x64 and Windows x64; on Linux arm64 it
says there is nothing to bundle, and on the other targets it is not read.
`nvidia_npu_pypi_url: <url>` fetches the wheels from an http(s) mirror of
files.pythonhosted.org that keeps its `packages/…` paths;
`nvidia_npu_wheels: <directory>` builds offline from a directory holding the
two wheels under their PyPI names (the mirror is then not used, and the build
says so), and `nvidia_npu_archives: <directory>` from one holding the
release's `litertlm-nvidia-<target>.tar.gz`; the pinned sha256s are checked
either way. `nvidia_tensorrt_rtx`, the define's name in
`0.21.0-dev.20261205`, fails the build: rename it to `nvidia_npu`, or remove
it.

`macos_companions`, read up to litertlm_dart 0.19.1+4, is obsolete and
ignored, with a warning. A define under the old key, which 0.19.x still read
with a warning, now fails the build with the line to move: put it under
`litertlm_dart:`.

On the MediaTek NPU every turn runs in a fresh native conversation that
replays the history: there a conversation answers its second message empty
(MT6989, LiteRT-LM #4256). The replay helps only while the whole prompt fits
one prefill chunk (128 tokens for Gemma 3 1B `…_mt6989`): past it the answer
may ignore the question, and a WARNING is printed after the first such turn.
Keep the context short there, or use a generic (non-NPU) build of the model on
the CPU or the GPU.

The native libraries are cached per release under
`~/Library/Caches/litertlm_dart/native/` (macOS), `~/.cache/litertlm_dart/native/`
(Linux) or `%LOCALAPPDATA%\litertlm_dart\native\` (Windows). Patches over
upstream include rewinding a stopped turn, NPU fixes and the thinking-budget
fix (`native/litert_lm/patch_c_api.sh`).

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

`EngineConfig.modelPath` is then a URL the page can fetch (`blob:`, `https:`),
with `backend: Backend.gpu()`. For Gemma 4 E2B use its GPU export
`gemma-4-E2B-it-gpu.litertlm` of 2026-11-11 (2.34 GB: pass an `https:` URL the
page can fetch, since a `blob:` URL of more than 2 GB fails in Chrome); the
older `gemma-4-E2B-it-web.litertlm` of 2026-05-19 answers a tool result with an
empty reply on 0.19.0. Import exactly the version above: this release is
measured on it, and another is said once with `print`, before the engine is
created, when the page fetched it by a versioned URL (0.18.0 refuses the GPU
export: "Unsupported backend: 2", and the create failure names the page's
version). `window.litertLm = m;` hands over the whole module, once: each member
this release calls is read from it when it is called (`Engine` when an engine is
created, `EmbeddingEngine` when an embedding engine is, `Backend` for both), so
all of them come from the one module the page loaded, and a later release that
calls more of it needs no new line. The backend ids sent and read back are the
module's own `Backend` (0.20.0 renumbered them). A page that does not set
`window.litertLm` is refused with a `StateError` quoting the line to add (on a
page that still sets `window.Engine` or `window.EmbeddingEngine`, the lines it
replaces); a module without a member this release calls, or with a `Backend` it
cannot read, is refused naming the member and the version above (an
`EmbedderLoadException` for an embedding engine). A self-hosted or bundled
runtime (`import * as m from '@litert-lm/core';` in the app's own module) is
handed over with the same lines. Another library that loads its own copy of
`@litert-lm/core` (from another URL) puts a second runtime in the page: this
release reads only `window.litertLm`, but two runtimes sharing the GPU and the
page's memory is not tested.

What differs on the web, measured with Gemma 4 E2B's GPU export on the
0.20.0 runtime in Chrome 158 (2026-11-25), and on 0.19.0 in Chrome 157
(2026-11-23), unless another version is named:

- **Images and audio** run with a `visionBackend` (GPU or CPU) and an
  `audioBackend` (CPU or GPU). A part goes as its bytes (`Content.imageBytes`,
  `Content.audioBytes`); a file path is refused, since the page cannot read
  it. `maxNumImages` counts the images of a whole conversation, not of a
  message as natively: the model reserves their space up front, unset is 1
  with a vision encoder, and an image past it is refused before it is sent
  (0.19.0 failed it: "Image index 1 must be less than 1."; 0.20.0 answers
  it).
- **A stop mid-reply is a rebuild.** After `cancel()` (or a cancelled
  subscription) stops a reply before its end, the runtime refuses every later
  send on that conversation ("Task cancelled"), so the next message goes to a
  new conversation built from the preface, the exchanges so far (images and
  audio included) and the stopped one, kept as natively: its text without
  thoughts, or the tool calls it made. A turn stopped before any output is
  taken back, as natively. A stop with nothing in flight, or after the last
  chunk, changes nothing. A turn the runtime fails
  leaves the conversation refusing every later send too; the next message
  goes to one rebuilt without the failed message. A rebuild that fails is
  tried again by the next message, except where it cannot succeed: a
  history holding a part it cannot replay ends the conversation with a
  `TurnFailedException` that says to open a new one.
- **A message that does not fit.** When the runtime refuses a message for
  its size, the turn fails with `ContextFullException`, as natively, and the
  message is left out: the next message goes to a conversation rebuilt
  without it, so a shorter one is answered. When the refusal's token counts
  say that no message fits beside the history, that turn and every later one
  fail with `ContextFullException` without being sent, as natively a
  conversation with no room left ends every turn at the context limit;
  nothing is truncated. A message with an image or audio ends the
  conversation only when the history fills the window. A reply that fills
  the window ends normally, so the turn after it is the one refused.
- **A stuck stop.** A stopped generation that does not end within 30 s, after
  a stop or a close, makes the page unusable for LiteRT-LM (the module may
  still be suspended in it): the turn, `close()` and every later call fail
  and say so.
  This is what every stop or close mid-reply does in a browser without
  WebAssembly JSPI (Chrome before 137, Firefox before 153, Safari before 27):
  there `@litert-lm/core` 0.20.0 and 0.21.0 run an Asyncify build whose
  `cancel()` leaves the generation suspended for good. Reload the page to go
  on (measured in Chrome 159 with JSPI turned off).
- **Tool results go as user text.** Each result of a turn's tool calls goes
  as `Tool <name> returned: <JSON>` (with a call id,
  `Tool <name> (call <id>) returned: <JSON>`), one per line, in one user
  message (an image or audio part sent with them stays in it, in order),
  never as a `role: 'tool'` message: with Gemma 4 E2B's GPU export
  the tool message got no text on 5 of 8 sampler seeds and under greedy
  decoding on 0.20.0 and 0.21.0-nightly.20261125 (the nightly ends that
  turn with `finish_reason: "stop"`), and on 3 of 8 seeds on 0.19.0 (greedy
  answered there), while the same results as text got a reply on all 8
  seeds and under greedy decoding on all three (measured 2026-11-26, Chrome
  158). A runtime older than 0.20.0, which might keep the tool message,
  lacks members this release calls and is refused before anything is sent.
  The runtime's history then holds the user message, and a rebuilt
  conversation replays it. A tool response in `initialMessages` goes the
  same way.
- **Per conversation, not per message:** the template variables
  (`extraContext`) and `maxOutputTokens`. `@litert-lm/core` 0.21.0 accepts
  `thinkingConfig` (`enableThinking` and `thinkingTokenBudget`) on both
  `ConversationConfig` and per-message `sendMessage`/`sendMessageStream` (on
  Gemma 4,
  enabling thinking mid-conversation after Turn 0 prefilled without
  `<|think|>` does not turn thinking on, matching native). Repetition
  penalties, no-repeat n-grams, suppressed tokens, response formats and
  speculative decoding are refused.
- **The sampler** of the model file cannot be read: a conversation without a
  `samplerConfig` samples with 0.8 / 40 / 0.95 / seed 1, said once per engine.
- **The context window** (`maxNumTokens`) is passed through as given (unset:
  the bundle's, 8192 for the GPU export); the 1024-token floor of the native
  CPU and GPU executors does not apply, nor does the native float32 rule for
  Gemma 4 on the GPU above 2,048 tokens: the web takes no activation type
  (below), and the runtime uses the bundle's (FP16 for the GPU export).
- **Refused:** the NPU, `cacheDir`, `activationDataType` (0.20.0 takes it,
  but its effect on the web export is measured on one prompt only),
  speculative decoding (accepted by 0.20.0, but the web export has no
  drafter and the runtime runs without one, silently), the tokenizer,
  option scoring, `benchmark()`, `Conversation.getBenchmarkInfo()`,
  `readBundleInfo`, `readBundleGenericData`, `ModelSync` and `Content.videoFrames`. `EngineConfig.backend` defaults to `Backend.gpu()` on the web (passing `Backend.cpu()` fails Gemma 4's GPU export at the first send: "Environment was not initialized during streaming.").
- **EmbeddingGemma 2** runs on WebGPU only: the CPU (WebAssembly) path of
  `@litert-lm/core` loads the bundles but is too slow to use (0.20.0: load
  110-225 s, then 9-12 s per short text on the page's main thread, about 80
  times WebGPU; 0.19.0 could not load them at all), so `Backend.cpu` is
  refused; `EmbeddingEngineConfig.backend` defaults to `Backend.gpu()` on the
  web. `cacheDir` and
  `requireWeightCache` are refused (the web keeps no weight cache). A page
  without WebGPU is refused before anything loads. Images on the 270m and
  audio on the 270m or the 440m are refused from the bundle's header: the
  runtime creates those towers and fails only the first input. A
  `maxInputLength` above the largest text signature (8192) is refused, as
  natively.
- **`EngineConfig.visualTokenBudget`** cannot be checked against the
  bundle's budgets on the web: `@litert-lm/core` takes any (70 and 100
  were both read back and answered on 0.20.0); unset, it is 280.
- **One module per page.** An LLM and an embedder share the page's
  WebAssembly module (4 GB) and WebGPU device: their calls take turns, and
  their memory adds up. The 440m with images loads next to Gemma 4 E2B's GPU
  export and embeds while a reply streams.

Run the browser suites with `dart test -p chrome` (and `-c dart2wasm`).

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
  not for apps. They promise nothing to anyone else, but no 0.20.x release
  breaks what a published package of this repository uses from them.
