---
name: flutter-edge-ai-mediapipe
description: Use when embedding images with flutter_edge_ai_mediapipe — Google's MediaPipe Image Embedder through MediaPipeEmbeddingBackend, the MediaPipeEmbedders catalog, GoogleUsageLogging, image-to-image search or an image RAG index on Android, iOS, macOS or web. Also use when MediaPipeEngine is undefined after an upgrade, a .task or .bin model reports no inference engine, or the embedder refuses the GPU, a host or a text input. The .task LLM engine was removed in flutter_edge_ai_mediapipe 2.0.0; for LLM inference use a .litertlm model (flutter-edge-ai-inference).
---

# The MediaPipe connector: image embeddings

## Rules

1. Depend on `flutter_edge_ai` and `flutter_edge_ai_mediapipe`, and import both. The connector does not re-export core.
2. `flutter_edge_ai_mediapipe` 2.0.0 has no LLM engine: MediaPipeEngine and `.task` / `.bin` inference were removed. Run `.litertlm` models with `flutter_edge_ai_litertlm` (flutter-edge-ai-inference). The 1.4.x line keeps the `.task` engine and is frozen: no new features.
3. Pass `usageLogging: GoogleUsageLogging.acknowledged` to `MediaPipeEmbeddingBackend`: Google's task code may send usage logs, and this package cannot turn that off.
4. Install the embedder from the catalog (`MediaPipeEmbedders`). The backend claims only the catalog's install names, never an app's own `.tflite`.
5. The embedder takes images only (JPEG, PNG) and runs on the CPU only. `preferredBackend: gpu` or `npu` throws `EmbeddingLoadException`; nothing falls back to the CPU.
6. Hosts: Android arm64 with `minSdk` 28, iOS arm64 from 15.0, macOS 15.0 or newer on Apple silicon (an older macOS is refused at load with `EmbeddingLoadException`), and the web; the load needs `supportImage: true`. Linux and Windows are not supported. The build hook refuses Intel macOS and the Intel iOS simulator; the Android x86_64 emulator is not a host.
7. An app with this package needs Flutter 3.47.5.

## Setup

```sh
flutter pub add flutter_edge_ai flutter_edge_ai_mediapipe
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
  EmbeddingInput.image(bytes), // JPEG or PNG bytes
  taskType: TaskType.sentenceSimilarity,
);
```

The model is MobileNetV3-small: one 1024-value vector per image. Google's own loader decodes the image, EXIF orientation included. A vector that is all zeros or not finite is an `EmbeddingEngineException`; after a failure Google's runtime reports, the task is closed and created again before the next call.

For an image search index, hand this embedder to `flutter_edge_ai_rag` as in the flutter-edge-ai-rag skill. Its vectors compare only with vectors of the same embedder: keep them in their own index.

## Platforms

- **Android:** `minSdk` 28 (Google's libraries are built for Android 9). The vision runtime adds 19.1 MB to an arm64 APK (`libmediapipe_tasks_vision.so`, stored uncompressed); ship an AAB or `abiFilters 'arm64-v8a'`.
- **iOS:** arm64, 15.0 or newer. Bare `use_frameworks!` and `use_frameworks! :linkage => :static` both work. The pod carries a privacy manifest (PrivacyInfo.xcprivacy) for the required-reason APIs Google's libraries call.
- **macOS:** 15.0 or newer, Apple silicon only. The app must exclude x86_64: add `ARCHS = arm64` and `EXCLUDED_ARCHS = x86_64` to `macos/Runner/Configs/AppInfo.xcconfig`, or the release build (`flutter build macos`, universal by default) fails in `mediapipe_vision`'s build hook, which refuses macos/x64. The app needs the `com.apple.security.network.client` entitlement for the model download.
- **Web:** no `<script>` to add. `@mediapipe/tasks-vision` is pinned by `mediapipe_core` and loaded from jsDelivr; to self-host, set MediaPipeWebRuntime.baseUrl (exported by `package:mediapipe_vision/mediapipe_vision.dart`) before the first task. A Content Security Policy must allow its origin and `odml.pa.googleapis.com`.
- **Build hook:** the `mediapipe_vision` `tasks` user define needs no change for `image_embedder`.

## Usage logging

Google's task code may send usage logs (the task, latencies and input counts, never the image; on mobile also the app's id and version) once a Google task exists. Describe it in the App Store privacy answers and the Play Data safety form, and on the web allow `odml.pa.googleapis.com` and `cdn.jsdelivr.net`, or self-host the runtime.

## Upgrading from 1.x (`.task` models)

After the upgrade a `.task` or `.bin` model fails at `getActiveModel` with "No inference engine can handle this model", and the error names the removal. Install the model's `.litertlm` build and register `LiteRtLmEngine()`:

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

await FlutterEdgeAi.initialize(inferenceEngines: [LiteRtLmEngine()]);
await FlutterEdgeAi.installModelFromCatalog(
  LiteRtLmModels.gemma4E2bIt.generic,
).install();
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
```

What changes on `.litertlm`: `maxTokens` is raised to 1024 on the CPU and the GPU, `maxOutputTokens` caps the reply, unset sampling comes from the model file, and response formats and tool choice work. Gemma 3 1B, Gemma 3 270M, DeepSeek R1, Qwen 2.5 and Phi-4 Mini have no `.litertlm` web build: on the web use Gemma 4 E2B's web build (`LiteRtLmModels.gemma4E2bIt.webGpu`), `flutter_edge_ai_onnx` or built-in AI, or keep `flutter_edge_ai_mediapipe: ^1.4.0`.
