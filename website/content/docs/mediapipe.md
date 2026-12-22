---
title: MediaPipe
description: Run .task / .bin models on Android, iOS and Web through Google's MediaPipe (tasks-genai) engine, and image embeddings through Google's Image Embedder on Android, iOS, macOS and Web.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

flutter_edge_ai's engines are **pluggable**: you register them in
`FlutterEdgeAi.initialize(...)`, and the registry picks one per model by its
declared `ModelFileType`. `flutter_edge_ai_mediapipe` is the engine for Google's
**MediaPipe** runtime (`tasks-genai`) — it runs `.task` bundles (and `.bin`).
A `.task` archive packages the model's `.tflite` weights, tokenizer, and
metadata together, and **MediaPipe applies each model's chat template
internally**, so you feed plain messages and it handles the formatting. A `.bin`
model carries no template: flutter_edge_ai adds the turn markers itself from the
`ModelType` you install it with — as it does for FunctionGemma `.task`, whose
bundle has none either.

> **MediaPipe LLM Inference is in maintenance mode.** Google moved the LLM
> Inference API (Android, iOS and Web) to maintenance-only: new features and
> optimizations focus on [LiteRT-LM](/docs/litertlm), and the iOS SDK marks
> `LlmInference`, `Session` and their options deprecated. For a new app, use
> `.litertlm` models with `flutter_edge_ai_litertlm`; keep this engine for
> `.task` and `.bin` models you already ship, and on web for models published
> only as `-web.task`.

## Platforms

| Platform | Support | Runtime |
|----------|---------|---------|
| Android | ✅ | `com.google.mediapipe:tasks-genai` (Gradle) — **`minSdk` 28+** |
| iOS | ✅ | `MediaPipeTasksGenAI` (CocoaPods) — **requires iOS 16.0+** |
| Web | ✅ | `@mediapipe/tasks-genai` (CDN) |
| macOS | image embedder only | Google's vision library — **macOS 15.0+, Apple silicon** |
| Windows, Linux | ❌ | not supported; Google's runtime has them but this backend has no run there |

> **The `.task` LLM engine is Mobile + Web only.** There is no MediaPipe LLM
> engine on desktop; for macOS/Windows/Linux run the `.litertlm` format via
> [LiteRT-LM](/docs/litertlm) instead. The image embedder below also runs on
> macOS 15+ (Apple silicon).

**Floors since 2.0.0:** Flutter 3.47.5, Android `minSdk` 28, macOS 15.0 for the
embedder. The build hook refuses the Intel iOS simulator and Intel macOS
(`mediapipe_core`'s family table has no runtime for them; not run here). See the
package's `MIGRATION.md`.

## Setup

Add the package and register `MediaPipeEngine()` at startup, alongside any other
engines your app uses:

```
dependencies:
  flutter_edge_ai: ^2.9.4
  flutter_edge_ai_mediapipe: ^1.4.0   # MediaPipe .task engine
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: [MediaPipeEngine()],
);
```

`MediaPipeEngine` handles `ModelFileType.task` and `ModelFileType.binary` (`.bin`, `.tflite`) models. Pass it
alongside other engines (e.g. `LiteRtLmEngine` from `flutter_edge_ai_litertlm`) if
your app uses both formats — the registry routes each model to the right one.

> **iOS:** this package requires **iOS 16.0+** (MediaPipe GenAI's floor; core
> builds from iOS 15, and [`flutter_edge_ai_llama`](/docs/llama) needs iOS
> 16.4+). Set `platform :ios, '16.0'` in
> the `Podfile` **and** the Runner's iOS Deployment Target in Xcode, and use
> `use_frameworks! :linkage => :static` (MediaPipe ships static xcframeworks).
> Android needs no extra setup — the MediaPipe Gradle deps are bundled.
>
> **Images:** `.task` models take images on Android and Web. On iOS, opening a chat
> with `supportImage: true` fails; use a `.litertlm` model there.

## Install a `.task` model

`installModel` defaults `fileType` to `ModelFileType.task`, so a `.task` model
needs **no explicit file-type declaration**:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
).fromNetwork('https://.../gemma3-1b-it.task').install();

final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
final session = await model.openSession();
await session.addQueryChunk(const Message(text: 'Hello!', isUser: true));
final response = await session.getResponse();
await session.close();
```

Models can also come from an asset, a bundled file, or a local path — see
[Models](/docs/models) for every source and the model catalog.

## Web setup

On Web the MediaPipe runtime is loaded from a CDN. Add this to your app's
`web/index.html` inside a `<script type="module">` (before the Flutter
bootstrap), exposing the symbols on `window`:

```
<script type="module">
import { FilesetResolver, LlmInference } from 'https://cdn.jsdelivr.net/npm/@mediapipe/tasks-genai@0.10.30';
window.FilesetResolver = FilesetResolver;
window.LlmInference = LlmInference;
</script>
```

The pinned version is **`@mediapipe/tasks-genai@0.10.30`**. Web runs **GPU-only**:
the web engine ignores `preferredBackend` and always runs on the browser's GPU
(WebGPU). The model storage helpers (`cache_api.js`, `opfs_helper.js`) are
needed as well — see [Installation → Web](/docs/installation#web).
**Vision** works on Web with Gemma 4's `.task` web build; thinking mode
(`extraContext`) is not available through MediaPipe on Web.

MediaPipe on Web keeps nothing between calls, so the session sends the whole
conversation, the model's replies included, with every turn. Each answer
re-reads the history, so its time grows with the chat, and `maxNumImages`
counts every image of the conversation. A turn that would exceed it fails with
an error naming `maxNumImages`; nothing is dropped. Each `openSession` or
`openChat` starts an independent conversation; close every returned handle.

`openSession` and `openChat` work on Web too. Each session keeps its own
conversation; they share the one loaded model and take turns on it, so a
session's turn waits for the other sessions' turns for as long as they run,
unless they are stopped (a wait past 30 s prints a warning once). They also
share its sampling and LoRA: those of the session that loaded the model apply
to every session, and a later session that asks for others gets a one-time
warning. A stop, a close or a cancelled response stream ends only that
session's turn.

## What a turn reports

Core's optional calls on MediaPipe, from `flutter_edge_ai_mediapipe` 1.4.0:

| | Android and iOS | Web |
|---|---|---|
| `chat.lastTurnEnd` | `stopped`, `closed`, and `contextLimit` for an input that did not fit; null for a reply that ran to its end | `stopped`, `closed`; null for a reply that ran to its end |
| `chat.lastTurnMetrics` | `timeToFirstToken` only: from the start of the turn to its first text, with any wait for another session's turn on the same model and without the input added before the turn, except on iOS, which processes that input inside the turn; on Android a chat's token count before the turn is not in it | the same |
| `chat.contextTokens()` | null | null |
| `chat.clone()` | `UnsupportedError` | copies the conversation; the copy counts toward `maxConcurrentSessions` |

MediaPipe ends a reply the same way when the model finished it and when the
context window cut it, and reports no token counts, so those values are null.
A turn that failed, was stopped or closed, or wrote no text has no
`lastTurnMetrics`. For a chat that calls tools both describe the last round.

`repetitionPenalty`, `thinkingTokenBudget`, `visualTokenBudget`,
`Message.withVideo`, and `toolChoice` or `allowedTools` for one message throw
`UnsupportedError`: MediaPipe has none of them.

## Image embeddings

`MediaPipeEmbeddingBackend` runs Google's Image Embedder (MobileNetV3-small, one
1024-value vector per image) through core's embedding API, for image-to-image
search and RAG indexes. It runs on Android arm64 (`minSdk` 28), iOS arm64,
macOS 15.0+ on Apple silicon and the web, on the CPU; Linux and Windows are not
run.

```dart
await FlutterEdgeAi.initialize(
  embeddingBackends: [
    MediaPipeEmbeddingBackend(usageLogging: GoogleUsageLogging.acknowledged),
  ],
);
await FlutterEdgeAi.installEmbedder()
    .fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(supportImage: true);
final vector = await embedder.embed(EmbeddingInput.image(jpegOrPngBytes));
```

- **Web:** the embedder needs no `<script>` in `index.html`. Its runtime,
  `@mediapipe/tasks-vision`, is pinned by `mediapipe_core` and loaded from
  jsDelivr. To self-host it, set `MediaPipeWebRuntime.baseUrl` before the first
  task (`dart run mediapipe_core:web_runtime web/mediapipe` fills a folder). A
  Content Security Policy must allow the runtime's origin and
  `odml.pa.googleapis.com` (Google's usage logging).
- **macOS:** the app needs the `com.apple.security.network.client` entitlement
  for the model download, and an Apple-silicon (`ARCHS = arm64`) build.
- **Build hook:** `mediapipe_vision`'s `tasks` user define only checks names;
  `image_embedder` works with its default, so no define is needed.
- `usageLogging: GoogleUsageLogging.acknowledged` is required: Google's task
  code may send usage logs and this package cannot turn that off. Describe it
  in your privacy answers.
- The vision runtime adds about 19 MB to an arm64 APK of every app that depends
  on the package, including apps that only use the LLM engine.

## Backends

| `PreferredBackend` | Android | iOS | Web |
|--------------------|---------|-----|-----|
| `cpu` | ✅ | ✅ | ignored — runs on GPU |
| `gpu` | ✅ | ⚠️ see below | ✅ (always) |

> **iOS GPU: use `.litertlm`.** Google lists Gemma 3 1B and Gemma 3n for
> Android and Web only. On an iPhone a `.task` on `PreferredBackend.gpu` either
> fails to initialize the GPU delegate or uses up the app's memory limit while
> loading, and iOS terminates the app without a crash report, with the memory
> entitlements present. The same Gemma 3 1B `.task` runs on the CPU, and the same
> model as `.litertlm`
> ([registry](/docs/registry#gemma-3-1b-it)) runs on the iPhone GPU through
> LiteRT-LM in under 1 GB.

Pass the backend when you open the model:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  preferredBackend: PreferredBackend.gpu, // on iOS: PreferredBackend.cpu
);
```

## See also

- [Models](/docs/models) — supported models, formats, and download sources
- [LiteRT-LM](/docs/litertlm) — the `.litertlm` engine (mobile **and** desktop)
- [Packages](/docs/packages) — the full opt-in package list and their APIs

**Writing this with a coding assistant?** `dart run skills@ get --all` installs [`flutter-edge-ai-mediapipe`](/docs/package-skills), the skill that teaches it `.task` and `.bin` models on Android, iOS and web.
