# flutter_edge_ai_mediapipe

> In 1.x this package was the `.task` engine, renamed from [`flutter_gemma_mediapipe`](https://pub.dev/packages/flutter_gemma_mediapipe). From 2.0.0 it is the image-embedder connector.

MediaPipe Tasks connector for [`flutter_edge_ai`](https://pub.dev/packages/flutter_edge_ai): Google's MediaPipe Image Embedder, for image-to-image search and RAG indexes. Opt-in package. It runs on Android arm64, iOS arm64, macOS 15+ on Apple silicon and the web; Linux and Windows are not run and not supported.

> **The `.task` LLM engine is gone from 2.0.0.** `MediaPipeEngine` and its Android, iOS and web code were removed: Google moved MediaPipe LLM Inference to maintenance-only and focuses on LiteRT-LM. Run `.litertlm` models with [`flutter_edge_ai_litertlm`](https://pub.dev/packages/flutter_edge_ai_litertlm) instead; [MIGRATION.md](MIGRATION.md) maps each `.task` model to its `.litertlm` build. An app that must keep `.task` stays on `flutter_edge_ai_mediapipe: ^1.4.0`, which is frozen: no new features, and 1.4.0 is its last release.

## Teach your AI assistant this package

```bash
dart run skills@ get --all
```

Installs the agent skills `flutter_edge_ai` bundles — this package depends on it, so they come with it. One of them, `flutter-edge-ai-mediapipe`, covers this package.

## Install

```yaml
dependencies:
  flutter_edge_ai: ^2.9.5
  flutter_edge_ai_mediapipe: ^2.0.0
```

It needs Flutter 3.47.5 or newer.

## Image embeddings

`MediaPipeEmbeddingBackend` runs Google's MediaPipe Image Embedder (MobileNetV3-small, one 1024-value vector per image) through core's embedding API, for image-to-image search and RAG indexes.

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

- It claims only the catalog's install names (`MediaPipeEmbedders`), never an app's own `.tflite`.
- It runs on the CPU. `preferredBackend: gpu` and `npu` are refused with `EmbeddingLoadException`, never run on the CPU instead.
- It needs Android arm64 with `minSdk` 28, iOS arm64 (15.0), macOS 15.0 or newer on Apple silicon, or the web; `describe()` refuses any other host, and a macOS older than 15.0, with `EmbeddingLoadException`. Linux and Windows are not run.
- JPEG and PNG; Google's own loader decodes the image, EXIF orientation included.
- A vector that is all zeros or not finite is an `EmbeddingEngineException`, and after a failure Google's runtime reports, the task is closed and created again before the next call.

### Setup

- **Android:** `minSdk` 28 (Google's libraries are built for Android 9). Ship an AAB or `abiFilters 'arm64-v8a'` to keep the download small; the vision runtime adds 19.1 MB to an arm64 APK (`libmediapipe_tasks_vision.so`, stored uncompressed).
- **iOS:** arm64 only. The build hook refuses the Intel simulator (`mediapipe_core`'s family table has no runtime for it); not run here.
- **macOS:** **15.0 or newer, Apple silicon only** (Google's vision dylib is built for macOS 15.0). The build hook refuses Intel macOS (`mediapipe_core`'s family table has no runtime for it), so the app must exclude x86_64: add `ARCHS = arm64` and `EXCLUDED_ARCHS = x86_64` to `macos/Runner/Configs/AppInfo.xcconfig`, or the release build (`flutter build macos`, universal by default) fails in `mediapipe_vision`'s build hook, which refuses macos/x64. The app needs the `com.apple.security.network.client` entitlement for the model download.
- **Web:** nothing to add to `index.html` for the embedder. Its runtime, `@mediapipe/tasks-vision`, is pinned by `mediapipe_core` and loaded from jsDelivr; to self-host it, run `dart run mediapipe_core:web_runtime web/mediapipe`, which fills `web/mediapipe/` with the verified runtime (it runs with `mediapipe_core` as a transitive dependency), add `mediapipe_vision` as a direct dependency of the app and set `MediaPipeWebRuntime.baseUrl = 'mediapipe/'` (exported by `package:mediapipe_vision/mediapipe_vision.dart`) before the first task. A Content Security Policy must allow the script, the WASM and `odml.pa.googleapis.com`, or the self-hosted origin, and needs `worker-src 'self' blob:`.
- **Linux and Windows:** `mediapipe_vision`'s hook still bundles Google's vision runtime into a Linux or Windows build of an app that depends on this package, although the connector refuses those hosts.
- **Build hook:** `mediapipe_vision`'s `hooks: user_defines: mediapipe_vision: tasks:` list only checks task names against the target (default `face_detector`, `face_landmarker`); `image_embedder` works with the default, so no define is needed.

### Google's usage logging

Google's task code may send usage logs (the task, latencies and input counts, never the image; on mobile also the app's id and version) once a Google task exists, and this package cannot turn that off. `usageLogging: GoogleUsageLogging.acknowledged` is your acknowledgement. Describe it in your App Store privacy answers and Play Data safety form, and on the web allow `odml.pa.googleapis.com` and `cdn.jsdelivr.net` or self-host the runtime. Details: [Google's privacy notes](https://github.com/google/flutter-mediapipe/blob/main/doc/privacy_and_licenses.md).

The iOS pod carries a `PrivacyInfo.xcprivacy` for the two required-reason APIs Google's libraries call (file timestamps, user defaults); the reasons are Google's reading of its own code, which it has not confirmed. For the usage logs it also declares performance data and other diagnostic data as collected for analytics, not linked to the user and not used for tracking.

## Platforms

| Platform | Support |
|----------|---------|
| Android  | ✅ arm64, **`minSdk` 28+** |
| iOS      | ✅ arm64, **iOS 15.0+** (Google's `MediaPipeTasksVisionC` is built for 15.0); bare `use_frameworks!` or `use_frameworks! :linkage => :static` |
| macOS    | ✅ macOS 15.0+, Apple silicon |
| Web      | ✅ `@mediapipe/tasks-vision`, pinned and loaded by `mediapipe_core` |
| Linux, Windows | ❌ Not supported. Google's runtime has them, but this backend has no run there |
