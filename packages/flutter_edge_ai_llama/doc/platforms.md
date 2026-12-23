# Platform support

The connector provides GGUF inference through llamadart on Android, iOS, macOS,
Windows, Linux and Web. Version 0.7.0, like 0.3.0 to 0.6.0, requires Flutter 3.47+ (with its Dart 3.13),
core 2.9.4+ (`flutter_edge_ai: >=2.9.4 <2.10.0`; 0.2.2 to 0.5.0 required core 2.9.2+, 0.2.1 required core 2.9.0+, 0.2.0
core 2.6.0+) and
llamadart `^0.35.0` (0.4.0 to 0.6.0 used `^0.30.0`; 0.3.0 used `^0.29.0`; 0.2.x used `^0.20.1`; 0.1.0 used
llamadart 0.17.5 with Apple companion 0.17.3; the 0.0.x releases are the
historical core 2.5.x line).
A passing build does not qualify every device, model or accelerator.

Version 0.0.6 pairs llamadart `>=0.17.5 <0.17.6` with exact Apple
companion `llamadart_llama_cpp_flutter` 0.17.3; full platform qualification is
pending. 0.0.3 to 0.0.5 paired SDK 0.15.1 with companion 0.15.0.
0.0.2 paired SDK 0.15.0 with companion 0.15.0; 0.0.1 paired 0.13.1 with 0.13.0.

| Feature | Native | Web |
| --- | --- | --- |
| GGUF text, independent chats and cancellation | Supported; inference shares one serialized runtime | Supported through the bridge worker |
| CPU | Supported | Supported through Wasm |
| GPU | Depends on the selected backend and device | Depends on browser WebGPU and runtime capabilities |
| Tools and thinking | Compatible model/template required | Compatible model/template/grammar required |
| Turn reports (`lastTurnEnd`, `lastTurnMetrics`, `contextTokens()`) | Supported | Null where the bridge does not say |
| Chat copies, per-message tool choice, `repetitionPenalty` | Supported | Supported |
| `thinkingTokenBudget` | Text input, when the runtime reports the sampler | Text input, when the bridge reports the sampler |
| `visualTokenBudget`, video | Unsupported | Unsupported |
| Response formats (`responseFormat`) | macOS arm64 CPU and Metal; refused on other hosts until they have run | Chrome on macOS running a dart2wasm build on WebGPU; refused on llama.cpp's WebAssembly CPU runtime, in dart2js builds, in other browsers and on other operating systems |
| Images and audio | Compatible app-owned projector required | Compatible projector and bridge capabilities required |
| LoRA | Installed adapter loads with the model; temporary session overrides are serialized | This connector does not wire Web adapters; it rejects installed or session adapters |
| GGUF embeddings | EmbeddingGemma 2 text; see per-platform status below | EmbeddingGemma 2 text, on WebAssembly CPU or WebGPU |
| OPFS stream model handles | Not applicable | Unsupported; use cacheApi or network URLs |
| NPU | Experimental on Android arm64 (Qualcomm Hexagon HTP0), text only, with app-packaged DSP skeletons ([Hexagon NPU](#hexagon-npu)); refused elsewhere | Refused |
| Separate encoder backends, LiteRT activation/MTP and MediaPipe LoRA ranks | Unsupported by this connector | Unsupported |

Core restores the paired native adapter after restart. A missing adapter prevents
restoration of the entire pair. Unsupported connector configurations throw
`UnsupportedError`; invalid arguments throw `ArgumentError`; invalid lifecycle
operations throw `StateError`. SDK unsupported and invalid-model/argument failures
map to `UnsupportedError` and `ArgumentError`. Load-time `LlamaModelException` is
preserved because the SDK cannot distinguish corrupt weights from insufficient
memory. Other SDK failures map to `StateError`; wrappers retain the cause and stack.

## Consumer setup

See the [README recipe](../README.md#add-it-to-your-app).

Declare `ModelFileType.gguf` and register `LlamaEngineProvider`. Put this selection
in the **application/workspace root** pubspec; dependency settings do not propagate:

```yaml
hooks:
  user_defines:
    llamadart:
      llamadart_native_runtimes: [llama_cpp]
```

Keep this explicit selection as defence in depth. llamadart 0.29.0 and later automatically
omits its LiteRT-LM when this connector or `flutter_edge_ai_litertlm` is present;
explicitly selecting both LiteRT-LM owners fails the native build. Core itself includes no inference
runtime. From llamadart 0.29.0, Vulkan is included by default on supported Android,
Linux and Windows targets. Android auto selection uses CPU; Linux/Windows use
Vulkan where available. The demo explicitly selects CPU-only bundles on those
platforms; apps choose backend packaging in their own hook settings.

Apple applications add `llamadart_llama_cpp_flutter: 0.35.0` directly and enable
Flutter SwiftPM. Use iOS 16.4+ and macOS 14+. iOS applications enable the
extended-virtual-addressing and increased-memory-limit entitlements; the example
includes both. Do not apply those kernel entitlements on macOS. From
`flutter_edge_ai_litertlm` 1.19.0 LiteRT-LM keeps SwiftPM on too (its macOS
companions come from its own Swift package): an app with this connector, its
companion and `flutter_edge_ai_litertlm` builds and loads both native libraries
(macOS, 2026-10-24). Running both engines' models in one app is not qualified.
From 0.0.6, the verified
[native v0.8.0-1 Windows x64 archive](https://github.com/leehack/llamadart-native/releases/download/v0.8.0-1/llamadart-native-windows-x64-v0.8.0-1.tar.gz)
contains `msvcp140.dll`, `vcruntime140.dll`, `vcruntime140_1.dll` and `vcomp140.dll`;
it does not contain `vcruntime140_threads.dll`. Its SHA-256 matches the SDK pin:
`e7bbc544cfc65780569b62823157f91e1bff45b79332b61fa1da87ff8fd62121`.
This archive evidence does not establish CRT packaging for 0.0.5 or earlier, or
Windows arm64. Older/custom bundles follow the SDK's redistributable diagnostics.
The app-local CRT DLLs can also be used by ONNX or LiteRT-LM DLLs in a combined
app; that coexistence remains unqualified here.
Android's example uses
API 28+ and includes arm64-v8a / x86_64 only; 32-bit armeabi-v7a is unsupported.
The emulator lane runs x86_64. A maintainer-run Galaxy S24 ARM64 CPU smoke passed
on the earlier 0.12.2/0.0.23 pair (see the dated PR record). This is not a recurring
CI lane or qualification of the new SDK pair on phones.
Oldest-device compatibility still requires device testing.

The Apple metadata fix in [native #110](https://github.com/leehack/llamadart-native/issues/110)
was included in companion 0.17.3 (native v0.8.0-1) and carried forward into
0.20.1 (native v1.0.0-2); 0.29.0 (native v1.1.1-4), 0.30.0 (native v1.1.1-5) and 0.35.0 (native v1.2.0-2) have not been rechecked for it.
App Store submission remains unvalidated. Apple
workspace setup is covered below.

Since llamadart 0.17.5, the SDK reads native hook contract 2 and downloads the Windows x64
CUDA sidecar only when `cuda` is selected. A CPU-only SDK download is about
15 MiB; it no longer includes the large CUDA DLL payload
([#812](https://github.com/leehack/llamadart/issues/812)).

## Hexagon NPU

Experimental from 0.7.0. `preferredBackend: PreferredBackend.npu` runs a GGUF
chat model through llama.cpp on the Qualcomm Hexagon NPU (HTP0) of an Android
arm64 phone, through llamadart's `ComputeDevice.npu`. It has run on three
phones with one model ([measured](#hexagon-npu-on-phones)); anything else is
unqualified.

```dart
await FlutterEdgeAi.initialize(
  inferenceEngines: [
    // ignore: experimental_member_use
    LlamaEngineProvider(hexagonAssetsDir: prepareHexagonAssets),
  ],
);
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 2048,
  preferredBackend: PreferredBackend.npu,
);
```

- **No backend fallback.** An NPU load is never retried on the CPU or a GPU,
  unlike the LiteRT-LM and ONNX engines' backend fallback. It is refused on
  the web and on any host but Android arm64, without `hexagonAssetsDir`, with
  image or audio input, and with a LoRA adapter (installed with the model or
  passed to a session). llamadart refuses a phone it cannot use (no Hexagon
  host module in the APK, no FastRPC, missing or mismatched skeletons) with
  the reason of its probe, as an `UnsupportedError`. A load whose report does
  not say llama.cpp on `Hexagon (HTP0)` with a non-zero GPU-layer setting is
  closed and refused. GGUF embeddings and image generation refuse the NPU.
- **`activeBackend` npu** is the HTP0 route llamadart took, not where each
  tensor runs: llama.cpp puts the tensors HTP0 cannot take on the CPU and only
  logs a warning ("cannot be used with preferred buffer type HTP0, using CPU
  instead"). The device smoke test reads that log and fails on it. Those
  model-buffer lines show where the weights are, not where every operation
  runs: an operation HTP0 does not support can still run on the CPU with every
  weight on HTP0. That the DSP runs the operations is shown by llama.cpp's
  `profile-op` lines under `GGML_HEXAGON_PROFILE=1` (the smoke test's
  `HEXAGON_OP_PROFILE` define); run on the Galaxy S24 only (below).
- **One skeleton directory per process.** llamadart registers one directory
  and refuses another, and may register it before a load fails. So once
  `hexagonAssetsDir` has returned a directory, the connector keeps it for the
  process, failed loads included, and the callback must return the same
  directory for the life of the process. A failure of the callback itself
  reaches the caller unchanged and is not kept.
- **GPU loads after an NPU load** in one process have not been run: on the
  three phones measured llamadart refuses llama.cpp's GPU (Vulkan) on Adreno's
  proprietary driver before any NPU question arises. llamadart leaves HTP0 out
  of a CPU or GPU load.
- **LiteRT-LM's Qualcomm NPU in the same process**: llamadart overwrites
  `ADSP_LIBRARY_PATH` with the skeleton directory when HTP0 registers, but
  llama.cpp opens its skeleton by absolute path from
  `GGML_HEXAGON_LIBHTP_DIR`, and LiteRT-LM's Qualcomm dispatch
  (`flutter_edge_ai_litertlm`) puts its own directory in front of the variable
  each time it creates its Qualcomm manager, so a LiteRT-LM engine created
  after Hexagon finds its Skels. The case left is a LiteRT-LM engine already
  running when Hexagon registers that then loads another DSP library;
  llamadart tracks it in
  [llamadart#3345](https://github.com/leehack/llamadart/issues/3345). Run
  together on one phone
  only (SM8750, below), with an EmbeddingGemma 2 embedder on LiteRT-LM's NPU,
  in both orders; elsewhere and with a LiteRT-LM chat model on the NPU, not
  run.
- **Process exit.** Await `close()` before the app exits: in llamadart's runs a
  C `exit()` during HTP generation crashed on the Galaxy S24 and S25 Ultra
  ([llamadart#2553](https://github.com/leehack/llamadart/issues/2553)), and
  its Android NPU guide lists Hexagon's forced-exit limitations.

### Packaging

llamadart's build hook packages the Hexagon host module (`libggml-hexagon.so`)
only when the app selects it:

```yaml
hooks:
  user_defines:
    llamadart:
      llamadart_native_backends:
        platforms:
          android-arm64: [cpu, hexagon]
          android: [cpu]
```

The DSP skeletons (`libggml-htp-v73.so` to `-v85.so`) are Hexagon ELF32 files,
not Android libraries, so the app packages them itself and extracts them into
an app-private directory at run time; `hexagonAssetsDir` returns that
directory. The example app does both:

- `example/android/app/build.gradle.kts`: `stageHexagonAssets<Variant>` copies
  the skeletons, `hexagon-assets.json` and `HEXAGON-NOTICES.txt` from the
  hook's sidecar whose manifest matches the packaged `libllamadart.so` into the
  APK's assets (`hexagon/*.so.bin`), checking every SHA-256 and failing the
  build when no sidecar matches. It decides from what the build targets and
  packs, not from `pubspec.yaml`: a build without android-arm64 among
  Flutter's target platforms stages nothing; an arm64 build must pack
  `libllamadart.so` (else it fails: the native assets are not where Flutter
  3.50 writes them); and the hook packs `libggml-hexagon.so` only when
  `hexagon` is selected, so an arm64 build without it stages nothing and one
  with it must stage the skeletons.
  The packaged libraries and the sidecars are its declared inputs, so a new
  llamadart reruns it. It also sets
  `packaging.jniLibs.useLegacyPackaging = true` and keeps the debug symbols of
  `libllamadart.so` and `libggml-hexagon.so`: llamadart checks both against the
  manifest, and AGP's strip would change them.
- `HexagonAssets.kt` and `lib/hexagon_assets.dart`: extract them, off the
  platform thread, to `noBackupFilesDir/llamadart_hexagon/<sha256 of the
  manifest>/` (outside Auto Backup) and return that path.

Core's Android manifest already declares `libcdsprpc.so` (FastRPC), so the app
adds no manifest entry. llamadart's
[Android NPU guide](https://llamadart.leehack.com/docs/next/guides/android-npu)
covers the devices, firmware and release-APK packaging it has measured.

The example's arm64 debug and release APKs (2026-12-22, llamadart 0.35.0,
native v1.2.0-2) carry the five skeletons and both libraries byte for byte as
the manifest lists them, `libggml-hexagon.so` 16 KB aligned. The check on a
phone is `example/integration_test/hexagon_npu_smoke_test.dart`
(`GGUF_MODEL_PATH`).

### Hexagon NPU on phones

Run on DDP 2026-12-22 (Samsung user builds, llamadart 0.35.0, native v1.2.0-2,
debug APKs of the example at #1055's `80b12c9a4`, through `am instrument`),
Qwen3-0.6B from `unsloth/Qwen3-0.6B-GGUF` at `50968a44`:

| Phone | SoC, HTP | Q4_K_M: prefill / decode tok/s, NPU vs CPU | PSS after load, NPU vs CPU |
|---|---|---|---|
| Galaxy S24 | SM8650, v75 | 871 / 69.5 vs 217-236 / 61-65 | 567 vs 1497 MB |
| Galaxy S25 Ultra | SM8750, v79 | 1598 / 89 vs 296-327 / 77-87 | 576 vs 1500 MB |
| Galaxy S26+ | SM8850, v81 | 1584 / 112 vs 270-314 / 64-76 | 586 vs 1676 MB |

Prefill is the first of three 366-token runs (the repeats of the same prompt
read 4,300-7,600 tok/s); decode is 128 tokens.

- **Qwen3-0.6B Q4_K_M passes on all three**: the smoke test (every layer's
  weights on HTP0: 406.58 MiB on HTP0, 121.71 MiB of token embeddings on the
  CPU, no tensor moved to the CPU, in two load cycles; the operations HTP0 ran
  were profiled on the S24 only, below; a multi-turn chat that recalls
  an earlier turn, two sessions, a stop then a continued turn, a close in the
  middle of a reply, a reload) and a tool call answered in text.
- **Operations on the DSP** (Galaxy S24, Q4_K_M, the smoke test with
  `HEXAGON_OP_PROFILE=true`, 2026-12-23): the first reply (a 37-token prompt,
  2 tokens out) printed 1,083 `profile-op` lines with cycles above zero on
  HTP0, among them an `OPBATCH` line of 314 operations and `MUL_MAT_NX`,
  `RMS_NORM+MUL` and `ROPE` (the test logs the count and the first five
  lines). The profile lists only what HTP0 ran, so whether any operation ran
  on the CPU was not measured. Not run on the S25 Ultra or the S26+.
- **Q4_0 is not claimed**: it also puts every layer's weights on HTP0 and answers tool
  calls, but answers "OK." instead of recalling an earlier turn, 3 of 3 times
  on each phone, on the CPU as on the NPU (the model, not the NPU).
- **Refusals** on all three, none running on the CPU: a tampered skeleton
  (SHA-256 check against `hexagon-assets.json`), a second skeleton directory in
  one process, and an APK built without `hexagon`.
- **Close mid-reply**: no fatal signal in logcat and no new tombstone in
  dropbox. (A force-stop is SIGKILL, so it shows nothing about teardown.)
- **With LiteRT-LM's Qualcomm NPU** (Galaxy S25 Ultra, EmbeddingGemma 2 270m
  `_Qualcomm_SM8750`): both orders work, each stack also when created again
  after the other. LiteRT-LM first sets `ADSP_LIBRARY_PATH` to the app's
  `lib/arm64`, Hexagon then replaces it with its skeleton directory and the
  embedder still loads; Hexagon first, LiteRT-LM puts `lib/arm64` in front of
  the skeleton directory.

## llamadart 0.35 behaviour changes

Version 0.7.0 moves from llamadart 0.30.0 to 0.35.0 (native llama.cpp `v1.2.0-2`,
Web bridge `v0.1.114`). The API of this package is unchanged. From llamadart's
changelogs for 0.31.0 to 0.35.0, these reach apps through this connector:

- **Image decoding.** The llama.cpp image decoder "no longer decodes PSD, Radiance
  HDR or Softimage PIC. BMP, GIF, JPEG, PNM, PNG and TGA remain supported."
  Video data sent as image or audio content now fails with a decode error.
- **Native runtime overrides** must be built from llama.cpp `v1.2.0`; earlier
  builds throw `LlamaUnsupportedException`.
- **Web:** subgroup shaders are enabled only when Chromium reports the WGSL
  `subgroup_id` feature (WebGPU generation on Chromium 134-143).
- **Web without a WebGPU device (0.31.0):** "a Web load that finds no WebGPU
  device now counts no effective GPU layers". The bridge used to report the
  requested layer count, so an automatic embedding load through this connector,
  which reads placement from the bridge's `llamadart.webgpu.n_gpu_layers`, said
  `gpu` while it ran on the CPU; it now says `cpu` and prints the connector's
  warning. A strict `gpu` load in such a browser was already refused before
  loading on 0.30.0 (`LlamaUnsupportedException`), and chat is unaffected (it
  reads `isGpuActive`). Not run.
- **Native:** decode is faster where automatic flash attention resolves to
  disabled (such as Adreno OpenCL).
- **Android CPU on Tensor G6:** native `v1.2.0-2` disables KleidiAI SME by
  default on Android arm64 Tensor G6, "for faster Q4_K CPU decode and lower
  memory use". Not run.
- **Web worker recovery (0.34.0, bridge `v0.1.113`):** a failed recovery that
  unloads the model surfaces `LlamaModelUnloadedException` (a
  `LlamaStateException`, already in 0.30.0): this connector reports it as a
  `StateError` and closes the model, so load it again. Not run.
- **Known limit, not new in 0.35:** when the first decode fails on WebGPU with
  the wasm64 core, the bridge can reload the model on the CPU and retry, while
  `activeBackend` and the response-format check, set at load, still say `gpu`.
  Not run.

## llamadart 0.30 behaviour changes

Version 0.4.0 moves from llamadart 0.29.0 to 0.30.0 (native llama.cpp `v1.1.1-5`,
Web bridge `v0.1.103` unchanged). The API of this package is unchanged.

- **Tool-call grammars hold more arguments to their schema.** In llamadart's
  words, they "now limit string `enum` and `const` arguments to their values" for
  K2 Horizon, Muse Glimmer/Spark, DeepSeek DSML, MiniMax M3, Kimi K3, Qwen3-Coder XML,
  Ling 3, Hunyuan V3, Hermes and Command R7B templates, and "hold each tool's
  arguments to their types and string enums" for MiniMax M2, MiniCPM5, Seed-OSS,
  Apriel, Xiaomi MiMo, Kimi K2 and Inkling templates. Kimi K2 and Inkling also
  require the required arguments, in any order, but only in objects with at most
  six required arguments; a larger object's required arguments stay optional in
  the grammar. On those templates a model can no longer write a string argument
  outside its `enum` or `const` (first list), or an argument of another type or
  enum value (second list). Other templates are unchanged, and the changelog names
  no change for `pattern` or length limits.
- **K2 Horizon keeps a failing call as text.** In llamadart's words, K2 Horizon "no
  longer returns a tool call whose string argument fails its schema; the call stays
  in `content`". This connector still refuses string constraints on K2 Horizon and
  Muse Spark (see the 0.29 list below): their grammars now limit `enum` and `const`
  values, but not `pattern` or length limits. Lifting the refusal for `enum` and
  `const` is a separate change.
- **Numbers.** Tool-call and response grammars no longer accept numbers that decode
  to infinity: exponents are limited to two digits. Integer parts are limited to 200
  digits in the tool-call grammars and to 16 in converted schemas, which response
  formats use; the 16-digit limit is not new (0.29.0 had it), so for response
  formats only the exponent limit is new.
- **Native llama.cpp `v1.1.1-5`** fixes the KleidiAI F16 4-D matmul dispatch and
  drops directories from native load logs.

## llamadart 0.29 behaviour changes

Version 0.3.0 moves from llamadart 0.20.1 to 0.29.0. These changes reach apps
through this connector; the API of this package is unchanged.

- **Explicit GPU inference is refused, not downgraded.** `PreferredBackend.gpu`
  throws `LlamaUnsupportedException` on iOS simulators (llama.cpp no longer runs on
  Metal there, 0.22.0: "On an iOS simulator, llama.cpp no longer runs on Metal") and
  on Android devices with a Qualcomm (0.23.0) or Imagination PowerVR (0.23.1)
  proprietary Vulkan device ("Block llama.cpp GPU loads on Android when ...").
  There is no fallback to the CPU for an explicit request; this is by design. An
  unset backend still tries the GPU and falls back to the CPU with a warning.
  Choose `PreferredBackend.cpu` on those targets. (GGUF embeddings keep their own
  policy above: an explicit GPU request loads on the CPU, or fails with
  `backendFallback: false`.)
- **Android OpenCL needs a manifest entry.** llamadart's optional `opencl` module,
  when an app selects it, needs `<uses-native-library android:name="libOpenCL.so"
  android:required="false"/>` in the app manifest (llamadart 0.19.11: "Document
  Android llama.cpp OpenCL requirements"). Without it the module cannot load and
  an explicit `GpuBackend.opencl` throws. A refused Qualcomm or PowerVR Vulkan
  device no longer blocks an explicit non-Vulkan GPU backend such as OpenCL (0.27.1).
- **Threads.** An unset thread count (0) uses at most `Platform.numberOfProcessors`
  threads and at most four (llamadart 0.17.1, already in 0.20.1). From 0.23.1
  llama.cpp CPU loads, including the Android Vulkan fallback, keep a persistent
  CPU thread pool, which needs the Apple companion 0.23.1 or later (0.35.0 here).
- **Tool calls and templates.** Chat-template detection, tool-call parsing and
  grammars follow llamadart 0.29.0. Under `ToolChoice.none`, llamadart 0.26 renders
  the declared tools in Qwen XML templates (Qwen3-Coder, Qwen3.5, LFM3) with no
  grammar and no parsing. So that the model does not see tools it must not call,
  this connector sends no tools under `none` while the history holds no tool call
  or tool result (as the LiteRT-LM adapter's conversation without the tools); once
  the history has tool turns the tools stay declared with llamadart's `none`, so the
  replay renders correctly, and a call the model then writes as text comes back as
  an ordinary reply, never as a tool call.
- **String constraints on XML-typed formats.** K2 Horizon and Muse Spark keep numeric
  argument constraints in their grammar but not string ones: Muse Spark rejects a
  violating call when parsing it, K2 Horizon passes it through. A tool with a string
  parameter carrying `enum`, a string `const`, `pattern`, `minLength` or `maxLength` (typed or not, at any depth, in `anyOf`/`items`/`$defs` or `propertyNames`) is therefore
  refused (`UnsupportedError`, naming the parameter path) on those two formats
  instead of being weakened. Olala and GigaChat V3 constrain the whole argument schema.

## Apple workspaces

With llamadart 0.20.1 and later, the hook discovers the Flutter app member and validates its
Apple companion. The old workspace-root discovery problem is fixed; the hook
uses the SwiftPM runtime rather than embedding another llama.cpp framework.

1. Add `llamadart_llama_cpp_flutter: 0.35.0` directly to the app member's
   `dependencies`, alongside this connector.
2. Set `llamadart_native_runtimes: [llama_cpp]` under `hooks.user_defines.llamadart`
   in the workspace root. Enable Flutter SwiftPM and keep the deployment targets
   and iOS entitlements described above.
3. Run `flutter pub get` from the root, then build or run from the app member.

The hook output is shared across the workspace. App members using llamadart
must declare the same Apple companions. Different companion choices, or a macOS workspace mixing
Flutter apps and Dart entry points that use llamadart, trigger a warning and
retain hook-bundled assets. Such mixed setups remain unqualified here; make the
configuration consistent or split the workspaces.

Qualification uses a workspace containing core, this connector and one app
member, with root hook settings and a companion declared only in the app.
The historically tested SDK/companion pair is **0.15.1 / 0.15.0**.
The current **0.35.0 / 0.35.0** pair awaits qualification of this workspace-member
setup beyond this repository's own example, which built and ran on macOS in it (2026-12-22; 0.30.0 / 0.30.0 on 2026-12-15, 0.29.0 / 0.29.0 on 2026-12-14). Source qualification and hosted consumer qualification remain independent gates.
This does not qualify App Store submission, physical iOS devices, oldest OS
versions or mixed LiteRT-LM/CocoaPods packaging.

## Example model storage

On Android, enter a GGUF download URL. The demo uses core's downloader instead of
`file_selector_android`, whose current implementation buffers a selected file in
the Java heap and is unsuitable for large models. iOS and desktop pickers copy
into app-owned storage. After a replacement loads, the demo deletes only its old
owned copies; external source files are preserved. Leave room for both copies
while importing. Projector storage remains app-owned.

## Qualification

Inference CI runs release builds for Android, iOS, macOS, Linux, Windows and
Web, with CPU chat/lifecycle baselines on macOS, Linux, Windows, the Android
emulator and iOS simulator. These lanes cover selected fixtures; they do not
qualify every device, model or accelerator.

| Platform | Automated baseline | Additional qualification needed |
| --- | --- | --- |
| Android | Release APK and emulator CPU lifecycle | Physical phones, Vulkan, oldest OS, advanced models |
| iOS | Release build and simulator CPU lifecycle | Physical devices, Metal, App Store validation |
| macOS | Packaged CPU lifecycle | Default-thread performance and model-specific GPU/media/LoRA combinations |
| Windows | Release build and packaged CPU lifecycle | Real hardware, Vulkan/CUDA and advanced combinations |
| Linux | Release build, VM and packaged CPU lifecycle | Real hardware, Vulkan/CUDA and advanced combinations |
| Web | Wasm build and real worker/Wasm generation | Hardware WebGPU, advanced model/browser combinations |

CI uses pinned Flutter 3.47.1 for reproducible checks; that is a test SDK, not the
package minimum. Version 0.7.0 constrains `llamadart: ^0.35.0`. On **2026-12-22**,
local checks on the **Mac mini (Apple M5 Pro, 64 GB, macOS 27.0.1)** used SDK **0.35.0**,
Apple companion **0.35.0** (native **v1.2.0-2**, llama.cpp v1.2.0), and Web bridge
**v0.1.114**. The machine was shared (load average 14-22). The macOS app ran with the
App Sandbox off in `DebugProfile.entitlements`, reverted after:
- Contracts lane (`verify.py contracts`, Flutter 3.50.0): format, analyze, tooling, VM (390), Chrome (344) and example (14) tests passed.
- Hosted package gate (`verify.py package`) passed with 0 warnings.
- Packaged macOS CPU chat smoke (`verify.py native`, SmolLM2 135M Q8_0): 3 lifecycle cycles passed in **10,941 ms**.
- macOS EmbeddingGemma 2 Q8_0: CPU passed 3 cycles (dim 768, fp32 golden cosines **0.999744-0.999940**, min **0.99974**) and Metal passed 3 cycles (CPU/Metal cosine **0.999939**), the values of 0.30.0.
- Native structured output (SmolLM2 135M): CPU passed (504.2 tok/s unconstrained, 358.0 constrained) and Metal passed (321.7 / 291.8); the explicit-GPU load capability passed.
- Web (Chrome 159, dart2wasm; `verify.py web`, then `run_web_smoke.py --structured-gpu`): CPU load, reply, cancellation rollback and retry passed, and the discriminating WebGPU structured-output check passed (it did not complete on 0.30.0).
- Web EmbeddingGemma 2 Q8_0 (`flutter drive`, Chrome 159, DDC debug build): WebAssembly CPU min cos **0.99979** and WebGPU **0.99990** to Sentence Transformers fp32, CPU/WebGPU **0.99985**, exact overflow 1024 / 1025 at the boundary, as on 0.30.0. The dart2js `--release` and dart2wasm `--wasm --release` builds (`flutter drive`, same day, with `EMBEDDING_WEB_REPORT`) gave the same: min cos **0.99979** (CPU) and **0.99990** (WebGPU), CPU/WebGPU **0.99985**, overflow 1024 / 1025; loads 4.5-5.6 s, embeds 90-488 ms on the CPU and 34-61 ms on WebGPU. `validate_web_build.py` passed on the `--wasm --release` build (it needs `main.dart.wasm`, so a dart2js-only build is refused by design).
- Connector CI on 0.35.0 (run 51159003656, 2026-12-22): the CPU chat lifecycle (3 cycles, SmolLM2 135M) on Linux x64, Windows x64 and the x86_64 Android emulator, and EmbeddingGemma 2 CPU embeddings on the emulator (min cosine to Sentence Transformers fp32 **0.99970**); release builds for Android, Linux, Windows and the web.
- Not run on 0.35.0: an Android phone, iOS (simulator or device), embeddings on Linux and Windows, image generation (SD-Turbo) on any platform, pana, and a browser without WebGPU.

Earlier, on **2026-12-15**, for 0.4.0,
local checks on the same **Mac mini (Apple M5 Pro, 64 GB, macOS 27.0.1)** used SDK **0.30.0**,
Apple companion **0.30.0** (native **v1.1.1-5**, llama.cpp v1.1.1), and Web bridge
**v0.1.103**. The machine was shared (load average 16-25), so times and speeds are
not comparable with the runs below; the same chat smoke on SDK 0.29.0 took **30,355 ms**
that day. The macOS app ran with the App Sandbox off in `DebugProfile.entitlements`
(this host cannot start a sandboxed debug app from an agent shell), reverted after:
- Contracts lane (`verify.py contracts`, Flutter 3.50.0): format, analyze, tooling, VM, Chrome and example tests passed.
- Packaged macOS CPU chat smoke (1 CPU thread, SmolLM2 135M Q8_0): 3 lifecycle cycles passed, twice, in **16,844** and **14,940 ms**.
- macOS EmbeddingGemma 2 Q8_0: CPU passed 3 cycles (dim 768, fp32 golden cosines **0.999744-0.999940**, min **0.99974**, every value equal to the 0.29.0 run to 16 digits) and Metal passed 3 cycles (CPU/Metal cosine **0.999939**).
- Native structured output (`verify.py capabilities --capability structured`, SmolLM2 135M): CPU passed (336.3 tok/s unconstrained, 264.9 constrained) and Metal passed (226.2 / 134.5); the explicit-GPU load capability passed.
- Web EmbeddingGemma 2 (`flutter drive`, Chrome 159): see the embedding table below.
- Web chat smoke (`run_web_smoke.py --structured-gpu`): not completed on this machine that day. The bridge did not initialize within 45 s and the model was never requested, on SDK 0.29.0 as on 0.30.0, so the run says nothing about either SDK. Web CPU chat and cancellation did run on 0.30.0 in connector CI (next items); the WebGPU structured-output check did not run on 0.30.0, locally or in CI.
- The standalone hosted consumer resolves SDK 0.30.0 on Flutter 3.47.0 and 3.47.1.
- Connector CI on commit `721d7d9d5` (2026-12-15, [PR #1026](https://github.com/DenisovAV/flutter_edge_ai/pull/1026)): the CPU chat lifecycle passed on the Android x86_64 emulator, the iOS simulator, Linux and Windows, and the web CPU chat smoke (load, reply, cancellation rollback and retry) passed in Chrome on Linux; release builds passed for Android, Linux, Windows, macOS and web (the iOS release build and the macOS CPU lane got no macOS runner).
- The same CI ran packaged CPU EmbeddingGemma 2 Q8_0 on 0.30.0: on Linux and Windows in GGUF source qualification run [49548388695](https://github.com/DenisovAV/flutter_edge_ai/actions/runs/49548388695) (3 cycles each, dim 768), and on the Android x86_64 emulator in job [152561898478](https://github.com/DenisovAV/flutter_edge_ai/actions/runs/49548388690/job/152561898478) (`verify_embeddings.py --backend auto`: CPU selected, 3 cycles, dim 768; explicit GPU refused, `unavailable on Android`). Each CPU load is held to the ten Sentence Transformers fp32 golden vectors (floor 0.999 on desktop, 0.998 on Android): min cosine **0.99966** on Linux, **0.99968** on Windows, **0.99970** on the Android emulator.
- Not run on 0.30.0: physical Android or iOS devices, embeddings on iOS, GPUs off macOS, the WebGPU structured-output check (so web response formats rest on the 0.29.0 run), pana, the placement unit-test mutations, and the web unit tests under `--wasm`.

Earlier, on **2026-12-14**, for 0.3.0,
local checks on a **Mac (Apple M5 Pro, 64 GB, macOS 27.0.1)** used SDK **0.29.0**,
Apple companion **0.29.0** (native **v1.1.1-4**, llama.cpp v1.1.1), and Web bridge
**v0.1.103**:
- Contracts lane (`verify.py contracts`, Flutter 3.50.0): format, analyze, tooling, VM, Chrome and example tests passed.
- Packaged macOS CPU chat smoke (1 CPU thread, SmolLM2 135M Q8_0): 3 lifecycle cycles passed in **9,453 ms**.
- macOS EmbeddingGemma 2 Q8_0: CPU passed 3 cycles (dim 768, fp32 golden cosines **0.999744-0.999940**, min **0.99974**) and Metal passed 3 cycles (CPU/Metal cosine **0.999939**).
- Native structured output (`verify.py capabilities --capability structured`, SmolLM2 135M): CPU passed (480.8 tok/s unconstrained, 380.7 constrained) and Metal passed (421.3 / 406.7); the explicit-GPU load capability passed.
- Web (Chrome 158, dart2wasm; `verify.py web` for the CPU smoke, then `python3 tool/run_web_smoke.py --model-url ... --structured-gpu` after `llamadart:web_setup`): CPU load, reply generation and cancellation rollback/retry passed, and so did the discriminating WebGPU structured-output check (SmolLM2 135M Q8_0 on `PreferredBackend.gpu`: the unconstrained control did not conform, two constrained turns conformed to an `enum`, `minimum`/`maximum` and `maxLength` schema; whole run 9.8 s). Web response formats are therefore allowed again on 0.29.0 only for the combination that ran: Chrome on macOS, a dart2wasm build and WebGPU.
- Hosted package gate (`verify.py package`) passed with 0 warnings; pana scored 160/160 on a clean copy; a standalone hosted consumer and the source-qualification stage both resolve on Flutter 3.47.0.
- Not run on 0.29.0: Android (emulator or phone), iOS (simulator or device), Linux, Windows. Their evidence below is from 0.20.1 or earlier.

Earlier, on **2026-11-19**, local checks on a **MacBook Pro (Apple M4 Max, 64 GB,
macOS 26.7.1)** used SDK **0.20.1**, Apple companion **0.20.1** (native
**v1.0.0-2**), and Web bridge **v0.1.86**:
- Packaged macOS CPU chat smoke (`verify.py native`, 1 CPU thread): 3 lifecycle cycles passed in **10,174 ms**.
- macOS EmbeddingGemma 2 Q8_0: CPU passed 3 cycles (dim 768, fp32 golden cosines **0.999744–0.999940**, min **0.99974**) and Metal passed 3 cycles (CPU/Metal cosine **0.999939**).
- Web (`verify.py web`, Chrome on macOS 26.7.1, dart2wasm): CPU load, reply generation, cancellation rollback/retry, and the WebGPU structured-output check passed.
- Android (`Android 16 API 36 arm64-v8a Pixel_9_Pro` emulator): packaged CPU chat smoke passed 3 lifecycle cycles in **9,246 ms** (1 CPU thread); EmbeddingGemma 2 Q8_0 selected CPU automatically (3 cycles, dim 768, fp32 golden cosines **0.998871–0.999703**, min **0.99887**), and explicit GPU embeddings were refused before loading (`unavailable on Android`).
- Hosted package gate (`verify.py package`) passed with 0 warnings; maintainer also reported the contracts lane green on Flutter 3.50 against 0.20.1 and Linux/Windows/minimum-SDK source jobs green on CI ([PR #855](https://github.com/DenisovAV/flutter_edge_ai/pull/855#issuecomment-7010382093)).

The example pins the Apple companion exactly. Its published dependency permits
`>=0.35.0 <0.36.0`; the SDK build hook checks the selected SwiftPM runtime.
For Web, consuming apps stage bridge assets with
`dart run llamadart:web_setup --no-index-html`, verify staged files with
`dart run llamadart:web_setup --no-index-html --check`, and validate release
builds with `tool/validate_web_build.py` (which invokes
`llamadart:web_setup --check --no-index-html --web-dir` from the consuming app
against its resolved SDK alongside bootstrap, storage-helper, license and
isolation-header checks).
The previously shipped SDK 0.17.5 used Apple companion 0.17.3 and bridge v0.1.79.

llamadart verifies llama.cpp archive SHA-256
digests before extraction
([#1039](https://github.com/leehack/llamadart/pull/1039)); SwiftPM verifies its
companion archives. Existing extracted native caches and explicit local runtime
paths retain the SDK's documented trust policy.

Web `cacheApi` and `none` installs buffer one byte array: use models below about
2 GB, subject to lower device/browser memory limits. Streaming OPFS handles
remain unsupported; select a supported storage mode before downloading.
Memory64 runtime wiring does not lift this installation ceiling. The example
uses a hardware-sized thread pool capped at four; CPU CI profiles are separate.
Required smoke lanes verify machine-reported completion of the model test; skipped
or absent model execution fails. Optional capability fixtures have their own
[explicit runner](development.md), and are not qualified merely because contracts pass.

### Embedding qualification by platform

All results below use the pinned EmbeddingGemma 2 Q8_0 fixture. **macOS**
CPU/Metal were measured on **llamadart 0.35.0** (2026-12-22), **0.30.0** (2026-12-15), **0.29.0** (2026-12-14) and, with the
**Android 16 arm64 emulator**, on **llamadart 0.20.1** (2026-11-19); **Linux**, **Windows**, and the **Pixel 8a** diagnostic
are historical **0.15.1** measurements that predate 0.20.1 (Linux and Windows
CPU embeddings also run in GGUF source CI; on **0.30.0** connector CI ran Linux,
Windows and Android emulator CPU embeddings, held to the Sentence Transformers fp32 golden: min cosine 0.99966 / 0.99968 / 0.99970 against floors of 0.999 / 0.999 / 0.998). Inference qualification does not
qualify embeddings or other EG2 quantizations. Source checks and standalone
hosted-consumer checks remain separate gates.

| Platform | Embedding evidence | Remaining scope |
| --- | --- | --- |
| macOS | **SDK 0.35.0 (2026-12-22, Mac mini Apple M5 Pro, 64 GB, macOS 27.0.1):** packaged CPU (3 cycles, dim 768, min cos **0.99974** to Sentence Transformers fp32) and Metal (3 cycles, CPU/Metal cos **0.99994** [`0.999939`]), the same values as on 0.30.0. **SDK 0.30.0 (2026-12-15, Mac mini Apple M5 Pro, 64 GB, macOS 27.0.1):** packaged CPU (3 cycles, dim 768, min cos **0.99974** to Sentence Transformers fp32) and Metal (3 cycles, CPU/Metal cos **0.99994** [`0.999939`]), the same values as on 0.29.0. **SDK 0.29.0 (2026-12-14, Mac Apple M5 Pro, 64 GB, macOS 27.0.1):** packaged CPU (3 cycles, dim 768, min cos **0.99974** to Sentence Transformers fp32) and Metal (3 cycles, CPU/Metal cos **0.99994** [`0.999939`]). Earlier, **SDK 0.20.1 (2026-11-19, MacBook Pro Apple M4 Max, 64 GB, macOS 26.7.1):** packaged CPU (3 cycles, dim 768, min cos **0.99974** to Sentence Transformers fp32) and Metal (3 cycles, CPU/Metal cos **0.99994** [`0.999939`]) | Other devices, models and quantizations |
| Linux | **SDK 0.30.0 (CI, 2026-12-15, run [49548388695](https://github.com/DenisovAV/flutter_edge_ai/actions/runs/49548388695)):** packaged CPU embeddings, 3 cycles, dim 768, min cos **0.99966** to Sentence Transformers fp32 (floor 0.999). Historical (SDK 0.15.1): packaged CPU embeddings measured; GGUF source CI runs Linux CPU embeddings against workspace core and resolved SDK | GPU and other hardware |
| Windows | **SDK 0.30.0 (CI, 2026-12-15, run [49548388695](https://github.com/DenisovAV/flutter_edge_ai/actions/runs/49548388695)):** packaged CPU embeddings, 3 cycles, dim 768, min cos **0.99968** to Sentence Transformers fp32 (floor 0.999). Historical (SDK 0.15.1): packaged CPU embeddings measured; GGUF source CI runs Windows CPU embeddings against workspace core and resolved SDK | GPU and other hardware |
| Android | **SDK 0.30.0 (CI, 2026-12-15, x86_64 emulator, job [152561898478](https://github.com/DenisovAV/flutter_edge_ai/actions/runs/49548388690/job/152561898478)):** automatic placement on CPU, 3 cycles, dim 768, min cos **0.99970** to Sentence Transformers fp32 (floor 0.998); explicit GPU refused (`unavailable on Android`). **SDK 0.20.1 (2026-11-19, Android 16 API 36 `arm64-v8a` `Pixel_9_Pro` emulator):** packaged CPU embeddings (3 cycles, dim 768, min cos **0.99887** to Sentence Transformers fp32), automatic placement on CPU, explicit GPU refused (`unavailable on Android`). Historical (0.15.1): maintainer Pixel 8a diagnostic below; CI runs the same gates on the x86_64 emulator | CPU qualification on physical devices; explicit GPU embeddings are refused |
| iOS | Unqualified; simulator GPU embeddings are refused | Physical-device CPU/Metal and simulator CPU embedding execution |
| Web | **SDK 0.35.0, bridge v0.1.114 (2026-12-22, Mac mini M5 Pro, Chrome 159, `flutter drive`; DDC debug, dart2js `--release` and dart2wasm `--release`):** WebAssembly CPU min cos **0.99979** and WebGPU **0.99990** to Sentence Transformers fp32, CPU/WebGPU **0.99985**, exact overflow 1024 / 1025; the same in dart2js `--release` and dart2wasm `--wasm --release` builds. **SDK 0.30.0, bridge v0.1.103 (2026-12-15, Mac mini M5 Pro, Chrome 159, `flutter drive`; DDC debug, dart2js `--release` and dart2wasm `--release`):** EmbeddingGemma 2 Q8_0 on WebAssembly CPU (min cos **0.99979** to Sentence Transformers fp32, **0.99978** to native CPU) and WebGPU on the Apple GPU (**0.99990**, **0.99985**) in all three builds, as on SDK 0.29.0 (Chrome 158, 2026-12-14/15); exact overflow (1024 / 1025) at the boundary; a page without cross-origin isolation refused by name (DDC and dart2js; not under wasm, where Flutter adds COEP). Per-build numbers in [embeddings.md](embeddings.md#web) | Safari, Firefox, non-Apple WebGPU, `cacheApi` installs |

Sasha Denisov [reported on 2026-10-21](https://github.com/DenisovAV/flutter_edge_ai/pull/691#pullrequestreview-5597154060)
that macOS CPU and Metal passed the embedding runner. On the core EG2 golden
set (five queries and five documents with core task prefixes), minimum cosine
against Sentence Transformers fp32 `google/embeddinggemma-2` was **0.99974**
on CPU and **0.99990** on Metal. Minimum cosine against the LiteRT EG2 vectors
was **0.977**; use separate GGUF and LiteRT RAG profile IDs.

The same maintainer report measured these diagnostic timings on a **Pixel 8a,
Tensor G3, Mali-G715, Android 14**, with Vulkan added to the example's Android
backends:

| Input words | CPU ms | Explicit GPU ms | CPU/GPU cosine |
| --- | --- | --- | --- |
| 1 | 49 | 2253 | 0.99944 |
| 8 | 57 | 2094 | 0.99926 |
| 38 | 140 | 1768 | 0.99950 |
| 112 | 348 | 4991 | 0.99946 |
| 297 | 1127 | 6050 | 0.99948 |
| 593 | 2835 | 11858 | 0.99949 |

A second CPU load gave cosine **1.000000**. The GPU was approximately **4–46×**
slower across these inputs. These are attributed maintainer diagnostics, not
full Android embedding qualification or release-app performance claims. The
report does not establish the warm-up state. Correct normalized vectors on
this phone do not qualify other GPUs: the ggml-vulkan small-matmul-tile defect
can produce incorrect unit-norm embeddings on affected devices
([llama.cpp #28637](https://github.com/ggml-org/llama.cpp/issues/28637)).
The adapter therefore refuses explicit GPU embeddings on Android and iOS
simulators before loading. From 0.0.6 the adapter also conservatively
refuses them on macOS x64/Rosetta because upstream reports Intel/AMD Metal
corruption ([llamadart #1597](https://github.com/leehack/llamadart/issues/1597));
EG2 corruption on that host has not been measured here. macOS arm64 Metal is
unaffected. With `backendFallback: true`, an explicit GPU
request can load CPU instead; with `false`, the request fails. The diagnostic
GPU timings above describe the measured unguarded path.
See the [embedding guide](embeddings.md) for the supported model profile and
reproducible checks.

## Image generation (0.5.0)

`LlamaImageGeneratorProvider` (experimental) runs text-to-image through
llamadart's `stable_diffusion` runtime (stable-diffusion-native v0.5.0 in 0.30.0
and 0.35.0); setup, limits and licences are in
[image generation](image_generation.md). SD-Turbo f16-q8_0 + TAESD, 512 × 512,
one step, on llamadart 0.30.0 (image generation has not been run on 0.35.0):

| Platform | Backend | Status |
| --- | --- | --- |
| Linux x64 | CPU | Ran 2026-12-16: 5.5 s a warm image, seed repeat, batch, cancel and close in sampling (run to the image's end), queue |
| Linux x64 | Vulkan (RTX 3050 Laptop, Intel ADL GT2) | Ran 2026-12-16: 0.43 s and 6.3 s a warm image, same checks; unset picks Vulkan |
| Android arm64, Armv8.0 CPU | — | Refused by llamadart (`requires Armv8.2 dot-product and fp16`), vivo 1933 (SD712), through `flutter test` and `am instrument` |
| Android arm64, Armv8.2+ | CPU | Ran 2026-12-17 on a Galaxy S24 (SM8650, Android 14, DDP): 13.1 s a warm image, seed repeat, batch, cancel and close in sampling (stopped before the image's end), queue |
| Android x86_64 | — | No runtime; refused (`not published for android-x64`) |
| Windows x64 | CPU (`gpu` is refused) | Not run; a cancel runs to the image's end; llamadart never refuses a load for memory |
| iOS, macOS | — | Not run; needs a companion package the provider does not set up |
| Linux arm64 | — | Not run |
| Web | — | Not supported: `canHandle` is false |

## Core 2.5.0 model ownership

GGUF inference continues through `FlutterEdgeAi.getActiveModel()`. This provider
does not opt into `MultiModelEngine`, so `FlutterEdgeAi.openModel()` refuses it
before loading. Supporting several caller-owned models needs separate lifecycle
qualification. The new core API does not change the active-model or embedding
cache contracts qualified here.
