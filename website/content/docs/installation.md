---
title: Installation
description: Add the packages, register engines, and complete per-platform setup for iOS, Android, Web, and Desktop.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

Flutter Edge AI is a small **core** package plus **opt-in** packages for each
engine / backend, so your app only pulls the native weight it actually uses. Add the core package, then the packages for the model
formats and features you need.

## 1. Add packages to `pubspec.yaml`

```
dependencies:
  flutter_edge_ai: ^2.9.7                      # Core — always required (no engine on its own); needs Flutter 3.47

  # Inference engines — add at least one:
  flutter_edge_ai_litertlm: ^1.26.0            # .litertlm models (FFI; mobile + desktop + web) + LiteRtEmbeddingBackend
  flutter_edge_ai_builtin_ai: ^0.6.0           # OS system models — Gemini Nano (Android) / Apple FM (iOS 26+/macOS 26+) / Windows AI Foundry / Chrome Prompt API (Web) — needs Flutter 3.47
  flutter_edge_ai_onnx: ^0.12.0                 # ONNX models — ORT-GenAI (FFI, native) / Transformers.js (web) + OnnxEmbeddingBackend, OnnxSttBackend
  flutter_edge_ai_llama: ^0.7.0                # .gguf models — llama.cpp through llamadart, + LlamaEmbeddingBackend (EmbeddingGemma 2 text, native and web) (see /docs/llama)

  # Optional — text-embedding tokenizer implementations (.tflite / .onnx models; an EmbeddingGemma 2 .litertlm needs none):
  flutter_edge_ai_embeddings: ^2.3.4           # embedding tokenizer implementations (Gemma SentencePiece, BERT WordPiece), registered via embeddingTokenizers: (needs a backend, e.g. LiteRtEmbeddingBackend above)

  # Optional — image embeddings with Google's MediaPipe Image Embedder:
  flutter_edge_ai_mediapipe: ^2.0.0            # MediaPipeEmbeddingBackend (Android, iOS, macOS 15+, web) — needs Flutter 3.47.5

  # Optional — independent RAG orchestration plus one storage provider:
  flutter_edge_ai_rag: ^1.3.2               # RagIndex, profiles, filters — needs Flutter 3.47
  flutter_edge_ai_qdrant: ^2.3.0            # qdrant-edge; fastest on native
  flutter_edge_ai_sqlite: ^2.3.1            # sqlite-vec / vec0; all platforms incl. web — needs Flutter 3.47
  # flutter_edge_ai_any: ^0.2.2             # experimental: any-sync store synced between a user's devices; native only, LAN for now; needs Flutter 3.47

  # Optional — on-device speech (STT + TTS):
  flutter_edge_ai_speech: ^0.8.2               # transcribe audio + synthesize speech (on-device STT + TTS; native only) + voice loop

  # Optional — on-device agent skills:
  flutter_edge_ai_agent: ^0.5.1                # agent skills the model runs itself (text / JS / native-intent / MCP)

  # Optional — memory diagnostics (Android + iOS + macOS + Linux + Windows):
  flutter_edge_ai_diagnostics: ^0.6.1          # what a model costs in memory the OS cannot reclaim, read from the OS
```

**Pick by need:**

| You want to… | Add |
|---|---|
| Run `.litertlm` models on any platform, desktop included (see [Models](/docs/models)) | `flutter_edge_ai_litertlm` |
| Run the OS system model with no download (Gemini Nano / Apple FM / Windows AI Foundry / the browser Prompt API) | `flutter_edge_ai_builtin_ai` |
| Run ONNX models — ORT-GenAI (native) or Transformers.js (Web) | `flutter_edge_ai_onnx` |
| Run `.gguf` models (llama.cpp) | `flutter_edge_ai_llama` (see [setup](/docs/llama)) |
| Generate text embeddings with EmbeddingGemma 2 (`.litertlm`) | `flutter_edge_ai_litertlm` (`LiteRtEmbeddingBackend`) alone |
| Embed images with EmbeddingGemma 2 (the 440m or 740m `.litertlm`) | `flutter_edge_ai_litertlm` (`LiteRtEmbeddingBackend`) alone |
| Embed audio, or several parts in one vector, with EmbeddingGemma 2 (the 740m `.litertlm`) | `flutter_edge_ai_litertlm` (`LiteRtEmbeddingBackend`) alone |
| Generate text embeddings with EmbeddingGemma 2 (`.gguf`) | `flutter_edge_ai_llama` (`LlamaEmbeddingBackend`), no tokenizer package; on iOS/macOS also `llamadart_llama_cpp_flutter`; see [llama.cpp](/docs/llama) |
| Generate text embeddings with EmbeddingGemma 1 / Gecko (`.tflite`) | `flutter_edge_ai_embeddings` + `flutter_edge_ai_litertlm` (`LiteRtEmbeddingBackend`) |
| Generate text embeddings from ONNX/ORT models | `flutter_edge_ai_embeddings` + `flutter_edge_ai_onnx` (`OnnxEmbeddingBackend`) |
| Embed images with Google's MediaPipe Image Embedder | `flutter_edge_ai_mediapipe` (`MediaPipeEmbeddingBackend`, see [MediaPipe](/docs/mediapipe)) |
| On-device RAG on native, fastest (Android/iOS/desktop) | `flutter_edge_ai_rag` + `flutter_edge_ai_qdrant` |
| On-device RAG on web, or a portable/exact store on any platform | `flutter_edge_ai_rag` + `flutter_edge_ai_sqlite` (Flutter 3.47+) |
| A RAG store that syncs between one user's devices (experimental, native, LAN only for now) | `flutter_edge_ai_rag` + `flutter_edge_ai_any` (Flutter 3.47+) |
| Transcribe audio, synthesize speech, or run a voice loop on-device (STT + TTS + voice) | `flutter_edge_ai_speech` |
| Run on-device agent skills the model executes itself (text / JS / native-intent / MCP) | `flutter_edge_ai_agent` |
| Measure what a model costs in memory the OS cannot reclaim (Android + iOS + macOS + Linux + Windows) | [`flutter_edge_ai_diagnostics`](/docs/diagnostics) |

Core registers **no** AI runtime by itself — wire inference, embedding, and
speech packages in `FlutterEdgeAi.initialize(...)` below. RAG is independent:
construct `FlutterEdgeAiRag` with a storage provider. Run `flutter pub get` to
install.

<Info>

**Migrating from `flutter_gemma` or Flutter Edge AI 1.x?** See the
[Migration guide](/docs/migration). Version 2.0 moves RAG out of core and adds
durable embedding profiles.

</Info>

## 2. Initialize Flutter Edge AI

Call `await FlutterEdgeAi.initialize(...)` once in `main()` and **register the opt-in
packages you added** to `pubspec.yaml`. Core registers no engine on its own, so
without this step `getActiveModel()` / `getActiveEmbedder()` throw a clear
"add the engine package" error.

```dart
import 'package:flutter/widgets.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_embeddings/flutter_edge_ai_embeddings.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await FlutterEdgeAi.initialize(
    // Inference engines — add the ones whose packages you depend on:
    inferenceEngines: const [
      LiteRtLmEngine(),     // flutter_edge_ai_litertlm  — .litertlm models
      BuiltInAiEngine(),    // flutter_edge_ai_builtin_ai — Gemini Nano / Apple FM
    ],
    // Optional — embeddings (also usable by an independent RAG index):
    embeddingBackends: const [
      LiteRtEmbeddingBackend(), // flutter_edge_ai_litertlm
    ],
    // The tokenizer is registered separately — which family a model needs is a
    // property of the model, not of the engine that runs it.
    embeddingTokenizers: const [
      GemmaEmbeddingTokenizers(), // flutter_edge_ai_embeddings
    ],
    // Optional — on-device speech-to-text:
    sttBackends: const [
      LiteRtSttBackend(), // flutter_edge_ai_speech
    ],
    // Optional — on-device text-to-speech:
    ttsBackends: const [
      LiteRtTtsBackend(), // flutter_edge_ai_speech
    ],
    // Common settings:
    // String.fromEnvironment yields '' when the define is absent, and an
    // empty token still sends a bare `Authorization: Bearer` header. Pass
    // null instead so the request goes out unauthenticated.
    huggingFaceToken: const String.fromEnvironment('HUGGINGFACE_TOKEN').isNotEmpty
        ? const String.fromEnvironment('HUGGINGFACE_TOKEN')
        : null,
    maxDownloadRetries: 10,
  );

  runApp(MyApp());
}
```

**Which parameter ← which package:**

| Parameter | Provided by | Notes |
|---|---|---|
| `inferenceEngines: [LiteRtLmEngine()]` | `flutter_edge_ai_litertlm` | `.litertlm` (mobile + desktop + web) |
| `inferenceEngines: [OnnxEngine()]` | `flutter_edge_ai_onnx` | ONNX models — ORT-GenAI (FFI: macOS arm64, Linux x64, Windows x64, Windows ARM64, Android arm64, iOS arm64) or Transformers.js (Web) |
| `inferenceEngines: [BuiltInAiEngine()]` | `flutter_edge_ai_builtin_ai` | the OS model, `ModelFileType.builtIn` (Android, iOS, macOS, Windows, Web) |
| `inferenceEngines: [LlamaEngineProvider()]` | `flutter_edge_ai_llama` | `.gguf` models via llama.cpp, `ModelFileType.gguf` (mobile + desktop + web) — [llama.cpp](/docs/llama) |
| `embeddingBackends: [LiteRtEmbeddingBackend()]` | `flutter_edge_ai_litertlm` | embeddings: EmbeddingGemma 2 `.litertlm` (text, images, audio; native and WebGPU) and `.tflite` models |
| `embeddingBackends: [OnnxEmbeddingBackend()]` | `flutter_edge_ai_onnx` | text embeddings from ONNX/ORT models |
| `embeddingBackends: [MediaPipeEmbeddingBackend(usageLogging: GoogleUsageLogging.acknowledged)]` | `flutter_edge_ai_mediapipe` | image embeddings (Google's Image Embedder; Android, iOS, macOS 15+, web) |
| `embeddingBackends: [LlamaEmbeddingBackend()]` | `flutter_edge_ai_llama` | EmbeddingGemma 2 `.gguf` text embeddings, native and web (automatic placement: GPU on Apple silicon and iOS devices; CPU on Android, iOS simulators and macOS x64; Linux and Windows the SDK's own choice, Vulkan where available); the GGUF carries its own tokenizer — see [llama.cpp](/docs/llama) |
| `embeddingTokenizers: [GemmaEmbeddingTokenizers()]` | `flutter_edge_ai_embeddings` | required by `LiteRtEmbeddingBackend` and `OnnxEmbeddingBackend` for `.tflite` and `.onnx` models — on the web for `.onnx` only, since LiteRT.js tokenizes `.tflite` in the browser; an EmbeddingGemma 2 `.litertlm` carries its own tokenizer |
| `sttBackends: [LiteRtSttBackend()]` | `flutter_edge_ai_speech` | speech-to-text (native only) |
| `sttBackends: [OnnxSttBackend()]` | `flutter_edge_ai_onnx` | speech-to-text for Whisper ORT-GenAI folders (macOS arm64, Linux x64, Android arm64) — [ONNX Runtime](/docs/onnx#speech-to-text--onnxsttbackend) |
| `ttsBackends: [LiteRtTtsBackend()]` | `flutter_edge_ai_speech` | text-to-speech (native only) |

Add only the runtimes you ship. Passing several engines lets one app run
several formats — the registry routes each model to the engine that handles
its file type. No engine runs `.task` / `.bin` models since
`flutter_edge_ai_mediapipe` 2.0.0 (see [MediaPipe](/docs/mediapipe#removed-in-200)). For RAG, register
`SqliteVectorStoreProvider()` or `QdrantVectorStoreProvider()` on a separate
`FlutterEdgeAiRag` instance; see [Embeddings & RAG](/docs/embeddings-and-rag).

**Common settings:**

- `huggingFaceToken`: authentication token for gated models (Gemma3n, Gemma 3 1B / 270M, EmbeddingGemma 1).
- `maxDownloadRetries`: number of retry attempts for failed downloads (default: 10).
- `webStorageMode` **(Web only)**: storage strategy for model files (default: `cacheApi`).
  - `WebStorageMode.cacheApi`: Cache API with Blob URLs (for models <2GB).
  - `WebStorageMode.streaming`: OPFS streaming (for large models >2GB like E4B, 7B).
  - `WebStorageMode.none`: no caching (ephemeral mode for testing).

  On the web, install and uninstall models from one tab of the app at a time:
  install records are not kept consistent between tabs (see
  [Troubleshooting → Web](/docs/troubleshooting#web), with the start clean-up
  of unrecorded downloads).

<Info>

Use `WebStorageMode.streaming` when shipping `.litertlm` web models: Gemma 4
E2B's web build is over the 2 GB limit of `cacheApi`.

</Info>

## 3. Platform-specific setup

<Warning>

Complete platform-specific setup before running a model.

</Warning>

### iOS

Required by any of these packages: `flutter_edge_ai_litertlm`, `flutter_edge_ai_mediapipe`,
`flutter_edge_ai_onnx`, `flutter_edge_ai_llama`, `flutter_edge_ai_builtin_ai` and/or
`flutter_edge_ai_speech`.

**Set the minimum iOS version to 15.0** — or **16.4** with
`flutter_edge_ai_llama`, whose llama.cpp companion needs it, and **15.1** with
`flutter_edge_ai_onnx`, whose iOS ONNX Runtime is built for it. Core,
`flutter_edge_ai_litertlm`, `flutter_edge_ai_mediapipe` and embeddings build
from 15.0.

On **macOS** the minimum is **14.0** with `flutter_edge_ai_litertlm` (and so
speech) or `flutter_edge_ai_llama`, **15.0** with `flutter_edge_ai_mediapipe`,
and **12.0** with `flutter_edge_ai_builtin_ai`. A macOS app with
`flutter_edge_ai_mediapipe` must also exclude x86_64: add `ARCHS = arm64` and
`EXCLUDED_ARCHS = x86_64` to `macos/Runner/Configs/AppInfo.xcconfig`, or the
release build (universal by default) fails in `mediapipe_vision`'s build hook,
which refuses macos/x64.

**Where you set it depends on the dependency manager.** Swift Package Manager is the
default, and an SPM-only app has no `Podfile` at all: set the **iOS Deployment
Target** on the Runner target in Xcode. Neither iOS nor macOS needs a Podfile step
(an old macOS block can be removed, see [Desktop → macOS](/docs/desktop#macos)).
`flutter_edge_ai_mediapipe` ships no `Package.swift`, so an app using it also gets a
`Podfile`; set the platform there as well:

```
platform :ios, '15.0'
```

Declare `platform` only once — CocoaPods rejects a second one with
`Invalid Podfile file: The target 'Pods' already has a platform set`.

**Change the linking type** of pods to static in `Podfile`:

```
use_frameworks! :linkage => :static
```

**Enable file sharing** in `Info.plist`:

```
<key>UIFileSharingEnabled</key>
<true/>
```

**Add a network access description** in `Info.plist` (for development):

```
<key>NSLocalNetworkUsageDescription</key>
<string>This app requires local network access for model inference services.</string>
```

**Enable performance optimization** in `Info.plist` (optional):

```
<key>CADisableMinimumFrameDurationOnPhone</key>
<true/>
```

**Add memory entitlements** in `Runner.entitlements` (for large models):

```
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.developer.kernel.extended-virtual-addressing</key>
	<true/>
	<key>com.apple.developer.kernel.increased-memory-limit</key>
	<true/>
	<key>com.apple.developer.kernel.increased-debugging-memory-limit</key>
	<true/>
</dict>
</plist>
```

### Android

Release builds need `<uses-permission android:name="android.permission.INTERNET"/>`
in `android/app/src/main/AndroidManifest.xml` to download models (Flutter's
template adds it only to the debug and profile manifests).

**Add-to-app hosts must declare the Kotlin Gradle Plugin themselves.** Flutter
auto-applies KGP to plugin modules only when the host provides it, so a Java-only native
host fails with `Could not find method kotlin()`. Add KGP to the host's root
`buildscript`/`plugins {}`. A normal `flutter build` app needs nothing — Flutter's own
Gradle plugin carries KGP.

**GPU and NPU (any engine): nothing to add to the manifest.** `flutter_edge_ai`'s
own manifest declares the libraries, and the manifest merger folds them into your
app. If you pin or audit the merged manifest, it must contain these. Without
`libvndksupport.so` the GPU does not work on Android 12 and later.

```
<uses-native-library android:name="libvndksupport.so" android:required="false"/>
<uses-native-library android:name="libOpenCL.so" android:required="false"/>
<uses-native-library android:name="libOpenCL-car.so" android:required="false"/>
<uses-native-library android:name="libOpenCL-pixel.so" android:required="false"/>
<uses-native-library android:name="libcdsprpc.so" android:required="false"/>
<uses-native-library android:name="libedgetpu_litert.so" android:required="false"/>
<uses-native-library android:name="libedgetpu_util.so" android:required="false"/>
```

It also declares the MediaTek NeuroPilot libraries; the full list is in `flutter_edge_ai`'s `android/src/main/AndroidManifest.xml`.

**NPU (opt-in).** A bundle compiled for a Qualcomm, Google Tensor or MediaTek NPU
needs that vendor's flag in the app's `pubspec.yaml` (the workspace root's, if the
app is a pub workspace member): `qualcomm_npu`, `google_tensor_npu` or
`mediatek_npu`.

```
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true
```

The build then downloads the vendor's libraries and bundles them. Without the flag
the bundle is refused with a message that says how to enable it. Devices, licences,
sizes and offline builds: [LiteRT-LM → NPU](/docs/litertlm#npu).

<Info>

`flutter_edge_ai_litertlm` is delivered as a Native-Assets dylib (no Java
classes), so it needs no ProGuard rules.

</Info>

<Info>

**`flutter_edge_ai_builtin_ai`** needs **`minSdk 26`** and **Kotlin 2.3.21** in
your app; below 26 the manifest merger fails. It brings `firebase-ai` and
`firebase-ai-ondevice` into the Android build through `flutter_local_ai`, which add
network permissions and Firebase's initialization provider to the app manifest;
this package uses neither. On AGP 9 keep `android.builtInKotlin=false`, which is
what Flutter's migrator writes: `true` fails for any app with a plugin that applies
the Kotlin Gradle plugin itself.

</Info>

#### Android architecture support

Everything backed by `libLiteRtLm` (`.litertlm` inference,
including its vision and audio input, embedding via LiteRT FFI, speech) is
**`arm64-v8a` only**:

| Android feature | arm64-v8a | x86_64 | armeabi-v7a |
|---|:---:|:---:|:---:|
| `.litertlm` (FFI) | ✅ | ❌ | ❌ |
| Embedding (LiteRT FFI) | ✅ | ❌ | ❌ |
| Speech STT + TTS (LiteRT FFI) | ✅ | ❌ | ❌ |

If your app uses only the arm64-only features, restrict the build to arm64 so the
Play Store does not offer broken APKs to incompatible devices. Flutter's Gradle
plugin already puts its own ABIs (`armeabi-v7a` among them) into
`ndk.abiFilters`, so clear the set before adding arm64; adding alone keeps the
32-bit slice:

```
android {
    defaultConfig {
        ndk {
            abiFilters.clear()
            abiFilters 'arm64-v8a'
        }
    }
}
```

In a Kotlin build script (`build.gradle.kts`):

```
android {
    defaultConfig {
        ndk {
            abiFilters.clear()
            abiFilters += "arm64-v8a"
        }
    }
}
```

With `--split-per-abi`, leave the filters to Flutter and pass
`--target-platform android-arm64` instead: explicit NDK filters and ABI splits
conflict in the Android Gradle Plugin.

<Warning>

Anything backed by `libLiteRtLm.so` on Android — `.litertlm` inference,
embeddings, and speech (STT + TTS) — requires **minSdk 30**: the library depends on
API 30+ Bionic syscalls (`pthread_cond_clockwait`, `sem_clockwait`) that cannot
be shimmed on older devices. `flutter_edge_ai_mediapipe` 2.0.0 needs **minSdk 28**
(Google's vision libraries are built for Android 9) and runs on `arm64-v8a`
only.

</Warning>

### Web

On web, LiteRT-LM runs on the GPU (WebGPU); ONNX honours
`PreferredBackend.cpu` by pinning WASM.

**Every web app** needs flutter_edge_ai's model storage helpers. Copy `cache_api.js`
and `opfs_helper.js` from the `flutter_edge_ai` package's `web/` directory into
your app's `web/` (find the package directory with
`grep -A1 '"name": "flutter_edge_ai"' .dart_tool/package_config.json`), then load
them in `web/index.html` by adding the following within the `<head>` section:

```
<script src="cache_api.js"></script>
<script src="opfs_helper.js"></script>
```

Then add the CDN script(s) for the **engine package(s) you use**.

**`flutter_edge_ai_mediapipe`** (image embeddings) needs no script: its
runtime is loaded by `mediapipe_core` (see [MediaPipe](/docs/mediapipe#platform-setup)).

**`flutter_edge_ai_litertlm`** (`.litertlm` language models and EmbeddingGemma 2
embedders; early preview, on `@litert-lm/core` 0.21.0). Import exactly this
version:

```
<script type="module">
window.litertLmReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.21.0/+esm');
  window.litertLm = m;
  return m;
})();
</script>
```

A language model must be a build made for the web: Gemma 4 E2B's GPU export
(`LiteRtLmModels.gemma4E2bIt.webGpu`: text, images and audio; 2.34 GB, so install
it with `WebStorageMode.streaming`). EmbeddingGemma 2 uses its generic bundles.
Both need a browser with WebGPU; there is no CPU fallback. A page without
`window.litertLm` fails the load with an error that quotes the line to add.

**`flutter_edge_ai_onnx`** (ONNX models on Web): generation runs on
[Transformers.js](https://huggingface.co/docs/transformers.js) v4, embeddings
on onnxruntime-web. Both are readiness-handshake shims, same shape as the
`litertLmReady` promise above:

```
<script type="module">
window.transformersReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@huggingface/transformers@4.3.1');
  window.transformers = m;
  return m;
})();
</script>

<script type="module">
window.ortReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/ort.bundle.min.mjs');
  m.env.wasm.wasmPaths = 'https://cdn.jsdelivr.net/npm/onnxruntime-web@1.30.0/dist/';
  window.ort = m;
  return m;
})();
</script>
```

Only add the shim(s) for the arm(s) you use — `transformersReady` for
`OnnxEngine`, `ortReady` for `OnnxEmbeddingBackend`.

**`LiteRtEmbeddingBackend`** (web embeddings, `flutter_edge_ai_litertlm`): runs on
LiteRT.js, which needs the four files in `flutter_edge_ai_litertlm`'s `web/`
copied into your app's `web/`: `litert_embeddings.js`, `sentencepiece.js`,
`litert.js` and `tensorflow.js`. The first imports the other three by relative
path — they are one bundle in four pieces — so they sit together and the entry
module is loaded locally:

```
<script type="module" src="litert_embeddings.js"></script>
```

Copy the four files again after every `flutter_edge_ai_litertlm` upgrade. A copy
too old for this version fails `getActiveEmbedder()` with an
`EmbeddingLoadException` that names `litert_embeddings.js`. Copies from 1.20.0 to
1.22.2 load but return NaN or zero vectors on WebGPU: replace them, and rebuild any
index made with them. These four files serve `.tflite` embedding models;
EmbeddingGemma 2 needs only the module script above.

The WASM runtime underneath comes from a pinned CDN copy by default
(`flutter_edge_ai_litertlm`) — nothing else to install. To serve it
yourself, copy `node_modules/@litertjs/core/wasm/` into `web/wasm/` and set
`LiteRtWebRuntime.wasmPath = '/wasm/';` before `getActiveEmbedder()`, which loads the runtime. See
[`flutter_edge_ai_litertlm`'s embeddings on web](https://pub.dev/packages/flutter_edge_ai_litertlm#embeddings-on-web).

**`flutter_edge_ai_sqlite`** (web RAG): no `<script>`. Copy the package's
`web/rag/sqlite3.wasm` (a `sqlite3.wasm` with `sqlite-vec` statically linked)
into your app's web root as `rag/sqlite3.wasm`, and serve the app with the
cross-origin isolation headers OPFS persistence needs:

```
Cross-Origin-Opener-Policy: same-origin
Cross-Origin-Embedder-Policy: require-corp
```

<Info>

**Model compatibility:** native `.litertlm` models never work on web — use a
build made for the web: `LiteRtLmModels.gemma4E2bIt.webGpu`
for Gemma 4 E2B. The older `-web.litertlm` exports of Gemma 4 E2B and E4B are
withheld (see [Migration](/docs/migration)).

</Info>

### Desktop (macOS, Windows, Linux)

Desktop is served **primarily** by **`flutter_edge_ai_litertlm`** (`.litertlm`
files), whose native library is fetched at build time by the
package's Native-Assets hook (no manual download/bundling). **`flutter_edge_ai_onnx`**
([ONNX Runtime](/docs/onnx)) and **`flutter_edge_ai_llama`**
([llama.cpp](/docs/llama), `.gguf`) also run on all three desktop OSes
(macOS/Windows/Linux), and the OS built-in model is available via
**`flutter_edge_ai_builtin_ai`** on **macOS** and **Windows**
([Built-in AI](/docs/builtin-ai)), not on Linux.

**macOS:** a deployment target of 14.0 (15.0 with `flutter_edge_ai_mediapipe`,
which also needs `ARCHS = arm64` and `EXCLUDED_ARCHS = x86_64`), with Swift
Package Manager on or off.

See [Desktop Support](/docs/desktop) for the full per-platform reference (macOS
deployment target, entitlements, Windows DLL loading — no VC++
redistributable needed — Linux Vulkan driver, and known limitations).

## Platform & architecture support

`flutter_edge_ai_litertlm`, `flutter_edge_ai_speech` and the LiteRT embedders
ship prebuilts only for the architectures below. Other ABIs fail at native load
with a typed error.

| Platform | Supported architecture | Not supported |
|---|---|---|
| Android | `arm64-v8a` (full) | `armeabi-v7a`, `x86_64` |
| iOS device | `arm64` | — |
| iOS Simulator | `arm64` (Apple Silicon Mac) | `x86_64` (Intel Mac) |
| macOS | `arm64` (Apple Silicon) | `x86_64` (Intel Mac) |
| Linux | `x86_64`, `arm64` | — |
| Windows | `x86_64` | `arm64` |

`flutter_edge_ai_onnx` also runs on Windows ARM64 (and has no Linux arm64
build), and `flutter_edge_ai_llama` follows llamadart's targets (its Android
build includes `x86_64`) — see
[ONNX](/docs/onnx) and [llama.cpp](/docs/llama).

For development, prefer an Apple Silicon Mac — the Android emulator runs
`arm64-v8a` natively, and macOS / iOS Simulator builds are arm64.

## HuggingFace authentication

Many models require authentication to download from HuggingFace. **Never commit
tokens to version control.**

### Recommended: `config.json` pattern

Create a config template `config.json.example`:

```
{
  "HUGGINGFACE_TOKEN": ""
}
```

Copy it and add your token from
[huggingface.co/settings/tokens](https://huggingface.co/settings/tokens):

```
cp config.json.example config.json
```

Add `config.json` to `.gitignore`, then run with the config:

```
flutter run --dart-define-from-file=config.json
```

Access it in code:

```dart
void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  const token = String.fromEnvironment('HUGGINGFACE_TOKEN');

  await FlutterEdgeAi.initialize(
    huggingFaceToken: token.isNotEmpty ? token : null,
    // plus inferenceEngines / embeddingBackends from step 2
  );

  runApp(MyApp());
}
```

### Which models require authentication?

**Gated (auth required):** Gemma3n (E2B, E4B), Gemma 3 1B, Gemma 3 270M,
EmbeddingGemma 1 (`.tflite`). EmbeddingGemma 2 is public.

For every other model, see the HF token column on [Models](/docs/models).

To use a gated repo: visit the model page → "Request Access" button.

## Logging

In release builds Flutter Edge AI's internal log prints the start-up notices
about active models that could not be restored — model output,
prompts, and conversation history are never written to logcat / syslog. In
debug builds it's shown according to `FlutterEdgeAi.logLevel`:

| Level | What it prints (debug builds) |
|---|---|
| `EdgeAiLogLevel.none` | Nothing from this log, the restore notices included. |
| `EdgeAiLogLevel.info` *(default)* | Lifecycle, errors, diagnostics. **No** model output / prompts. |
| `EdgeAiLogLevel.verbose` | Everything above **plus** model output, prompts, and conversation history. |

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';

// See the model's generated tokens and prompts while debugging:
FlutterEdgeAi.logLevel = EdgeAiLogLevel.verbose;

// Or silence this log, the restore notices included:
FlutterEdgeAi.logLevel = EdgeAiLogLevel.none;
```

Release builds keep one part of this log, the restore notices, and
`EdgeAiLogLevel.none` silences them too; under `WebStorageMode.none` the
notices about model files that are gone stay in the debug log, since no file
outlives a page load there. Some messages are printed in every build whatever
`logLevel` says: warnings about failures the app would not otherwise see, and
a few notices (for example the NPU's greedy-decoding note, once per engine, and the
hidden-reasoning note, once per chat). The level is
process-global and per-isolate; set it once at startup.
