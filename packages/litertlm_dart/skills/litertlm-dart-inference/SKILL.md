---
name: litertlm-dart-inference
description: Use when running a .litertlm model (Gemma 4, Gemma 3n, FunctionGemma, Qwen) with litertlm_dart — Engine.create, EngineConfig, CPU/GPU/NPU backends, Conversation, sendMessage or sendMessageStream, stopping a reply, system instructions, thinking, sampling, JSON or regex response formats, images and audio, LoRA, speculative decoding, several conversations, clone, token counts, a low-level Session, tokenize, option scoring, benchmark(), or porting code from LiteRT-LM's Kotlin or Swift API. Also use when a reply is cut short, maxNumTokens does not shorten replies, a second send throws StateError, ContextFullException or ConstraintUnsupportedException is thrown, or a GPU reply is nonsense. Tools are in litertlm-dart-function-calling, embeddings in litertlm-dart-embeddings, install and platforms in litertlm-dart-setup, browsers in litertlm-dart-web.
---

# Running a model with litertlm_dart

## Rules

1. Import `package:litertlm_dart/litertlm_dart.dart` only. `internal.dart`, `internal_io.dart` and `internal_web.dart` are internals for the packages built on this one, with no compatibility promise to apps; `bindings.dart` and `litert_bindings.dart` are raw native bindings outside it.
2. `maxNumTokens` is the context window: prompt, history and every reply. Cap a reply with `ConversationConfig.maxOutputTokens`, or natively `maxOutputTokens:` on one `sendMessage`/`sendMessageStream` (the web refuses a per-message cap).
3. `Engine.create` makes one attempt on the backend you name. Nothing falls back to another backend; catch the exception and decide yourself.
4. One message at a time per conversation: a send while another reply is still being listened to is a `StateError`.
5. Close what you create: `conversation.close()`, then `engine.close()` (which also closes every conversation it still holds). An idle native conversation keeps its KV cache (about 37 MiB for Gemma 4 E2B at `maxNumTokens: 4096`), so close the ones you no longer use.
6. In code that also imports a library with a `Message`, `Tool`, `ResponseFormat` or `ActivationDataType`, import this package with a prefix: `import 'package:litertlm_dart/litertlm_dart.dart' as lm;`.

## Load and chat

```dart
import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(
  EngineConfig(
    modelPath: modelPath,
    backend: const Backend.gpu(), // or Backend.cpu(), Backend.npu()
    maxNumTokens: 4096, // the context window, not the reply length
    cacheDir: cacheDir, // optional: compiled programs, weight caches
  ),
);
final conversation = await engine.createConversation(
  ConversationConfig(
    systemInstruction: 'You are a helpful assistant.',
    maxOutputTokens: 512,
  ),
);

final reply = await conversation.sendMessage(
  Message.user('What is the capital of France?'),
);
print(reply.text);

await for (final piece in conversation.sendMessageStream(
  Message.user('Tell me a long story.'),
)) {
  stdout.write(piece.text);
}

await conversation.close();
await engine.close();
```

`Engine.create` loads the model on an isolate of its own.

- `maxNumTokens` below 1024 is raised to 1024 on the CPU and the GPU (the cache length those bundles bake). Unset, LiteRT-LM chooses: the bundle's `max_num_tokens`, else 4096 (at most 4096 on a GPU other than Apple's).
- `Backend.cpu(threadCount:)` takes a thread count. `Backend.npu()` reads the NPU vendor (Qualcomm, Google Tensor, MediaTek, Intel, Apple Core AI, NVIDIA TensorRT-RTX) from the bundle (per-SoC NPU bundles must match that NPU; NVIDIA TensorRT-RTX compiles generic bundles on device with `nvidia_npu: true`); `Backend.npu(dispatchDir:)` names a directory holding that vendor's dispatch libraries, and only that vendor's (LiteRT loads the first dispatch it finds there; on Android copy one vendor's libraries out of the APK into a directory of their own, never pass `nativeLibraryDir`). Platform rules are in litertlm-dart-setup.
- `initialMessages` on `ConversationConfig` seeds a history: `Message.user(...)`, `Message.model(...)`.
- `extraContext` on `ConversationConfig`, and per message on `sendMessage`/`sendMessageStream`, feeds the model's prompt template; per-message keys win.

## Stopping a reply

`conversation.cancel()` stops the reply and keeps what was generated: the stream ends normally. Cancelling the subscription stops it too and drops what has not reached you; leaving an `await for` early (`break`, `return`, an exception) cancels the subscription the same way. Either way the next message waits for the stopped turn to end. The conversation keeps the message and the partial reply as a finished exchange; a turn stopped before any output is taken back, message included.

```dart
import 'dart:async';

import 'package:litertlm_dart/litertlm_dart.dart';

final text = StringBuffer();
final done = Completer<void>();
conversation
    .sendMessageStream(Message.user('Count to one thousand.'))
    .listen(
      (piece) => text.write(piece.text),
      // A failed turn ends the stream with its error; the stream then closes.
      onError: (Object e, StackTrace s) {
        if (!done.isCompleted) done.completeError(e, s);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
await Future<void>.delayed(const Duration(seconds: 2));
conversation.cancel(); // keeps `text`, the stream ends normally; a subscription cancel would drop what had not arrived
await done.future;
```

## Thinking

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final thinker = await engine.createConversation(
  ConversationConfig(
    thinkingConfig: ThinkingConfig(thinkingTokenBudget: 1024),
    maxOutputTokens: 2048,
  ),
);
final reply = await thinker.sendMessage(
  Message.user('Solve this logic puzzle step by step.'),
);
print('Thought: ${reply.channels['thought']}');
print('Answer: ${reply.text}');

// Per message:
final quick = await thinker.sendMessage(
  Message.user('Give a concise answer.'),
  thinkingConfig: ThinkingConfig(enableThinking: false),
);
```

`ThinkingConfig()` turns thinking on with no budget; `enableThinking: false` turns it off. A budget is 1 to 2,147,483,647, caps the first channel the bundle declares (`thought` on Gemma 4), and counts towards `maxOutputTokens`. On a bundle that declares no output channel a budget caps nothing, and the engine says so once with a warning. Upstream's -1 and 0 (no cap) are an `ArgumentError` here: leave the budget unset instead.

## Sampling and constrained decoding

- `SamplerConfig(topK:, topP:, temperature:, seed:)` — `topK`, `topP` and `temperature` are required, `seed` defaults to 0. With no `SamplerConfig`, a conversation uses the sampler the model file carries, field by field, then 0.8 / 40 / 0.95 / seed 1. Natively each conversation on the CPU and the GPU has its own sampler. On the NPU the executor decodes greedily whatever is sent, and an explicit sampler prints a warning.
- `ResponseFormat.json(schema)` and `ResponseFormat.regex(pattern)` constrain every reply of the conversation while it is decoded. Constrained decoding is qualified on the CPU and GPU of macOS arm64, iOS, Linux x64 and Windows x64, the Android CPU and the Adreno, Mali and PowerVR GPUs; elsewhere (every NPU, Linux arm64, an Android GPU that is none of those three or cannot be identified) `createConversation` throws `ConstraintUnsupportedException`; a send ends with the same exception for a schema LLGuidance cannot compile, or for a response format combined with a thinking budget.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final structured = await engine.createConversation(
  ConversationConfig(
    samplerConfig: SamplerConfig(topK: 10, topP: 0.95, temperature: 0.8),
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

Per message, `sendMessage` and `sendMessageStream` also take `repetitionPenaltyConfig` (`RepetitionPenaltyConfig`), `noRepeatNgramConfig` (`NoRepeatNgramConfig`) and `suppressTokens`.

## Images and audio

An encoder loads only when you name its backend. Read where the file wants them before creating the engine; the Gemma 4 and Gemma 3n audio encoders declare the CPU.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final info = await readBundleInfo(modelPath); // native only
print('${info.declaredVisionBackend} / ${info.declaredAudioBackend}');
final multimodal = await Engine.create(
  EngineConfig(
    modelPath: modelPath,
    backend: const Backend.gpu(),
    visionBackend: const Backend.gpu(),
    audioBackend: const Backend.cpu(),
  ),
);
final chat = await multimodal.createConversation();
final reply = await chat.sendMessage(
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

- `Content.imageBytes` and `Content.imageFile` take encoded images (JPEG, PNG, …); `Content.audioBytes` and `Content.audioFile` take encoded audio (WAV, MP3, FLAC, …).
- `EngineConfig.maxNumImages` is how many images one message may carry (1 when unset).
- `Content.videoFrames` takes frames your app decoded (`VideoFrame.imageBytes`, `.imageFile`, `.pixels`), native only. Only Qwen4 bundles exported with temporal vision inputs take it (run on Qwen4-35B-A3B, macOS Metal); Gemma 4 E2B answers "Video input is not supported by this model". Frames must be of one size; without timestamps or `fps` they count as 2 per second.
- An engine created without a `visionBackend` (or `audioBackend`) loads no such encoder: a message or initial message with an image (or audio) is then an `UnsupportedError` ("This engine loaded no vision encoder") before it is sent.
- `EngineConfig.visualTokenBudget` is the most tokens per image the engine prepares (unset: the bundle's largest); `ConversationConfig.visualTokenBudget` is what each image of that conversation takes. Each needs a `visionBackend` and must be one of the bundle's vision budgets (Gemma 4 E2B: 70, 140, 280); a conversation's may not exceed the engine's. LiteRT-LM applies it to Gemma 4 only; on other models it has no effect.

## Several conversations, state, sessions

An engine holds several conversations at once. On most backends each has its own native conversation; on the others (iOS, the Android CPU and PowerVR GPU, Linux and Windows GPUs, the Linux arm64 Qualcomm NPU, the MediaTek NPU, GPU_ARTISAN engines) they share one and replay their messages when they take it over. Either way the conversations of one engine generate one at a time: a message waits while another conversation of the same engine generates.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

await conversation.sendMessage(
  Message.user('My name is Ada.'),
  maxOutputTokens: 16,
);
final branch = await conversation.clone(); // history and KV cache
print(await branch.getTokenCount());
print(await branch.renderMessageIntoString(Message.user('Who am I?')));
```

- `getTokenCount()`, `renderMessageIntoString` and `renderPrefaceIntoString` are an `UnsupportedError` where conversations share one native conversation; there a clone replays the history when it first sends.
- Natively, on a model with linear attention state (Qwen3.5, LFM2) or one whose file could not be read to tell, `Conversation.clone()` is a new conversation that replays the messages (the visible replies, not their thoughts nor a message's own `extraContext`). `Session.clone()` is an `UnsupportedError` on the former and the native clone on the latter, with a warning printed at load. On the web both are `@litert-lm/core`'s clone.
- `ConversationConfig.chatTemplate` replaces the model's Jinja template for one conversation.
- `Engine.createSession(SessionConfig)` is LiteRT-LM's low-level `Session`, under Kotlin's names: `runPrefill`, `runDecode`, `generateContent`, `generateContentStream`, `cancelProcess` (Swift's `cancel`), `clone`. Kotlin's and Swift's `runDecodeStream`, `runTextScoring`, `getBenchmarkInfo` and `isAlive` are not offered. Text only. LiteRT-LM puts the turn markers the bundle declares around the input, unless `SessionConfig(applyPromptTemplate: false)`. A bundle with only a Jinja template declares none, and the text must then hold them: Gemma 4 E2B answers nothing without them. `cancelProcess` ends the session: every later call but `close()` is a `StateError`. Refused on the PowerVR GPU and the MediaTek NPU.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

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

## Speculative decoding, signatures, LoRA

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final fast = await Engine.create(
  EngineConfig(
    modelPath: modelPath,
    backend: const Backend.gpu(),
    speculativeDecoding: SpeculativeDecodingConfig(
      mode: SpeculativeDecodingMode.on, // or .adaptive, .off
      // lenience: in [0, 1]; null is LiteRT-LM's (exact). Above 0 a drafted
      // token that differs from the model's own sample may still be accepted,
      // so the reply can differ from what the model would write.
    ),
  ),
);
```

- Speculative decoding uses the bundle's multi-token-prediction drafter: check `(await readBundleInfo(modelPath)).hasMtpDrafter` before turning it on.
- `ConversationConfig.speculativeDecoding` overrides it per conversation; each null field inherits the engine's. A conversation asking for mode on or adaptive on an engine whose mode is off is an `ArgumentError`: the drafter loads at engine create only. The NPU ignores the lenience.
- `EngineConfig.selectedSignatures` compiles only the named signatures (for example `['prefill_128', 'decode']`; keep `verify` with speculative decoding). A name the model does not have is an `ArgumentError`.
- LoRA: `ConversationConfig(loraConfig: LoraConfig(loraPath: ..., audioLoraPath: ...))` with `.tflite` adapter weights, on a model exported with LoRA input signatures. A conversation without an adapter on the same engine runs the base weights. Refused before the conversation exists: a missing file, a model whose `decode` signature has no LoRA inputs, an audio adapter on an engine that loaded no audio encoder, the NPU, a GPU_ARTISAN engine and the web. An adapter LiteRT-LM fails to activate is an `ArgumentError` with LiteRT-LM's error at the first conversation or session of an engine that uses the file, and at every later one.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final tunable = await Engine.create(EngineConfig(modelPath: modelPath));
final tuned = await tunable.createConversation(
  ConversationConfig(loraConfig: LoraConfig(loraPath: '/path/task_lora.tflite')),
);
final base = await tunable.createConversation();
```

## Reading a model, tokens, scores, benchmark

- `readBundleInfo(path)` reads what a `.litertlm` says about itself (sections, NPU stamp, completeness) without loading it; `engine.bundleInfo` is the same for a loaded engine, and is null for a file the reader does not understand and always on the web. `readBundleGenericData` reads a generic data section.
- `ModelSync.updateModel(localPath, outputPath, ModelSync.createHttpRangeFetcher(url))` (native only) downloads only the sections whose `sha256` in the header changed; a file without these values is downloaded in full. `planSync` says how much that is, `cacheSync(cacheDir, modelId, fetcher)` keeps one file per model and falls back to it offline, with a printed warning. Do not run two updates of the same output file at once.
- `engine.tokenize(text)` and `engine.detokenize(ids)` use the model's tokenizer.
- `engine.scoreTargets(prompt, targets)` scores each target as a continuation of the prompt: `ScoringRun.tokenScores` holds, for each target, the natural-log probability of each of its tokens; sum a target's list for its log-probability. Targets after the first are scored after a rewind to the prompt; `sessionPerTarget: true` scores each in a fresh session of its own instead, for a model whose state a rewind does not restore (LFM2, Qwen 3.5) or whose file could not be read to tell, where a rewind is refused with an `UnsupportedError`. Not on the NPU. Before trusting the scores, check once per model that two different targets score differently and that a repeated run is bit-identical.
- `benchmark()` (experimental, Kotlin's) loads the model in LiteRT-LM's benchmark mode — exactly `prefillTokens` and `decodeTokens` (defaults 256 and 256) — sends one message and closes the engine.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final run = await benchmark(
  modelPath: modelPath,
  backend: const Backend.gpu(),
  cacheDir: cacheDir, // a new empty directory: the first run is a cold load
);
print('${run.prefillTokensPerSecond} / ${run.decodeTokensPerSecond} tok/s, '
    'first token ${run.timeToFirstToken}, init ${run.initTime}, '
    'context ${run.maxNumTokens}');
```

Unset, `cacheDir` is the model's directory and its caches outlive the process; pass a new empty directory, or `':nocache'`, for a cold run. Compare runs with the same `run.maxNumTokens`.

## Errors and logging

Every exception below extends `LiteRtLmException`. Programming errors stay `ArgumentError`, `StateError` and `UnsupportedError` (a call this backend, platform or model family does not take, such as a `ToolChoice` other than auto on a family that drops it).

| Exception | When |
|---|---|
| `LiteRtLmBundleException` | not a `.litertlm` this release reads, incomplete, or cannot run as asked; before any engine exists |
| `NpuDispatchUnavailableException` | the NPU cannot be reached |
| `LiteRtLmEngineCreateException` | LiteRT-LM refused the engine |
| `LiteRtLmLibraryException` | libLiteRtLm did not load, or is not a build this release drives |
| `ContextFullException` | a message did not fit what the context window had left |
| `ConversationClosedException` | the conversation or its engine closed while a reply streamed |
| `TurnFailedException` | native failed the turn; or a reply chunk could not be read, and the stream goes on without that chunk (an `await for` stops at it: use `listen(onError:)` to keep the rest) |
| `ConstraintUnsupportedException` | a response format or an explicit `ToolChoice` is not supported here, a schema does not compile, or a response format is combined with a thinking budget |
| `HttpRangeStatusException` | a server answered `ModelSync`'s range request with a status or a range it cannot use |
| `LiteRtLmNativeException` | a LiteRT-LM call failed; the message names the call and native's status |
| `ScoringCancelledException` | a `scoreTargets` run was cancelled |

A failed turn ends its stream with the exception; the next message recovers the conversation first (a turn that produced nothing, failed or did not fit is taken back).

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation();
try {
  final reply = await conversation.sendMessage(Message.user('Hello!'));
  print(reply.text);
} on ContextFullException {
  // The message did not fit what the window had left and was taken back:
  // send less, or start a new conversation.
} on TurnFailedException catch (e) {
  // Native failed the turn; the next message recovers the conversation.
  print('Turn failed: ${e.message}');
  rethrow; // or tell the user and let them retry
} finally {
  await conversation.close();
  await engine.close();
}
```

Set LiteRT-LM's native log level before the engine is created:

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

LiteRtLmLog.nativeLevel = LiteRtLmLogLevel.error;
LiteRtLmLog.level = LiteRtLmLogLevel.warning; // this package's own lines
```

## Traps

- **Reply cut short.** `maxNumTokens` is the whole context; a small value starves the reply. Set `maxOutputTokens` for the reply length. Check `Message.finishReason` on the last stream chunk or on `sendMessage`'s reply: `max_tokens` means the context window filled. `stop` also covers a reply cut by `maxOutputTokens`. `Message.executorStats` comes with it.
- **GPU nonsense.** `activationDataType` unset keeps the bundle's, except Gemma 4 above a 2,048-token context and FunctionGemma bundles that declare no type get `ActivationDataType.float32` on the GPU. `int16` and `int8` are refused on the GPU for Gemma 4 and FunctionGemma: they decode nonsense.
- **Tool choice, LoRA or rewinds on `*-gpu.litertlm`.** Those GPU_ARTISAN bundles run through Google's prebuilt library (`gpu_artisan: true`, see litertlm-dart-setup) and refuse a tool choice other than auto and LoRA.
- **Kotlin/Swift ports.** The names mostly match; the differences are in [references/kotlin-swift-differences.md](references/kotlin-swift-differences.md).
