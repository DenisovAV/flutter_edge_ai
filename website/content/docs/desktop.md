---
title: Desktop Support
description: Setup and reference for running flutter_edge_ai on macOS, Windows, and Linux via dart:ffi.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

Detailed setup and reference for running flutter_edge_ai on **macOS, Windows, and
Linux**. Desktop platforms run LiteRT-LM **directly via `dart:ffi`** — no Java,
no separate process, no IPC.

LiteRT-LM (`.litertlm`) is the **primary** desktop engine (core registers no
engine, so register `LiteRtLmEngine()`), but not the only one. **`flutter_edge_ai_onnx`** ([ONNX Runtime](/docs/onnx) — ORT-GenAI
generation + ORT embeddings) also runs on desktop (macOS arm64, Linux x64,
Windows x64 and Windows ARM64), **`flutter_edge_ai_llama`** ([llama.cpp](/docs/llama), `.gguf`)
runs on all three desktops, and the OS built-in model is available through
**`flutter_edge_ai_builtin_ai`** ([Built-in AI](/docs/builtin-ai)) on **macOS**
(Apple Foundation Models) and, since 0.3.0, on **Windows** (AI Foundry / Phi
Silica — nothing to configure to build: `flutter_local_ai` resolves the Windows
App SDK projection itself; running needs Windows 11 25H2+ on Copilot+-class
hardware and a packaged app).
Linux has no OS built-in model. What holds across all of desktop is the narrower
statement: **there is no MediaPipe engine on desktop.** See
[Installation](/docs/installation) and [Packages](/docs/packages).

## Architecture

```
┌─────────────────────────────────────────────────────┐
│              Flutter Desktop App                     │
│                                                      │
│   ┌──────────────────────────────────────────────┐ │
│   │  FlutterEdgeAiDesktop (lib/src/desktop/)       │ │
│   │           ↓                                    │ │
│   │  LiteRtLmFfiClient                            │ │
│   │  (litertlm_dart/lib/src/ffi/)                   │ │
│   │           ↓ dart:ffi                           │ │
│   │  ───────────────────────────────────           │ │
│   │  libLiteRtLm.{dylib,so} / LiteRtLm.dll         │ │
│   │  + libLiteRt.{dll,so} (Linux/Windows)          │ │
│   │  + libLiteRtWebGpuAccelerator.{dll,so}         │ │
│   │    (Linux/Windows; macOS: Metal is built in)   │ │
│   │  + webgpu_dawn.dll / libwebgpu_dawn.so         │ │
│   │    (Windows / Linux GPU)                       │ │
│   │  + dxil.dll + dxcompiler.dll (Windows GPU)     │ │
│   └──────────────────────────────────────────────┘ │
└──────────────────────────────────────────────────────┘
```

**Native libraries** are fetched at build time by the package's `hook/build.dart`
from the GitHub release, SHA256-verified, and bundled by Flutter
[Native Assets](https://docs.flutter.dev/development/platform-integration/c-interop)
into the application bundle. The Dart FFI layer is shared with mobile — Android
and iOS use the same `LiteRtLmFfiClient` against the same C API. Only the dynamic
library loading sequence differs per platform.

<Warning>

**Model format (LiteRT-LM engine):** the LiteRT-LM engine on desktop accepts only
`.litertlm` files. MediaPipe `.bin` / `.task` models used on web won't load on
desktop. A generic `.litertlm` build runs on every desktop. A build compiled for an NPU runs only on its vendor's platform: Intel on Windows x64, Qualcomm on Linux arm64 with `qualcomm_npu`. With `nvidia_npu: true`, `PreferredBackend.npu` on Linux x64 and Windows x64 is an NVIDIA RTX GPU (compute capability 8.6–8.9, 12.x) through TensorRT-RTX, which compiles a generic build on the device at its first load (LiteRT drives it as an NPU vendor). On a Windows PC with both an Intel NPU and an RTX GPU, `npu` means the RTX for a generic build and the Intel NPU for an `_Intel_PTL` one; LiteRT's NPU dispatch is process-wide, so one process uses one NPU vendor, the first one loaded (an `_Intel_PTL` EmbeddingGemma 2 and an LLM on NVIDIA cannot share a process: the later load falls back with a warning or is refused). MediaTek builds are refused on every desktop (they run on the Android NPU only), and the `-web.litertlm` exports are for the web. The [Model Registry](/docs/registry) shows where each build runs. (The
[ONNX engine](/docs/onnx) uses its own `.onnx` model directories instead.)

</Warning>

## Supported platforms

| Platform | Architecture | GPU backend | Vision | Audio | Notes |
|---|---|---|---|---|---|
| macOS | arm64 (Apple Silicon) | Metal | ✅ | ✅ | Vision verified on Gemma 4 + Gemma 3n (text decoder on Metal; the vision encoder runs where the bundle says: CPU on Gemma 4, GPU on Gemma 3n) |
| macOS | x86_64 | — | — | — | Not supported (Apple Silicon only) |
| Windows | x86_64 | DirectX 12 (via Dawn/WebGPU) | ✅ | ✅ | Nothing to install |
| Windows | arm64 | — | — | — | Not supported |
| Linux | x86_64 | Vulkan (via Dawn/WebGPU) | ✅ | ✅ | glibc ≥ 2.34, libstdc++ ≥ 6.0.30 (Ubuntu 22.04+, Debian 12+, RHEL 10+; RHEL 9 ships GCC 11's older libstdc++) |
| Linux | arm64 | Vulkan (via Dawn/WebGPU) | ✅ | ✅ | Same glibc and libstdc++ requirement |

Qualcomm Linux arm64 boards also run `PreferredBackend.npu` on the Hexagon DSP
when the app opts in with `qualcomm_npu: true` — see
[LiteRT-LM](/docs/litertlm).

<Info>

**Windows NPU.** `PreferredBackend.npu` on Windows requires **Intel
LunarLake/PantherLake** silicon — the Windows native archive ships
`LiteRtDispatch.dll` + the OpenVino runtime + TBB to drive it. Other Windows
hardware has no NPU to run on: use `PreferredBackend.gpu` or `.cpu`. The load
does not check for one — a bundle compiled for the Intel NPU is not refused on a
PC without it, and what LiteRT does then is not measured. LLMs on the Intel NPU
need `flutter_edge_ai_litertlm` 1.15.0: every release from
`flutter_gemma_litertlm` 1.7.0 (`native-v0.17.0`) through 1.14.0 failed the load
or ended the process with `0xC0000409`
([LiteRT-LM#4023](https://github.com/google-ai-edge/LiteRT-LM/issues/4023)).

Intel's Gemma 4 12B for Panther Lake needs `flutter_edge_ai_litertlm` 1.17.0:
its NPU blobs carry metadata 2.7, which the OpenVINO 2026.3 of earlier releases
refuses. 1.17.0 ships OpenVINO 2026.4.1, and from 1.23.0 (`native-v0.20.1`)
the stack is OpenVINO 2026.5.0 rc1. Measured with Intel NPU driver
32.0.100.4778 on both PCs.

A bundle whose NPU blobs carry no weights makes the dispatch copy them to
`%TEMP%\litert_ov_bank_<hex>.bin` at every load: 5.55 GB for Intel's 12B, 74.5
MB for EmbeddingGemma 2 270m `_Intel_PTL`. Keep that much free on the system
drive. The dispatch deletes the file when the model is closed, so an app that
exits without closing the model leaves it behind. From 1.17.0 each app marks
its banks with a `<bank>.<pid>.owner` file it keeps open while the model is
loaded. The next NPU load deletes the banks whose owner is gone, and the
unmarked ones written before the PC last started, and prints how much it freed.
Windows' Fast Startup shutdown does not count as a start. An unmarked bank
written since the start is kept, because an app on an older release or another
LiteRT program may still be using it.

Run **Gemma 4** there. On the Intel NPU a Gemma 3 bundle loses every prefill
chunk after the first — the reply is fluent, answers from the opening of your
prompt and never mentions the rest, with no error raised
([LiteRT-LM#3508](https://github.com/google-ai-edge/LiteRT-LM/issues/3508)).

EmbeddingGemma 2's Panther Lake bundles (`…_Intel_PTL.litertlm`) load on the
same stack from `flutter_edge_ai_litertlm` 1.13.2. The 270m is enabled in code
and was measured on a Panther Lake PC, 2026-10-21; see
[EmbeddingGemma 2 on an Intel NPU](/docs/embeddings-and-rag#embeddinggemma-2-on-an-intel-npu).

</Info>

## Requirements

- **Flutter** ≥ 3.47.0 (core 2.9.1; on 3.44–3.46 an app resolves core 2.9.0)
- **macOS**: Apple Silicon (arm64); 14.0 with `flutter_edge_ai_litertlm` (and so `flutter_edge_ai_speech`) or `flutter_edge_ai_llama`, 12.0 with `flutter_edge_ai_builtin_ai`
- **Windows**: 10/11 64-bit. LiteRT-LM needs no Visual C++ Redistributable (see below); `flutter_edge_ai_llama`'s Windows runtime comes from llamadart; whether its current archive carries the Visual C++ runtime is not checked (see [llama.cpp](/docs/llama)).
- **Linux**: glibc ≥ 2.34, libstdc++ ≥ 6.0.30 (Ubuntu 22.04+, Debian 12+, Fedora 36+, RHEL 10+ — RHEL 9 ships GCC 11's libstdc++, which is too old)
- **GPU drivers**: any vendor driver with WebGPU/Vulkan/Metal/DX12 support; falls back to CPU if not available (`LiteRtLmEngine(backendFallback: false)` turns the fallback off)

No Java/JVM/JRE required.

## Quick Start

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

Future<void> chat() async {
  // Once, in main(): core has no engine of its own.
  await FlutterEdgeAi.initialize(inferenceEngines: const [LiteRtLmEngine()]);

  // Install model (downloads on first run, cached after). Gemma 4 from
  // litert-community is public — no token needed.
  await FlutterEdgeAi.installModel(
    modelType: ModelType.gemma4,
    fileType: ModelFileType.litertlm,
  ).fromNetwork(
    'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/main/gemma-4-E2B-it.litertlm',
  ).install();

  // Create model with full capabilities — keep it for the app's lifetime.
  final model = await FlutterEdgeAi.getActiveModel(
    maxTokens: 4096,
    preferredBackend: PreferredBackend.gpu,
    supportImage: true,
    supportAudio: true,
  );

  // Each chat / conversation is a session. Sessions are cheap to create
  // and destroy; the engine is reused across them.
  // Sampling left unset: the model's own sampler, else its family's defaults.
  final session = await model.openSession();
  await session.addQueryChunk(Message(text: 'Hi!', isUser: true));
  await for (final chunk in session.getResponseAsync()) {
    print(chunk);
  }
  await session.close();
}
```

For the high-level chat API with history + thinking + tool calling, use
`model.openChat(...)` and `chat.generateChatResponseAsync()`.

## Platform-specific setup

### macOS

**macOS 14 or later.** `flutter_edge_ai_litertlm` declares macOS 14.0, so the
app's deployment target must be 14.0: in Xcode, Runner target → General
→ Minimum Deployments (`MACOSX_DEPLOYMENT_TARGET = 14.0` in
`macos/Runner.xcodeproj/project.pbxproj`), and `platform :osx, '14.0'` in
`macos/Podfile` if the app has one. Below it the build stops with `The package
product 'flutter-edge-ai-litertlm-product' requires minimum platform version
14.0`, or CocoaPods' `required a higher minimum deployment target`.

Native libs are fetched and bundled via Native Assets. Since
`flutter_edge_ai_litertlm` 1.22.0 (`litertlm_dart` 0.20.0) that is all there
is (plus, from 1.23.0, `LiteRtLmArtisan` with `gpu_artisan: true`): `libLiteRtLm` carries
the tool-call constraints and the Metal accelerator itself, so there are no
companion libraries to stage, with Swift Package Manager on or off.

Up to 1.21.3 two companion libraries, `GemmaModelConstraintProvider` and
`LiteRtLmMetalAccelerator`, reached the app outside Native Assets
([#247](https://github.com/DenisovAV/flutter_edge_ai/issues/247)): with Swift
Package Manager on from this package's Swift package, with it off from a
`post_install` block in `macos/Podfile`, the one below. An app that has that
block keeps building on 1.22.0: the build replaces the script it runs with
one that does nothing and says the block can be removed. Delete the block, and
the `[flutter_gemma] Setup LiteRT-LM macOS` build phase from the Runner target,
when convenient. An older inline block of the same name, which copies
`libGemmaModelConstraintProvider.dylib` itself, fails the build on 1.22.0:
delete it.

```
post_install do |installer|
  installer.pods_project.targets.each do |target|
    flutter_additional_macos_build_settings(target)
  end

  # Up to flutter_edge_ai_litertlm 1.21.3 (litertlm_dart 0.19.1+4) this build
  # phase staged LiteRT-LM's macOS companion libraries into the built .app.
  # From litertlm_dart 0.20.0 there are none: Native Assets bundles everything,
  # and the script the phase runs is a no-op stub litertlm_dart's build hook
  # writes, so an app that keeps this block still builds. The block can be
  # removed; delete the phase from the Runner target's Build Phases as well.
  installer.aggregate_targets.each do |aggregate_target|
    aggregate_target.user_targets.each do |user_target|
      phase_name = '[flutter_gemma] Setup LiteRT-LM macOS'

      # Only the app target embeds the Frameworks/ this phase patches.
      # RunnerTests inherits Runner's framework search paths and has no
      # Contents/Frameworks of its own — having the phase there creates a
      # cross-target dependency on Runner's framework output that Xcode reports
      # as "Cycle inside Flutter Assemble" (#300). Remove any stale copy from
      # non-app targets and skip them.
      unless user_target.name == 'Runner'
        user_target.build_phases
          .select { |p| p.respond_to?(:name) && p.name == phase_name }
          .each { |p| user_target.build_phases.delete(p) }
        next
      end

      existing = user_target.shell_script_build_phases.find { |p| p.name == phase_name }
      phase = existing || user_target.new_shell_script_build_phase(phase_name)
      # The embedded LiteRtLm binary is an INPUT so the phase re-ran whenever
      # Flutter's `embed` phase re-copied it (#368, up to 1.21.3).
      phase.input_paths = [
        '$(BUILT_PRODUCTS_DIR)/$(PRODUCT_NAME).app/Contents/Frameworks/LiteRtLm.framework/Versions/A/LiteRtLm',
      ]
      # A declared output lets Xcode order the phase in its dependency graph
      # instead of treating it as "runs every build with no outputs" — the other
      # half of the cycle warning (#300). The script touches this file.
      phase.output_paths = ['$(DERIVED_FILE_DIR)/flutter_gemma_litertlm_macos.stamp']
      phase.shell_script = <<~SHELL
        set -e
        STAGER="${HOME}/Library/Caches/flutter_gemma/native/macos_arm64/stage_macos_companions.sh"
        if [ ! -f "${STAGER}" ]; then
          echo "[flutter_gemma] ERROR: ${STAGER} not found." >&2
          echo "  flutter_edge_ai_litertlm installs it there from its build hook." >&2
          echo "  Upgrade the package, then: flutter clean && flutter pub get" >&2
          exit 1
        fi
        sh "${STAGER}" "${BUILT_PRODUCTS_DIR}/${PRODUCT_NAME}.app/Contents/Frameworks"
        mkdir -p "$(dirname "${SCRIPT_OUTPUT_FILE_0}")"
        touch "${SCRIPT_OUTPUT_FILE_0}"
      SHELL
    end
  end
end
```

**Flutter 3.44 with Xcode 27.** With Swift Package Manager off, the first
build stops with `The macOS deployment target 'MACOSX_DEPLOYMENT_TARGET' is set
to 10.15, but the range of supported deployment target versions is 12.0 to
27.0.x` on the Pods targets, `FlutterMacOS` among them. This is Flutter 3.44.0
on Xcode 27, not this package: an app with only `shared_preferences` and Swift
Package Manager off fails the same way. Add one line inside the
`installer.pods_project.targets.each` loop of the block above, after
`flutter_additional_macos_build_settings(target)`:

```
target.build_configurations.each { |c| c.build_settings['MACOSX_DEPLOYMENT_TARGET'] = '14.0' }
```

Flutter 3.44.0 on Xcode 27.2 still needs it (2026-12-11); Flutter 3.47.8
builds the same Podfile without it (measured on Xcode 27.1, 2026-10-28; see
also [Troubleshooting](/docs/troubleshooting)).

From Flutter 3.50 a build with Swift Package Manager off prints `Enabling
Swift Package Manager will be required in a future version of Flutter.`

**Turning Swift Package Manager back on.** An app that turned it off for an
earlier `flutter_edge_ai_litertlm` can delete the
`enable-swift-package-manager: false` line. It builds and loads LiteRT-LM with
the Podfile still there; Flutter then prints the steps that remove CocoaPods
(`pod deintegrate`, the two `Pods-Runner` includes). The
`[flutter_gemma] Setup LiteRT-LM macOS` build phase stays in the Xcode project
after them; delete it from the Runner target's Build Phases.

**Entitlements** — add to both `macos/Runner/DebugProfile.entitlements` and
`Release.entitlements`:

```
<key>com.apple.security.network.client</key>
<true/>
<key>com.apple.security.app-sandbox</key>
<true/>
```

`network.client` lets the sandboxed app download a model.

Up to 1.21.3, with Swift Package Manager off, also add:

```
<key>com.apple.security.cs.disable-library-validation</key>
<true/>
```

It takes effect once Hardened Runtime is on, which notarization requires: the
Podfile block signed the companion libraries ad hoc, and library validation
refuses code not signed by Apple or by the app's own team. With Swift Package
Manager on, Xcode signed them with the app's team. From 1.22.0 there are no
companion libraries to sign.

Do not add the iOS `com.apple.developer.kernel.*` memory entitlements — they are
iOS-only. Without a signing team the build fails with `"Runner" has entitlements
that require signing with a development certificate`, and a team-signed build
drops them. A `.litertlm` model loads on macOS without them.

### Windows

`flutter_edge_ai_litertlm` bundles every required DLL — no manual setup. The bundle
includes:

- `LiteRtLm.dll`, `LiteRt.dll`, `StreamProxy.dll`
- `LiteRtWebGpuAccelerator.dll`
- `webgpu_dawn.dll` (Dawn WebGPU backend — split into a shared lib in LiteRT-LM v0.14.0; the accelerator delay-loads it, so GPU fails without it)
- `dxil.dll` + `dxcompiler.dll` (DirectX Shader Compiler runtime — required for WebGPU/DX12 shader compilation; from [microsoft/DirectXShaderCompiler v1.9.2602](https://github.com/microsoft/DirectXShaderCompiler/releases/tag/v1.9.2602))
- `LiteRtDispatch.dll`, the OpenVINO runtime (`openvino*.dll`) and TBB (`tbb*.dll`) — the Intel NPU dispatch behind `PreferredBackend.npu` on Lunar Lake / Panther Lake

`LiteRt.dll` and `LiteRtWebGpuAccelerator.dll` also ship as `libLiteRt.dll` and
`libLiteRtWebGpuAccelerator.dll`: Native Assets drops the `lib` prefix on
Windows, while `LiteRtLm.dll` imports `libLiteRt.dll` and LiteRT's GPU
registry opens `libLiteRtWebGpuAccelerator.dll`, by those names. Dawn ships once, as
`webgpu_dawn.dll`. With `gpu_artisan: true` the bundle also carries
`LiteRtLmArtisan.dll`.

`StreamProxy.dll` exposes a `LoadLibraryExA(LOAD_WITH_ALTERED_SEARCH_PATH)` helper
that `litertlm_dart` uses to pre-load `LiteRt.dll` and
`libLiteRtWebGpuAccelerator.dll`, then `LiteRtLm.dll` itself. Without this,
modern Windows DLL search order doesn't always include the application directory
for secondary `LoadLibrary` calls — they would fail to find the GPU accelerator
DLL and silently fall back to CPU.

End-users need nothing installed. `LiteRtLm.dll` is linked against the static CRT and imports no C++ runtime at all;
measured on `native-v0.20.0`, 12 of its 20 DLLs import none.

The other eight are the Intel NPU stack behind `PreferredBackend.npu`: our own
`LiteRtDispatch.dll`, which links OpenVINO's C++ API and keeps the dynamic CRT, plus
three of Intel's six `openvino*` (the NPU compiler, its loader and the NPU VM runtime import none)
and its four `tbb*`. Each imports some of `msvcp140`,
`vcruntime140` and `vcruntime140_1` — the runtimes any Flutter Windows app already
resolves — and none imports `vcruntime140_threads.dll`, the Visual Studio 2022 17.8
one that used to make this page ask for a redistributable and that failed a Microsoft
Store certification VM ([#456](https://github.com/DenisovAV/flutter_edge_ai/issues/456)).
Nothing statically imports `LiteRtDispatch.dll` either, and `litert_dispatch_lib_dir`
is set only for that backend, so an app that never asks for the Intel NPU never loads
them at all.

### Linux

The bundle includes:

- `libLiteRtLm.so`, `libLiteRt.so`
- `libLiteRtWebGpuAccelerator.so`, `libStreamProxy.so`
- `libLiteRtLmArtisan.so`, only with `gpu_artisan: true`
- `libLiteRtDispatch_Qualcomm.so`, the `libcdsprpc.so` shim and Qualcomm's QNN runtime — Linux arm64 only, with `qualcomm_npu: true`
- `libwebgpu_dawn.so` (Dawn WebGPU backend — split into a shared lib in LiteRT-LM v0.14.0; the accelerator loads it via `$ORIGIN` rpath, so GPU fails without it)

`libStreamProxy.so` exposes `stream_proxy_load_global` (an `RTLD_GLOBAL`
`dlopen`). `litertlm_dart` uses it to pre-load `libLiteRt.so`, then
`libLiteRtWebGpuAccelerator.so`, before `libLiteRtLm.so`, so the WebGPU
accelerator's runtime `dlsym(RTLD_DEFAULT, "LiteRt*")` resolves and LiteRT's GPU
registry finds the accelerator by its bare name — without `RTLD_GLOBAL`, Dart's
default `RTLD_LOCAL` would hide the symbols.

Build dependencies:

```
sudo apt install clang cmake ninja-build libgtk-3-dev lld
```

Linux GPU uses Dawn/WebGPU on top of Vulkan, so you need a working vendor Vulkan
driver. On NVIDIA install the proprietary driver; on Intel/AMD the open-source
Mesa driver works on most distros.

```
sudo apt install vulkan-tools libvulkan1
# Plus your vendor driver, e.g. NVIDIA:
sudo apt install nvidia-driver-535-server
```

<Warning>

Mesa's `llvmpipe` software fallback caps `maxStorageBufferRange` at 128 MB, which
is below Gemma 4's per-buffer requirement — Gemma 4 will not run on `llvmpipe`.
Install a vendor driver before running on GPU. For headless / server-side use,
`Xvfb` is enough as a fake display surrogate.

</Warning>

## Model lifecycle

### One model, many sessions

The recommended pattern for one model:

```dart
// At app startup, ONCE:
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  preferredBackend: PreferredBackend.gpu,
  supportImage: true,
  supportAudio: true,
);

// During app runtime, MANY TIMES:
final session = await model.openSession(...);
// ... chat, generate, etc.
await session.close();   // cheap

// At app shutdown:
await model.close();
```

Sessions do not reload the model weights, so they are cheap to create/destroy
compared with `engine_create` (2–10 s depending on backend and model size),
which happens once when the model is first opened. Native sessions still have
the per-session memory cost below.

For independent conversations, use `openSession` or `openChat`. LiteRT-LM gives
each session its own native conversation and KV cache on macOS CPU/Metal and on
Linux/Windows CPU. Linux Vulkan and Windows D3D12 use virtual sessions instead:
they replay full messages into one shared conversation when sessions switch.
Hybrid models such as LFM2 rebuild from full messages when recovery is needed
and never rewind. Native sessions consume memory while idle: Gemma 4 E2B on an
M5 Pro added 36.8 MiB of RSS per idle session at `maxTokens: 4096`, from the
third session onward. Bound the count with
`maxConcurrentSessions` on `getActiveModel` or `openModel`.

### Several models at once

`getActiveModel` gives the one active model: cached, and rebuilt (the previous
one closed) when a runtime parameter or the active model changes. To hold
several models at once, such as one file on CPU and on GPU, or two files, use
`FlutterEdgeAi.openModel` (`flutter_edge_ai` 2.5.0) with an engine that
supports it: `LiteRtLmEngine` (`flutter_edge_ai_litertlm` 1.16.0) on Android,
iOS and desktop.

```dart
final spec = (await FlutterEdgeAi.installModel(
  modelType: ModelType.gemma4,
  fileType: ModelFileType.litertlm,
).fromFile(path).install(activate: false)).spec;

final cpu = await FlutterEdgeAi.openModel(spec, preferredBackend: PreferredBackend.cpu);
final gpu = await FlutterEdgeAi.openModel(spec, preferredBackend: PreferredBackend.gpu);
// ... generate on either ...
await gpu.close();
await cpu.close();
```

- Each open model holds its own weights and KV cache, and the caller closes
  it: the plugin has no memory policy. On iOS a process past its memory limit
  is killed, with no exception to catch; read
  `FlutterEdgeAiDiagnostics.memorySnapshot()` (`flutter_edge_ai_diagnostics`)
  before opening another model.
- The models share the engine cache directory `getActiveModel` uses (the
  cache files of one model file serve every engine on it), the native
  libraries the process loaded, and LiteRT-LM's log level. Engine creations
  run one at a time; generation on open models does not wait for them.
- An opened model is never cached: a `getActiveModel` rebuild leaves it open,
  and closing it leaves the active model alone. While it is open, the
  uninstall of its files, and another install that would replace them, are
  refused (`StateError`): close it first.
- `install(activate: false)` registers the file without making it the active
  model, and `openModel` takes the spec it returns. A model is its file name
  without the extension, so two files with the same name are one model; an
  `activate: false` install that would replace the active model's file throws
  a `StateError`.
- Measured on macOS (Apple silicon): CPU and GPU engines on one file, two GPU
  engines, and both created at the same time on an empty cache. On Windows
  Lunar Lake, CPU, GPU and NPU engines ran together in the Intel NPU demo
  (LiteRT-LM clients on `native-v0.18.0-f`). Not measured: Android, iOS,
  Linux, and two GPU engines on Windows.

To swap the active model, call `model.close()` first, then
`getActiveModel(...)` again. Switching its backend (CPU ↔ GPU) works the same way.

## Known limitations

### Windows discrete GPU (historical)

`flutter_gemma_litertlm` 1.2.0–1.3.1 crashed on Windows **discrete GPUs**: the
Windows build passed a Bazel define upstream had removed, so the LiteRt runtime
was linked statically and conflicted with the separately shipped WebGPU
accelerator. Fixed in 1.4.0, before the rename — every
`flutter_edge_ai_litertlm` release has the fix.

### Per-token sampler: CPU on Linux and Windows

When `preferredBackend: PreferredBackend.gpu`, the **forward pass** (prefill +
decode) runs on the GPU accelerator (Metal, DX12, Vulkan). Where the **per-token
sampler** (top-k / top-p / argmax) runs depends on the platform; on CPU it costs
roughly 1–5 ms per token, small next to the forward pass. An unset **vision
or audio encoder** backend follows the bundle — the section's
`backend_constraint`, else the NPU it is compiled for, else CPU (the GPU
delegate can't prepare the vision encoder's ops); set
`preferredVisionBackend:` / `preferredAudioBackend:` on `getActiveModel(...)`
only where the section allows it
(`(await readLiteRtLmBundleInfo(path)).audioEncoder?.backendConstraint`).

- **Linux and Windows** — CPU. From `native-v0.19.0-a` no GPU sampler ships there (our build of the fused WebGPU sampler crashed the first GPU decode), so LiteRT-LM samples on the CPU while the logits stay on the GPU.
- **macOS** — LiteRT-LM's samplers are linked into `libLiteRtLm` (from `native-v0.19.0-a`).

### `randomSeed` / `temperature` / `topK` / `topP` — each session's own

From `flutter_edge_ai_litertlm` 1.22.0 (LiteRT-LM 0.20, `native-v0.20.0`) every
session on one engine gets its own sampler on the CPU and the GPU: [LiteRT-LM
#2080](https://github.com/google-ai-edge/LiteRT-LM/issues/2080) no longer
reproduces natively. Measured with one engine and sessions greedy → `topK: 40,
randomSeed: 7` → the same → greedy, the seeded pair equal to each other and not
to greedy, on macOS arm64 CPU and Metal, Linux x64 CPU and a Tesla T4, and
Windows x64 CPU and an Arc B390 (D3D12); each conversation's own sampler was
also measured on Android Adreno 830 and Mali-G715 (GPU and CPU). Not measured on
iOS, Linux arm64, Android PowerVR or a GPU_ARTISAN bundle (`gpu_artisan: true`).
On the NPU the executor decodes greedily whatever is sent, and an explicit
sampler prints a warning.

Up to `flutter_edge_ai_litertlm` 1.21.x (LiteRT-LM 0.19 and earlier) the first
generation on an engine set the sampler, random state included, for every later
session: closing and reloading the model was the way to change it, and from
1.12.0 a warning said so once per loaded model when a later session asked for
other values and either set was the caller's. Web `.litertlm` gives each
conversation its own sampler too (`@litert-lm/core`, measured the same
way on WebGPU with Gemma 4 E2B's GPU export on macOS: 0.20.0 in Chrome 158,
0.21.0 in Chrome 159; the WebAssembly backend not measured), and no longer warns.

The retest is
`packages/flutter_edge_ai/example/integration_test/sampler_baking_2080_test.dart`
(`--dart-define=LATCH_BACKEND=gpu` for the GPU).

### Audio modality requires LiteRT-LM models

Audio input only works with `.litertlm` models that include the audio adapter
(Gemma 3n E2B/E4B, Gemma 4 E2B/E4B). See [Multimodal](/docs/multimodal).

### iOS Simulator: GPU disabled

iOS Simulator's Metal has a 256 MB single-allocation cap that LLM weight tensors
exceed. Use CPU on the simulator, or test on a physical iPhone for GPU validation.

## Troubleshooting

### Engine create fails with no native log on Linux

In **debug builds** `flutter_edge_ai_litertlm` redirects native stderr to
`<tmpdir>/litertlm_native.log` and dumps it via `debugPrint` after a failed
`engine_create`. Stdout stays where it was, so `print` keeps reaching
`flutter run` (from litertlm 1.17.0; earlier debug builds on macOS and Linux
sent it to the same file after the first model load). In release builds stderr goes to the systemd journal / app's own
stderr.

### `glibc 2.38 not found` on Linux

The loaded `libLiteRtLm.so` was built against a newer glibc than your system
has. The released Linux bundle needs glibc 2.34, so this is a stale copy in the
build cache. Clear it and let `hook/build.dart` re-fetch the release:

```
rm -rf ~/.cache/litertlm_dart/native
flutter clean && flutter run
```

Working on the package itself? A local `native/litert_lm/prebuilt/linux_x86_64/`
takes precedence over the release without saying so — delete that too.

### Windows GPU shaders fail to compile

Symptom: `engine_create` returns null with no Dart-side error, app silently falls
back to CPU. Verify `dxcompiler.dll` and `dxil.dll` are next to your `app.exe`
(Native Assets bundles them). Neither imports the Visual C++ runtime, so a missing
redistributable is not the cause — look at the GPU driver instead.

### macOS: generation or embedding slows down while the app is in the background

App Nap throttles a backgrounded macOS app after about a minute, and on-device
models then run several times slower (measured: an EmbeddingGemma 2 image went
from 0.35 s to 2–7 s, with memory flat). An app that embeds or generates while
it is in the background should hold an activity for the duration of that work,
from its macOS runner:

```
let activity = ProcessInfo.processInfo.beginActivity(
  options: .userInitiated, reason: "Indexing photos")
// … the work …
ProcessInfo.processInfo.endActivity(activity)
```

An `NSAppSleepDisabled` key in `Info.plist` did not turn App Nap off in our
measurements; the activity does. The example app holds one for its whole
lifetime, because its integration tests run in the background.

### Model file not found

On desktop the model is downloaded to a `flutter_gemma/` folder in the
platform's standard "app support" directory on macOS and Linux, and in
`%LOCALAPPDATA%` on Windows (see [Troubleshooting → desktop storage](/docs/troubleshooting#desktop-storage-locations)). Use
`FlutterEdgeAi.installModel(...).fromNetwork(...).install()` to download, or
`.fromFile(absolutePath)` if you already have it locally.

### Pre-cached engine + new code = stale cache

LiteRT-LM caches compiled GPU shaders in the app's support directory (what
`getApplicationSupportDirectory()` returns — not the `flutter_gemma/` folder the
model sits in), as `<model>.litertlm_<mtime>_<size>_mldrift_program_cache.bin`.
The name is keyed on the model file's timestamp and size, so a new model build
gets a fresh cache by itself (the old file stays behind). After upgrading the
plugin, delete the file and the engine rebuilds the cache on first run.
