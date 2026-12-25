---
title: MediaPipe
description: Image embeddings on Android, iOS, macOS and Web through Google's MediaPipe Image Embedder. The .task LLM engine was removed in flutter_edge_ai_mediapipe 2.0.0; run .litertlm models instead.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

`flutter_edge_ai_mediapipe` is the connector for Google's **MediaPipe Tasks**:
it runs Google's **Image Embedder** (MobileNetV3-small, one 1024-value vector
per image) through core's embedding API, for image-to-image search and RAG
indexes. Google's runtime comes from `mediapipe_vision`; the package has no
native code of its own.

> **The `.task` LLM engine was removed in 2.0.0.** `MediaPipeEngine` and
> `.task` / `.bin` inference are gone: Google moved MediaPipe LLM Inference to
> maintenance-only and focuses on LiteRT-LM. Run `.litertlm` models with
> [LiteRT-LM](/docs/litertlm); [Removed in 2.0.0](#removed-in-200) maps each
> `.task` model to its `.litertlm` build. An app that must keep `.task` stays
> on `flutter_edge_ai_mediapipe: ^1.4.0`, which is frozen: no new features.

## Platforms

| Platform | Support |
|----------|---------|
| Android | ✅ arm64, **`minSdk` 28+** |
| iOS | ✅ arm64, **iOS 15.0+** |
| macOS | ✅ **macOS 15.0+, Apple silicon** |
| Web | ✅ `@mediapipe/tasks-vision`, pinned and loaded by `mediapipe_core` |
| Windows, Linux | ❌ not supported; Google's runtime has them, but this backend has no run there |

The package needs Flutter 3.47.5. The build hook refuses the Intel iOS
simulator and Intel macOS (`mediapipe_core`'s family table has no runtime for
them), and the Android x86_64 emulator is not a host.

## Setup

```
dependencies:
  flutter_edge_ai: ^2.9.6
  flutter_edge_ai_mediapipe: ^2.0.0
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';

await FlutterEdgeAi.initialize(
  embeddingBackends: [
    MediaPipeEmbeddingBackend(usageLogging: GoogleUsageLogging.acknowledged),
  ],
);
await FlutterEdgeAi.installEmbedder()
    .fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(supportImage: true);
final vector = await embedder.embed(
  EmbeddingInput.image(jpegOrPngBytes),
  taskType: TaskType.sentenceSimilarity,
);
```

- It claims only the catalog's install names (`MediaPipeEmbedders`), never an
  app's own `.tflite`.
- Images only, JPEG and PNG; Google's own loader decodes them, EXIF orientation
  included.
- CPU only: `preferredBackend: gpu` and `npu` throw `EmbeddingLoadException`,
  never run on the CPU instead.
- A vector that is all zeros or not finite is an `EmbeddingEngineException`.
  After a failure Google's runtime reports, the task is closed and created
  again before the next call.
- Its vectors compare only with vectors of the same embedder: give them their
  own [RAG index](/docs/embeddings-and-rag).

## Platform setup

- **Android:** `minSdk` 28 (Google's libraries are built for Android 9). The
  vision runtime adds 19.1 MB to an arm64 APK (`libmediapipe_tasks_vision.so`,
  stored uncompressed); ship an AAB or `abiFilters 'arm64-v8a'`.
- **iOS:** arm64, 15.0 or newer. Bare `use_frameworks!` and
  `use_frameworks! :linkage => :static` both work. The pod carries a
  `PrivacyInfo.xcprivacy` for the required-reason APIs Google's libraries call
  (file timestamps, user defaults).
- **macOS:** 15.0 or newer on Apple silicon. The app must exclude x86_64:
  add `ARCHS = arm64` and `EXCLUDED_ARCHS = x86_64` to
  `macos/Runner/Configs/AppInfo.xcconfig`, or the release build (`flutter build
  macos`, universal by default) fails in `mediapipe_vision`'s build hook, which
  refuses macos/x64. The app needs the `com.apple.security.network.client`
  entitlement for the model download.
- **Web:** nothing to add to `index.html`. `@mediapipe/tasks-vision` is pinned
  by `mediapipe_core` and loaded from jsDelivr. To self-host it, run
  `dart run mediapipe_core:web_runtime web/mediapipe`, which fills
  `web/mediapipe/` with the verified runtime (it runs with `mediapipe_core` as a
  transitive dependency), add `mediapipe_vision` as a direct dependency and set
  `MediaPipeWebRuntime.baseUrl = 'mediapipe/'` before the first task. A Content Security Policy must allow the runtime's origin
  and `odml.pa.googleapis.com`.
- **Build hook:** `mediapipe_vision`'s `tasks` user define only checks names;
  `image_embedder` works with its default, so no define is needed.

## Google's usage logging

Google's task code may send usage logs (the task, latencies and input counts,
never the image; on mobile also the app's id and version) once a Google task
exists, and this package cannot turn that off.
`usageLogging: GoogleUsageLogging.acknowledged` is your acknowledgement.
Describe it in your App Store privacy answers and Play Data safety form, and on
the web allow `odml.pa.googleapis.com` and `cdn.jsdelivr.net`, or self-host the
runtime. Details:
[Google's privacy notes](https://github.com/google/flutter-mediapipe/blob/main/doc/privacy_and_licenses.md).

<a id="backends"></a>

## Removed in 2.0.0

`MediaPipeEngine`, its `.task` / `.bin` inference on Android, iOS and Web, and
its backends are gone from 2.0.0. After the upgrade a `.task` or `.bin` model
fails at `getActiveModel` with "No inference engine can handle this model",
and from core 2.9.5 the error names the removal. Move each model to its
`.litertlm` build with `flutter_edge_ai_litertlm`:

```dart
await FlutterEdgeAi.initialize(inferenceEngines: [LiteRtLmEngine()]);
await FlutterEdgeAi.installModelFromCatalog(
  LiteRtLmModels.gemma4E2bIt.generic,
).install();
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
```

| `.task` model | `.litertlm` build (`LiteRtLmModels`) | Web |
|---|---|---|
| Gemma 4 E2B / E4B (web `.task`) | `gemma4E2bIt`, `gemma4E4bIt` (`generic`, `gpu`) | `gemma4E2bIt.webGpu` |
| Gemma 3n E2B / E4B | `gemma3nE2bIt`, `gemma3nE4bIt` (`generic`; adds audio) | `web` variants; see the [registry](/docs/registry) |
| Gemma 3 1B | `gemma3_1bIt.q4Ekv4096` | none |
| Gemma 3 270M | `gemma3_270mIt.q8` | none |
| DeepSeek R1 Distill Qwen 1.5B | `deepseekR1DistillQwen1_5b.q8Ekv4096` | none |
| Qwen 2.5 1.5B | `qwen2_5_1_5bInstruct.q8Ekv4096` | none |
| Phi-4 Mini | `phi4MiniInstruct.q8Ekv4096` | none |
| FunctionGemma 270M | `functiongemma270mIt.generic`, `functiongemma270mFlutterDemo.q8Ekv1024` | none |
| Qwen 2.5 0.5B, SmolLM 135M | none | none |

What changes on `.litertlm`:

- `maxTokens` is raised to 1024 on the CPU and the GPU;
  `maxOutputTokens` caps the reply.
- Unset sampling comes from the model file.
- LoRA is a `.tflite` LoRA adapter for a `.litertlm` exported with LoRA input
  signatures, passed as the session's `loraPath`, not `.task` ranks.
- Response formats and tool choice work.
- The iOS GPU runs it (a `.task` on the iOS GPU did not load).

A web app whose model has no `.litertlm` web build can use
[ONNX Runtime](/docs/onnx), [Built-in AI](/docs/builtin-ai) or Gemma 4 E2B's
web build. A model installed as `.task` stays on disk after the upgrade:
uninstall it and install the `.litertlm` build.

**Staying on 1.4.x.** `flutter_edge_ai_mediapipe: ^1.4.0` keeps the `.task`
engine and keeps resolving against core 2.9.x. The line is frozen: no new
features. Its documentation is the
[1.4.0 README on pub.dev](https://pub.dev/packages/flutter_edge_ai_mediapipe/versions/1.4.0).

## See also

- [Embeddings & RAG](/docs/embeddings-and-rag) — indexes, search, stores
- [LiteRT-LM](/docs/litertlm) — the `.litertlm` engine (mobile, desktop and web)
- [Packages](/docs/packages) — the full opt-in package list

**Writing this with a coding assistant?** `dart run skills@ get --all` installs [`flutter-edge-ai-mediapipe`](/docs/package-skills), the skill that teaches it the image embedder and the upgrade from `.task` models.
