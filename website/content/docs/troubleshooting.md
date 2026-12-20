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

- **Interrupted downloads** continue from their partial data when the server allows it (a strong ETag and range requests; the Hugging Face CDN does, and core 2.9.1 resumes those too). Otherwise flutter_edge_ai retries with exponential backoff and **restarts** the download. Tune the attempt count via `maxDownloadRetries` in `FlutterEdgeAi.initialize(...)` (default: 10).
- **Large downloads on Android**: since 2.9.1 a download that runs past Android's 9-minute worker limit continues from its partial data (on a server with a strong ETag and range requests, Hugging Face included); up to 2.9.0 it started again from byte 0. Pass `foreground: true` to get a foreground service (which shows a notification) so a download keeps running while the app is in the background. The default (`null`) does not configure a notification, and without one the platform never starts the service — so the size threshold alone does nothing. iOS uses native URLSession and needs no special handling. See [Models → downloads](/docs/models#android-foreground-service-large-downloads).
- **Using `background_downloader` in your own app too?** flutter_edge_ai no longer listens to `FileDownloader().updates` (fixed in `flutter_gemma` 1.6.3). That stream takes a single subscription, so claiming it made every later `FileDownloader().updates.listen(...)` in the host app throw *"Stream has already been listened to"*. Updates are now scoped to flutter_edge_ai's own task group and the stream stays yours.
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
- Use smaller models (1B-2B parameters) for devices with <6GB RAM. Gemma 4 E2B loads on a 4 GB phone (a Galaxy A05s, GPU, 4096 tokens, at `float16` and at `float32`), but at `float32` the system killed the app during a 3,649-token prompt; at `float16` that prompt completed (see [Wrong numbers on GPU](#wrong-numbers-on-gpu)). The larger Gemma 4 E4B and Gemma 3n files have no measured floor.
- Close sessions and models when not needed; monitor usage with `sizeInTokens()`.
- To see what a model actually costs, measure the memory the OS cannot reclaim before and after loading it with [`flutter_edge_ai_diagnostics`](/docs/diagnostics) (Android + iOS + macOS + Linux + Windows). The RSS a profiler shows also counts mmapped weights the OS can drop, so it does not show that cost.
- **Linux, `.litertlm` on the CPU: memory grows while the app switches between open sessions or chats.** Up to `litertlm_dart` 0.20.1+1 (`native-v0.20.1-a`) every switch copied the session's whole KV cache and freed the previous one, and glibc keeps the freed copies (Qwen3.5 0.8B at 4096 tokens: +931 to +2217 MiB over 100 switches, #920). Fixed in `litertlm_dart` 0.20.2 (`native-v0.20.2`); the same run grows by +1.9 MiB on Linux x86_64 and +10.8 MiB on Linux arm64, and after the model closes the process holds less than before the engine was created (1243 to 2563 MiB more up to 0.20.1+1). An app that also uses `flutter_edge_ai_speech` needs speech 0.7.3, which allows 0.20.2 (0.7.2 allows `<0.20.2` and keeps the app on 0.20.1+1; use the `MALLOC_MMAP_THRESHOLD_` setting below there). It needs `flutter_edge_ai_litertlm` 1.23.1 or later (1.23.0 and earlier pin an older `litertlm_dart` exactly): run `flutter pub upgrade flutter_edge_ai_litertlm litertlm_dart` and check that `pubspec.lock` lists `litertlm_dart` 0.20.2. On an earlier release, start the app with `MALLOC_MMAP_THRESHOLD_=1048576` in its environment (glibc reads it at process start, so set it in the launcher, not from Dart): the growth stays near zero, but one extra copy of the state still exists during each switch and each switch is slower.

## maxTokens vs maxOutputTokens

`maxTokens` (on `getActiveModel`/`createModel`) is the **context window** — the total budget shared by the input (system prompt + history + your message) **and** the generated output (the KV-cache size). It is **not** the reply length.

`.litertlm` models require a context window of at least **1024**. Passing a smaller `maxTokens` (e.g. `100`) used to crash with `DYNAMIC_UPDATE_SLICE failed to prepare` / `Failed to allocate tensors` (even on CPU — the failure is at graph compile, before the backend runs). As of **`flutter_gemma_litertlm` 1.0.2** a too-small `maxTokens` is clamped up to 1024 automatically with a log warning — except on `PreferredBackend.npu`, where the context is baked into the compiled bundle (see [NPU](#npu)).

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

- **`Library not loaded: @rpath/GemmaModelConstraintProvider.framework/…`** (or `@rpath/libGemmaModelConstraintProvider.dylib` before `flutter_edge_ai_litertlm` 1.19.0; inside an error that says `LiteRT-LM did not load on macOS` and names this cause): LiteRT-LM's companion libraries are not in the app (up to `flutter_edge_ai_litertlm` 1.21.3; from 1.22.0 there are none, so upgrade). Every LiteRT feature fails to load (LLM, embeddings, speech), on every backend, and the build itself succeeds. With Swift Package Manager on, `flutter_edge_ai_litertlm` 1.19.0 and later bring them through its Swift package: upgrade, then run `flutter clean` and build again. With it off, replace the `post_install` block of `macos/Podfile` with ours, see [Desktop → macOS](/docs/desktop#macos); if the block is already there, run `flutter clean` and build again.
- **`The package product 'flutter-edge-ai-litertlm-product' requires minimum platform version 14.0 for the macOS platform`**, or CocoaPods' `required a higher minimum deployment target` naming `flutter_edge_ai_litertlm`: raise the Runner target's macOS deployment target to 14.0 in Xcode, and `platform :osx, '14.0'` in `macos/Podfile` if the app has one. LiteRT-LM's companion libraries are built for macOS 14.
- **Flutter 3.44 with Xcode 27: `The macOS deployment target 'MACOSX_DEPLOYMENT_TARGET' is set to 10.15, but the range of supported deployment target versions is 12.0 to …`.** Flutter 3.44's template targets macOS 10.15, which Xcode 27 refuses, for any app. Raise the Runner target to 12.0 in Xcode and `platform :osx, '12.0'` in `macos/Podfile`; with a Podfile, also add `target.build_configurations.each { |c| c.build_settings['MACOSX_DEPLOYMENT_TARGET'] = '12.0' }` inside the `installer.pods_project.targets.each` loop of `post_install`, because 3.44 raises pods only to 10.15. Flutter 3.47's template needs neither (measured on Xcode 27.1, 2026-10-21). With `flutter_edge_ai_litertlm` use 14.0 in all three places instead, because its companion libraries are built for macOS 14 ([Desktop → macOS](/docs/desktop#macos)).
- **`incompatible architecture (have 'arm64', need 'x86_64')`:** LiteRT-LM ships for Apple silicon only. It does not run on an Intel Mac or in an x86_64 (Rosetta) process.
- **`library load disallowed by system policy`:** macOS refused a quarantined or un-notarized library. Notarize the app; for a local test build, remove the quarantine attribute with `xattr -dr com.apple.quarantine` on the app.
- **`have different Team IDs`:** macOS library validation refused a library. Sign the app and its frameworks with the same team, or add the `com.apple.security.cs.disable-library-validation` entitlement.

## Android

- **`.litertlm` models require minSdk 30.** `libLiteRtLm.so` depends on API 30+ Bionic syscalls (`pthread_cond_clockwait`, `sem_clockwait`) that can't be shimmed on older devices. MediaPipe `.task` models work on lower API levels.
- **`.litertlm` / embeddings / vision are `arm64-v8a` only.** MediaPipe text inference (`.task` / `.bin`) also runs on `x86_64` and `armeabi-v7a`. If you only use arm64-only features, add `ndk { abiFilters 'arm64-v8a' }` (in `build.gradle.kts`: `ndk { abiFilters += listOf("arm64-v8a") }`) so the Play Store doesn't offer broken APKs. See [Installation → Android architecture](/docs/installation#android-architecture-support).
- **GPU:** nothing to add — the OpenCL `<uses-native-library>` entries come from the core plugin's own manifest (`flutter_gemma` 1.2.0+) through the manifest merger. If the GPU backend still falls back, check that the merged manifest contains `libvndksupport.so` and `libOpenCL.so`. See [Installation → Android](/docs/installation#android).
- **Which GPU flush ran (`kernel_batch_size`).** On an Adreno GPU (`/dev/kgsl-3d0` exists) the GPU load asks LiteRT-LM to flush every 2 kernels, so the UI keeps drawing during a long prefill ([#364](https://github.com/DenisovAV/flutter_edge_ai/issues/364)); on every other Android GPU it sets nothing and the engine's default applies, which is faster on Mali ([#763](https://github.com/DenisovAV/flutter_edge_ai/issues/763)). Debug builds log the choice (`[LiteRtLmFfi] Android GPU (Adreno): hint_kernel_batch_size=2`). In a release build, create the engine with `LiteRtLmEngine(nativeLogLevel: LiteRtLmLogLevel.verbose)` and look in logcat for the engine's `kernel_batch_size` line at load: `-1` is the engine default (no flush), as reported in #763.
- **Gemma 4 on an Adreno GPU fails at the first token: `Stream error: INTERNAL … Failed to invoke the compiled model`, with `Invalid work group size` in logcat.** Fixed in `flutter_edge_ai_litertlm` 1.22.2 (`litertlm_dart` 0.20.0+4). Up to 1.22.1 the model loads, then the first decode fails: some LiteRT GPU kernels ask for more work items than the compiled kernel allows on an Adreno 610 at the default half precision (a Galaxy A05s at `maxTokens` 4096; [LiteRT #12075](https://github.com/google-ai-edge/LiteRT/pull/12075)) and on an Adreno 830 at `ActivationDataType.float32` (a Galaxy S25 Ultra). 1.22.2 lowers the work-group limit when it creates the engine and creates it again; on an older version, load the model on the CPU (`preferredBackend: PreferredBackend.cpu`). That retry covers LLM engines only: a GPU speech model, loaded through the LiteRT C API, on an Adreno 610 is still refused at load, until `native-v0.20.1-a`; use the CPU there.
- **Google Play rejects the release: "Your app does not support 16 KB memory page sizes".** Fixed in `flutter_gemma_litertlm` 1.8.0; every `flutter_edge_ai_litertlm` release includes the fix. Nothing fails at build or run time — the rejection happens at submission. The Qualcomm Hexagon DSP blobs of the NPU path (`libQnnHtpV{73,75,79,81}Skel.so`) come from Qualcomm with a 4 KB `p_align`, and Play scans `lib/**/*.so` without caring that a Hexagon image is loaded by the DSP rather than mapped by the kernel. Since 1.10.0 they ship only in apps that set `qualcomm_npu: true`, and the build hook raises them to 16 KB. Check your own build with Google’s `check_elf_alignment.sh` against the APK. See [#529](https://github.com/DenisovAV/flutter_edge_ai/issues/529).
- **GPU backend crashes at `engine_create` on Mali GPUs (`SIGSEGV`, `pc 0` in `libLiteRtOpenClAccelerator.so`).** Fixed in `flutter_gemma_litertlm` 1.8.2; every `flutter_edge_ai_litertlm` release includes the fix. In 1.7.0–1.8.1 the OpenCL and GPU accelerators called `AHardwareBuffer_allocate` without declaring `libandroid.so`, so Android bound the call to address 0; only Mali GPUs (Samsung A-series, MediaTek, Google Tensor) take that path, so CPU and Adreno were unaffected. See [#545](https://github.com/DenisovAV/flutter_edge_ai/issues/545).
- **Zero chunks and `Stream error: <U+FFFD>`, then `SIGABRT`.** Fixed in `flutter_gemma_litertlm` 1.5.2; every `flutter_edge_ai_litertlm` release includes the fix. On Android the first `dlopen` of `libLiteRtLm` decides for the whole process whether its symbols are reachable from the default search scope, and bionic never promotes it afterwards — so an app that embedded or transcribed anything before its first generation left the stream-callback ABI probe blind and the wrong callback shape was registered. If your own or third-party code loads `libLiteRtLm` first, load it with `RTLD_GLOBAL` — the package cannot repair that case, but it raises a `StateError` naming it rather than generating corrupt text. See [#447](https://github.com/DenisovAV/flutter_edge_ai/issues/447).

## Web

- **MediaPipe is GPU-only on web.** The web engine ignores `preferredBackend` and always runs on the browser's GPU (WebGPU). ONNX on web is the exception: `PreferredBackend.cpu` pins WASM there.
- **Mobile `.task` models often don't work on web** — use the `-web.task` (MediaPipe) export, or for LiteRT-LM a build made for the web: Gemma 4 E2B's GPU export (`LiteRtLmModels.gemma4E2bIt.webGpu`) or Gemma 3n's `-web.litertlm` exports (documented on `@litert-lm/core` 0.18.0, not measured on 0.19.0). A native `.litertlm` installs on web and then fails at the first generation.
- **Memory / cache limits:**

| Browser | Max Model Size | Notes |
|---|---|---|
| **Chrome/Firefox** | ~2 GB | ArrayBuffer limit |
| **Safari** | — | ⚠️ Not suitable |

- **Large models (>2GB):** use `WebStorageMode.streaming` (OPFS) to bypass the ~2 GB blob limit. Check support with `await FlutterEdgeAi.isStreamingSupported()`. See [Installation → web storage](/docs/installation#2-initialize-flutter-edge-ai).
- **Storage modes:** `cacheApi` (default, persists across restarts, <2GB), `streaming` (OPFS, large models, requires Chrome 86+/Edge 86+/Safari 15.2+), `none` (ephemeral, testing only).
- **Install and uninstall from one tab at a time.** Install records live in localStorage, which every tab of the app shares but which reaches another tab late. Two Chrome 158 tabs incrementing one localStorage counter 500 times each, under one Web Lock, ended at 815 to 989 instead of 1000. So in the moment after an install ends, another tab may not see its record yet. A model's downloaded bytes are protected across tabs: an install holds a Web Lock on where it stores them until its record is written, so an uninstall, a replacement or the start clean-up in another tab leaves them alone. An uninstall does not close a model open in another tab.
- **"This page has no Web Locks":** the browser has no `navigator.locks` (Chrome before 69, Firefox before 96, Safari before 15.4), or the page is not served over HTTPS. Keep the app to one tab there; the start clean-up is off.
- **Start clean-up:** at `initialize`, core deletes the entries of its Cache API cache `flutter_gemma_models` that no install record names, that no install is storing, and that are more than an hour old (an interrupted download). The age is the time core writes on each entry; for an entry from an earlier release it is its metadata, and an entry with neither stays. OPFS files are never touched. Keep your own data out of that cache.
- **Full quota:** when the Cache API is full, core deletes entries older than 30 days, except those an install record names.
- **Web `.tflite` embeddings are all zeros or NaN on WebGPU:** the app's `web/litert_embeddings.js` is a copy from `flutter_edge_ai_litertlm` 1.20.0 to 1.22.2 (LiteRT.js 2.6.0 at fp16). Copy the four files from 1.23.0 and rebuild the index; see [Migration](/docs/migration).

### LiteRT-LM on web (early preview)

Web `.litertlm` inference runs `.litertlm` models in the browser via the
upstream [`@litert-lm/core`](https://www.npmjs.com/package/@litert-lm/core)
package (WebGPU + WASM). It is an **early preview** and a subset of the native
path. MediaPipe `.task` on web is not subject to these limits, though MediaPipe
LLM Inference is maintenance-only — see [MediaPipe](/docs/mediapipe).

**Works on web `.litertlm`:** text generation (sync + streaming), multi-turn chat
with history, system instruction, **function calling / tool calls** (Gemma 4),
**thinking mode** (Gemma 4 measured in Chrome; core parses `<think>` tags from
any model that emits them), **images and audio** with Gemma 4 E2B's GPU export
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
compatible MediaPipe `.task` build also takes images. A page on 0.18.0 fails
the GPU export at load ("Unsupported backend: 2"): import 0.21.0.

</Info>

## Windows desktop GPU crashes

<Warning>

**Historical.** Windows **discrete GPUs** crashed on `PreferredBackend.gpu` in
`flutter_gemma_litertlm` 1.2.0–1.3.1, fixed in 1.4.0 — before the rename, so
every `flutter_edge_ai_litertlm` release has the fix. macOS/Linux GPU and
Windows CPU/NPU were never affected. See [Desktop → Known
limitations](/docs/desktop#known-limitations).

</Warning>

## Wrong numbers on GPU

**Gemma 4 copies digits wrongly out of a long prompt on some GPUs**, the same
way on every run: asked when a delivery arrived (`2026/06/23`), it answers
`20226/12/17`. It shows from about 2,000 prompt tokens, on Metal and on Adreno.
The published Gemma 4 `.litertlm` files ask for half-precision activations,
and at half precision the rotary positions past about 2,048 tokens stop being
distinct ([LiteRT-LM #4001](https://github.com/google-ai-edge/LiteRT-LM/issues/4001)).
Since `flutter_edge_ai_litertlm` 1.20.1 a model installed as `ModelType.gemma4`
and loaded with `maxTokens` above 2,048 and no `activationDataType` gets full
precision on its GPU attempt
by itself; on Android since 1.22.2 (1.21.0 to 1.22.1 kept half precision there
and printed a WARNING, because float32 failed at the first token on Adreno 8xx
GPUs). With an older version, or a smaller `maxTokens`, ask for it (on an
Adreno 8xx GPU only from 1.22.2):

```dart
final model = await FlutterEdgeAi.getActiveModel(
  preferredBackend: PreferredBackend.gpu,
  activationDataType: ActivationDataType.float32,
);
```

Prefill gets slower (about 3× on an iPhone 11, under 1.5× on an Apple M3 Max); decode speed barely changes on Apple GPUs and on
flagship Adreno, but not on every Android GPU (below). Upstream:
[LiteRT-LM#3012](https://github.com/google-ai-edge/LiteRT-LM/issues/3012) (Adreno),
[LiteRT-LM#2814](https://github.com/google-ai-edge/LiteRT-LM/issues/2814) (Metal).

On Android, what `float32` by default costs, measured with Gemma 4 E2B at a
4096-token context (`flutter_edge_ai_litertlm` 1.22.2):

- **Decode:** about 2% slower on a Galaxy S25 Ultra (Adreno 830), 25% on a
  Pixel 8a (Mali-G715) and 42% on a Galaxy A05s (Adreno 610: 1.1 against
  1.9 tokens/s).
- **First token:** a Galaxy S25 Ultra took 5.1–6.1 s to the first token of a
  3,459-token prompt at `float32` against 4.2–4.9 s at `float16` (4,029 tokens:
  6.8–7.0 s against 5.5–6.1 s); a Galaxy A05s took 6.6 s on a short prompt
  against 3.9–4.2 s.
- **Load:** on an Adreno 830 every cold `float32` start (empty program cache)
  lowers an OpenCL work-group limit and creates the engine again: 8.3 s against
  5.5–6.1 s for a cold `float16` start (Galaxy S25 Ultra, 4096 tokens, two cold
  starts each), and about 2.5–3 s from the program cache afterwards. The lowered
  limit holds until the process ends, for every GPU model built after it.
- **First load after updating:** the GPU programs are compiled again once (a
  Pixel 8a took 28 s instead of 3 s). The `float16` programs do not serve
  `float32`: on that Pixel 8a a `float32` load at 1024 tokens took 28.3 s right
  after a `float16` load came from the cache in 4.0 s, and a `float32` load at
  4096 then took 26.7 s again.
- **Memory:** on a 4 GB phone (Galaxy A05s) `float32` left 244 MiB available
  after the load, and the system killed the app during a 3,649-token prompt;
  `float16` left 396 MiB and completed it, slowly (about 2 minutes to the first
  token), though both answers copied the wrong digits (0 of 2).

An app that targets low-RAM phones should set
`activationDataType: ActivationDataType.float16`; elsewhere keep half precision
that way where these costs matter.

**Not on web.** The web engine ignores `activationDataType` — it has no such
setting — and so do MediaPipe, ONNX and built-in AI. On the engines that read
it, it reaches the text decoder only: the vision and audio encoders keep the
type the model file asks for.

Every `flutter_edge_ai_litertlm` release applies it (it arrived in
`flutter_gemma_litertlm` 1.8.3; older versions accepted the argument and
ignored it).

On Android the GPU shares system memory, so on a 4–6 GB phone running out of it
at `float32` can end the app rather than fall back to CPU. Both precisions share
one compiled GPU program cache per model, so switching recompiles the GPU
programs (about 600 MB for Gemma 4 E2B): pick one precision per install rather
than per request.

`float32` activations also need more GPU memory than `float16`. If the GPU
engine cannot be created the model falls back to CPU **without an exception**,
only a WARNING line in the log — the digits are then right and the model is far
slower, which is easy to mistake for the fix working. Register
`LiteRtLmEngine(backendFallback: false)` to get a `BackendInitException` with
LiteRT-LM's reason instead, or read the backend the model actually got:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  preferredBackend: PreferredBackend.gpu,
  activationDataType: ActivationDataType.float32,
);
if (model.activeBackend != PreferredBackend.gpu) {
  // CPU fallback: right digits, but not the run you asked for.
}
```

## Windows embeddings and speech fail with status 3

<Warning>

**Fixed in litertlm 1.7.0.** On Windows, embeddings and on-device speech
(STT/TTS) fail with `LiteRT call failed: CreateTensorBufferFromHostMemory(...)
(status=3)` in litertlm 1.4.0–1.6.4. Fixed in `flutter_gemma_litertlm` 1.7.0 and
`flutter_gemma_speech` 0.5.1, so every `flutter_edge_ai_*` release has it. Text generation and the other platforms
were never affected.

</Warning>

## Qwen3 0.6B fails with "Failed to create engine"

`Qwen3-0.6B.litertlm` from
[litert-community/Qwen3-0.6B](https://huggingface.co/litert-community/Qwen3-0.6B)
fails at engine creation (`Failed to create engine on <backend>: <LiteRT-LM's
reason>. Model: …`; before `flutter_edge_ai_litertlm` 1.14.0,
`Failed to create engine. Model may be invalid`) whatever the `maxTokens` and
backend. Since LiteRT-LM v0.17.0
(`flutter_gemma_litertlm` 1.7.0) the runtime rejects a piece in that bundle's
SentencePiece tokenizer (`piece must not include null character` — on Android
only in logcat); upstream
[LiteRT-LM#3865](https://github.com/google-ai-edge/LiteRT-LM/issues/3865). On
2026-10-13 at 15:53 UTC the repo replaced the file's tokenizer
([e6687177](https://huggingface.co/litert-community/Qwen3-0.6B/commit/e6687177)), and the file downloaded since loads (measured on macOS with
`flutter_edge_ai_litertlm` 1.15.0). A copy downloaded before that keeps the
old tokenizer and the same name, and the installer does not fetch a file it
already has: uninstall the model and install it again. Or use
`Qwen3-0.6B_dynamic_wi4b32_afp32.litertlm` from the same repo, installed the
same way (`ModelType.qwen3`, `ModelFileType.litertlm`). See [#659](https://github.com/DenisovAV/flutter_edge_ai/issues/659).

## NPU

**The model answers, fluently, about the beginning of a long prompt and ignores
the rest.** That is most Gemma 3 bundles on an NPU. Nothing raises, nothing is
logged: every prefill chunk after the first is dropped, so the model genuinely
never saw the end of your prompt. On Qualcomm the published 270M bundles for
SM8750 and SM8850 and the 1B `…_sm8750` and `…_sm8550` do it; the 1B
`…_sm8850` does not. In a bundle you build with `npu_export` it is a size
threshold in the prefill mask (~1 MiB; at prefill 128 the largest working
`cache_length` for Gemma 3 — 4 attention heads per KV head — is 896), and a
build calibrated only on short prompts loses a longer prompt past ~450 tokens
(Gemma 3 1B,
[litert-torch#1344](https://github.com/google-ai-edge/litert-torch/issues/1344)).
On Intel it happens regardless of size, through a different defect. Run a
**Gemma 4** bundle on the NPU (none is published for MediaTek, where Gemma 3 1B `…_mt6989`
may ignore the question past one prefill chunk of 128 tokens: measured on MT6989
2026-12-11, LiteRT-LM #4256), or the same model's generic bundle on
`PreferredBackend.cpu` / `.gpu` — a bundle compiled for an NPU is refused there
with a `LiteRtLmBundleException`. Upstream:
[LiteRT-LM#3508](https://github.com/google-ai-edge/LiteRT-LM/issues/3508).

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
to load, after an upgrade.** From `flutter_edge_ai_litertlm` 1.10.0 the
Qualcomm QNN runtime is not part of the package; the app opts in with
`qualcomm_npu: true` under `hooks: user_defines: litertlm_dart:` in
its pubspec (`flutter_edge_ai_litertlm:` before `flutter_edge_ai_litertlm`
1.21.0) — see [LiteRT-LM](/docs/litertlm). Without it a bundle compiled for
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
refused when the engine is created (measured on an MT6989 with MT6991 and MT6993
bundles: NeuroPilot reports an unsupported target or a Neuron SDK version
mismatch). It never falls back to the GPU or the CPU.
A build without network access fails while fetching the dispatch AAR: download
it and set `mediatek_npu_aar: <path>`.

**`PreferredBackend.npu` on Windows fails at load or the process ends with
`0xC0000409`.** Every release from `flutter_gemma_litertlm` 1.7.0
(`native-v0.17.0`) through `flutter_edge_ai_litertlm` 1.14.0 has this bug in its
Intel NPU load (LiteRT-LM#4023); upgrade to 1.15.0.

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

Models installed by older 0.14.x / 0.15.0 builds that still live under
`Documents/` keep working via a fallback read.

On Windows, flutter_gemma **before 1.4.0** could write a *fresh* download to a
`$CWD`-relative path (`<cwd>\Users\…\AppData\Local\flutter_gemma\`) instead of the
absolute `%LOCALAPPDATA%\flutter_gemma\`, because `%LOCALAPPDATA%` is not one of
`background_downloader`'s base directories. The model then reported "installed"
but failed to load with *"model file paths not found"*. **Fixed in 1.4.0** — it
affected every fresh inference / embedding / STT download on Windows, so upgrade
if you hit it.

## Multimodal

- Ensure the model has a vision (or audio) encoder — see [Multimodal](/docs/multimodal) and [Models](/docs/models).
- Set `supportImage: true` (and `supportAudio: true` for audio) when creating the model. On MediaPipe (Android and iOS), pass `supportImage: true` to `openChat` as well, or the image is dropped.
- Check device memory — multimodal models require more RAM.
- **Image input crashes at model load on a GPU text backend (older releases).**
  On Metal (iOS/macOS) and WebGPU (Windows/Linux) the vision encoder's ops can't
  be prepared by the GPU delegate. Fixed in **`flutter_gemma_litertlm` 1.4.2 /
  core 1.5.9** — a vision encoder its bundle says nothing about runs on CPU
  while the text decoder keeps the GPU. Upgrade if you hit it.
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
`flutter_edge_ai_sqlite` cache under `~/.cache/flutter_gemma/native/`. This
applies to `flutter_edge_ai_litertlm` (always has), `flutter_edge_ai_onnx`, and
`flutter_edge_ai_sqlite` (every release; as `flutter_gemma_rag_sqlite` from
1.3.0 — before that it shipped the loadables inside the package).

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
- **A build that used to succeed now fails instead of quietly skipping.** That is
  deliberate. These hooks used to report success while bundling nothing, which
  surfaced later as an opaque `dlopen` crash on a user's device. A platform the
  package claims to support now fails the build when its library cannot be
  produced.
- **Maintainers only:** a local `native/<name>/prebuilt/<target>/` overrides the
  pinned release. `flutter_edge_ai_sqlite` says so on stderr when it takes that
  path; `litertlm_dart` (under `flutter_edge_ai_litertlm`) and `flutter_edge_ai_onnx` take it silently. If a
  new release "did not take", look for that directory first.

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

- **`EmbeddingLoadException` naming `web/litert_embeddings.js`** on web, at the first `getActiveEmbedder()` after upgrading to `flutter_edge_ai_litertlm` 1.13.0. The LiteRT.js bundle changed its API, and your app's `web/` still holds the copy of an earlier version. Copy all four files again from the package's `web/` (`litert_embeddings.js`, `sentencepiece.js`, `litert.js`, `tensorflow.js`). See [Installation → Web](/docs/installation#web).
- **`window.litertLm is not set`** on web (a `StateError`, or an `EmbeddingLoadException` for an EmbeddingGemma 2 embedder), when a `.litertlm` model or embedder loads. The runtime reads `@litert-lm/core` from `window.litertLm`, the whole module, which your `web/index.html` does not hand over. In its `@litert-lm/core` module script, replace `window.Engine = m.Engine;`, `window.EmbeddingEngine = m.EmbeddingEngine;` and `return m.Engine;` with `window.litertLm = m;` and `return m;`. See [Installation → Web](/docs/installation#web) and [Migration](/docs/migration).
- **`EmbeddingLoadException: EmbeddingGemma 2 on the web needs WebGPU`** on web, when an EmbeddingGemma 2 (`.litertlm`) embedder loads in a browser without WebGPU — no `navigator.gpu`, or no GPU adapter (WebGPU switched off, a blocklisted driver, a headless browser without a GPU). On the web EmbeddingGemma 2 runs on WebGPU only: the CPU (WebAssembly) path of `@litert-lm/core` loads these bundles but takes 110–225 s to load and 9–12 s per short text (measured on 0.20.0; 0.19.0 could not load them), so it is refused and there is nothing to fall back to. Use a browser with WebGPU enabled; check `navigator.gpu` and `await navigator.gpu.requestAdapter()` in its console. See [Embeddings & RAG](/docs/embeddings-and-rag#embeddinggemma-2).
- **`EmbeddingInputTooLongException`** from `embed`, `embedAll` or `RagIndex.add`/`search`. The input is longer than the model's `maxInputTokens`, task prefix, BOS and EOS included; since 2.3.0 it is refused instead of silently truncated. Split the text into smaller chunks — at most 512 tokens for EmbeddingGemma 2, whose limit is 1024. See [Embeddings & RAG](/docs/embeddings-and-rag#embedding-api).
- **`EmbeddingLoadException` … `No embedding tokenizer is configured`** from `getActiveEmbedder()`, for a `.tflite` or ONNX embedder (an EmbeddingGemma 2 `.litertlm` carries its own and needs none). Since `flutter_gemma` 1.9.0 an embedding backend no longer carries a tokenizer: which family a model needs (Gemma SentencePiece, BERT WordPiece) is a property of the model, not of the engine that runs it, so the app registers it once. Add `flutter_edge_ai_embeddings` to `pubspec.yaml`, import it, and pass `embeddingTokenizers: [GemmaEmbeddingTokenizers()]` to `FlutterEdgeAi.initialize()` beside `embeddingBackends:`. The error text names the package and the parameter. See [Embeddings & RAG](/docs/embeddings-and-rag).
- **On the old `flutter_gemma_*` packages: `Target of URI doesn't exist: package:flutter_gemma_embeddings/web_embedding_model.dart`** at `flutter build web`. `flutter_gemma_embeddings` 2.2.0 moved that file into `flutter_gemma_litertlm` 1.8.0, alongside the rest of the LiteRT.js bundle it belongs to. A lockfile holding `flutter_gemma_litertlm` at 1.7.x while `flutter_gemma_embeddings` moves to 2.2.0 resolves cleanly and only then fails to compile. Upgrade `flutter_gemma_litertlm` to 1.8.0. Native builds are unaffected — that import sits behind a web-only conditional export.

## Function calling

- Which models call functions, and how: see [Function Calling](/docs/function-calling) and [Models](/docs/models). If you pass `tools` with `supportsFunctionCalls: false`, the chat logs a warning (debug builds only), does not write them into the prompt and does not parse calls out of the reply — the model still works for text generation. Gemma 4 and FunctionGemma on a `.litertlm` still get the declarations through LiteRT-LM, and a `.gguf` model drops them with no warning. Pass `supportsFunctionCalls: true` for models that support it.
