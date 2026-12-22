# flutter_edge_ai_mediapipe

> **Renamed from [`flutter_gemma_mediapipe`](https://pub.dev/packages/flutter_gemma_mediapipe).** Same package, new name:
> swap the dependency and the `package:flutter_gemma_mediapipe/` imports; nothing on the device
> changes. See the [migration guide](https://flutteredge.ai/docs/migration).

MediaPipe (`.task`) on-device inference engine for [`flutter_edge_ai`](https://pub.dev/packages/flutter_edge_ai). Opt-in package — add it only if you run MediaPipe `.task` models. The LLM engine runs on Android, iOS and Web. Image embeddings run on Android arm64, iOS arm64, macOS 15+ on Apple silicon and the web; Linux and Windows are not run and not supported.

> **Google moved MediaPipe LLM Inference to maintenance-only.** New features and optimizations focus on LiteRT-LM, so a new app should use `.litertlm` models with [`flutter_edge_ai_litertlm`](https://pub.dev/packages/flutter_edge_ai_litertlm). On iOS, do not load a `.task` model on the GPU: Gemma 3 1B reached the app's memory limit while loading and iOS terminated the app ([details](https://flutteredge.ai/docs/mediapipe#backends)).

## Teach your AI assistant this package

```bash
dart run skills@ get --all
```

Installs the agent skills `flutter_edge_ai` bundles — this package depends on it, so they come with it. One of them, `flutter-edge-ai-mediapipe`, covers `.task` and `.bin` models on Android, iOS and web, and the image embedder.

## Usage

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: [MediaPipeEngine()],
);
```

`MediaPipeEngine` handles `ModelFileType.task` / `ModelFileType.binary` (`.bin`, `.tflite`) models; pass it alongside other engines (e.g. `LiteRtLmEngine` from `flutter_edge_ai_litertlm`) if your app uses both formats.

`maxTokens` is the whole context (input plus output), and a small value is not raised as it is on `.litertlm`. `maxOutputTokens` is ignored (only a debug log says so); stop early with `session.stopGeneration()`.

Images work on Android and on the web. On Android, pass `supportImage: true` to `openChat` as well as to `getActiveModel`, or the image is dropped. On iOS MediaPipe has no image support: opening a chat with `supportImage: true` fails, so use a `.litertlm` model for images there. The Gemma 3n `.task` files carry no audio encoder; use a `.litertlm` model for audio.

## Image embeddings

`MediaPipeEmbeddingBackend` runs Google's MediaPipe Image Embedder (MobileNetV3-small, one 1024-value vector per image) through core's embedding API, for image-to-image search and RAG indexes.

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

- It claims only the catalog's install names (`MediaPipeEmbedders`), never an app's own `.tflite`.
- It runs on the CPU. `preferredBackend: gpu` and `npu` are refused with `EmbeddingLoadException`, never run on the CPU instead.
- It needs Android arm64 with `minSdk` 28, iOS arm64 (16.0), macOS 15.0 or newer on Apple silicon, or the web; `describe()` refuses any other host with `EmbeddingLoadException`. Linux and Windows are not run.
- JPEG and PNG; Google's own loader decodes the image, EXIF orientation included.
- A vector that is all zeros or not finite is an `EmbeddingEngineException`, and after a failure Google's runtime reports, the task is closed and created again before the next call.

### Setup

- **Android:** `minSdk` 28 (Google's libraries are built for Android 9). Ship an AAB or `abiFilters 'arm64-v8a'` to keep the download small; the vision runtime adds about 19 MB to an arm64 APK, for every app that depends on this package.
- **iOS:** arm64 only. The build hook refuses the Intel simulator (`mediapipe_core`'s family table has no runtime for it); not run here.
- **macOS:** **15.0 or newer, Apple silicon only** (Google's vision dylib is built for macOS 15.0). The build hook refuses Intel macOS (`mediapipe_core`'s family table has no runtime for it); not run here. The app needs the `com.apple.security.network.client` entitlement for the model download.
- **Web:** nothing to add to `index.html` for the embedder. Its runtime, `@mediapipe/tasks-vision`, is pinned by `mediapipe_core` and loaded from jsDelivr; to self-host it, set `MediaPipeWebRuntime.baseUrl` (exported by `package:mediapipe_vision/mediapipe_vision.dart`) before the first task; `dart run mediapipe_core:web_runtime web/mediapipe` fills a folder with the verified runtime. A Content Security Policy must allow the script, the WASM and `odml.pa.googleapis.com`, or the self-hosted origin.
- **Build hook:** `mediapipe_vision`'s `hooks: user_defines: mediapipe_vision: tasks:` list only checks task names against the target (default `face_detector`, `face_landmarker`); `image_embedder` works with the default, so no define is needed.

### Google's usage logging

Google's task code may send usage logs (the task, latencies and input counts, never the image; on mobile also the app's id and version) once a Google task exists, and this package cannot turn that off. `usageLogging: GoogleUsageLogging.acknowledged` is your acknowledgement. Describe it in your App Store privacy answers and Play Data safety form, and on the web allow `odml.pa.googleapis.com` and `cdn.jsdelivr.net` or self-host the runtime. Details: [Google's privacy notes](https://github.com/google/flutter-mediapipe/blob/main/doc/privacy_and_licenses.md). The `.task` LLM engine (`MediaPipeEngine`) does not create a Google task and is unchanged.

The iOS pod carries a `PrivacyInfo.xcprivacy` for the two required-reason APIs Google's libraries call (file timestamps, user defaults); the reasons are Google's reading of its own code, which it has not confirmed.

## Structured output

MediaPipe does not expose constrained decoding. `model.structuredOutputSupport`
reports no support, and `openSession(responseFormat: …)` /
`openChat(responseFormat: …)` throw `ResponseFormatUnsupportedException`.
Use prompt-only JSON or an engine that supports `ResponseFormat`.

## Sampling

A `.task` file ships no sampler, so an unset `temperature`, `topK` or `topP` comes from the model family's defaults (`SamplingParams.forModelType`), with an unset `topK` capped at 40, MediaPipe's own default; an unset `randomSeed` is 1. `topK: 1` or `temperature: 0` decodes greedily, as Phi and Hammer do by default; before 1.2.0 every family did. On Android and iOS each session starts from its seed, so vary `randomSeed` for a different answer to the same prompt. On web the loaded model keeps the sampling and LoRA of its first session, so those of a later `openSession` are not applied, and a one-time warning names them; web also has no top-p, and a `topP` you pass is ignored with a one-time warning.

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

## Web setup

This section is for the `.task` LLM engine; the image embedder needs none of it (see "Image embeddings" above).

On Web, the MediaPipe runtime is loaded from a CDN. Add this to your app's `web/index.html` (inside a `<script type="module">` before your Flutter bootstrap), exposing the symbols on `window`:

```html
<script type="module">
import { FilesetResolver, LlmInference } from 'https://cdn.jsdelivr.net/npm/@mediapipe/tasks-genai@0.10.30';
window.FilesetResolver = FilesetResolver;
window.LlmInference = LlmInference;
</script>
```

Load the model's `-web.task` build (e.g. `gemma3-1b-it-int4-web.task`); mobile `.task` files generally do not run on web. Also copy `cache_api.js` and `opfs_helper.js` from the `flutter_edge_ai` package's `web/` directory into your app's `web/` and load them inside the `<head>` of `web/index.html` with `<script src="cache_api.js"></script>` and `<script src="opfs_helper.js"></script>` — see [Installation → Web](https://flutteredge.ai/docs/installation#web). Web runs on the GPU only.

On web, MediaPipe keeps nothing between calls, so the session keeps the conversation itself and sends all of it with every turn: each answer re-reads the whole history, and its time grows with the chat. Past turns stay in it with the model's replies, images and audio included, so `maxNumImages` counts every image of the conversation, not one prompt. A turn that would go past it fails with an error that names `maxNumImages`; nothing is dropped. `openSession` and `openChat` open sessions that stay live side by side until closed: each keeps its own conversation, and they take turns on the one loaded model, so a turn waits for the turns of the other sessions, as long as they run, unless they are stopped (a wait past 30 s prints a warning once). `maxConcurrentSessions` caps them. A stop, a close or a cancelled response stream of one session ends only its own turn. The turn markers are read from the `.task` file's own metadata (Gemma 4 declares `<|turn>`), and a file that declares none falls back to its model type. A `.bin` file and FunctionGemma keep the markers core writes into their messages, and a `.task` that carries MediaPipe's own `prompt_templates` is sent without markers of ours. `stopGeneration()` keeps what a streamed reply had produced. A turn that fails, or is stopped before any text, is taken back: the conversation is left as it was before that turn's user message, as the chat leaves its history.

(Android needs no extra setup — the MediaPipe Gradle deps are bundled by this package.)

## iOS setup

**iOS needs a 16.0 minimum.** MediaPipe GenAI requires it — core, `flutter_edge_ai_litertlm`,
built-in AI and embeddings build from 15.0 (#441); `flutter_edge_ai_llama` needs 16.4.

This package ships no `Package.swift`, so even an app on Swift Package Manager gets a
`Podfile` for it. Set the floor in BOTH places: `platform :ios, '16.0'` in the `Podfile`,
and **iOS Deployment Target** on the Runner target in Xcode. Below 16, `pod install`
reports that specs satisfying the `flutter_edge_ai_mediapipe` dependency "required a higher
minimum deployment target".

MediaPipe ships static xcframeworks, so the `Podfile` also needs
`use_frameworks! :linkage => :static` — with the Flutter template's bare
`use_frameworks!`, `pod install` fails on "transitive dependencies that include
statically linked binaries".

## Platforms

| Platform | Support |
|----------|---------|
| Android  | ✅ `com.google.mediapipe:tasks-genai` 0.10.35 (Gradle) — **`minSdk` 28+**; image embeddings on arm64 |
| iOS      | ✅ `MediaPipeTasksGenAI` 0.10.35 (CocoaPods) — **requires iOS 16.0+**; run `.task` models on `PreferredBackend.cpu`; image embeddings on arm64 |
| Web      | ✅ `@mediapipe/tasks-genai` 0.10.30 (CDN, see above) — GPU only, `-web.task` models |
| macOS    | Image embeddings only (macOS 15.0+, Apple silicon); no `.task` LLM engine — use `flutter_edge_ai_litertlm` |
| Linux, Windows | ❌ Not supported. Google's runtime has them, but this backend has no run there; `.task` is not supported on desktop |
