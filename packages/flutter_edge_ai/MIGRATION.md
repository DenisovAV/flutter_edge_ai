# Migration guide

## flutter_edge_ai 2.9.5 and flutter_edge_ai_mediapipe 2.0.0: no `.task` engine

`flutter_edge_ai_mediapipe` 2.0.0 is the MediaPipe Tasks connector: Google's
Image Embedder (`MediaPipeEmbeddingBackend`, `MediaPipeEmbedders`). Its `.task`
LLM engine, `MediaPipeEngine`, was removed, so no engine of this repository
runs `ModelFileType.task` or `ModelFileType.binary` models any more. Core
2.9.5 changes no API: `installModel` still defaults to `ModelFileType.task`,
and a `.task` or `.bin` model with no engine fails at `getActiveModel` with
"No inference engine can handle this model", which now names the removal.

Move each model to its `.litertlm` build with `flutter_edge_ai_litertlm`:

```dart
await FlutterEdgeAi.initialize(inferenceEngines: [LiteRtLmEngine()]);
await FlutterEdgeAi.installModelFromCatalog(
  LiteRtLmModels.gemma4E2bIt.generic,
).install();
```

| `.task` model | `.litertlm` build (`LiteRtLmModels`) | Web |
|---|---|---|
| Gemma 4 E2B / E4B (web `.task`) | `gemma4E2bIt`, `gemma4E4bIt` (`generic`, `gpu`) | `gemma4E2bIt.webGpu` |
| Gemma 3n E2B / E4B | `gemma3nE2bIt`, `gemma3nE4bIt` (`generic`; adds audio) | `web` variants; see the [registry](https://flutteredge.ai/docs/registry) |
| Gemma 3 1B | `gemma3_1bIt.q4Ekv4096` | none |
| Gemma 3 270M | `gemma3_270mIt.q8` | none |
| DeepSeek R1 Distill Qwen 1.5B | `deepseekR1DistillQwen1_5b.q8Ekv4096` | none |
| Qwen 2.5 1.5B | `qwen2_5_1_5bInstruct.q8Ekv4096` | none |
| Phi-4 Mini | `phi4MiniInstruct.q8Ekv4096` | none |
| FunctionGemma 270M | `functiongemma270mIt.generic`, `functiongemma270mFlutterDemo.q8Ekv1024` | none |
| Qwen 2.5 0.5B, SmolLM 135M | none | none |

On `.litertlm`, `maxTokens` is raised to 1024 on the CPU and the GPU,
`maxOutputTokens` caps the reply, unset sampling comes from the model file,
LoRA is a `.tflite` LoRA adapter for a `.litertlm` exported with LoRA input
signatures (not `.task` ranks), and response formats and tool choice work; the iOS GPU runs it. A web app without a `.litertlm` web
build can use `flutter_edge_ai_onnx`, built-in AI or Gemma 4 E2B's web build.

An app that must keep `.task` stays on `flutter_edge_ai_mediapipe: ^1.4.0`,
which keeps resolving against core 2.9.x. The 1.4.x line is frozen: no new
features. A model installed as `.task` stays on disk after the upgrade: uninstall
it and install the `.litertlm` build.

## flutter_edge_ai 2.9.4

Everything below is optional: code that does not use it behaves as before. A
session, chat, message or request option needs an engine that supports it;
another throws `UnsupportedError`, and `lastTurnMetrics` and `contextTokens()`
are null there.

### For apps

- `openSession` and `openChat` take three more options:
  - `visualTokenBudget`: vision tokens per image. A smaller budget can speed up
    image processing at the cost of detail. The model file decides which values
    it takes; another value, or a budget on a session without images, throws
    `ArgumentError`.
  - `thinkingTokenBudget`: thinking tokens per turn, 1 or more, with
    `enableThinking: true`.
  - `repetitionPenalty`: finite and above 0; 1.0 is no penalty.
- `generateChatResponse`, `generateChatResponseAsync` and
  `generateChatResponseWithTools` take `toolChoice` and `allowedTools` for one
  message.
- `InferenceChat` has `lastTurnEnd`, `lastTurnMetrics`, `contextTokens()` and
  `clone()`; a session has `contextTokens()`.
- `Message.withVideo` carries a video as image frames. `MessageTranscriptCodec`
  writes a transcript with a video as `formatVersion` 3, which core before 2.9.4
  refuses with a `FormatException`. Other transcripts keep version 1 or 2, and
  all three are read.
- `EmbeddingInput(visionTokensPerImage:)` sets the image budget of one request.

Some code needs a change to compile:

- A class that implements `Message` needs `videoFrames` and `videoFps`. One that
  overrides `copyWith` needs both as parameters.
- A class that implements `InferenceChat` needs `lastTurnEnd`,
  `lastTurnMetrics`, `contextTokens()`, `clone()`, `cloning`, and the
  `toolChoice` and `allowedTools` parameters of the three methods above. An
  override of one of those methods needs the parameters too. A test fake does
  not have to do either: pass `turnHooks:` with your own `ChatTurnHooks` to
  `InferenceChat`.

### For engine authors

Every new member has a default, so an engine compiles unchanged. Override a
member only where the engine applies the option.

- **Session options.** `SessionRequest` carries `visualTokenBudget`,
  `thinkingTokenBudget` and `repetitionPenalty`. Core checks the values and
  refuses an option before `openEngineSession` unless the model overrides
  `supportsVisualTokenBudget`, `supportsThinkingTokenBudget` or
  `supportsRepetitionPenalty`.
- **Turn reports.** `EngineTurn` takes `exactEnd` and `metrics`. `exactEnd` is
  how the turn ended when the engine knows it, and null when `end` is a guess.
  Both complete with the text and never with an error. A value missing in
  `TurnMetrics` is null, not 0.
- **Video.** A session that passes `Message.videoFrames` and `videoFps` to the
  model overrides `supportsVideoFrames`. Any other session refuses a message
  with `videoFrames` in its `addQueryChunk` with `UnsupportedError`: core checks
  chats and structured sessions, not a message sent to the engine's own session.
- **One message's tools.** `startTurnWith(TurnOptions)` runs a turn with its own
  `toolChoice` and `allowedTools`. Throw `UnsupportedError` for an option the
  engine cannot apply, before anything is sent.
- **Copy and count.** `cloneSession()` returns an independent session with the
  same context, options and queued messages; it counts toward
  `maxConcurrentSessions`. `contextTokens()` returns null when the engine cannot
  say.
- **Engines that run the chat's turns.** `ChatTurnHooks` has `responsesWith`
  (called instead of `responses` when the app set an option for the message),
  `lastTurnEnd` and `lastTurnMetrics`. `createChatTurnHooks` also runs once per
  `InferenceChat.clone()`.
- **Embeddings.** `EmbeddingPassInfo.requestVisionTokensPerImage` lists the
  budgets one request may ask for; null means none. Core refuses any other
  before `EmbeddingPass.embed`, which reads the value from
  `input.visionTokensPerImage`.

## flutter_edge_ai_litertlm 1.25.0 (litertlm_dart 0.21.0)

`flutter_edge_ai_litertlm` 1.25.0 runs on `litertlm_dart` 0.21.0 (LiteRT-LM
0.21.0) and needs `flutter_edge_ai` 2.9.4. Its Dart API takes no changes in your
code; these behaviours change:

- **Web: import `@litert-lm/core@0.21.0`** in the `litertLmReady` module script
  of `web/index.html`. A page set up for 1.22.0 or later changes nothing else.
  A page that loads another version by its versioned URL prints a warning.
- **Rotated photos embed differently.** The native engine now honours a JPEG's
  EXIF orientation, so a photo stored sideways is read upright. Its
  EmbeddingGemma 2 vector changes, and so can a model's answer about it. An
  image index built with an earlier release then mixes old and new vectors:
  embed such photos again. Photos your app already turned upright before
  embedding are not affected.
- **FunctionGemma tool arguments come in alphabetical order**, not in the order
  the tool declares them. Read them by name.
- **GPU caches are rebuilt once**, so the first GPU load of each model after the
  upgrade takes longer. The cache files keep the old build's entries; to reclaim
  the space, delete the model's `*_mldrift_*_cache.bin` files while no engine
  has it loaded.

## flutter_edge_ai 2.9.3

### Decision models: the answer space is `options` for every question type

`DecisionModel.createDecider` now takes the answer space as `options` for all
three question types, in the shape `InferenceModel.createDecider` uses, except that
a Noul or Score question may also pass no options:

- Choice: the options, as before.
- Noul: no options, or exactly `no` and `yes` in that order, each optionally
  with a `description`. Core adds nothing when you pass none.
- Score: no options (the provider uses its own levels, and core checks no
  legend), or the levels `"0"`, `"1"`, … `"K - 1"`, lowest first, K >= 2, each
  with its text in `description`. With levels, core builds the answer's
  `legend` from them and refuses a provider's answer whose legend differs
  (exact text by level id) with a `StateError` from `choose`, naming the
  difference; the model stays open.

For providers (`DecisionModelProvider`):

- A provider that lists `score` reads its levels from `request.options`
  (`options[i].description` is level `i`), refuses a request that differs from
  levels in its own file with `ArgumentError`, and refuses what it cannot use
  (`examples`, a Noul's descriptions) with `ArgumentError`.
- `request.options` and `DeciderRequest.candidates` are no longer always empty
  for Noul and Score: a Score request carries its levels, a Noul request
  `no`/`yes` when the app passed them. Do not read empty candidates of a Noul
  question as an abstention.
- New `DecisionModelDescription.maxLevels` (`int?`, positive when set) bounds
  a Score question's levels; when null `maxOptions` bounds them too.
  `maxOptions` bounds Choice options; neither bounds a Noul's two answers. A
  description that lists `score` with an effective level bound below 2 is now
  an `ArgumentError`.

## flutter_edge_ai 2.9.2

### Upgrading

Core 2.9.2 ships with the engine releases that send a call's narration on
replay: `flutter_edge_ai_litertlm` 1.24.1, `flutter_edge_ai_onnx` 0.10.3 and
`flutter_edge_ai_llama` 0.2.2. Upgrade them together (`flutter pub upgrade`).

### `Message.narration`: a call turn's text before the call

A model may write a sentence and then call a tool in the same turn ("Let me
check the weather." and then `get_weather`). `Message.toolCall(narration:)`
and `Message.narration` keep that sentence beside the calls; `text` keeps its
meaning, the call as text engines replay it.

`InferenceChat` records it the same way on every path. Up to 2.9.0 a blocking
`generateChatResponse` on a text tool format kept it inside `text`, while a
streamed turn and the LiteRT-LM path dropped it. Now the sentence before the
first call is the `narration` on every path. A streamed turn records each call
as it completes, so its `text` is that call alone; a blocking reply is one
message with every call it holds, and its `text` runs from the first call to
the end of the reply. Code that read a call's `text` expecting the sentence in
front reads `narration` instead.

Core's own prompt formatting (`.bin`/`.tflite`, MediaPipe `.task`, built-in
AI) puts the narration before the call in the same model turn, as the
family's template does: `narration` + `\n` + call (FunctionGemma without the
newline). Gemma 4 and Llama leave it out: their templates have no place for
text before a call. On `.litertlm`, ONNX and GGUF core sends the call alone,
and the narration reaches the model where the engine reads it in its own
replay: `flutter_edge_ai_litertlm` 1.24.1, `flutter_edge_ai_onnx` 0.10.3 and
`flutter_edge_ai_llama` 0.2.2 do. With an older engine a replayed call loses
the sentence that 2.9.1's blocking path kept in its `text`.

An engine that replays a history as text calls
`MessageExtension.transformToReplayPrompt` (engine SPI, `engine.dart`) instead
of `transformToChatPrompt`: on `.litertlm`, ONNX and GGUF it adds a call's
narration by the same per-family rule, and is `transformToChatPrompt`
everywhere else.

`MessageTranscriptCodec` writes format version 2, with a `narration` key on
every message, when some message has a narration, and version 1 otherwise; it
reads both. A 2.9.1 or older build refuses a version 2 file with its version error, so
a transcript that holds a narration needs 2.9.2 to read it back.
`MessageTranscriptCodec.formatVersion` is 2, and version 1 files stay valid:
code that refused a file whose `json['version'] != formatVersion` now refuses
its own saved files. Compare with `>` to detect a newer file.

A class that `implements Message`, or overrides `copyWith`, adds the field and
the parameter.

## flutter_edge_ai 2.9.1

Android model downloads now continue from their partial data when Android
ends the download worker after 9 minutes, or when the connection drops, for
Hugging Face URLs too. Up to 2.9.0 such a download started again from byte 0,
up to ten times, and a Hugging Face model that needed more than about 9
minutes to download never finished without `foreground: true`. The partial
file is kept for the resume. When a paused or resumed download makes no
progress for 90 seconds (Android deferring it in Doze, or no network), the
install fails with a network `DownloadException`; the download stays with
background_downloader, and installing again attaches to it and continues
from its partial data once it runs.

**Flutter 3.47 (Dart 3.13) or later.** Core 2.9.1 declares `flutter: '>=3.47.0'`
and `sdk: '>=3.13.0 <4.0.0'`, because `background_downloader` 9.8.0 needs them.
Core also caps `background_downloader` at `<9.9.0`: it reads that package's
stored resume data, for which 9.8.0 has no public API. An app that pins
`background_downloader` 9.9 or later itself cannot use core 2.9.1 until a
core release raises the cap.
An app on Flutter 3.44 to 3.46 resolves `flutter_edge_ai` 2.9.0 and keeps the
old download behaviour; the engine packages still declare 3.44 and resolve
there with 2.9.0. Nothing changes on iOS, desktop or the web.

Speech recognition, speech synthesis, image generation and decision throw
`NoActiveModelError` when no model of theirs is active, as chat and the
embedder already did. It is a `StateError`, so code catching `StateError`
still catches it.

## flutter_edge_ai 2.9.0

### Upgrading

Core 2.9.0 owns the close of every role (see
[Core owns close, for engines and fakes](#core-owns-close-for-engines-and-fakes)),
so the engine packages are released the same day, inside their caret ranges,
with `^2.9.0` floors: `flutter_edge_ai_litertlm` 1.24.0 (`>=2.9.0 <2.10.0`),
`flutter_edge_ai_mediapipe` 1.3.2, `flutter_edge_ai_onnx` 0.10.2,
`flutter_edge_ai_builtin_ai` 0.4.4, `flutter_edge_ai_llama` 0.2.1 and
`flutter_edge_ai_speech` 0.7.4 (with `flutter_edge_ai_litertlm: ^1.24.0`);
`flutter_edge_ai_agent` 0.5.0 also needs 2.9.0, and Flutter 3.47 (see
[below](#flutter_edge_ai_agent-050-widgets-on-material_ui)). `genkit_flutter_edge_ai` 0.12.2+2,
`flutter_edge_ai_sqlite` 2.3.1 and `flutter_edge_ai_any` 0.2.1 are released
with them.

Run `flutter pub upgrade`, not only `flutter pub upgrade flutter_edge_ai`: an
app that keeps an older engine release (pinned exactly, or with only core
upgraded) does not compile against 2.9.0.

### `flutter_edge_ai_agent` 0.5.0: widgets on material_ui

The agent's UI widgets (`AgentChatView`, `SkillManagerView`, `McpManagerView`,
`SkillResultView`, `SkillTesterView`, `SecretEditorDialog`,
`McpToolCallPermissionDialog`, `AddSkillDisclaimerDialog`) are built on
`package:material_ui` instead of `package:flutter/material.dart`. No Dart
signature changes.

- **Flutter 3.47 (Dart 3.13) or later.** An app on Flutter 3.44 stays on 0.4.x;
  `^0.4.4` does not move to 0.5.0.
- **Android: `compileSdk` 37, Android Gradle plugin 9.1.0.** The agent moves
  to `flutter_local_notifications` 23, whose `androidx.core` 1.19.0 refuses an
  app compiled against Android 36, Flutter's default, or built with an Android
  Gradle plugin before 9.1.0. Set `compileSdk = maxOf(flutter.compileSdkVersion, 37)`
  in `android/app/build.gradle(.kts)`, and the plugin version in
  `android/settings.gradle(.kts)` if it is older.
- **No bridge.** A material_ui app no longer needs
  `MaterialUiCompatibilityBridge` for the agent's widgets; keep it only for
  other widgets that need it.
- **In a `package:flutter/material.dart` app** the widgets still work, but no
  longer follow the app's theme: they take material_ui's default theme, light or
  dark by the platform brightness, and English Material strings. To style them,
  wrap them, or `MaterialApp.builder`, in material_ui's `Theme`. Such an app
  compiles both libraries' code for the widgets used.
- **Errors.** A failed add in `SkillManagerView` or `McpManagerView` is a snack
  bar only when the view sits inline under a material_ui `Scaffold` (0.4.x: a
  dialog). Everywhere else it is a dialog: in a `package:flutter/material.dart`
  app (0.4.x: a snack bar when inline), on a page without a material_ui
  `Scaffold`, and in the sheet or side panel `showAdaptive` opens (as in 0.4.x).
- **Widget tests** that find the agent's widgets by type need material_ui's
  types: `find.byType(AlertDialog)` with `package:material_ui` imported matches
  them, the `flutter/material.dart` one no longer does.

### `genkit_flutter_edge_ai` 0.13.0: one action per role

The plugin exposes one Genkit action per flutter_edge_ai role, each running the
model that role has active, and takes load-time settings from a loader per
role instead of from request options. It needs `flutter_edge_ai` ^2.9.0.

```dart
// 0.12
final ai = Genkit(plugins: [
  GenkitFlutterEdgeAiPlugin(
    models: [FlutterEdgeAiModelConfig(name: 'gemma', modelType: ModelType.gemma4)],
    embedders: [FlutterEdgeAiEmbedderConfig(name: 'eg')],
  ),
]);
await ai.generate(
  model: flutterEdgeAi.model('gemma'),
  prompt: 'Hi',
  config: FlutterEdgeAiModelOptions(maxTokens: 4096, supportImage: true, temperature: 0.2),
);

// 0.13.0
final edge = flutterEdgeAi(
  model: () => FlutterEdgeAi.getActiveModel(maxTokens: 4096, supportImage: true),
);
final ai = Genkit(plugins: [edge]);
await ai.generate(
  model: flutterEdgeAi.model(),
  prompt: 'Hi',
  config: FlutterEdgeAiModelOptions(temperature: 0.2),
);
```

- **The plugin.** `flutterEdgeAi(...)` builds it;
  `GenkitFlutterEdgeAiPlugin(models:, embedders:, runtime:)`,
  `FlutterEdgeAiModelConfig` and `FlutterEdgeAiEmbedderConfig` are gone. The
  model's type (chat template, tool format) is the loaded model's own, so
  `modelType` and `fileType` have nowhere to go; `fileType` was never read.
- **Names.** The actions are `flutter-edge-ai/model`, `/embedder`,
  `/image-generator`, `/speech-to-text`, `/text-to-speech` and
  `/decider/<name>`, built by `flutterEdgeAi.model()`, `.embedder()`,
  `.imageGenerator()`, `.speechToText()`, `.textToSpeech()` and
  `.decider(name)`. A 0.12 name (`flutter-edge-ai/gemma`) is NOT_FOUND: update
  string ids in `.prompt` files and saved traces. Capability routing is
  `genkit_hybrid`'s `HybridTarget.onDevice(ref, supports:)`, replacing
  `supportsTools` and `supportsMedia`.
- **Loaders replace `FlutterEdgeAiRuntime`.** Each role takes a
  `ModelLoader<T>` (`Future<T> Function()`), by default core's
  `FlutterEdgeAi.getActive*()`. `FlutterEdgeAiRuntime` and
  `DefaultFlutterEdgeAiRuntime` are gone: a test passes fakes as loaders
  (`flutterEdgeAi(model: () async => fakeModel)`); a loader may return a model
  the app opened and owns, which the plugin never closes.
- **Options that moved.** `maxTokens`, `supportImage`, `supportAudio`,
  `enableSpeculativeDecoding`, `preferredBackend`, `preferredVisionBackend`
  and `preferredAudioBackend` go into the model loader
  (`getActiveModel(...)`); the embedder's `preferredBackend` into
  `getActiveEmbedder(...)`. `toolChoice` is Genkit's own `toolChoice:`, and
  `systemInstruction` Genkit's `system:` or a system message. A request that
  still sends one fails with `INVALID_ARGUMENT` naming where it moved; so does
  any key an options schema does not list.
- **`trimContext` takes the budget.** `trimContext({required int maxInputTokens})`:
  `maxInputTokens` = the loader's `maxTokens` minus the room for the reply.
  `trimContext()` and `reserveOutputTokens` are gone. With no `maxTokens` in a
  0.13 request, the old derived budget was `1024 - max(256, maxOutputTokens)`:
  768 by default, less with a larger reply budget. To keep that behaviour,
  pass `maxInputTokens: 768` (or 1024 minus your reply budget);
  `trimContext(maxInputTokens: n)` works as before.
- **`FlutterEdgeAiEmbedConfig` is `FlutterEdgeAiEmbedderOptions`**, with
  `taskType` only, which takes all nine `TaskType` names.
- **Warm-up.** `flutterEdgeAi.warmUp(ref)` is the plugin instance's
  `warmUp(ref)`: `HybridTarget.onDevice(flutterEdgeAi.model(), warmUp:
  edge.warmUp)`.
- **`dispose()` is gone**: the plugin holds nothing; core closes every model.
- **Tools and media on a model without them: no cloud fallback any more.** In
  0.12, `supportsTools: false` or `supportsMedia: false` made a request with
  tools or media `UNIMPLEMENTED`, and a `genkit_hybrid` router moved it to
  the cloud. In 0.13.0 tools always reach the model (an engine without a tool
  path only warns), and an image or audio part on a model loaded without that
  encoder is `FAILED_PRECONDITION`, which stays on the device. To keep
  sending such requests to the cloud, declare what the device target takes:
  `HybridTarget.onDevice(flutterEdgeAi.model(), supports: {...})`.
- **Loaders and your own `getActive*` calls.** A loader must pass the
  arguments the rest of the app passes: core keeps one model per role and
  rebuilds it on other arguments, so the default loader next to the app's
  own `getActiveModel(maxTokens: 4096)` rebuilds that model on every
  request. Give the plugin `model: () => FlutterEdgeAi.getActiveModel(maxTokens: 4096)`.
- **Errors.** One table for every role, for a turn already running too: no
  active model of any role and `BackendInitException` are `UNAVAILABLE`, so a
  `genkit_hybrid` router falls back (`BackendInitException` was `INTERNAL`);
  no registered provider for the model is `UNIMPLEMENTED`; an embedder load
  the engine refused is `FAILED_PRECONDITION`. Engine failures (`INTERNAL`)
  and a model closed under the request stay on the device. Embedder and
  generation failures are `GenkitException`s with the core error as `cause`,
  no longer the core exception itself.
- **New.** Embeddings of images, audio and combined inputs (load the embedder
  with `supportImage` / `supportAudio`); image generation, with progress
  chunks; speech-to-text (16 kHz mono 16-bit audio) and text-to-speech (WAV);
  deciders as models replying Jev JSON (`flutterEdgeAi(deciders: {...})`).
  Image generation and deciders are experimental, as in core.

### Core owns close, for engines and fakes

Every object an engine builds — an `InferenceModel`, an `InferenceModelSession`,
a `SpeechRecognizer`, a `SpeechSynthesizer`, an `EmbeddingModel` — closes the
way `DecisionModel` and `ImageGenerator` do: core owns `close()`, `isClosed`
and `addCloseListener` (`@nonVirtual`), the engine implements one teardown.

- **`InferenceModel`, `InferenceModelSession`, `SpeechRecognizer` and
  `SpeechSynthesizer` are `abstract base class`.** Extend them (from a `base`,
  `final` or `sealed` class); `implements` no longer compiles. A mock of them
  does not compile either: write a fake that extends them.
- **Implement `@protected Future<void> closeModel()`** (a session:
  `closeSession()`) instead of `close()`. Core calls it once. Drop
  `with CloseNotifier` (deprecated, removed in 3.0.0), `fireCloseListeners()`,
  your `isClosed` and `addCloseListener` overrides, and any "close once" or
  shared-teardown future of your own. Do not override `close`, `isClosed` or
  `addCloseListener`: they are `@nonVirtual`, and an override would bypass
  core's close.
- **`RawSdkResponseSession` is a `base mixin`**: a session that mixes it in
  is itself `base`, `final` or `sealed`.
- **Core closes the children first.** An inference model's deciders and open
  sessions (the deprecated singleton `session` included) are closed and
  awaited before its `closeModel`; do not close them again there. Core
  tracks every session `openSession` handed out, so one your
  `engineSessions` does not list is closed too; the `createSession` one is
  closed through your `session` getter.
- **`isClosing`** (`@protected`) is true from the moment core's close starts:
  refuse new work on it, not on a flag your `closeModel` sets. The deprecated
  `createSession` lane is yours, not core's: check `isClosing` again after
  each await in it, and close what it made when the close has started. Keep
  the previous session in `session` until its close has ended, so the
  model's close finds it; a failed close of it fails that `createSession`
  once.
- **`isClosed` means the close has ended**, not that it started.
- **A close from your own code.** Inside a call core makes, a `close()` of
  that object, or of the model it belongs to, starts or joins the close and
  returns at once; a close of any other object (a sibling session, a
  session from `closeModel`) is awaited as usual. Those calls are:
  `openEngineSession`, `closeModel`/`closeSession`, the scorer calls inside
  `createDecider`, and a session's `startTurn`, `getResponseAsync`,
  `addQueryChunk`, `stopGeneration`, `sizeInTokens` and `validateMessage`
  when a chat or a structured session calls them. Anywhere else (a stream
  the app listens to directly, `createSession`, `transcribe`, a worker-exit
  handler) do not await it: `unawaited(close().catchError(...))`, since a
  close that waits for your own callback would wait for itself. Such a
  close still has core's 60 s bound: a teardown that runs longer prints
  core's warning, and the `TimeoutException` reaches your `catchError`.
- **Listeners run when the close ends, even when your teardown throws.** Its
  error reaches every caller of `close()`; a second `close()` does not run the
  teardown again (no retry). A teardown step that times out while the native
  side may still end is retried inside your hook until the resource is freed:
  core's 60 s bound gives the app a `TimeoutException` meanwhile, and the
  model stays closing, its files leased, until your hook ends.
- **An app's `EmbeddingModel` fake** implements `closeModel()` (an empty body
  is fine) instead of `close`, `isClosed` and `addCloseListener`.
- **Releases:** the engine packages released with this core require it. An
  app gets a working set with `flutter pub upgrade`; one that keeps an older
  engine release (pinned exactly, or with only `flutter_edge_ai` upgraded)
  does not compile against this core (see [Upgrading](#upgrading)).
- **What an app sees change:**
  - `isClosed` of an inference model and of an embedding model is true once
    the close has ended, no longer from its start (on a session, a speech
    model, a decision model and an image generator it is new).
  - `close()` waits at most 60 s: then it throws `TimeoutException` while
    the close keeps running, and the model stays held until it ends. So does
    a `createSession` that waits for the previous session's slow close.
  - After a failed close, every later `close()` throws the same error; it
    does not run the teardown again.
  - An error closing one of a model's sessions is printed in release builds,
    not thrown from the model's `close()` (ONNX threw it).
  - Built-in AI: closing the model closes each of its sessions first.
  - llama: `openSession` on a model that closed itself says the model is
    closed; the cause stays on `createSession` and on its other sessions.

### Custom models and leases

A custom model is files core downloads, checks and keeps for the app, which
no engine of core reads (a `.tflite` for `flutter_litert`, labels, a
vocabulary). It is keyed by its name:

```dart
final installation = await FlutterEdgeAi.installCustomModel(name: 'yolo')
    .fromNetwork(modelUrl, expectedSize: 123)
    .fromNetwork(labelsUrl)
    .install();
final lease = await installation.acquire(holder: 'detector');
final interpreter = Interpreter.fromFile(File(lease.path('yolo.tflite')));
// …
interpreter.close();
lease.release();
```

- **`ModelManagementType` gains `custom`.** An exhaustive `switch` over it
  needs an arm or a `default:`.
- **A name** is a portable file name without `__`. Its files keep the names
  given, side by side in a directory of the model (an ONNX model's external
  data, split GGUF shards and a tokenizer find their siblings); they are
  recorded as `custom.<name>/<file>`, apart from every other role's. A
  second install of a name replaces the first once it is installed.
- **`expectedSize`** is checked on `fromNetwork` and `fromHuggingFace`, as
  for every role; `fromFile`, `fromBundled` and `fromAsset` take none: core
  never checks or deletes the app's own file.
- **`fromBundled`** takes a resource at the root of the app's bundled
  resources: a name with a path in it is refused (`ArgumentError`).
- **Listed by file when installed by records.** A custom model installed
  with `fromFile` or `fromBundled`, or on the web, has no installation of its
  own: `listInstallations` lists one entry per file (as for every role's
  records), and an entry's id uninstalls that file alone. Uninstall the
  whole model with `uninstallCustomModel(name)`.
- **`CustomInstallation.path` / `paths`** are valid while the model is
  installed, but do not hold it: an uninstall is not refused by them. They
  throw `UnsupportedError` on the web, where a lease serves the bytes
  (`url`, `readBytes`).
- **A `ModelLease`** holds an installation until `release()`: its uninstall
  (by name, by id or by file name), a new install of a custom name and an
  install that would write its files again are refused with `StateError`
  naming the holders. A lease dropped without `release()` is said in release
  builds and released. Leases live in memory, per isolate: a new process,
  or another isolate, holds none of them.
- **`FlutterEdgeAi.openModel` and `openDecisionModel` hold a lease** until
  the model closes: an uninstall of its files is refused instead of
  deleting them under it, and an uninstall of the active model of a role
  without an id (`uninstallDecisionModel()`, `uninstallEmbedder()`, …)
  is refused before it closes anything. Close the model first.

### Image generation

An image generator (files an engine package's `ImageGeneratorProvider`
runs, such as a Stable Diffusion GGUF and its TAESD) is a role of its own,
installed and loaded as the other roles are:

```dart
await FlutterEdgeAi.initialize(imageGenerators: [/* the package's provider */]);
await FlutterEdgeAi.installImageGenerator()
    .fromNetwork(checkpointUrl, role: const ModelFileRole('checkpoint'))
    .fromNetwork(taesdUrl)
    .install();
final generator = await FlutterEdgeAi.getActiveImageGenerator(
  defaults: const ImageGenConfig(steps: 1, guidanceScale: 1),
);
final task = generator.generate(TextToImageRequest(prompt: 'a red fox'));
task.progress.listen((p) => print('${p.phase.name} ${p.step}/${p.steps}'));
final [image] = await task.result;
final png = image.toPng();
```

- **Provider authors:** `ImageGenerator.close`, `isClosed` and
  `addCloseListener` are core's (`@nonVirtual`): core fails the waiting
  generations, cancels the running one and waits for it, then calls the
  engine's `@protected closeModel()` once. An engine error is an
  `ImageGenException` with the engine's error as its `cause` (an
  `ArgumentError` for a request out of the engine's bounds stays one).
- **Sizes and names:** `expectedSize` is checked on `fromNetwork` and
  `fromHuggingFace`, as for every role; `fromFile`, `fromBundled` and
  `fromAsset` take none: core never checks or deletes the app's own file.
  `filename:` installs a downloaded or asset file under another name (two
  files of one name from different places, as a Diffusers layout has).
- **`ModelManagementType` gains `imageGen`.** An exhaustive `switch` over it
  needs an arm or a `default:`.
- **Each `from…` call adds one file.** A `role` names what it is in the
  provider's terms; leave it null and the provider detects it. The same
  files in other roles are another installation.
- **The install is refused before any byte** without a registered provider
  that claims the model (`StateError`): on the web too, where none runs yet.
- **`CatalogVariant` gains `ImageGenVariant`** (experimental). An
  exhaustive `switch` over `CatalogVariant` needs an arm or a `default:`. A
  catalog model's variants are of one kind: a catalog whose model id mixes
  kinds is refused at `initialize`. `fromCatalog(variant)` installs every
  file of one, in its order, with its role, pinned to its catalog's
  provider; its first file decides the slot. It is not mixed with other
  `from…` calls on one builder (`StateError`). Pass its
  `generationDefaults` to `getActiveImageGenerator(defaults:)` and its
  `runtimeDefaults.preferredBackend` as `preferredBackend:`. On the web the
  pin is not kept (the web keeps no installation manifest): the
  highest-priority provider that claims the model runs it.
- **`getActiveImageGenerator` loads the model**, with no progress and no
  cancel. Another `preferredBackend` or other `defaults` close the cached
  generator and build another.
- **Generations run one at a time, in order.** A second `generate` waits;
  `cancel()` takes a waiting one out of the queue or stops the running one.
  `progress` is single-subscription, and cancelling its subscription does not
  stop the generation. `warmUp()` compiles what a first generation would.
- **A request's null fields** are the generator's `ImageGenConfig`, then the
  engine's own. `count` images use `seed`, `seed + 1`, …;
  `GeneratedImage.seed` reports the seed used.
- **Errors:** `ImageGenCancelledException`, `ImageGenMemoryException`
  (`requiredBytes`, `availableBytes`, null when the engine does not say),
  `ImageGenUnsupportedException` (a request kind, backend or runtime it does
  not run); an invalid request is an `ArgumentError`.
- **Pixels are equal for one seed on one device** with the same backend and
  runtime build; across backends they may differ.
- **A third-party `ModelFileManager`** keeps compiling and has no imageGen
  role: `clearActiveImageGenIdentity` throws `UnsupportedError` there.

### Decision models

A decision model (a file an engine package's `DecisionModelProvider` runs,
such as a MediaPipe DecisionMaker file) is a role of its own, installed and
loaded as the other roles are:

```dart
await FlutterEdgeAi.initialize(decisionModels: [/* the package's provider */]);
await FlutterEdgeAi.installDecisionModel()
    .fromNetwork(url, expectedSize: 123)
    .install();
final model = await FlutterEdgeAi.getActiveDecisionModel();
final decider = await model.createDecider(
  question: 'Which team answers?',
  options: [DeciderOption('billing'), DeciderOption('support')],
);
final answer = await decider.choose(DeciderInput(EmbeddingInput.text(text)));
```

- **`ModelManagementType` gains `decision`.** An exhaustive `switch` over it
  needs an arm or a `default:`.
- **The install is refused before any byte** without a registered provider
  that claims the model (`StateError`), or with one that cannot run it here
  (`DeciderUnsupportedException`).
- **`expectedSize`** (on `fromNetwork` and `fromHuggingFace`, as for every
  role) is checked once the file is installed, before the model becomes
  active: a file of another size is deleted, and the install throws
  `ModelValidationException`. `fromFile`, `fromBundled` and `fromAsset` take
  none: core never checks or deletes the app's own file. On the web the size
  is not checked, as for every role: the browser keeps the file.
- **`CatalogVariant` gains `DecisionVariant`** (experimental). An
  exhaustive `switch` over `CatalogVariant` needs an arm or a `default:`. A
  catalog model's variants are of one kind: a catalog whose model id mixes
  kinds is refused at `initialize`. `fromCatalog(variant)` installs one,
  pinned to its catalog's provider; pass its `runtimeDefaults` to
  `getActiveDecisionModel(defaults:)` or `openDecisionModel(defaults:)`,
  which read their `preferredBackend`. On the web the pin is not kept (the web keeps no
  installation manifest): the highest-priority provider that claims the
  model runs it.
- **A catalog variant listing one file name twice**, names that differ
  only by case included, is refused before any byte, for every role.
- **Closing the model closes its deciders.** So do replacing it and
  uninstalling it (`uninstallDecisionModel`). A `choose` still running then
  fails with `DeciderCancelledException`; a later one throws `StateError`.
  A cancelled `choose` closes nothing. An engine failure is a
  `DeciderEngineException` (with the engine's error as its `cause`) and
  closes the model; the next `getActiveDecisionModel` builds it again.
- **Provider authors:** `DecisionModel.close`, `isClosed` and
  `addCloseListener` are core's (`@nonVirtual`): core closes the deciders,
  awaits their sessions, then calls the engine's `@protected closeModel()`
  once. An engine that has to stop on its own calls `close()`.
- **New decider types:**
  - `ScoreKind.probability` and `DeciderMethod.crossEncoder`;
  - `DeciderAnswer.predictionSet`;
  - `DeciderInputTooLongException` (a request longer than the model's
    window, never cut) and `DeciderEngineException` (the engine failed).
- **An `InferenceModel` decider's over-long `choose`** throws
  `DeciderInputTooLongException` instead of `ArgumentError`.
- **A decider of your own answers among the request's candidates.**
  `Decider.choose` now throws `StateError` when the answer of a `decide`
  override names an id (its `choice`, a `ranked` entry or a `predictionSet`
  member) that is not one of `request.candidates`.
- **`openDecisionModel(installationId)`** opens a decision model the app
  owns, beside the active one, as `openModel` does for inference: built on
  every call, never cached, from a provider that implements
  `MultiModelEngine` (else `UnsupportedError`). Replacing the active model
  leaves it open; its files' uninstall is refused until it closes.
- **A third-party `ModelFileManager`** keeps compiling and has no decision
  role: the decision calls (`installDecisionModel`, `getActiveDecisionModel`,
  `openDecisionModel`, `clearActiveDecisionIdentity`, …) throw
  `UnsupportedError` there.

### A catalog install runs on its catalog's provider

A model installed with `fromCatalog` (or `installModelFromCatalog`) on
Android, iOS and desktop is pinned to the catalog it came from: only the
provider whose `modelCatalog` is that catalog (the package that ships it)
loads it, even when another registered provider claims it first. Without
that provider in `FlutterEdgeAi.initialize`, or when it declines the
model, the install throws a `StateError` naming the catalog before anything
downloads, on every platform. Natively, a model installed while that
provider was registered throws a `StateError` at load once it is gone:
register the package again, or uninstall the model. The web keeps no pin,
so there any provider that claims the model loads it. Reinstalling the same
files with `fromNetwork` keeps the pin; a catalog install of files another
catalog installed is refused (uninstall it first).
`InstallationInfo.catalogVariant` names the variant. Models you install from
your own URLs are not pinned.

- **A pinned load ignores `priority`:** the catalog's provider runs it,
  whatever other registered providers claim it first.
- **A catalog install over an installation pinned to another catalog** is a
  `ModelStorageException` with operation `catalogPin`, before any byte.
- **A catalog install that pins a model already loaded** (the app's own
  install of the same files) closes the model the role's cache built from
  it, when another provider built it, so the next load uses the catalog's.
  Models `openModel` opened are the caller's and stay open.
- **The refusal at load** says whether the catalog's provider is not
  registered or is registered and declines the model. A manifest of the
  installation that cannot be read (corrupt, or a newer release's) refuses
  the load too, naming it.
- **Provider authors:** a package that ships a catalog implements
  `ModelCatalogSource` on the provider that runs its variants, and its
  `modelCatalog.name` must equal every variant's `catalogName`:
  `FlutterEdgeAi.initialize` refuses a catalog that lists a variant of
  another catalog (`StateError` naming both), unless it is that catalog's
  own variant object, reused.
- **Embedder file names starting `mediapipe-`** are reserved for the
  MediaPipe connector's own files: `flutter_edge_ai_litertlm` does not claim
  them, and a refusal that no backend loads such a file says so.

### Installations by id

Every install result has an `installationId`, and
`FlutterEdgeAi.listInstallations({type})` lists each model as an
`InstallationInfo` (its id, kind, name, state, whether it is active, its
files and size). An id makes a model active again
(`activateModel`/`activateEmbedder`/`activateStt`/`activateTts`) and
uninstalls it (`uninstallModel(id)` for inference, `uninstallEmbedder(id)`,
`uninstallStt(id)`, `uninstallTts(id)`). `install(activate: false)` on every
builder installs without making the model active, and
`installModel().fromCatalog(variant)` takes the model and file type from the
variant (`installModelFromCatalog` stays). `installModel`'s `modelType` may
be left out for `fromCatalog` and `fromHuggingFace`; any other source still
needs it, and its install throws `StateError` without one.

What to know:

- **Models without an installation of their own** (installed with `fromFile`
  or `fromBundled`, installed by an earlier release, and every model on the
  web) are listed as `InstallationState.legacy`, one entry per file (a
  multi-file model and an earlier release's directory model included), named
  as the file. An entry's id uninstalls that one file, as
  `uninstallModel(file)` does: a file the active model reads is refused
  (`StateError`), and `uninstallEmbedder()`/`Stt()`/`Tts()` remove that
  model. `activate*(id)` throws `ArgumentError`: install the model again with
  `install()`, which makes it active. **On the web no model is made active by
  its id in this release.**
- **The id of a `fromFile` model is its path as recorded**, spelled as given
  (on Windows `C:\m\a.task` and `c:/m/a.task` are two ids). On iOS it stays
  the same when an app update or a backup restore moves the app's data
  container: the record keeps the path it was installed from, which is read
  in the new container. An installation can still go without an uninstall:
  one whose files a backup restore did not bring back is dropped at the next
  start. Read the ids from `listInstallations` rather than storing them
  across launches.
- **A built-in OS model or an ONNX model on the web is no installation.** It
  is not listed, and its install result's `installationId` throws
  `StateError`.
- **`uninstallModel(id)`**: a file installed under that exact name wins over
  an installation's id.
- **New errors:**
  - `install(activate: false)` that would make the active model read
    another source's file under its name throws `StateError`, before
    anything changes;
  - `installModel(modelType:, fileType:).fromCatalog(variant)` with a type
    other than the variant's throws `ArgumentError`;
  - an installation that `uninstallModel(file)` left without a file it needs
    is `InstallationState.damaged`, and its activation throws `StateError`:
    install it again;
  - an id that names a later release's installation throws
    `ModelStorageException`, one that cannot be read `StateError`; both are
    kept, with their files, and are not listed;
  - an activation or an uninstall by id that another one overtakes (the
    installation uninstalled, installed again or made active meanwhile)
    throws `StateError` and changes nothing.

### Where native models are stored

On Android, iOS and desktop, a network or asset install of any role goes into
a folder of its own, under a new root (`fromFile` and bundled installs stay
where 2.8 put them):

- Android: `<noBackupFilesDir>/fea`, never in a backup;
- iOS: `<Application Support>/fea`, excluded from iCloud and Finder backups;
- macOS and Linux: `<Application Support>/fea` (macOS is not excluded from
  backup, as in 2.8);
- Windows: `<Local AppData>\fea\<company or _>\<product>`.

What to change and know:

- **Ask core for a model's path** (`FlutterEdgeAi.getModelPath(fileName)`)
  instead of building it from core's 2.8 directory, where a model 2.9 installs
  is not.
- **A model 2.8 installed stays where it is** and loads as before. Installing
  it again from the same source moves its file into its folder instead of
  downloading it; on Windows, where core's 2.8 directory is shared by every
  app, it is downloaded.
- **A backup restore** (Android Auto Backup, iCloud) brings the install
  records back without the files: such an installation is dropped at the next
  start; install the model again. When it was its role's active model, the
  `getActive*` call throws `NoActiveModelError` until then, as in 2.8.
- **Run one copy of the app at a time on Windows and Linux.** A second copy
  can erase the install records of a model the first installed meanwhile, and
  a later start then deletes its files as unrecorded.
- **Going back to 2.8.** 2.8 reads only its own records: a model 2.9
  installed, or moved in from 2.8, is not found there, and 2.8 downloads it
  again at its next install; 2.8 neither reads nor deletes the `fea` folder.
  An embedder installed without a tokenizer file is not active either (see
  [Nullable maxInputTokens on embedder variants](#nullable-maxinputtokens-on-embedder-variants)).
  Back on 2.9, a copy 2.8 downloaded meanwhile from the same source is deleted
  at start; one from another source stays a 2.8 model, and 2.9 does not make
  its own installation of that name active over it: install the model again or
  uninstall it.
  - 2.9 writes the same active-model keys 2.8 reads: a role whose active model
    you changed under 2.9 has no active model under 2.8 (a built-in model
    stays active). Back on 2.9 the 2.9 choice is active again, unless the app
    made another model of that role active under 2.8.
  - Decision, custom and image generation models are unknown to 2.8. Natively,
    one installed with `fromFile` or `fromBundled` loses its record at 2.8's
    first `listInstalledModels()`; your own file stays. On the web 2.8 drops
    every install of these roles the same way, and the bytes stay behind (in
    the Cache API until 2.9's start clean-up, in OPFS for good). 2.9 no longer
    lists such a model: install it again.

### An install replaces the active model of its slot

Native network and asset installs go into a directory of their own (install
storage v2): the builders, and `ModelFileManager.ensureModelReadyFromSpec`,
`downloadModel` and `downloadModelWithProgress` alike, whose files no longer
land in core's 2.8 directory. A model an earlier release installed, installed
again from the same source, is moved into its directory instead of downloaded
again (on Windows, where that directory is shared by every app, it is
downloaded). An install over the active model of its own slot (the same model
file or directory; a voice of the same type), with or without an
`expectedSize`, is no longer refused with "uninstall that model first":

- the new model is installed first, made active, and the old one is removed
  after it;
- the model `getActiveModel`, `getActiveEmbedder`, `getActiveStt` or
  `getActiveTts` built from the old one is closed first, the handle and chats
  the app holds included. A running generation, embedding or synthesis ends
  first, and `getActive*` waits until then. Get the model again afterwards;
- when that close does not end within 60 s, `install()` throws `StateError`:
  the new model is installed but not active, and the old one stays active.
  Calling `install()` again makes the new one active without a download.

An install that would write a file another model reads (of another slot or
role, or an active model an earlier release installed from another source)
is still refused before the download when it carries an `expectedSize`.
`installTts().fromCatalog` installs exactly the files the variant lists.

### `initialize()` before installs; activations and uninstalls in order

- **Every install needs `FlutterEdgeAi.initialize()` first**, a built-in OS
  model's included, and so do `uninstallEmbedder()`, `uninstallStt()` and
  `uninstallTts()`; without it they throw `StateError` ("FlutterEdgeAi not
  initialized!").
- **Activations and uninstalls run one at a time, in call order**, within one
  app process. New `StateError`s:
  - an activation of a model one of whose files has no install record or is
    not where its record says;
  - `uninstallEmbedder()`, `uninstallStt()` or `uninstallTts()` when a model
    with other files became active while the old one closed (nothing is
    deleted);
  - an activation or uninstall still waiting when `FlutterEdgeAi.reset()` or
    `dispose()` runs: call `initialize()`, then call it again.
- **`dispose()` waits for a running activation or uninstall**, with no time
  limit, and `initialize()` and `dispose()` run one after the other, in call
  order.
- A third-party `ModelFileManager` activates as before.

### `uninstallModel` and another role's files

**`uninstallModel` refuses a file another role's active model reads.** Given a
file the active embedder, speech-to-text or text-to-speech model reads (its
model file, its tokenizer, a bundle file), `uninstallModel` now throws a
`StateError` and removes nothing; before, it deleted the file and left that
model active on it. Remove such a file with `uninstallEmbedder()`,
`uninstallStt()` or `uninstallTts()`, which close the model first. A file no
active model of those roles reads uninstalls as before, and so does the active
inference model's.

### Web: installs and uninstalls

- **An uninstall deletes the model's bytes**, its Cache API entry or OPFS file,
  not only its record: the place the install recorded, whichever of
  `cacheApi` and `streaming` the page runs in later. A page in
  `WebStorageMode.none` stores nothing and deletes nothing: its records live
  in memory and name no stored bytes. A failed delete of a recorded OPFS file
  (an OPFS `SecurityError`, a page without OPFS) now throws and keeps the
  record, so the uninstall can be called again. A record 2.8 wrote has no
  location: its bytes are searched for, as before, and when the page has no
  OPFS, OPFS refuses access (`SecurityError`) or the file is not there, the
  uninstall goes on without an error.
- **Leases hold in their own tab only.** A `ModelLease`, and the hold of an
  `openModel` or `openDecisionModel` model, lives in the tab's memory and
  takes no Web Lock: an uninstall in another tab is not refused by it.
- **An install of a new source under an installed name** frees the old bytes
  first, in any storage mode; when the new download then fails, the name is
  left uninstalled. A streaming install of a new source downloads it instead
  of reusing the old file.
- **Install and uninstall from one tab at a time** (see
  [Troubleshooting](https://flutteredge.ai/docs/troubleshooting#web)). Without
  `navigator.locks` (an older browser, or a page not served over HTTPS) core
  prints a warning at each `initialize()`, and the start clean-up below is off.
- **At start**, core deletes the entries of its Cache API cache that no record
  keeps and that were stored more than an hour ago. An entry an earlier
  release stored carries no time of its own: it is kept when this tab sees no
  metadata for it, or metadata younger than an hour, so an entry with neither
  stays until an uninstall or a replacement of its model deletes it.

### A chat reports the media its session takes

**`InferenceChat.supportImage`, `supportAudio` and `supportsImages` report
what the chat's session takes**, not only what the chat was opened with. A
chat opened with `supportImage: true` on a `.litertlm` model loaded without
its vision encoder (or from a bundle that has none) now reads `false`; a
MediaPipe web chat reads the model's own flags, which are what its session
goes by, even when it was opened with `false`. Code that shows an image or
audio control from these flags shows it only where a message with that
medium is taken; code that needs what it asked for should keep its own copy.

**Engine authors:** the image and audio support your `resolveChatRequest`
returns are what the chat reports and what its session is opened with. Core's
legacy `createChat` now calls it too, with its own arguments, and reads only
those two fields from it; a request it refuses throws from `createChat` as
from `openChat`. An engine that overrides `createChat` sets the
chat's flags itself and should apply the same rule.

### `addQueryChunk`'s `prefix` no longer pins a message

`InferenceChat.addQueryChunk(message, noTool, prefix)`'s `prefix` is
deprecated and does nothing: a message queued with it is an ordinary message,
kept at its position, counted, trimmed and replayed in order. Context that
must outlive a trim goes in `openChat`'s `systemInstruction`:

```dart
// Before: pinned ahead of the history.
await chat.addQueryChunk(Message(text: rules, isUser: true), false, true);

// 2.9.0
final chat = await model.openChat(systemInstruction: rules);
```

### `InferenceChat` counts more and reports its context window

- **The chat counts the user's text and every image**, and checks before a
  turn: when the count plus the message about to be queued reaches
  `maxTokens - tokenBuffer`, it drops its oldest whole exchanges and rebuilds
  the session before the message is sent. A chat therefore trims earlier than
  in 2.8. Audio stays uncounted.
- **`chat.contextWindow`** (experimental) says which messages of `fullHistory`
  the model still holds: `start`, `messages` (`history[start..]`) and
  `forgotten`; `start` is null when the engine cannot say (llama; built-in AI
  on the web after the browser reported a context overflow).
  `contextWindowChanges` sends a snapshot after each trim, reset and
  `clearHistory`. To restore a window after a restart, save `history` and
  `start` (for instance with `MessageTranscriptCodec`), open the chat with the
  same `systemInstruction` and tools, and call
  `clearHistory(replayHistory: history.sublist(start ?? 0))`.
- **Engine authors:** an engine that knows its own start reports it through
  `ChatTurnHooks.contextWindowStart`; a value outside `0..history.length` is
  read as unknown.

### Gemma 4 tools off `.litertlm` use the JSON format

Gemma 4 uses the runtime's own tool calls on `.litertlm` only. On a MediaPipe
`.task`, with no file type, and on ONNX, a Gemma 4 chat with tools now sends
the JSON tools prompt and parses JSON calls (on `.task` the tools reached
nothing before); on `.bin` the tools reach nothing, and a chat with tools says so
once.

**Breaking for direct callers:** `InferenceChat` (whose `fileType` defaults to
`.task`), `FunctionCallParser.usesSdkPassthrough` and
`FunctionCallParser.runtimeInjectsToolDeclarations` with `ModelType.gemma4`
and no file type now use the JSON format, and `FunctionCallParser.parse` /
`parseAll` parse JSON calls for it. Pass `fileType: ModelFileType.litertlm`
for the runtime's tools.

### `BackendInitException` is core's

`BackendInitException` and `BackendInitAttemptFailure` move from
`flutter_edge_ai_litertlm` to core (`package:flutter_edge_ai/flutter_edge_ai.dart`,
and so `engine.dart`). `flutter_edge_ai_litertlm` 1.24.0 re-exports them, so
an app that imports only it keeps naming and catching them, and importing
both packages is not ambiguous. When every backend fails, the message now says
"every backend failed" (was "all FFI backends failed"): match on the type, not
the text.

**Engine authors:** `initializeWithBackendFallback<T>` (`engine.dart`) is the
backend fallback loop: it tries the backends in order, shuts a failed client
down before the next, prints one warning per failure and throws a
`BackendInitException` with every attempt when all fail. Use it instead of an
exception of your own.

### Embedding backends decide whether a file needs a tokenizer

**Engine authors:** `EmbeddingBackendProvider.needsTokenizerFile(spec)` is new.
When an app installs an embedder file that is not a `.litertlm` or `.gguf`
container without a tokenizer, core asks the backend that would load it,
before anything downloads: `false` installs the one file, `true` refuses the
install, naming the backend. The default keeps the old rule (only those
containers carry their tokenizer). To load such a file, claim the spec in
`canHandle` and answer `false` here, deciding by the install file name
(`spec.files.first.filename`), since a restored spec's source is the installed
file. Such a spec is `isSelfContained`. A pass whose runtime has its own
isolate may ask to run on the calling isolate:
`EmbeddingPassDescriptor.host: EmbeddingPassHost.callingIsolate`.

### Nullable maxInputTokens on embedder variants

**`EmbedderVariant.maxInputTokens` is `int?`.** An image-only embedder has no
token bound, and its catalog variant may say so with null instead of a
number. Code
that reads it from a variant must handle null (`variant.maxInputTokens ?? …`).
A class that extends `EmbedderVariant` and declares `int get maxInputTokens`
keeps compiling: returning `int` still overrides it. The loaded model's limit,
`EmbeddingModel.maxInputTokens`, was already `int?` and is unchanged.

**Rolling back.** An embedder installed without a tokenizer file (a file that
is not a `.litertlm` or `.gguf` container, which the backend that loads it
reads without one) is stored as identity schema 3, which 2.8 does not read:
after a downgrade no embedder is active until it is installed again.
`EmbeddingModelSpec.isSelfContained` is true for such a spec as well, not only
for a container: it means "no tokenizer file".

### Hugging Face: a backend hint, and speech repos

- **`installModel(...).fromHuggingFace(repo, preferredBackend:)`** passes the
  backend to the resolver, so a repo with one variant per backend installs
  that backend's: the `.litertlm` resolver installs a variant that lists it
  (else keeps its own choice and says so in `install.notes`), and the ONNX
  resolver (`flutter_edge_ai_onnx` 0.10.2) the folder built for it. Load with
  `getActiveModel(defaults: install.runtime)`, whose `preferredBackend` is what
  the resolver says it installed. Left null, nothing changes. Passing it with
  `file:` throws `ArgumentError`.
- **`installStt().fromHuggingFace(repo)` and `installTts().fromHuggingFace(repo)`**
  install a speech catalog repo's variant (`flutter_edge_ai_speech` 0.7.4):
  the first build that runs here, the f32 one for the catalog's models, as
  `fromCatalog` of it would. Install an i8 or NPU build with `fromCatalog`, and
  a repo outside the catalog with `fromNetwork` as before. Not on the web.

## flutter_edge_ai 2.8.0: streaming speech members

`SpeechRecognizer` gains `streaming`, `transcribeStream` and `flush`;
`SpeechSynthesizer` gains `supportsStreaming`, `synthesizeStream` and
`openTextStream`. Each has a default body that reports "cannot stream", so a
class that `extends` either one compiles unchanged and callers see the
non-streaming answer (`streaming` null, `supportsStreaming` false; the streams
end with an `UnsupportedError`, `openTextStream` throws one, `flush` fails with
a `StateError`). A class that `implements` either one must add its three
members: return those defaults, or extend the class instead. Apps that
only call `installStt`/`installTts` and their models change nothing;
`flutter_edge_ai_speech` 0.7.0 implements the streaming members for Parakeet CTC
and needs core 2.8.0, and `flutter_edge_ai_litertlm` 1.22.1 is the first adapter
that resolves with it.

## flutter_edge_ai_litertlm 1.22.0 and litertlm_dart 0.20.0: one web shim line

**Web: one shim line replaces three.** `flutter_edge_ai_litertlm` 1.22.0 (on `litertlm_dart` 0.20.0, LiteRT-LM 0.20.0) reads `@litert-lm/core` from `window.litertLm`, the whole module, instead of `window.Engine` and `window.EmbeddingEngine`. The backend ids it sends now come from the module's own `Backend` enum, because 0.20.0 renumbered them. In `web/index.html`, inside the `litertLmReady` module script, replace
```js
window.Engine = m.Engine;
window.EmbeddingEngine = m.EmbeddingEngine;
return m.Engine;
```
with
```js
window.litertLm = m;
return m;
```
and import `@litert-lm/core@0.20.0`. A 0.19.0 page with the new line still runs, with a one-time version note. A page without the line is refused at create, quoting the line to add: a language model with a `StateError`, an EmbeddingGemma 2 embedder with an `EmbeddingLoadException`. Later releases that use more of the module need no further page edit.

**macOS: no companion libraries.** `libLiteRtLm` now carries the tool-call constraints (LLGuidance) and the Metal accelerator itself, so nothing is staged next to it. A `macos/Podfile` with the `[flutter_gemma] Setup LiteRT-LM macOS` block that runs the stager keeps building: the stager is now a no-op that says the block can be removed. An older inline block of the same name, which copies `libGemmaModelConstraintProvider.dylib` itself, fails the build: delete that build phase from the Podfile's `post_install` and from the Runner target. Apps still target macOS 14.0.

**`user_defines`:** an NPU define under the old `flutter_edge_ai_litertlm:` key now fails the build; put it under `hooks: user_defines: litertlm_dart:`.

## flutter_edge_ai_litertlm 1.21.1: web on `@litert-lm/core` 0.19.0

`.litertlm` models on the web now run on `@litert-lm/core` 0.19.0. Native
apps change nothing.

- **Import 0.19.0 in `web/index.html`.** 0.18.0 fails the engine create
  with "Unsupported backend: 2", and the error names the page's version when
  the page fetched `@litert-lm/core` by a versioned URL
  (`@litert-lm/core@X.Y.Z`); a copy hosted under a URL without its version
  is not recognised. Change the version in the handshake's import:

  ```
  const m = await import('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.19.0/+esm');
  ```
- **Gemma 4 E2B on the web is `LiteRtLmModels.gemma4E2bIt.webGpu`.** The
  catalog no longer offers `gemma4E2bIt.web` or `gemma4E4bIt.web` (the
  `-web.litertlm` exports) on the web. An app that installed one of them
  keeps loading it. On 0.19.0 the E2B one answers a tool result with an
  empty reply; the E4B one is not measured there. The new E2B build is
  2.34 GB, more than the 2 GiB a `WebStorageMode.cacheApi` install holds.
  The storage mode is read once per page load (a second `initialize` with
  another mode only logs a warning), so the move takes two runs:
  1. In a run that still initializes with the storage mode the old file was
     installed under (`cacheApi` unless the app chose another), uninstall it:

     ```
     await FlutterEdgeAi.uninstallModel('gemma-4-E2B-it-web.litertlm');
     // or 'gemma-4-E4B-it-web.litertlm'
     ```

     What an uninstall under `streaming` removes of a file installed under
     `cacheApi` is not measured: uninstall first.
  2. In the next run (after a reload), initialize with
     `webStorageMode: WebStorageMode.streaming`.
  3. Install the new build:

     ```
     await FlutterEdgeAi.installModelFromCatalog(
       LiteRtLmModels.gemma4E2bIt.webGpu,
     ).install();
     ```
- **`maxTokens` reaches the web runtime.** The default context is 1024
  tokens, as on native. Before, the web arm did not send it, and the runtime
  used the model's own context. A prompt longer than 1024 tokens needs a
  larger `maxTokens`.
- **`maxNumImages` counts a whole conversation on the web** (natively, one
  message), 1 when unset. An image past it is refused with an
  `UnsupportedError` before it is sent. To send more images in one chat,
  pass a larger `maxNumImages` to `getActiveModel`.

## flutter_edge_ai 2.7.0: Hugging Face resolvers per role

- A `HuggingFaceResolver` implementation adds the role it serves:
  `@override ModelManagementType get type => ModelManagementType.inference;`
  for a language-model resolver (`embedding`, `stt` or `tts` for the others).
  `initialize` throws `StateError` for a provider whose
  `HuggingFaceResolverSource` resolver serves another role than the list it
  is passed in.
- `ResolvedHfModel.modelType` is `family`, a `ModelFamily` (`ModelType`,
  `SttModelType` or `TtsModelType`). A resolver passes `family:`; an app that
  read the language-model family casts it:
  `r.family as ModelType? ?? ModelType.general`. The installer of
  `installModel` throws `StateError` for a family that is not a `ModelType`.
- `resolveHuggingFace` takes `type:` (default `inference`); apps that call it
  for a language model change nothing.
- `getActiveEmbedder`'s `supportImage` and `supportAudio` are `bool?`: an
  omitted argument takes the `defaults:` value, then `false` as before. A
  subclass of `EmbedderVariant`, `SttVariant` or `TtsVariant` inherits a
  `runtimeDefaults` it may override.
- A language-model directory install (`installModel(...).fromHuggingFace`)
  checks each member's size when the resolver gives one, as catalog and
  embedder installs do, and then also refuses to write over the files of the
  active model: close and `uninstallModel` the active model before installing
  another revision into the same directory. The ONNX resolver gives no sizes
  yet, so its installs are unchanged. (From 2.9.0, with install
  storage v2, such an install replaces the active model instead; see
  [An install replaces the active model of its slot](#an-install-replaces-the-active-model-of-its-slot).)

## flutter_edge_ai_litertlm 1.21.0: the LiteRT-LM runtime is `litertlm_dart`

```
dependencies:
  flutter_edge_ai_litertlm: ^1.21.0
```

The native library, its build hook and the Dart runtime under the engine moved
to a new pure-Dart package, `litertlm_dart`, which `flutter_edge_ai_litertlm`
depends on.

- **NPU flags move to the `litertlm_dart:` key.** `qualcomm_npu`,
  `google_tensor_npu` and the Qualcomm `qualcomm_npu_maven_url` /
  `qualcomm_npu_aar` / `qualcomm_npu_qairt_zip` settings now go under
  `hooks: user_defines: litertlm_dart:` (the workspace root's pubspec, if the
  app is a workspace member):

  ```
  hooks:
    user_defines:
      litertlm_dart:
        qualcomm_npu: true
  ```

  1.21.0 still reads them under `flutter_edge_ai_litertlm:` and prints a
  warning naming each one; a key set under both takes the `litertlm_dart:`
  value. The old key is to be dropped with the next upstream LiteRT-LM version.
- **The native cache moved.** The hook caches each release in its own
  directory, `litertlm_dart/native/<release tag>/<platform>` (`native-v0.19.1-c`
  for 1.21.0) under
  `~/Library/Caches` (macOS), `~/.cache` (Linux) or `%LOCALAPPDATA%` (Windows).
  To force a fresh download, delete `litertlm_dart/native` there and run
  `flutter clean`. The macOS Podfile `post_install` block still reads
  `~/Library/Caches/flutter_gemma/native/macos_arm64`, which the hook keeps
  filled; keep the block as it is.
- **`flutter_edge_ai_speech` 0.6.2 needs `flutter_edge_ai_litertlm` 1.21.0.**
  An older `flutter_edge_ai_litertlm` beside `litertlm_dart` would bundle
  `libLiteRtLm` a second time.

## flutter_edge_ai 2.6.0

### Typed responses

`openSession` and `openChat` now take `responseFormat:`. `createSession` and
`createChat` do not: move a conversation that needs constrained JSON to
`openSession` / `openChat`, keep the returned session/chat, and close it
yourself. Check the loaded model with `structuredOutputSupport` and
`refusalFor(format)` first; support depends on the engine, platform and active
backend.

A refused format throws `ResponseFormatUnsupportedException`. If a structured
generation's text closes normally but its `TurnEnd` is `outputLimit`,
`contextLimit`, `stopped` or `closed`, `IncompleteStructuredOutputException`
carries that end and `partialText`; a refused input that never fit the context
fails with `ContextLimitException` instead. A normally ended reply that is not
exactly one JSON value matching the schema throws
`NonConformingStructuredOutputException`. On an incremental engine the text
chunks arrive before the final validation error;
`StructuredOutputSupport.delivery == StructuredDelivery.buffered` means one
complete chunk. Formats cannot be combined with tools or
`enableThinking: true`.

### Open sessions and chats

`createSession`, `createChat`, `session` and `chat` are deprecated and will be
removed in 3.0.0. Keep the handle returned by `openSession` or `openChat`, and
close it when done.

Before:

```dart
final model = await FlutterEdgeAi.getActiveModel();
final session = await model.createSession();
await session.addQueryChunk(Message(text: prompt, isUser: true));
final reply = await session.getResponse();
// A later createSession() closed this session implicitly.
```

After:

```dart
final model = await FlutterEdgeAi.getActiveModel();
final session = await model.openSession();
try {
  await session.addQueryChunk(Message(text: prompt, isUser: true));
  final reply = await session.getResponse();
} finally {
  await session.close();
}
```

For a chat, make the same ownership explicit:

```dart
final chat = await model.openChat();
try {
  await chat.addQueryChunk(Message(text: prompt, isUser: true));
  final reply = await chat.generateChatResponse();
} finally {
  await chat.close();
}
```

The behavior differs intentionally: `createSession` closed the previous
singleton session, while `openSession` does not close any prior session. Every
open session remains live and counts against `maxConcurrentSessions` until it
or its model is closed. Do not rename a per-turn `createSession` call to
`openSession` without retaining and closing the returned handle; that leaks one
session per turn and eventually reaches the concurrency cap (or exhausts
memory). The same ownership rule applies to `openChat`.

### `implements InferenceModel`

> 2.9.0 supersedes this: `InferenceModel` is an `abstract base class`, so
> `implements` no longer compiles; extend it and implement `closeModel()`. See
> [Core owns close, for engines and fakes](#core-owns-close-for-engines-and-fakes).

A class that `implements InferenceModel` declares two new members,
`readDecisionSection` and `openOptionScorer`: fail both with
`DeciderUnsupportedException`. A class that `extends InferenceModel` inherits
defaults that do. An engine that mixed in `OptionScoringModel`, which is
removed, drops the mixin and keeps its two overrides.

A class that `implements InferenceModel` also declares four new members, all in
`package:flutter_edge_ai/engine.dart`: `openEngineSession(SessionRequest)` (fail
it with `UnsupportedError` if the class opens no independent sessions),
`resolveChatRequest(ChatRequest)`,
`createChatTurnHooks(ResolvedChatRequest)` (return `ChatTurnHooks()` for core
behavior), and `engineSessions`. `openEngineSession` serves both `openSession`
and every initial or rebuilt `openChat` session. `resolveChatRequest` fills only
unset values, preserves caller-set values, and must carry `responseFormat`
unchanged. `engineSessions` returns the legacy session plus every still-open
independent engine session. A class that `extends InferenceModel` inherits
core's defaults. Move overrides of `openSession`, `openChat`, and `sessions` to
those SPI members.

For typed responses it also declares `structuredOutputSupport` and
`refusalFor(ResponseFormat)`, which core implements once for every class that
`extends InferenceModel`, and the engine SPI behind them,
`engineStructuredOutputSupport` and `engineRefusalFor(JsonSchemaResponseFormat)`;
its `openSession` and `openChat` take `ResponseFormat? responseFormat`. Such a
class gets none of core's format checks, so it should refuse every format:
`StructuredOutputSupport.none(reason)`, and from `refusalFor` a
`ResponseFormatUnsupportedException`, which `openSession` and `openChat`
throw when a format is passed.

### `implements InferenceModelSession`

> 2.9.0 supersedes this: `InferenceModelSession` is an `abstract base class`,
> so `implements` no longer compiles; extend it and implement `closeSession()`.
> See [Core owns close, for engines and fakes](#core-owns-close-for-engines-and-fakes).

A class that `implements InferenceModelSession` declares `startTurn()`,
returning an `EngineTurn` (from `package:flutter_edge_ai/engine.dart`):
`EngineTurn(text: getResponseAsync(), end: null)` when it cannot say how a
turn ended, and `validateMessage(Message message)`, empty when the session
takes every message. A class that `extends InferenceModelSession` inherits
both.

### Chat turns

`InferenceChat.generateChatResponse` and `generateChatResponseAsync` are
`@nonVirtual`: a subclass that overrides them, an app's test fake among
them, gets an `invalid_override_of_non_virtual_member` warning. Script the
turns through `InferenceChat(turnHooks:)` instead, with a `ChatTurnHooks`
subclass whose `responses` returns the turn's stream, and give a chat built
with `sessionCreator: null` a session (`chat.session = …`), which the hooks
receive.

### A failed chat turn commits nothing

When the engine fails a turn of an `InferenceChat` (its text ends with an
error), the messages staged for that turn, and any tool call the turn had
committed, are taken back out of `fullHistory` before the error reaches the
caller; up to 2.5.x they stayed. `generateChatResponseWithTools` then answers
no tool call of that turn. Both hold for core's turns; an engine that runs
its turns through `ChatTurnHooks.responses` (llama) keeps its own history
and its committed calls are answered as before. A stop or a cancelled
subscription is not a failure and keeps what was generated, except a stop
before any text: such a turn is taken back as well.

`ContextLimitException` has one precise meaning: the input did not fit what
remained of the context window, so neither the input nor a reply was committed.
Its `EngineTurn.end` is `TurnEnd.contextLimit`; resend a shorter input or start
the chat over. A turn may also end cleanly with `TurnEnd.contextLimit` when
generation fills the context during decoding. That case has no stream error and
keeps its input and partial reply. With a `responseFormat`, the clean cut is
reported as
`IncompleteStructuredOutputException(end: TurnEnd.contextLimit, partialText: ...)`.

The engine session must mirror the same take-back. After any error on a turn's
text, restore its context to before the turn, or make the session unusable if it
cannot be restored. Do the same for a stopped turn that emitted no non-empty
text. A stop after text, `outputLimit`, and a decode that reaches `contextLimit`
keep the partial exchange; a refused input fails with `ContextLimitException`
plus `TurnEnd.contextLimit` and commits nothing.

## flutter_edge_ai 2.5.x: engines that keep core below 2.6.0

> These versions require `flutter_edge_ai` `<2.6.0`, so `flutter pub upgrade` keeps
> core on 2.5.x until each engine moves to its next line:
> `flutter_edge_ai_litertlm` 1.19.2 · `flutter_edge_ai_mediapipe` 1.2.6 ·
> `flutter_edge_ai_builtin_ai` 0.3.8 · `flutter_edge_ai_onnx` 0.8.0 ·
> `flutter_edge_ai_llama` 0.0.6 · `flutter_edge_ai_speech` 0.5.14 (also
> `flutter_edge_ai_litertlm` `<1.20.0`) · `genkit_flutter_edge_ai` 0.11.0+.
> App code does not change.

## flutter_edge_ai 2.5.0: several open models, removed and deprecated members, embedding providers

### Removed members

| Removed | Use |
|---|---|
| `EmbeddingModel.generateEmbedding(t)` | `embed(EmbeddingInput.text(t), taskType: TaskType.retrievalQuery)` |
| `EmbeddingModel.generateEmbeddings(ts)` | `embedAll([for (final t in ts) EmbeddingInput.text(t)], taskType: TaskType.retrievalQuery)` |
| `EmbeddingModel.getDimension()` | `dimension` |
| `InferenceModelSpec.fromLegacyUrl(name:, modelUrl:, loraUrl:)` | `InferenceModelSpec(name: …, modelSource: …, loraSource: …, modelType: …)` |

The removed embedding methods embedded as `TaskType.retrievalQuery` unless given
a `taskType:`; pass the same task to keep their vectors.
`genkit_flutter_edge_ai` 0.9.0 and older call `generateEmbeddings` and do not
compile against 2.5.0: upgrade it to 0.9.1 or later. For `fromLegacyUrl`, use
the `ModelSource` that matches the URL: `ModelSource.network(url)` for
`http(s)://`, `ModelSource.asset(path)` for `asset://` or a bare path,
`ModelSource.bundled(name)` for `native://`, `ModelSource.file(path)` for
`file://`. The factory defaulted to `modelType: ModelType.general`.

### `FlutterEdgeAiPlugin.createModel` is deprecated

`FlutterEdgeAiPlugin.instance.createModel(modelType:, fileType:, …)` is
deprecated and removed in 3.0.0. On Android, iOS and desktop it ignored
`modelType` and `fileType` and returned the active model, which is what
`FlutterEdgeAi.getActiveModel()` returns. The two ways to get a model are on
`FlutterEdgeAi`:

| Before | After |
|---|---|
| `FlutterEdgeAiPlugin.instance.createModel(modelType: …, maxTokens: …)` | `FlutterEdgeAi.getActiveModel(maxTokens: …)` |
| several models through `src/` imports | `FlutterEdgeAi.openModel(spec, …)` on a spec from `install(activate: false)`, with `LiteRtLmEngine` (`flutter_edge_ai_litertlm` 1.16.0) |

### Embedding providers: `.gguf` without a tokenizer, accelerators

Embedding specs accept `.gguf` without a separate tokenizer. For an opaque URL,
use `modelFromNetwork(url, filename: 'model.gguf')`. Old `.gguf` plus tokenizer
specs are now refused during installation and stored-identity restoration; no
published backend produced those pairs. Other model/tokenizer pairs and existing
`.litertlm` identity schemas keep their behavior. No GGUF embedding backend ships
yet; a separate engine package is required to execute these files.

Follow-on: `flutter_edge_ai_llama` 0.0.3 adds the opt-in
`LlamaEmbeddingBackend` for native EmbeddingGemma 2 GGUF text embeddings using
the core 2.5.0 embedding SPI and llamadart 0.15.1. Register it through
`FlutterEdgeAi.initialize(embeddingBackends:)` and install the GGUF alone.
Keep a separate RAG vector profile from LiteRT; matching dimensions are not
vector compatibility. `flutter_edge_ai_embeddings` remains tokenizer-only.
The statement above describes availability at the core 2.5.0 release.

Engine authors declare explicit accelerator capabilities through
`EmbeddingBackendProvider.honouredBackends(spec)`; core computes cache identity.
Automatic requests reuse only a non-NPU embedder for the same installed model
and media; explicit NPU requests always retain a separate key. Repeated explicit
CPU/GPU requests reuse their originating model, including a fallback, until a
rebuild is needed or the model is closed. A fallback warning is printed once per
new load, including reporting-provider NPU fallbacks. GPU-capable
providers must report the loaded accelerator in `EmbeddingPassInfo.activeBackend`.
Existing providers using the default capability set retain descriptor fallback,
including the fixed WebGPU-only LiteRT-LM path.

`maxInputTokens` is the effective limit accepted by the loaded pass, including
context and single-pass batch limits, task prefixes and special tokens. A null
limit means unknown, not unlimited. GGUF's configured 1024-token context and
micro-batch can be smaller than a model file's theoretical limit; advertising
that larger limit would let RAG choose chunks the runtime cannot execute.
Existing providers' numeric limits do not change. Inputs are never truncated.

## flutter_edge_ai 2.4.1 / flutter_edge_ai_litertlm 1.15.0: `npu` on a generic bundle runs on the GPU or the CPU

```yaml
dependencies:
  flutter_edge_ai: ^2.4.1
  flutter_edge_ai_litertlm: ^1.15.0
```

Only apps that pass `PreferredBackend.npu` with a generic `.litertlm` — one
compiled for no NPU: no `tf_lite_aux` section and no `LiteRtStamp` on its text
model — need to act. Where 1.14.0 tried such a bundle on the NPU, LiteRT ran it
on the CPU while `activeBackend` said `npu`. 1.15.0 never tries the NPU for it
([Where a model runs](https://pub.dev/packages/flutter_edge_ai_litertlm#where-a-model-runs)):

- `npu` falls back to the GPU, then the CPU: the log says why, and
  `activeBackend` names the backend that ran.
- With `LiteRtLmEngine(backendFallback: false)` the load is refused with a
  `LiteRtLmBundleException` (`wrongBackend`). Ask for `gpu` or `cpu`, or
  install the bundle compiled for your device's NPU.

A `.litertlm` the reader cannot read keeps the old rules.

Google Tensor G5/G6 bundles run on the NPU of a Pixel with that Tensor
generation and Android 16 or later (not a `BP2A` build). It is opt-in, as
Qualcomm's is: `google_tensor_npu: true` in the same `user_defines` block.
Without it such a bundle fails with a `BackendInitException` that says how to
enable it.

## `flutter_edge_ai_agent` 0.4.0: `schedule_notification` is opt-in

```yaml
dependencies:
  flutter_edge_ai_agent: ^0.4.0
```

`NativeIntentExecutor()` no longer schedules notifications: the intent returns
an error until the app passes `NotificationIntentSettings`. Before, it
scheduled whether or not the app had called `initialize`, and without it the
app crashed: on macOS when the intent scheduled, on Android when the reminder
fired with no small icon. An app that uses the intent:

1. calls `FlutterLocalNotificationsPlugin().initialize(...)` once at startup,
   with its own callbacks, its default icon and settings for every platform it
   builds for (`initialize` throws without them) — the agent never does;
2. passes `NativeIntentExecutor(notifications: const NotificationIntentSettings())`;
3. on Android, declares `SCHEDULE_EXACT_ALARM` and, on Android 14 and newer,
   asks for it with `requestExactAlarmsPermission()`, or passes
   `androidExactAlarm: false` for an inexact reminder.

The intent checks the permissions and refuses instead of asking for them, and
it no longer loads the time zone database, which reset the app's `tz.local`
to UTC. A `schedule_notification` entry in `handlers:` still replaces the
built-in intent, but not together with `notifications:`.

Every `schedule_notification` call, an app's own handler included, is now
refused before it runs when its date is partial (a `day` without `year` and
`month`) or does not exist (February 31). Without a date, a time that has
passed today moves to tomorrow at the same wall-clock time, across a clock
change too. The mail and SMS intents write a space as `%20` instead of `+`.
See [Agent → Setup](https://flutteredge.ai/docs/agent#setup).

## flutter_edge_ai 2.4.0 / flutter_edge_ai_litertlm 1.14.0: backends follow the model file

> Upgrade these together: `flutter_edge_ai` 2.4.0, `flutter_edge_ai_litertlm`
> 1.14.0, `flutter_edge_ai_agent` 0.3.0 and `genkit_flutter_edge_ai` 0.10.0.
> litertlm 1.13.x and genkit 0.9.x compile against core 2.4.0 but ignore
> `multimodalOrder`, `activeVisionBackend` / `activeAudioBackend` and tool call
> ids. The other packages are unchanged.

```yaml
dependencies:
  flutter_edge_ai: ^2.4.0
  flutter_edge_ai_litertlm: ^1.14.0
  flutter_edge_ai_agent: ^0.3.0       # if you use it
  genkit_flutter_edge_ai: ^0.10.0     # if you use it
```

### `implements InferenceModel`

A class that `implements InferenceModel` declares three new members:
`createDecider` (fail it with `DeciderUnsupportedException`), and the getters
`activeVisionBackend` and `activeAudioBackend` (null when the model has no such
encoder or the engine does not say). A class that `extends InferenceModel`
inherits all three.

### Where a `.litertlm` runs

Before it creates an engine, litertlm 1.14.0 reads the bundle's header and
decides from it
([Where a model runs](https://pub.dev/packages/flutter_edge_ai_litertlm#where-a-model-runs)).
What can change for an existing app:

- A bundle compiled for an NPU (e.g. `…_qualcomm_sm8750.litertlm`) with no
  `preferredBackend` now runs on the NPU. With `PreferredBackend.gpu` or `cpu`
  it is refused with a `LiteRtLmBundleException` (`wrongBackend`); on a device
  whose NPU cannot be reached it fails with a `BackendInitException` that names
  the cause. It is never tried on the GPU or the CPU. A generic bundle with
  `npu` still falls back to GPU, then CPU.
- An encoder you leave unset runs where its section says, reported in
  `activeVisionBackend` / `activeAudioBackend`: Gemma 4 vision and audio on the
  CPU, Gemma 3n vision on the GPU and its audio on the CPU.
- `preferredAudioBackend: PreferredBackend.gpu` on Gemma 4 or Gemma 3n is
  refused with a `LiteRtLmBundleException` (`wrongBackend`): their audio
  encoders declare `backend_constraint` cpu. Remove it.
- `preferredVisionBackend: PreferredBackend.cpu` on Gemma 3n is refused the
  same way: its vision encoder declares gpu only. Remove it.
- An encoder backend left unset and an explicit `PreferredBackend.cpu` are
  different requests now: switching between them reloads the model.
- A download that stopped early is refused before any engine
  (`LiteRtLmBundleException`, `incomplete`): install the file again.

New and optional: `LiteRtLmEngine(backendFallback: false)` makes one attempt
and fails with LiteRT-LM's own reason, and `readLiteRtLmBundleInfo(path)` shows
what the engine reads.

### Gemma 4 gets its audio after the text

litertlm 1.14.0 sends a Gemma 4 message's images, then its text, then its audio
(`MultimodalOrder.imagesTextAudio`, the order of the model card); every other
model keeps images, audio, text. Pass
`getActiveModel(multimodalOrder: MultimodalOrder.imagesAudioText)` to keep the
old order.

### `flutter_edge_ai_agent` 0.3.0

`EmptyAnswerRetryEvent` is a new `AgentEvent`, so an exhaustive `switch` over
`AgentEvent` needs a case for it: the loop emits it when it asks again after an
empty answer that followed `loadSkill` (`emptyAfterSkillRetries`, default 1).
A turn that stays empty ends with `EmptyAnswerEvent`, a `DoneEvent`.

### `genkit_flutter_edge_ai` 0.10.0

Requires `flutter_edge_ai` ^2.4.0. Tool `ref`s travel as call ids both ways: a
tool request's `ref` is the call's id (`call_0`, `call_1`, … when it has none),
and a tool response's `ref` becomes the `toolCallId` of the message it is sent
back as.

## flutter_edge_ai 2.3.0: the embedding API, EmbeddingGemma 2, RAG 1.1

> **Upgrade every flutter_edge_ai package together** (`flutter pub upgrade`,
> not `flutter pub upgrade flutter_edge_ai`). Minimum versions with core
> 2.3.0: `flutter_edge_ai_litertlm` 1.13.0 · `flutter_edge_ai_embeddings`
> 2.3.0 · `flutter_edge_ai_onnx` 0.5.8 · `flutter_edge_ai_mediapipe` 1.2.2 ·
> `flutter_edge_ai_builtin_ai` 0.3.5 · `flutter_edge_ai_speech` 0.5.6 ·
> `flutter_edge_ai_agent` 0.2.9 · `flutter_edge_ai_rag` 1.1.0 ·
> `flutter_edge_ai_sqlite` 2.1.0 · `flutter_edge_ai_qdrant` 2.1.0. An older
> one fails to compile inside that package. `genkit_flutter_edge_ai` 0.9.0
> still compiles; 0.9.1 calls the new API and re-resolves a closed embedder.
> `flutter_edge_ai_diagnostics` and `genkit_hybrid` are unaffected.

```yaml
dependencies:
  flutter_edge_ai: ^2.3.0
  flutter_edge_ai_litertlm: ^1.13.0
  flutter_edge_ai_embeddings: ^2.3.0 # EmbeddingGemma 1 and other two-file models
  flutter_edge_ai_rag: ^1.1.0
  flutter_edge_ai_sqlite: ^2.1.0     # or flutter_edge_ai_qdrant: ^2.1.0
```

### Embeddings

`EmbeddingModel` takes an `EmbeddingInput` and a required `TaskType`. The three
old methods stayed as deprecated forwarders until 2.5.0 removed them.

| Before (2.2) | After (2.3) |
|---|---|
| `generateEmbedding(t)` | `embed(EmbeddingInput.text(t), taskType: TaskType.retrievalQuery)`. The task is required; `TaskType.none` embeds the text with no prefix. |
| `generateEmbeddings(ts)` | `embedAll([for (final t in ts) EmbeddingInput.text(t)], taskType: …)`; it also takes a `cancelToken:`. |
| `await m.getDimension()` | `m.dimension` |
| a closed model threw `StateError` synchronously | `EmbedderClosedException`; every embedding error arrives as a failed future. Catch `EmbeddingException` for all of them. |
| inputs longer than the model's sequence length were truncated without a word (EmbeddingGemma 1 `.tflite`, ONNX static graphs, LiteRT.js on web, SigLIP) | `EmbeddingInputTooLongException(maxInputTokens, actualTokens)`. Chunk your text below `model.maxInputTokens` — task prefix, BOS and EOS included. |
| `TaskType { retrievalQuery, retrievalDocument }` | seven values appended: `none`, `questionAnswering`, `factChecking`, `codeRetrieval`, `classification`, `clustering`, `sentenceSimilarity`. Add the cases or a default branch to exhaustive switches; the first two keep their index. |
| `getActiveEmbedder({preferredBackend})` | adds `supportImage` and `supportAudio`: declare media at load. Media sent to a model that did not declare them throws. |
| `FlutterEdgeAiPlugin.createEmbeddingModel(modelPath:, tokenizerPath:)` | the explicit paths are gone. Install the files with `installEmbedder().modelFromFile(…)` (and `tokenizerFromFile(…)` unless it is a `.litertlm`), then call `getActiveEmbedder()`. |
| `EmbeddingModelSpec(tokenizerSource:)` was required | `tokenizerSource` is null for a `.litertlm` embedder; check `spec.isSelfContained`. `spec.files` has one entry then. |
| `installEmbedder()` without a tokenizer always threw | a `.litertlm` installs alone; a tokenizer for a `.litertlm` is an `ArgumentError` before any download, and a model no registered backend can run on this platform is an `UnsupportedError` before any download. |

New and additive: `EmbeddingInput.image`/`.audio`, `EmbeddingModality`,
`EncodedMediaFormat`, `sniffEncodedMediaFormat`, `EmbeddingModel.modalities`,
`maxInputTokens` and the `EmbeddingException` family
(`EmbeddingLoadException`, `EmbeddingEngineException`, …).

Test fakes and mocks: `EmbeddingModel` is an `abstract base class` now. A fake
is `final class FakeEmbedder extends EmbeddingModel` (add `with CloseNotifier`
from `package:flutter_edge_ai/engine.dart` for close listeners) implementing
`dimension`, `isClosed`, `embed`, `addCloseListener` and `close`.
`implements EmbeddingModel`, and therefore a mockito or mocktail mock of it, no
longer compiles, and `isClosed` is no longer defaulted.

> 2.9.0 supersedes this close: a fake implements `closeModel()` instead of
> `close`, `isClosed` and `addCloseListener`, and `CloseNotifier` is deprecated.
> See [Core owns close, for engines and fakes](#core-owns-close-for-engines-and-fakes).

### EmbeddingGemma 2

`flutter_edge_ai_litertlm` 1.13.0 runs EmbeddingGemma 2 text: one `.litertlm`
file that carries its own tokenizer, so it installs without
`tokenizerFrom…()` and needs no `flutter_edge_ai_embeddings`. Natively
(Android, iOS, macOS, Linux, Windows) on CPU, at most 1024 input tokens — keep
chunks at 512 or fewer. litertlm 1.13.1 adds images (the 440m and 740m
bundles), audio (the 740m), the web on WebGPU (text and images; audio and
combined inputs from 1.13.2) and Qualcomm NPUs (per-SoC bundles, Android and
Linux arm64); 1.13.2 adds the Intel Panther Lake NPU on Windows. See
the [litertlm README](https://pub.dev/packages/flutter_edge_ai_litertlm) for
the install snippet and its disk and memory cost.

### Web: copy the new `litert_embeddings.js`

The LiteRT.js embedding bundle changed its API. Copy `web/litert_embeddings.js`
from `flutter_edge_ai_litertlm` 1.13.0 (with the three files next to it) into
your app's `web/`. A stale copy fails `getActiveEmbedder()` with an
`EmbeddingLoadException` that names the file. Web EmbeddingGemma 1 now gets
the same task prefix and the same token ids as native for every `TaskType`.
From litertlm 1.13.1 an EmbeddingGemma 2 `.litertlm` embedder runs on web too,
on WebGPU: add `window.EmbeddingEngine = m.EmbeddingEngine;` to the
`@litert-lm/core` script in `web/index.html` (see the litertlm README's web
setup).

### Imports: `flutter_edge_ai.dart` for apps, `engine.dart` for engines

Core's internals moved under `lib/src`, which is private. The public
libraries are `flutter_edge_ai.dart` (apps), `engine.dart` (engine and
tokenizer packages; it re-exports the app library), `engine_io.dart`,
`engine_web.dart` and `genai.dart`.

| Before | After |
|---|---|
| `package:flutter_edge_ai/core/…`, `/mobile/…`, `/web/…`, `/desktop/…`, `/flutter_edge_ai_interface.dart`, `/model_file_manager_interface.dart` | `package:flutter_edge_ai/flutter_edge_ai.dart`; engine packages `package:flutter_edge_ai/engine.dart` |
| `EmbeddingTokenizerRegistry`, `SkillExecutorRegistry`, `ForwardResult`, `EmbeddingOutputContract`, `EmbeddingTokenizer`, `TokenizedInput`, `EmbeddingTokenizerFactory`, `meanPoolAndNormalize` from the app library | from `package:flutter_edge_ai/engine.dart` |
| `ModelThinkingFilter` through `package:flutter_edge_ai/core/extensions.dart` | the app library |
| `EmbeddingForwardPass`, `ForwardPassDescriptor`, `EmbeddingForwardPassFactory`, `CommonEmbeddingModel.create`, `EmbeddingBackendProvider.createModel` | `EmbeddingPass`, `EmbeddingPassInfo`, `EmbeddingPassDescriptor<C>`, `TokenEmbeddingPass` (if you tokenize in Dart) and `EmbeddingBackendProvider.describe()`, which returns `EmbeddingPassDescriptor(engineTag:, factory:, config:, activeBackend:)`. Core builds, hosts and closes the model. |
| `CommonEmbeddingModel.inputSequenceLength`, `.outputDimension` | `EmbeddingModel.maxInputTokens`, `.dimension` |
| `class MyBackend implements EmbeddingBackendProvider` | `final class MyBackend extends EmbeddingBackendProvider` (an `abstract base class`) |
| `flutter_edge_ai_embeddings` re-exported core's seam types | it exports only `GemmaEmbeddingTokenizers`; import the seam types from `engine.dart`. A SigLIP input over 63 tokens throws instead of truncating. |
| onnx `OnnxEmbeddingForwardPass` | `OnnxEmbeddingPass` with `OnnxEmbeddingConfig`; it extends `TokenEmbeddingPass` |
| litertlm `WebEmbeddingModel` (`web_embedding_model.dart`) | removed: `FlutterEdgeAi.getActiveEmbedder()` |

### Removed deprecated members

| Removed | Use |
|---|---|
| `FlutterEdgeAi.initialize(enableWebCache:)` | `webStorageMode:` |
| `ModelFileManager.ensureModelReady(filename, url)` | `ensureModelReadyFromSpec(spec)` |
| `installModelFromAsset`, `installModelFromAssetWithProgress` | `FlutterEdgeAi.installModel(…).fromAsset(path)`, with `.withProgress(…)` |
| `setModelPath` | `FlutterEdgeAi.installModel(…).fromFile(path)` |
| `setLoraWeightsPath` | `FlutterEdgeAi.installModel(…).withLoraFromFile(path)` |
| `deleteLoraWeights` | install the model again without LoRA |
| `deleteCurrentModel` | `deleteModel(spec)` |
| `FunctionCallParser.isJsonStart`, `isJsonComplete` | `isFunctionCallStart`, `isFunctionCallComplete(buffer, modelType: …)` |
| `StopTokenFilter` | nothing: stop tokens have not reached the output since 0.14.0 |
| `FileSystemService.getTargetPath` | `getReadTargetPath` or `getWriteTargetPath` |
| `InferenceModelSpec.modelUrl`, `loraUrl` | `modelSource`, `loraSource` |
| `EmbeddingModelSpec.modelUrl`, `tokenizerUrl` | `modelSource`, `tokenizerSource` |
| `EmbeddingModelSpec.fromLegacyUrl` | `EmbeddingModelSpec(name: …, modelSource: ModelSource.network(url), tokenizerSource: ModelSource.network(tokenizerUrl))` |
| `MobileModelManager`/`WebModelManager.currentActiveModel`, `SmartDownloader.isHuggingFaceUrl` | these classes are internal now; read `FlutterEdgeAi.activeModelSpec` / `activeEmbedderSpec` |

`InferenceModelSpec.fromLegacyUrl` was deprecated here and removed in 2.5.0. Build
the spec with the `ModelSource` that matches the URL:
`ModelSource.network(url)` for `http(s)://`, `ModelSource.asset(path)` for
`asset://` or a bare path, `ModelSource.bundled(name)` for `native://`,
`ModelSource.file(path)` for `file://`. The factory defaulted to
`modelType: ModelType.general`; pass that to keep its behaviour.

### RAG: `flutter_edge_ai_rag` 1.1, `flutter_edge_ai_sqlite` and `flutter_edge_ai_qdrant` 2.1

A location now binds one embedding profile **and** one document modality
(`VectorStoreSpec.documents`: text, image or audio).

| rag 1.0 | rag 1.1 |
|---|---|
| `open(spec:, activeEmbedderProfileId: id)`, profile bound on the first text operation | `open(spec:, embedder: FlutterEdgeAiActiveEmbedder(profileId: id))` — or `.forActiveModel(namespace:)` — resolves the profile (loading the model) and binds the location at once: install the embedder before `open()` |
| `open(spec:, embeddingProfile: p)` for precomputed vectors | `openVectors(spec:, profile: p)` |
| `index.addText(id:, content: c)` | `index.add(id:, document: EmbeddingInput.text(c))` |
| `index.searchText(query: q)` | `index.search(query: EmbeddingInput.text(q))` |
| `index.embeddingProfile` could be null | never null; `index.documents` names the modality |
| `RagEmbedder { profile, embedDocument(String), embedQuery(String) }` | `{ resolveProfile(), modalities, embedDocument(EmbeddingInput), embedQuery(EmbeddingInput, documentModality:) }`: wrap strings in `EmbeddingInput.text`, return `{EmbeddingModality.text}` from `modalities` |
| a filter on an undeclared field was ignored | `ArgumentError`: declare every filtered field in `VectorStoreSpec.filterSchema` |
| `VectorStoreRepository` (`implements`) with `readEmbeddingProfile`/`bindEmbeddingProfile` | `abstract base class` (`extends`) with `readBinding()`/`bind(VectorStoreBinding)`; the [rag README](https://pub.dev/packages/flutter_edge_ai_rag) describes how a store persists the binding |
| `EmbeddingProfile` ids could contain control characters | U+0000–U+001F are refused, and `EmbeddingProfile` can no longer be implemented |

`flutter_edge_ai_rag` re-exports `EmbeddingInput`, `EmbeddingModality`,
`TaskType` and the `EmbeddingException` family, and every error of a
`Future`-returning `RagIndex` or `FlutterEdgeAiRag` method arrives as a failed
future.

Stores written by sqlite/qdrant 2.0.x open unchanged in 2.1.0 as text
locations, and text locations move both ways. A location bound to images or
audio cannot be opened by sqlite/qdrant 2.0.x.

## flutter_edge_ai 2.2.0: sampling defaults come from the model

`createSession`, `openSession`, `createChat` and `openChat` no longer default to
`temperature: 0.8, randomSeed: 1, topK: 1`, which was greedy decoding for every
model. The four parameters are nullable, and an unset one comes from:

1. the sampler the model file ships — a native `.litertlm` bundle's, or an
   ONNX model's `genai_config.json`;
2. the defaults its family publishes, `SamplingParams.forModelType` (Gemma:
   `temperature: 1.0, topK: 64, topP: 0.95`);
3. `temperature: 0.8, topK: 40, topP: 0.95, randomSeed: 1`.

Output that was greedy is now sampled on LiteRT-LM and MediaPipe, except for
the families whose publishers decode greedily (Phi, Hammer). ONNX leaves unset
values to the model's config, on web too, where it used to decode greedily
whatever the config said; built-in AI keeps `temperature: 0.8, topK: 1`. Pass
`topK: 1` or `temperature: 0` to keep it greedy. Values you pass now also reach
ONNX and web `.litertlm`, which used to drop them, and a value no engine can
sample with (a negative temperature,
`topK` below 1, `topP` outside (0, 1]) throws an `ArgumentError`. `.litertlm`
kept the sampler of an engine's first generation for every later conversation
(google-ai-edge/LiteRT-LM#2080) up to `flutter_edge_ai_litertlm` 1.21.x: close
and reload the model to change it there. From 1.22.0 each native conversation
has its own on the CPU and the GPU, and web `.litertlm` on `@litert-lm/core`
0.20.0 does too (measured on WebGPU).
`genkit_flutter_edge_ai` 0.8.1 and `flutter_edge_ai_agent` 0.2.8 pass unset
values through the same way. What each engine reads, and what it ignores, is
under [Sampling](https://flutteredge.ai/docs/getting-started#sampling).

Upgrade every `flutter_edge_ai_*` package together (`flutter pub upgrade`, not
`flutter pub upgrade flutter_edge_ai` alone): earlier engine releases override
the old signature and do not compile against core 2.2.0.

If you implement `InferenceModel` yourself, declare the parameters as
`double? temperature, int? randomSeed, int? topK, double? topP` and fill unset
ones with `SamplingParams.resolve`.

## flutter_edge_ai 2.1.0: `isThinking` is `enableThinking`

A rename with no `dart fix` rule, so the compiler finds every call site:

- `createSession`, `openSession`, `createChat` and `openChat` take
  `enableThinking:` instead of `isThinking:`.
- `ModelRuntimeDefaults.isThinking` is `thinkingDeclared` — what the model's
  manifest declares, which you pass on as
  `enableThinking: r.runtime.thinkingDeclared ?? false`.
- `genkit_flutter_edge_ai` 0.7: the `isThinking` model option is
  `enableThinking`.

Requires `flutter_edge_ai_litertlm` 1.9.0 or later, which sends the flag to the
runtime under the key chat templates read.

## flutter_edge_ai_litertlm 1.10.0: Android NPU is opt-in

Only apps that use `PreferredBackend.npu` on Android need to act. Qualcomm
licenses its QNN runtime for redistribution inside an application only, so the
package no longer ships it and every other Android app is about 83 MB smaller
on the device. An app that wants the Qualcomm NPU asks for it:

```yaml
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true
```

- Put it in the pubspec of the app you build, or in the workspace root's
  pubspec if the app is a pub workspace member; pub reads `user_defines` from
  nowhere else, and the runtime log then says the stack is not enabled.
- The build hook downloads `com.qualcomm.qti:qnn-runtime` from Maven Central
  once per machine and caches it. Offline builds and CI without Maven access set
  `qualcomm_npu_maven_url` to a mirror or `qualcomm_npu_aar` to the AAR itself.
- Setting the flag accepts Qualcomm's AI Stack License. Qualcomm's notices are
  in the package's `NOTICES` and reach your app's licence page on their own.
- Requires `flutter_edge_ai` 2.1.1: core prepares the libraries the NPU
  dispatch loads, now from split APKs as well and off the main thread.

Without the flag a generic bundle still loads: `npu` falls back to GPU, then
CPU, as on any device without an NPU. A bundle compiled for an NPU cannot run
anywhere else, so from litertlm 1.14.0 its load fails instead, with a
`BackendInitException` whose one attempt says the stack is not enabled.

**Linux arm64 (`flutter_edge_ai_litertlm` 1.11.0).** The same flag also bundles
the Qualcomm NPU stack into Linux arm64 builds — Qualcomm Linux boards such as
the QCS6490, QCS8275 or QCS9075. The hook reads the QNN runtime out of
Qualcomm's public QAIRT SDK zip (about 32 MB of it, by range request);
`qualcomm_npu_qairt_zip` points it at a local copy. On the board the user must
be in group `fastrpc`. A Linux x64 build ignores the flag.

## Flutter Edge AI 1.x → 2.0: RAG leaves core

Flutter Edge AI 2.0 keeps inference, embeddings, speech, installation, and
model lifecycle in `flutter_edge_ai`, but moves RAG orchestration and all
vector-store contracts to `flutter_edge_ai_rag`. RAG is now instance-scoped and
can run with the active core embedder, a custom embedder, or precomputed vectors
without initializing core. The snippets below use the current RAG API
(`flutter_edge_ai_rag` 1.1, see the 2.3.0 section above).

Update dependencies:

```yaml
dependencies:
  flutter_edge_ai: ^2.3.0
  flutter_edge_ai_rag: ^1.1.0
  flutter_edge_ai_sqlite: ^2.1.0 # or flutter_edge_ai_qdrant: ^2.1.0
```

Remove `vectorStore:` and `filterSchema:` from `FlutterEdgeAi.initialize()`.
Register only AI runtimes there:

```dart
await FlutterEdgeAi.initialize(
  inferenceEngines: const [LiteRtLmEngine()],
  embeddingBackends: const [LiteRtEmbeddingBackend()],
  embeddingTokenizers: const [GemmaEmbeddingTokenizers()],
);
```

Then create and own the RAG index independently:

```dart
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';

final rag = FlutterEdgeAiRag(
  providers: const [SqliteVectorStoreProvider()],
);
final index = await rag.open(
  spec: VectorStoreSpec(
    providerId: SqliteVectorStoreProvider.providerId,
    location: databasePath,
    filterSchema: FilterSchema(fields: [
      FilterField(name: 'category', type: FilterFieldType.string),
    ]),
  ),
  embedder: FlutterEdgeAiActiveEmbedder(
    profileId: 'embeddinggemma-300m-seq256-mp-rev-29888fcee321-'
        'retrieval-prefix-meanpool-l2-v1',
  ),
);

try {
  await index.add(id: 'doc-1', document: EmbeddingInput.text('Text to retrieve'));
  final hits = await index.search(
    query: EmbeddingInput.text('What should I retrieve?'),
  );
  await index.flush();
  print(hits);
} finally {
  await index.dispose();
}
```

The old and new calls map as follows:

| 1.x core RAG | `RagIndex` |
|---|---|
| `FlutterEdgeAi.rag.initialize(location)` | `FlutterEdgeAiRag(...).open(spec: VectorStoreSpec(location: ...), embedder: ...)` |
| `addDocument(...)` | `add(id: ..., document: EmbeddingInput.text(...))` |
| `addDocumentWithEmbedding(...)` | `addVector(...)` |
| `searchSimilar(query: ...)` | `search(query: EmbeddingInput.text(...))` |
| low-level vector search | `searchVector(embedding: ...)` |
| `removeDocument(id: ...)` | `remove(id: ...)` |
| `stats()` / `flush()` / `clear()` | same methods on the owned index |
| core/plugin teardown | `RagIndex.dispose()` before core/embedder teardown |

Also breaking in 2.0:

- `Filter`, `FilterSchema`, `RetrievalResult` and `VectorStoreRepository` now
  import from `package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart`.
- `ModelFileManager.setActiveModel` is removed; use `ensureModelReadyFromSpec`.
- The flutter_gemma-era name aliases (`FlutterGemma`, …) are gone;
  `dart fix --apply` still renames them.

### Embedding-profile migration

Every persistent location is now durably bound to an `EmbeddingProfile`. Its
ID must version the weights, tokenizer, pooling, normalization, and
document/query prefix contract; a path or mutable download URL is not a stable
identity. Use a different location after any of those inputs change.

For precomputed vectors, open a vector-only index with the profile of the
pipeline that produced them:

```dart
final index = await rag.openVectors(
  spec: VectorStoreSpec(
    providerId: SqliteVectorStoreProvider.providerId,
    location: databasePath,
  ),
  profile: EmbeddingProfile(
    id: embeddingProfileId,
    dimension: 768,
  ),
);
```

A new store cannot infer which embedding space raw numbers belong to, so the
profile is required. If later searches embed text with the active core
embedder, open with `embedder: FlutterEdgeAiActiveEmbedder(profileId:
embeddingProfileId)` instead — `addVector` and `searchVector` work on that index
too. For independent text RAG, pass a custom `RagEmbedder` whose
`resolveProfile()` reports the same stable identity.

A nonempty 1.11 store has no profile metadata. The safest migration is a new,
profile-versioned location plus re-indexing. If you can independently attest
the exact old model and preprocessing, open once with
`VectorStoreSpec(…, allowLegacyProfileAdoption: true)` and the verified
`EmbeddingProfile` passed as `profile:` to `rag.openVectors`; the provider
checks the stored vector dimension before persisting the binding.

SQLite filter schemas are part of the physical `vec0` table. Adding or changing
a field requires a new schema-versioned location and re-indexing. Do not open a
database first without a schema and later expect `vec0` to alter it.

On Web, one location may have only one live SQLite index because the provider
holds an exclusive Web Lock. Keep one app-owned `RagIndex`, make its open future
single-flight, and dispose it before reopening the location. Dispose all RAG
indexes before `FlutterEdgeAi.dispose()` or before disposing a custom embedder.

## Historical: flutter_gemma → flutter_edge_ai (1.11.4)

The project is now **Flutter Edge AI**. Every package moved to a new name; the
code, the platforms and the on-device data are the same.

| Before | After |
|--------|-------|
| `flutter_gemma` | `flutter_edge_ai` 1.11.4 |
| `flutter_gemma_litertlm` | `flutter_edge_ai_litertlm` 1.8.6 |
| `flutter_gemma_mediapipe` | `flutter_edge_ai_mediapipe` 1.0.8 |
| `flutter_gemma_embeddings` | `flutter_edge_ai_embeddings` 2.2.1 |
| `flutter_gemma_rag_sqlite` | `flutter_edge_ai_sqlite` 1.4.0 |
| `flutter_gemma_rag_qdrant` | `flutter_edge_ai_qdrant` 1.3.2 |
| `flutter_gemma_speech` | `flutter_edge_ai_speech` 0.5.2 |
| `flutter_gemma_agent` | `flutter_edge_ai_agent` 0.2.6 |
| `flutter_gemma_builtin_ai` | `flutter_edge_ai_builtin_ai` 0.3.0 |
| `flutter_gemma_onnx` | `flutter_edge_ai_onnx` 0.5.1 |
| `flutter_gemma_diagnostics` | `flutter_edge_ai_diagnostics` 0.1.0 |
| `genkit_flutter_gemma` | `genkit_flutter_edge_ai` 0.6.2 |

The old `flutter_gemma*` packages stay on pub.dev as they are, so an app that
has not moved yet keeps working.

To move:

1. Replace each `flutter_gemma*` dependency in `pubspec.yaml` with its new name
   and the version from the table.
2. In your import lines replace `flutter_gemma` with `flutter_edge_ai`
   everywhere it appears — the package and the file name, e.g.
   `package:flutter_gemma/flutter_gemma.dart` →
   `package:flutter_edge_ai/flutter_edge_ai.dart`. Two packages also drop
   `rag_`: `flutter_gemma_rag_sqlite` → `flutter_edge_ai_sqlite` and
   `flutter_gemma_rag_qdrant` → `flutter_edge_ai_qdrant`.
3. Run `dart fix --apply` (Flutter 3.44 or newer). It renames `FlutterGemma`,
   `FlutterGemmaPlugin`, `FlutterGemmaDesktop`, `GemmaLogLevel`,
   `FlutterGemmaDiagnostics` and the genkit names to their new spellings. In 1.11.4
   they still compiled as deprecated aliases; `flutter_edge_ai` 2.0.0,
   `flutter_edge_ai_diagnostics` 0.2.0 and `genkit_flutter_edge_ai` 0.7.0 drop
   the aliases, and `dart fix --apply` renames the old names all the same.

If you installed the agent skills, run `dart run skills@ get --all` again
and delete the old `flutter-gemma-*` skill directories: they still teach the
old names.

What did not change in the 1.11.4 rename itself:

- Installed models, the model directory and the Web cache stay where they are,
  so nothing downloads again.
- Existing Qdrant and SQLite vector stores opened as before in 1.11.4. Moving
  onward to 2.0 requires the embedding-profile migration above.
- The Android package `dev.flutterberlin.*`, the platform channels and the
  macOS `post_install` snippet in your Podfile are unchanged.

Genkit: model and embedder ids are now `flutter-edge-ai/<name>`, and the
context-window middleware is registered as `flutter-edge-ai-context-window`.
Code that uses `flutterEdgeAi.model(...)` and `trimContext()` picks this up; a
hard-coded `'flutter-gemma/<name>'` string has to change. The old Dart names were
deprecated aliases in 0.6.2; 0.7.0 drops them, and `dart fix --apply` renames them.

Move every package at once: an app that keeps a `flutter_gemma_X` next to
`flutter_edge_ai_X` gets the same native libraries and Android classes twice,
and the build fails. An old satellite you did not move (say
`flutter_gemma_speech`) pulls the old engine back in the same way.

`flutter_edge_ai_sqlite` needs Flutter 3.47. An app on Flutter 3.44 that uses
the SQLite store upgrades Flutter first.

## Historical: flutter_gemma 0.x → 1.0

1.0 split the monolithic `flutter_gemma` plugin into a small **core** package
plus **opt-in** packages, so your app only ships the native weight it actually
uses. This is the **only breaking change**: you add the packages you need and one
`initialize(...)` call. The model/session/chat/embedding APIs stayed compatible
in that release; RAG later changed in 2.0 as documented above.

## TL;DR

1. Add the opt-in packages for the formats/features you use (see table below).
2. Call `await FlutterEdgeAi.initialize(inferenceEngines: [...], ...)` once in `main()`,
   passing the engines/backends from the packages you added.
3. Everything else stays the same.

## 1. pubspec.yaml

**Before (0.16.x):**
```yaml
dependencies:
  flutter_gemma: ^0.16.3
```

**Current equivalents (2.5):**
```yaml
dependencies:
  flutter_edge_ai: ^2.5.5                 # core — always required
  flutter_edge_ai_litertlm: ^1.19.2       # .litertlm + LiteRtEmbeddingBackend
  flutter_edge_ai_mediapipe: ^1.2.6       # .task / .bin
  flutter_edge_ai_embeddings: ^2.3.2      # tokenizer providers
  flutter_edge_ai_rag: ^1.1.2             # RAG orchestration + contracts
  flutter_edge_ai_qdrant: ^2.1.1          # native qdrant provider
  flutter_edge_ai_sqlite: ^2.1.1          # sqlite-vec provider; needs Flutter 3.47
```

Pick by what you actually used in 0.16.x:

| In 0.16.x you used… | Add now |
|---|---|
| `.litertlm` models (Gemma 4, Qwen3, FastVLM, any desktop) | `flutter_edge_ai_litertlm` |
| `.task` / `.bin` models (Gemma3n, Gemma 3, DeepSeek, Qwen 2.5, Phi-4, …) | `flutter_edge_ai_mediapipe` ^1.4.0, or their `.litertlm` builds: 2.0.0 removed the `.task` engine ([above](#flutter_edge_ai-295-and-flutter_edge_ai_mediapipe-200-no-task-engine)) |
| `generateEmbedding()` / `installEmbedder()` | `flutter_edge_ai_litertlm` + `flutter_edge_ai_embeddings` (tokenizers, required since 1.9; see [Embedder decoupling](#embedder-decoupling-litertlm-150) below). `generateEmbedding` is `embed` since 2.3.0 |
| RAG on native | `flutter_edge_ai_rag` + `flutter_edge_ai_qdrant` |
| RAG on web | `flutter_edge_ai_rag` + `flutter_edge_ai_sqlite` |

> Not sure which format your models are? Desktop runs `.litertlm`
> (`flutter_edge_ai_litertlm`), ONNX, GGUF (`flutter_edge_ai_llama`) or
> built-in AI — no MediaPipe. On
> mobile/web check the file extension you install.
> You can add **both** engine packages and let the registry route each model by
> its file type.

> **New opt-in packages since 1.2/1.3** (not migration targets from the 0.16.x
> monolith — they add new capabilities): `flutter_edge_ai_agent` (on-device agent
> skills — SKILL.md + tool-calling loop), `flutter_edge_ai_builtin_ai` (OS
> system models — Gemini Nano on Android and Web, Apple Foundation Models on
> iOS/macOS, Windows AI Foundry on Windows; a thin adapter over
> `flutter_local_ai`, which owns the native layer), `flutter_edge_ai_onnx` (ONNX
> Runtime generation and embeddings), `flutter_edge_ai_llama` (GGUF models
> through llama.cpp) and `flutter_edge_ai_diagnostics` (memory a model costs,
> read from the OS).
> Add any of them only if you want that feature — see the README **Features** list.

## 2. main.dart — the one new call

**Before (0.16.x):** engines were bundled into core; `initialize()` was optional.
```dart
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // (initialize was optional — only for HF token / retries)
  runApp(MyApp());
}
```

**After (1.0):** register the packages you added.
```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await FlutterEdgeAi.initialize(
    inferenceEngines: const [LiteRtLmEngine(), MediaPipeEngine()],
    embeddingBackends: const [LiteRtEmbeddingBackend()],
    embeddingTokenizers: const [GemmaEmbeddingTokenizers()],
    // '' when the define is absent, and an empty token still sends a
    // bare `Authorization: Bearer` header — pass null instead.
    huggingFaceToken: const String.fromEnvironment('HUGGINGFACE_TOKEN').isNotEmpty
        ? const String.fromEnvironment('HUGGINGFACE_TOKEN')
        : null,
  );

  runApp(MyApp());
}
```

Only list the AI runtimes you ship. RAG storage is registered independently on
`FlutterEdgeAiRag`, not on core.

## 3. Everything else is unchanged

These kept the same API through the 1.0 split — no edits needed for it (later
breaking changes, such as `isThinking` → `enableThinking` in 2.1.0, RAG
moving to `flutter_edge_ai_rag` in 2.0 and the embedding API of 2.3.0, are
covered above):

```dart
// install + run a model
await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4, fileType: ModelFileType.litertlm)
    .fromNetwork(url, token: token).install();
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 2048);
final chat  = await model.createChat();
await chat.addQueryChunk(Message.text(text: 'Hello', isUser: true));
await for (final r in chat.generateChatResponseAsync()) { /* r is a ModelResponse */ }

// embeddings
await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(modelUrl, token: token)
    .tokenizerFromNetwork(tokenizerUrl, token: token)
    .install();

// RAG: use the independently owned RagIndex shown in the 2.0 section above.
```

## What you'll see if you forget step 2

- Calling `getActiveModel()` with no matching `inferenceEngines` registered throws
  a `StateError` naming the model's `ModelFileType` and the engines that are
  registered — add the engine package for that file type.
- `FlutterEdgeAi.getActiveEmbedder()` with no `embeddingBackends` throws
  a clear "add an embedding backend package" error (e.g. `flutter_edge_ai_litertlm`'s
  `LiteRtEmbeddingBackend`).
- `FlutterEdgeAiRag.open()` with no matching provider throws and reports the
  registered provider IDs.

## Platform setup

Native setup moved to the package that owns it:

- **MediaPipe Gradle / Pod deps + the `@mediapipe/tasks-genai` web CDN** are now in
  `flutter_edge_ai_mediapipe` (bundled automatically on Android/iOS; add the CDN
  `<script>` for web — see the main README).
- **The `.litertlm` native library + the `@litert-lm/core` web CDN** are in
  `flutter_edge_ai_litertlm`.
- **The custom `sqlite3.wasm` (with `sqlite-vec`/`vec0` linked in)** ships as a web asset in `flutter_edge_ai_sqlite`.

The iOS/Android entitlements and manifest entries from the main README still
apply when you ship an inference engine. See the
[README platform setup](README.md#platform-setup) for the full list.

## Embedder decoupling (litertlm 1.5.0)

If you were on an earlier 1.x and imported `LiteRtEmbeddingBackend` from
`flutter_gemma_embeddings`, that class moved:

**Before:**
```dart
import 'package:flutter_gemma_embeddings/flutter_gemma_embeddings.dart';
```

**After:**
```dart
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
```

`LiteRtEmbeddingBackend()` itself is unchanged — only the import path moved,
and there is no re-export shim, so it must be updated.

### Register a tokenizer (litertlm 1.8.0 / onnx 0.4.0)

An embedding backend no longer names a tokenizer. Which family a model needs
is a property of the MODEL, not of the engine that runs it — EmbeddingGemma is
SentencePiece whether LiteRT or ONNX Runtime executes its weights — so the app
supplies it, and the engine packages stopped depending on
`flutter_gemma_embeddings` because of it.

**Add the dependency** (it no longer arrives through the engine):
```yaml
dependencies:
  flutter_edge_ai_embeddings: ^2.3.0
```

**Add one line to `initialize`:**
```dart
await FlutterEdgeAi.initialize(
  embeddingBackends: [LiteRtEmbeddingBackend()],
  embeddingTokenizers: [GemmaEmbeddingTokenizers()],   // new
);
```

Omit it and `getActiveEmbedder()` fails with an `EmbeddingLoadException`
(its `cause` a `StateError`) naming this step. It
never falls back to a tokenizer of its own choosing: the wrong family produces
vectors that are quietly the wrong point in the embedding space, which no test
downstream can tell from a working model.

An app that never embeds anything passes neither list and can drop
`flutter_edge_ai_embeddings` entirely.

If your app used embeddings **without** also using `.litertlm` inference, add
`flutter_edge_ai_litertlm` to your `pubspec.yaml` — this also delivers the
shared native bundle (`libLiteRtLm`) your app was previously getting
transitively through `flutter_gemma_embeddings`'s old dependency on it.

## Troubleshooting

- **`dlopen` "library not found" after removing a package:** if you had both
  `flutter_edge_ai_litertlm` and `flutter_edge_ai_speech` and removed one, run
  `flutter clean` and delete `~/Library/Caches/litertlm_dart/native` (Linux:
  `~/.cache/litertlm_dart/native`; Windows: `%LOCALAPPDATA%\litertlm_dart\native`;
  `flutter_gemma/native` before `flutter_edge_ai_litertlm` 1.21.0), then
  `flutter pub get`. They share one native library (`flutter_edge_ai_embeddings` 2.x has no native code); see
  those packages' READMEs.
