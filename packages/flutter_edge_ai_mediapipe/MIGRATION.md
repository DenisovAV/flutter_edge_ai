# Migrating to flutter_edge_ai_mediapipe 2.0.0

2.0.0 turns the package into the MediaPipe Tasks connector: it adds image embeddings through Google's MediaPipe Image Embedder and **removes the `.task` LLM engine** (`MediaPipeEngine` and its Android, iOS and web code). Google moved MediaPipe LLM Inference to maintenance-only, with new features and optimizations focused on LiteRT-LM.

## Removed

- `MediaPipeEngine`, on every platform.
- The `package:flutter_edge_ai_mediapipe/pigeon.g.dart` library (`PlatformService`, its own `PreferredBackend` and codecs). The package's library never exported it, but its path was importable.
- The Android code (`com.google.mediapipe:tasks-genai`), the iOS `MediaPipeTasksGenAI` pods and the web `@mediapipe/tasks-genai` script.

With 2.0.0 no engine claims `ModelFileType.task` or `.binary`: `getActiveModel` on a stored `.task` model fails with core's "no inference engine" error.

## Moving a `.task` model to `.litertlm`

Add [`flutter_edge_ai_litertlm`](https://pub.dev/packages/flutter_edge_ai_litertlm), register `LiteRtLmEngine()` in `FlutterEdgeAi.initialize(inferenceEngines: …)`, and install the model's `.litertlm` build from the catalog:

```dart
await FlutterEdgeAi.installModelFromCatalog(
  LiteRtLmModels.gemma3_1bIt.q4Ekv4096,
).install();
```

| `.task` model | `.litertlm` build (`LiteRtLmModels`) | Web |
|---|---|---|
| Gemma 4 E2B / E4B (`-web.task`) | `gemma4E2bIt`, `gemma4E4bIt` (`generic`, `gpu`) | `gemma4E2bIt.webGpu` (2.34 GB GPU export); the E4B `web` build is withheld |
| Gemma 3n E2B / E4B | `gemma3nE2bIt`, `gemma3nE4bIt` (`generic`); these add audio | `gemma3nE2bIt.web`, `gemma3nE4bIt.web` |
| Gemma 3 1B | `gemma3_1bIt.q4Ekv4096` | none |
| Gemma 3 270M | `gemma3_270mIt.q8` | none |
| DeepSeek R1 Distill Qwen 1.5B | `deepseekR1DistillQwen1_5b.q8Ekv4096` | none |
| Qwen 2.5 1.5B Instruct | `qwen2_5_1_5bInstruct.q8Ekv4096` | none |
| Phi-4 Mini Instruct | `phi4MiniInstruct.q8Ekv4096` | none |
| FunctionGemma 270M | `functiongemma270mIt.generic`, `functiongemma270mFlutterDemo.q8Ekv1024` | none |
| Qwen 2.5 0.5B, SmolLM 135M | none | none |

A model with no web build has three other ways onto the web: ONNX (`flutter_edge_ai_onnx`, Transformers.js), the browser's own model (`flutter_edge_ai_builtin_ai`, Chrome Prompt API), or a Gemma 4 E2B web export. Which builds run where: <https://flutteredge.ai/docs/registry>.

A model already stored on the device as `.task` is not converted: uninstall it and install the `.litertlm` build. To ship a model as an app asset, add the `.litertlm` file and install it with `fileType: ModelFileType.litertlm` (`installModel` still defaults to `task`).

### What behaves differently on `.litertlm`

- `maxTokens` is the context window, and a CPU or GPU load raises a value below 1024 to 1024; MediaPipe kept a small value.
- `maxOutputTokens` caps the reply; MediaPipe ignored it.
- An unset `temperature`, `topK` or `topP` comes from the model file's own sampler, then from the family defaults.
- LoRA is a LiteRT-LM adapter (`.tflite`) passed as the session's `loraPath`, not a MediaPipe `.task` LoRA with its ranks.
- Response formats (`responseFormat`) and per-message tool choice work.
- On iOS the GPU works (a `.task` model on the iOS GPU never finished loading), and images and audio work on Gemma 3n and Gemma 4.

## Staying on 1.4.x

`flutter_edge_ai_mediapipe: ^1.4.0` keeps the `.task` engine and keeps resolving against core 2.9.x. The 1.x line is frozen: no new features, and 1.4.0 is its last release.

## Floors

| | 1.4.x | 2.0.0 |
|---|---|---|
| Flutter | >=3.47.0 | **>=3.47.5** |
| Android `minSdk` | 24 | **28** (Google's libraries are built for Android 9; `mediapipe_vision`'s build hook refuses a lower one) |
| `flutter_edge_ai` | >=2.9.4 <2.10.0 | >=2.9.5 <2.10.0 |
| iOS | 16.0 (MediaPipe GenAI) | **15.0** (Google's `MediaPipeTasksVisionC` is built for 15.0), arm64 only for the simulator |
| macOS (image embedder) | not supported | **15.0**, Apple silicon only (Google's vision dylib is built for macOS 15.0) |

New dependency: `mediapipe_vision` ^0.6.0 (Google's family; `mediapipe_core` 0.6 refuses any family below 0.6.0).

## What to change

- Replace `MediaPipeEngine()` with `LiteRtLmEngine()` and your `.task` models with their `.litertlm` builds (above), or pin `^1.4.0`.
- Remove the `@mediapipe/tasks-genai` script from `web/index.html`; the image embedder needs nothing there.
- Raise `minSdk` to 28 in `android/app/build.gradle(.kts)`, and Flutter to 3.47.5 or newer.
- iOS: the floor drops to 15.0, and the Flutter template's bare `use_frameworks!` works again (the GenAI pods needed `:linkage => :static`).
- **Intel builds are refused.** `mediapipe_vision`'s build hook has no library for Intel macOS or the Intel iOS simulator (`mediapipe_core`'s family table has no `macos/x64` or `ios-simulator/x64` runtime), so an app that depends on this package and builds for either slice fails with the hook's own error, which names the setting to change. Not run here.
- On macOS the embedder needs macOS 15.0 or newer; set the app's deployment target to 15.0.
- macOS apps must exclude x86_64: add `ARCHS = arm64` and `EXCLUDED_ARCHS = x86_64` to `macos/Runner/Configs/AppInfo.xcconfig`, or the release build (`flutter build macos`, universal by default) fails in `mediapipe_vision`'s build hook, which refuses macos/x64.
- To keep the Android download small, ship an AAB or set `abiFilters 'arm64-v8a'`: the family adds libraries for armeabi-v7a and x86_64 too.
- Using `MediaPipeEmbeddingBackend` requires `usageLogging: GoogleUsageLogging.acknowledged`; read "Google's usage logging" in the README first.
