---
title: Troubleshooting
description: Common issues — downloads, memory, iOS simulator GPU, Android minSdk, web caching, and desktop storage.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

Common issues and fixes. For desktop-specific problems (Linux native logs,
glibc, Windows DXC, stale GPU shader cache) see
[Desktop Support → Troubleshooting](/docs/desktop#troubleshooting).

## Downloads

- **Interrupted downloads** continue from their partial data when the server allows it (a strong ETag and range requests; the Hugging Face CDN does). Otherwise flutter_edge_ai retries with exponential backoff and **restarts** the download. Tune the attempt count via `maxDownloadRetries` in `FlutterEdgeAi.initialize(...)` (default: 10).
- **Large downloads on Android**: a download that runs past Android's 9-minute worker limit continues from its partial data (on a server with a strong ETag and range requests, Hugging Face included). Pass `foreground: true` to get a foreground service (which shows a notification) so a download keeps running while the app is in the background. The default (`null`) does not configure a notification, and without one the platform never starts the service — so the size threshold alone does nothing. iOS uses native URLSession and needs no special handling. See [Models → downloads](/docs/models#android-foreground-service-large-downloads).
- **Using `background_downloader` in your own app too?** flutter_edge_ai keeps its downloads in its own task group and does not listen to `FileDownloader().updates`, so that stream stays yours.
- **Custom servers on Web** must enable CORS headers. HuggingFace is already configured correctly; for Firebase Storage see the [CORS configuration docs](https://firebase.google.com/docs/storage/web/download-files#cors_configuration).

### Gated models / download errors (401, 403)

`installModel(...).install()` throws a public `DownloadException` carrying a sealed `DownloadError`, so you can react to gated HuggingFace models (HTTP 401/403) by **type** instead of substring-matching error strings:

```dart
try {
  await FlutterEdgeAi.installModel(modelType: ModelType.gemmaIt)
      .fromNetwork(url, token: hfToken)
      .install();
} on DownloadException catch (e) {
  switch (e.error) {
    case UnauthorizedError():   // 401 — missing/invalid HuggingFace token
    case ForbiddenError():      // 403 — token lacks access to this gated model
      showGatedModelDialog();
    case NotFoundError():       // 404 — bad URL (use /resolve/main/, not /blob/main/)
      showNotFoundDialog();
    case RateLimitedError():    // 429
    case ServerError():         // 5xx
    case NetworkError():        // connectivity
    case CanceledError():       // user canceled
    case UnknownError():
      showRetryDialog(e.error.toUserMessage());
  }
}
```

For a **gated** model (401/403): pass a valid `huggingFaceToken` to `FlutterEdgeAi.initialize(...)` (or `token:` on `fromNetwork(...)`), open the model page on HuggingFace, accept its license, and request access. Each `DownloadError` also exposes `toUserMessage()`, `toTitle()`, `isRetryable`, and `requiresUserAction` for building UI.

<Info>

Auth errors (401/403/404) fail fast after one attempt — they are not retried. Only `NetworkError`, `ServerError`, and `RateLimitedError` are retryable (see `isRetryable`).

</Info>

## Memory

- **iOS:** ensure `Runner.entitlements` contains the memory entitlements and the deployment target is at least 15.0 (16.0 with `flutter_edge_ai_mediapipe`, 16.4 with `flutter_edge_ai_llama`) — in Xcode on the Runner target under SPM, or in the `Podfile` when one exists. See [Installation → iOS](/docs/installation#ios).
- **iOS, MediaPipe `.task` on GPU:** the app is terminated while the model loads, with the entitlements present and no crash report. Run `.task` models on `PreferredBackend.cpu` on iOS, or use the `.litertlm` build. See [MediaPipe → Backends](/docs/mediapipe#backends).
- Reduce `maxTokens` if you hit memory pressure — but **keep it at 1024 or higher for `.litertlm` models** (see "maxTokens vs maxOutputTokens" below). To shorten replies, use `maxOutputTokens`, not a smaller `maxTokens`.
- Use smaller models (1B-2B parameters) for devices with <6GB RAM. Gemma 4 E2B loads on the GPU of a 4 GB phone, but there set `activationDataType: ActivationDataType.float16`: at `float32` a long prompt can get the app killed (see [Wrong numbers on GPU](#wrong-numbers-on-gpu)).
- Close sessions and models when not needed; monitor usage with `sizeInTokens()`.
- To see what a model actually costs, measure the memory the OS cannot reclaim before and after loading it with [`flutter_edge_ai_diagnostics`](/docs/diagnostics) (Android + iOS + macOS + Linux + Windows). The RSS a profiler shows also counts mmapped weights the OS can drop, so it does not show that cost.

## maxTokens vs maxOutputTokens

`maxTokens` (on `getActiveModel`/`createModel`) is the **context window** — the total budget shared by the input (system prompt + history + your message) **and** the generated output (the KV-cache size). It is **not** the reply length.

`.litertlm` models need a context window of at least **1024**. On the CPU and the GPU a smaller `maxTokens` is raised to 1024 with a log warning. On `PreferredBackend.npu` the context is fixed by the compiled bundle (see [NPU](#npu)).

To limit how many tokens the model **generates**, use `maxOutputTokens` on `openSession` or `openChat` instead:

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 1024); // context window
final chat = await model.openChat(maxOutputTokens: 100);        // reply cap
```

(`maxOutputTokens` is honored on `.litertlm`, ONNX, `.gguf` and built-in AI on Android, iOS and macOS; the MediaPipe `.task` path has no session-level output cap and ignores it, and so does built-in AI on Windows and the Web.)

## iOS

- **Build issues:** ensure the minimum iOS version is at least 15.0 (16.0 with `flutter_edge_ai_mediapipe`, 16.4 with `flutter_edge_ai_llama`). If the app has a `Podfile` (any app using `flutter_edge_ai_mediapipe` does — it ships no `Package.swift`), also use static linking (`use_frameworks! :linkage => :static`) and reinstall with `cd ios && pod install --repo-update`. An SPM-only app has no `Podfile`; there the deployment target lives on the Runner target in Xcode.
- **Simulator GPU disabled:** iOS Simulator's Metal has a 256 MB single-allocation cap that LLM weight tensors exceed (e.g. Gemma 3 1B's KV cache alone is 288 MB). Use CPU on the simulator, or test GPU on a physical iPhone. This is a simulator limit, not a plugin bug.

## macOS

- **`The package product 'flutter-edge-ai-litertlm-product' requires minimum platform version 14.0 for the macOS platform`**, or CocoaPods' `required a higher minimum deployment target` naming `flutter_edge_ai_litertlm`: raise the Runner target's macOS deployment target to 14.0 in Xcode, and `platform :osx, '14.0'` in `macos/Podfile` if the app has one. See [Desktop → macOS](/docs/desktop#macos).
- **`incompatible architecture (have 'arm64', need 'x86_64')`:** LiteRT-LM ships for Apple silicon only. It does not run on an Intel Mac or in an x86_64 (Rosetta) process.
- **`library load disallowed by system policy`:** macOS refused a quarantined or un-notarized library. Notarize the app; for a local test build, remove the quarantine attribute with `xattr -dr com.apple.quarantine` on the app.
- **`have different Team IDs`:** macOS library validation refused a library. Sign the app and its frameworks with the same team, or add the `com.apple.security.cs.disable-library-validation` entitlement.

## Android

- **`.litertlm` models require minSdk 30.** `libLiteRtLm.so` depends on API 30+ Bionic syscalls (`pthread_cond_clockwait`, `sem_clockwait`) that can't be shimmed on older devices. `flutter_edge_ai_mediapipe` 2.0.0 needs minSdk 28 (Google's vision libraries); 1.x `.task` models work on lower API levels.
- **`.litertlm` / embeddings / vision are `arm64-v8a` only.** MediaPipe text inference (`.task` / `.bin`) also runs on `x86_64` and `armeabi-v7a`. If you only use arm64-only features, add `ndk { abiFilters 'arm64-v8a' }` (in `build.gradle.kts`: `ndk { abiFilters += listOf("arm64-v8a") }`) so the Play Store doesn't offer broken APKs. See [Installation → Android architecture](/docs/installation#android-architecture-support).
- **GPU:** nothing to add — the OpenCL `<uses-native-library>` entries come from the core plugin's own manifest through the manifest merger. If the GPU backend still falls back, check that the merged manifest contains `libvndksupport.so` and `libOpenCL.so`. See [Installation → Android](/docs/installation#android).
- **Google Play rejects the release: "Your app does not support 16 KB memory page sizes".** The native libraries this package ships are aligned to 16 KB, the Qualcomm NPU ones included. Run Google's `check_elf_alignment.sh` against your APK to find which library it is.
- **A `StateError` about `libLiteRtLm` when a model loads.** The app, or another package, loaded `libLiteRtLm` itself first, without `RTLD_GLOBAL` (as `System.loadLibrary` does). Load it with `RTLD_GLOBAL`, or leave the loading to this package. See [#447](https://github.com/DenisovAV/flutter_edge_ai/issues/447).

## Web

- **MediaPipe is GPU-only on web.** The web engine ignores `preferredBackend` and always runs on the browser's GPU (WebGPU). ONNX on web is the exception: `PreferredBackend.cpu` pins WASM there.
- **Mobile `.task` models often don't work on web** — use the `-web.task` (MediaPipe) export, or for LiteRT-LM a build made for the web: Gemma 4 E2B's GPU export (`LiteRtLmModels.gemma4E2bIt.webGpu`), or Gemma 3n's text-only web builds (`gemma3nE2bIt.web`, `gemma3nE4bIt.web`). A native `.litertlm` does not run on the web.
- **Memory / cache limits:**

| Browser | Max Model Size | Notes |
|---|---|---|
| **Chrome/Firefox** | ~2 GB | ArrayBuffer limit |
| **Safari** | — | ⚠️ Not suitable |

- **Large models (>2GB):** use `WebStorageMode.streaming` (OPFS) to bypass the ~2 GB blob limit. Check support with `await FlutterEdgeAi.isStreamingSupported()`. See [Installation → web storage](/docs/installation#2-initialize-flutter-edge-ai).
- **Storage modes:** `cacheApi` (default, persists across restarts, <2GB), `streaming` (OPFS, large models, requires Chrome 86+/Edge 86+/Safari 15.2+), `none` (ephemeral, testing only).
- **Install and uninstall from one tab at a time.** Right after an install ends, another tab may not see its record yet. The downloaded bytes are protected across tabs: an uninstall, a replacement or the start clean-up in another tab leaves a running install alone. An uninstall does not close a model open in another tab.
- **"This page has no Web Locks":** the browser has no `navigator.locks` (Chrome before 69, Firefox before 96, Safari before 15.4), or the page is not served over HTTPS. Keep the app to one tab there; the start clean-up is off.
- **Start clean-up:** at `initialize`, core deletes the entries of its Cache API cache `flutter_gemma_models` that no install record names, that no install is storing, and that are more than an hour old (an interrupted download). The age is the time core writes on each entry; for an entry from an earlier release it is its metadata, and an entry with neither stays. OPFS files are never touched. Keep your own data out of that cache.
- **Full quota:** when the Cache API is full, core deletes entries older than 30 days, except those an install record names.
- **Web `.tflite` embeddings are all zeros or NaN on WebGPU:** the app's `web/litert_embeddings.js` is a copy from `flutter_edge_ai_litertlm` 1.20.0 to 1.22.2. Copy the four files again from the version you use and rebuild the index; see [Migration](/docs/migration).

### LiteRT-LM on web (early preview)

Web `.litertlm` inference runs `.litertlm` models in the browser via the
upstream [`@litert-lm/core`](https://www.npmjs.com/package/@litert-lm/core)
package (WebGPU + WASM). It is an **early preview** and a subset of the native
path. MediaPipe `.task` on web is not subject to these limits, though MediaPipe
LLM Inference is maintenance-only — see [MediaPipe](/docs/mediapipe).

**Works on web `.litertlm`:** text generation (sync + streaming), multi-turn chat
with history, system instruction, **function calling / tool calls** (Gemma 4),
**thinking mode** (Gemma 4, and any model that writes `<think>` tags), **images and audio** with Gemma 4 E2B's GPU export
loaded with `supportImage`/`supportAudio` (`maxNumImages` counts a whole
conversation's images on the web), concurrent sessions (serialized), large
models via OPFS streaming.

**Not supported on web `.litertlm` yet:**

- ❌ **Images or audio without `supportImage`/`supportAudio`** — such a
  message throws `UnsupportedError` instead of being dropped.
- ❌ **LoRA weights** — `loraPath` throws `UnsupportedError` on the web; there
  LoRA works only with MediaPipe `.task` models (natively `.litertlm` takes
  one, see [LiteRT-LM](/docs/litertlm)).

<Info>

On Web, `.litertlm` images and audio need Gemma 4 E2B's GPU export on
`@litert-lm/core` 0.21.0, loaded with `supportImage`/`supportAudio`; a
compatible MediaPipe `.task` build also takes images.

</Info>

## Wrong numbers on GPU

**Gemma 4 copies digits wrongly out of a long prompt on some GPUs**, the same
way on every run. It happens when the model runs at half precision (`float16`)
with a prompt longer than about 2,000 tokens
([LiteRT-LM #4001](https://github.com/google-ai-edge/LiteRT-LM/issues/4001)).

A model installed as `ModelType.gemma4` and loaded with `maxTokens` above 2,048
and no `activationDataType` runs at full precision on the GPU by itself. If you
set `float16`, or see this with another model, ask for full precision:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  preferredBackend: PreferredBackend.gpu,
  activationDataType: ActivationDataType.float32,
);
```

`float32` has a cost. The first token comes later on every GPU. Decode speed
barely changes on Apple GPUs and flagship Adreno, and drops by about 25% on a
mid-range Mali and 40% on an entry-level Adreno. It also needs more memory, which
an Android GPU shares with the system: on a 4 GB phone a long prompt can get the
app killed. An app for low-RAM phones should set
`activationDataType: ActivationDataType.float16`.

**Not on web.** The web engine ignores `activationDataType` — it has no such
setting — and so do MediaPipe, ONNX and built-in AI. On the engines that read
it, it reaches the text decoder only: the vision and audio encoders keep the
type the model file asks for.

Switching precision recompiles the model's GPU programs, which makes that load
slow: pick one precision per install rather than per request.

If the GPU engine cannot be created, the model falls back to the CPU **without an
exception**, only a WARNING line in the log: the digits are then right and the
model is far slower. Register `LiteRtLmEngine(backendFallback: false)` to get a
`BackendInitException` with LiteRT-LM's reason instead, or read the backend the
model actually got:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  preferredBackend: PreferredBackend.gpu,
  activationDataType: ActivationDataType.float32,
);
if (model.activeBackend != PreferredBackend.gpu) {
  // CPU fallback: right digits, but not the run you asked for.
}
```

## Qwen3 0.6B fails with "Failed to create engine"

A `Qwen3-0.6B.litertlm` from
[litert-community/Qwen3-0.6B](https://huggingface.co/litert-community/Qwen3-0.6B)
downloaded before 13 October 2026 fails at engine creation on every backend: its
tokenizer was replaced on that day. The installer does not fetch a file it already
has, so uninstall the model and install it again. See
[#659](https://github.com/DenisovAV/flutter_edge_ai/issues/659).

## NPU

**The model answers, fluently, about the beginning of a long prompt and ignores
the rest.** That is most Gemma 3 bundles on an NPU: every part of the prompt after
the first chunk is dropped, with no error. On Qualcomm the published 270M bundles
for SM8750 and SM8850 and the 1B `…_sm8750` and `…_sm8550` do it; the 1B
`…_sm8850` does not. Gemma 3 1B on MediaTek and the Intel Gemma 3 bundles do it
too. Run a **Gemma 4** bundle on the NPU, or the same model's generic bundle on
`PreferredBackend.cpu` / `.gpu` (a bundle compiled for an NPU is refused there with
a `LiteRtLmBundleException`). If you build a bundle with `npu_export`, calibrate it
on long prompts and, for Gemma 3 at prefill 128, keep `cache_length` at 896 or
below. Upstream:
[LiteRT-LM#3508](https://github.com/google-ai-edge/LiteRT-LM/issues/3508),
[litert-torch#1344](https://github.com/google-ai-edge/litert-torch/issues/1344).

Note that `maxTokens` is **not** clamped up to 1024 for a bundle compiled for an
NPU, unlike a generic one — the context is baked into the compiled bundle (4096 for
the Gemma 4 E2B NPU builds, 1280 for Gemma 3 1B and FastVLM, 4096 for Gemma 3
270M; the catalog's `requiredMaxTokens`), so keep `maxTokens` at or below it. A generic bundle is tried on
the NPU only where NVIDIA TensorRT-RTX compiles it on the device
(`nvidia_npu: true`, Linux x64 and Windows x64); elsewhere it has no NPU graph,
and LiteRT-LM would run it on the CPU and report `npu`. A bundle compiled for an
NPU never runs on the GPU or CPU, so the floor applies only to a generic
bundle, its NVIDIA attempt included.

**`PreferredBackend.npu` on Android falls back to GPU, or an NPU bundle fails
to load.** The Qualcomm QNN runtime is opt-in: set `qualcomm_npu: true` under
`hooks: user_defines: litertlm_dart:` in the app's pubspec, see
[LiteRT-LM → NPU](/docs/litertlm#npu). Without it a bundle compiled for
an NPU is refused with a `BackendInitException` whose
`NpuDispatchUnavailableException` names it. A generic bundle never runs on a
Qualcomm NPU, with or without the flag: it has no NPU graph, so `npu` falls back to GPU,
then CPU, for it, and the log says so. If it says the stack is not enabled although the flag is
set, the flag is in the wrong pubspec: in a pub workspace only the workspace
root's `user_defines` count. If the build fails fetching `qnn-runtime`, the
machine cannot reach Maven Central; set `qualcomm_npu_maven_url` to a mirror or
`qualcomm_npu_aar` to a local copy of the same AAR.

**`PreferredBackend.npu` on a Qualcomm Linux board falls back to GPU, or an NPU
bundle fails to load.** The same `qualcomm_npu: true` covers Linux arm64
builds. The `BackendInitException` for a bundle compiled for an NPU names
which of these is missing:
- The build did not bundle the stack — the flag is not set, or not in the
  workspace root's pubspec.
- `/dev/fastrpc-cdsp` does not exist — the board exposes no compute DSP.
- It, or `/dev/dma_heap/system`, is not accessible — add the user to group
  `fastrpc` (`sudo usermod -aG fastrpc $USER`) and log in again.
- `libcdsprpc.so.1` does not open — install Qualcomm's FastRPC
  (`qcom-fastrpc1` on Ubuntu).

If the build fails reading the QAIRT SDK, the machine cannot reach
`softwarecenter.qualcomm.com`; download `v2.53.0.261127.zip` elsewhere and set
`qualcomm_npu_qairt_zip` to its path. Do not set `DSP_LIBRARY_PATH`: FastRPC
prefers it over `ADSP_LIBRARY_PATH`, which is where the bundled Skels are
announced.

**A Google Tensor bundle fails to load.** The `BackendInitException` names the
cause: the app does not set `google_tensor_npu: true` (in a pub workspace, at the
root); the device runs Android below 16 (API 36) or a BP2A build; it is not a
Tensor SoC; or the Pixel's `libedgetpu_litert.so` did not open. A G5 bundle on a
G6 Pixel, or the reverse, is refused by LiteRT when the engine is created. It
never falls back to the GPU or the CPU.

**A MediaTek bundle fails to load.** The `BackendInitException` names the cause:
the app does not set `mediatek_npu: true` (in a pub workspace, at the root);
the device runs Android below 12 (API 31) or its SoC manufacturer is not
MediaTek; or none of the phone's NeuroPilot adapters (`libneuron_adapter_mgvi.so`,
`libneuronusdk_adapter*.mtk.so`, …) opened in the app, which means the phone's
vendor does not expose NeuroPilot to apps. A bundle compiled for another SoC is
refused when the engine is created. It never falls back to the GPU or the CPU.
A build without network access fails while fetching the dispatch AAR: download
it and set `mediatek_npu_aar: <path>`.

**`PreferredBackend.npu` is unavailable on a recent Snapdragon.** SoC coverage is
the runtime's, not ours: Snapdragon 8 Gen 5 (**SM8845** — OnePlus 15R, iQOO 15R
and the like) is not covered upstream, and a context compiled for SM8850 is
rejected by an SM8845 device even though both are Hexagon v81. Tracked at
[LiteRT#7516](https://github.com/google-ai-edge/LiteRT/issues/7516); note the
easily-confused naming — 8s Gen 4 is SM8735, not SM8845.

## Desktop storage locations

Desktop builds store downloaded models **outside** the user's `Documents/` folder
to avoid OneDrive / iCloud / Domain-Roaming sync corrupting FFI mmap of large
`.litertlm` files:

- **Windows:** `%LOCALAPPDATA%\flutter_gemma\` (never OneDrive-synced)
- **macOS:** `~/Library/Application Support/<bundle>/flutter_gemma/`
- **Linux:** `~/.local/share/<app>/flutter_gemma/`

The directory keeps its `flutter_gemma` name across the rename, so installed models stay found.

## Multimodal

- Ensure the model has a vision (or audio) encoder — see [Multimodal](/docs/multimodal) and [Models](/docs/models).
- Set `supportImage: true` (and `supportAudio: true` for audio) when creating the model. On MediaPipe (Android), pass `supportImage: true` to `openChat` as well, or the image is dropped.
- `No registered object with name: LlmVisionInferenceCalculator` on iOS: MediaPipe `.task` models take no images there. Use a `.litertlm` model.
- Check device memory — multimodal models require more RAM.
- Use the GPU backend for faster text decoding. An unset encoder backend
  follows the bundle: the section's `backend_constraint`, else the NPU it is
  compiled for, else CPU. Set `preferredVisionBackend`/`preferredAudioBackend`
  only where the section allows it
  (`(await readLiteRtLmBundleInfo(path)).audioEncoder?.backendConstraint`, or
  `visionEncoder`); the published Gemma 4 and Gemma 3n audio encoders declare
  cpu, and a backend the section excludes is refused before the model loads.
  See [Multimodal](/docs/multimodal).

## Native libraries fetched at build time

Some packages download their native library from a GitHub Release when you first
build for a platform, then cache it. LiteRT-LM (`litertlm_dart`, under
`flutter_edge_ai_litertlm`) caches each release in its own directory under
`~/.cache/litertlm_dart/native/` (`~/Library/Caches/…` on macOS,
`%LOCALAPPDATA%\…` on Windows); `flutter_edge_ai_onnx` and
`flutter_edge_ai_sqlite` cache under `~/.cache/flutter_gemma/native/`.

- **The build fails with a download error or an HTTP status.** The first build of
  each platform needs `github.com` reachable; an Android build with
  `flutter_edge_ai_onnx` also needs `repo1.maven.org`, and the `qualcomm_npu`
  opt-in needs Maven Central (Android) or `softwarecenter.qualcomm.com` (Linux
  arm64). In an air-gapped or proxied CI,
  copy the cache directories (`litertlm_dart/native` and `flutter_gemma/native`)
  from a machine that built the same package versions; for
  `flutter_gemma/native`, include its hidden version-marker files — a folder
  copied without them is discarded and fetched again. Only the
  Qualcomm NPU stack has settings that point the build at a mirror or a copy
  you vendor yourself (`qualcomm_npu_maven_url`, `qualcomm_npu_aar`,
  `qualcomm_npu_qairt_zip`; see [NPU](#npu)).
- **The build fails with `CHECKSUM MISMATCH`.** The bytes served do not match
  what the package version was pinned to. Re-run once to rule out a corrupt
  transfer. If it persists, the release asset was replaced after publication —
  do not work around it by clearing the checksum; report it.

## Another package bundles its own LiteRT-LM

**`The LiteRT-LM library at … is not the one litertlm_dart ships (it
lacks litert_lm_engine_settings_set_kernel_batch_size)`** — a `StateError` (an
`EmbeddingLoadException` for an embedder) when a `.litertlm` model, an embedder
or speech loads. Another package in the app ships its own LiteRT-LM under the
same library name — `llamadart` before 0.12.0 does by default (from 0.12.0 its
build hook leaves it out next to `flutter_edge_ai_litertlm`), and
`llamadart_litert_lm_flutter` links one through Swift Package Manager. On iOS
and macOS that app still builds: depending on the order of the app's
dependencies, Flutter renames our framework to `LiteRtLm1.framework`, and
`LiteRtLm.framework` is the other package's build, which
flutter_edge_ai_litertlm refuses rather than binds. On Android, Linux and
Windows the build fails instead.

For llamadart, upgrade it to 0.12.0 or later, or leave its LiteRT-LM runtime
out in the app's `pubspec.yaml` (the workspace root's, if the app is a workspace
member) and remove `llamadart_litert_lm_flutter` if the app depends on it; then
run `flutter clean` once:

```
hooks:
  user_defines:
    llamadart:
      llamadart_native_runtimes: [llama_cpp]
```

## Embeddings

- **`EmbeddingLoadException` naming `web/litert_embeddings.js`** on web, at the first `getActiveEmbedder()` after an upgrade of `flutter_edge_ai_litertlm`. Your app's `web/` still holds the copy of an earlier version. Copy all four files again from the package's `web/` (`litert_embeddings.js`, `sentencepiece.js`, `litert.js`, `tensorflow.js`). See [Installation → Web](/docs/installation#web).
- **`window.litertLm is not set`** on web (a `StateError`, or an `EmbeddingLoadException` for an EmbeddingGemma 2 embedder), when a `.litertlm` model or embedder loads. The runtime reads `@litert-lm/core` from `window.litertLm`, the whole module, which your `web/index.html` does not hand over. In its `@litert-lm/core` module script, replace `window.Engine = m.Engine;`, `window.EmbeddingEngine = m.EmbeddingEngine;` and `return m.Engine;` with `window.litertLm = m;` and `return m;`. See [Installation → Web](/docs/installation#web) and [Migration](/docs/migration).
- **`EmbeddingLoadException: EmbeddingGemma 2 on the web needs WebGPU`** on web, when an EmbeddingGemma 2 (`.litertlm`) embedder loads in a browser without WebGPU — no `navigator.gpu`, or no GPU adapter (WebGPU switched off, a blocklisted driver, a headless browser without a GPU). On the web EmbeddingGemma 2 runs on WebGPU only, with no CPU fallback. Use a browser with WebGPU enabled; check `navigator.gpu` and `await navigator.gpu.requestAdapter()` in its console. See [Embeddings & RAG](/docs/embeddings-and-rag#embeddinggemma-2).
- **`EmbeddingInputTooLongException`** from `embed`, `embedAll` or `RagIndex.add`/`search`. The input is longer than the model's `maxInputTokens`, task prefix, BOS and EOS included; it is never truncated. Split the text into smaller chunks — at most 512 tokens for EmbeddingGemma 2, whose limit is 1024. See [Embeddings & RAG](/docs/embeddings-and-rag#embedding-api).
- **`EmbeddingLoadException` … `No embedding tokenizer is configured`** from `getActiveEmbedder()`, for a `.tflite` or ONNX embedder (an EmbeddingGemma 2 `.litertlm` carries its own and needs none). These models need a tokenizer that the app registers once. Add `flutter_edge_ai_embeddings` to `pubspec.yaml`, import it, and pass `embeddingTokenizers: [GemmaEmbeddingTokenizers()]` to `FlutterEdgeAi.initialize()` beside `embeddingBackends:`. The error text names the package and the parameter. See [Embeddings & RAG](/docs/embeddings-and-rag).

## Function calling

- Which models call functions, and how: see [Function Calling](/docs/function-calling) and [Models](/docs/models). If you pass `tools` with `supportsFunctionCalls: false`, the chat logs a warning (debug builds only), does not write them into the prompt and does not parse calls out of the reply — the model still works for text generation. Gemma 4 and FunctionGemma on a `.litertlm` still get the declarations through LiteRT-LM, and a `.gguf` model drops them with no warning. Pass `supportsFunctionCalls: true` for models that support it.
