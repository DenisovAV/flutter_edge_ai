---
title: Desktop Support
description: Setup and reference for running flutter_edge_ai on macOS, Windows, and Linux via dart:ffi.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

Setup and reference for running flutter_edge_ai on **macOS, Windows, and
Linux**. LiteRT-LM runs **directly via `dart:ffi`**: no Java, no separate process,
no IPC.

LiteRT-LM (`.litertlm`) is the **primary** desktop engine (core registers no
engine, so register `LiteRtLmEngine()`). These also run on desktop:

- **[ONNX Runtime](/docs/onnx)** (`flutter_edge_ai_onnx`): macOS arm64, Linux x64,
  Windows x64 and Windows ARM64;
- **[llama.cpp](/docs/llama)** (`flutter_edge_ai_llama`, `.gguf`): all three;
- **[Built-in AI](/docs/builtin-ai)** (`flutter_edge_ai_builtin_ai`): the OS
  model on macOS (Apple Foundation Models) and Windows (Phi Silica, which needs
  Windows 11 25H2 or later on Copilot+-class hardware and a packaged app).

See [Installation](/docs/installation) and [Packages](/docs/packages).

**Native libraries** are downloaded at build time by the package's build hook,
checked against a pinned SHA-256, and bundled by Flutter
[Native Assets](https://docs.flutter.dev/development/platform-integration/c-interop)
into the application.

<Warning>

**Model format:** the LiteRT-LM engine on desktop accepts only `.litertlm` files.
`.bin` / `.task` models and the `-web.litertlm` exports do not load there. A generic `.litertlm` build runs on every desktop. A build compiled for an
NPU runs only on that NPU: Intel on Windows x64, Qualcomm on Linux arm64, Apple
Core AI on macOS 27 (see [NPU](/docs/litertlm#npu)). The
[Model Registry](/docs/registry) shows where each build runs. (The
[ONNX engine](/docs/onnx) uses its own `.onnx` model directories instead.)

</Warning>

## Supported platforms

What the LiteRT-LM engine supports:

| Platform | Architecture | GPU backend | Vision | Audio | Notes |
|---|---|---|---|---|---|
| macOS | arm64 (Apple Silicon) | Metal | ✅ | ✅ | macOS 14.0 or later |
| macOS | x86_64 | — | — | — | Not supported |
| Windows | x86_64 | DirectX 12 (via Dawn/WebGPU) | ✅ | ✅ | Nothing to install |
| Windows | arm64 | — | — | — | Not supported; [ONNX](/docs/onnx) is |
| Linux | x86_64 | Vulkan (via Dawn/WebGPU) | ✅ | ✅ | glibc ≥ 2.34, libstdc++ ≥ 6.0.30 |
| Linux | arm64 | Vulkan (via Dawn/WebGPU) | ✅ | ✅ | Same glibc and libstdc++ requirement |

## Requirements

- **Flutter** ≥ 3.47.0
- **macOS**: Apple Silicon (arm64); 14.0 with `flutter_edge_ai_litertlm` (and so `flutter_edge_ai_speech`) or `flutter_edge_ai_llama`, 15.0 with `flutter_edge_ai_mediapipe`, 12.0 with `flutter_edge_ai_builtin_ai`
- **Windows**: 10/11 64-bit. LiteRT-LM needs no Visual C++ Redistributable
- **Linux**: glibc ≥ 2.34, libstdc++ ≥ 6.0.30 (Ubuntu 22.04+, Debian 12+, Fedora 36+, RHEL 10+; RHEL 9's libstdc++ is too old)
- **GPU drivers**: any vendor driver with Vulkan/Metal/DX12 support; without one the engine falls back to the CPU (`LiteRtLmEngine(backendFallback: false)` turns the fallback off)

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

Native Assets bundles everything the engine needs, with Swift Package Manager on
or off: there are no companion libraries to stage.

**With `flutter_edge_ai_mediapipe`** (image embeddings) the deployment target is
**15.0** (Google's vision dylib is built for macOS 15.0; below it the embedder
refuses to load), and the app must exclude x86_64: add `ARCHS = arm64` and
`EXCLUDED_ARCHS = x86_64` to `macos/Runner/Configs/AppInfo.xcconfig`, or the
release build (`flutter build macos`, universal by default) fails in
`mediapipe_vision`'s build hook, which refuses macos/x64.

**An old Podfile block.** `flutter_edge_ai_litertlm` up to 1.21.3 needed the
`post_install` block below in `macos/Podfile` when Swift Package Manager was off.
An app that still has it keeps building; it does nothing now. Delete the block,
and the `[flutter_gemma] Setup LiteRT-LM macOS` build phase from the Runner
target. An older inline block of the same name, which copies
`libGemmaModelConstraintProvider.dylib` itself, fails the build: delete it.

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

**Swift Package Manager.** An app that turned it off for an earlier
`flutter_edge_ai_litertlm` can delete the `enable-swift-package-manager: false`
line. Flutter then prints the steps that remove CocoaPods (`pod deintegrate`, the
two `Pods-Runner` includes).

**Entitlements** — add to both `macos/Runner/DebugProfile.entitlements` and
`Release.entitlements`:

```
<key>com.apple.security.network.client</key>
<true/>
<key>com.apple.security.app-sandbox</key>
<true/>
```

`network.client` lets the sandboxed app download a model.

Do not add the iOS `com.apple.developer.kernel.*` memory entitlements — they are
iOS-only. Without a signing team the build fails with `"Runner" has entitlements
that require signing with a development certificate`, and a team-signed build
drops them. A `.litertlm` model loads on macOS without them.

### Windows

Nothing to set up and nothing for your users to install:
`flutter_edge_ai_litertlm` bundles every DLL it needs next to the executable.

- `LiteRtLm.dll`, `LiteRt.dll`, `StreamProxy.dll`
- `LiteRtWebGpuAccelerator.dll`, `webgpu_dawn.dll`, `dxil.dll` and
  `dxcompiler.dll`: the GPU
- `LiteRtDispatch.dll`, the OpenVINO runtime (`openvino*.dll`) and TBB
  (`tbb*.dll`): the Intel NPU
- `LiteRtLmArtisan.dll`, only with `gpu_artisan: true`

`LiteRt.dll` and `LiteRtWebGpuAccelerator.dll` also ship under `lib`-prefixed
names. Keep both copies: the libraries open each other by those names.

Only the Intel NPU libraries import the Visual C++ runtime (`msvcp140`,
`vcruntime140`, `vcruntime140_1`), and an app that never asks for the NPU never
loads them.

### Windows NPU

`PreferredBackend.npu` on Windows runs a bundle compiled for **Intel Lunar Lake or
Panther Lake** on that NPU. Every build carries the Intel stack, with no flag. With
`nvidia_npu: true` it is also an NVIDIA RTX GPU, for generic bundles
([experimental](/docs/litertlm#npu)). On other hardware use
`PreferredBackend.gpu` or `.cpu`.

- **Install the NPU driver.** Windows does not check for the NPU before the load,
  so on a PC without one the error comes from the engine.
- **Run Gemma 4 there.** A Gemma 3 bundle on the Intel NPU reads only the start of
  a long prompt, with no error
  ([LiteRT-LM#3508](https://github.com/google-ai-edge/LiteRT-LM/issues/3508)).
- **Disk space.** A large bundle may copy its weights to
  `%TEMP%\litert_ov_bank_<hex>.bin` at every load: 5.55 GB for Intel's Gemma 4
  12B, 75 MB for EmbeddingGemma 2 270m. Keep that much free on the system drive.
  Closing the model deletes the file. The next Intel NPU load deletes the files
  an app left behind; one it cannot attribute is kept until the PC restarts
  (Fast Startup is not a restart).
- **A PC with both an Intel NPU and an RTX GPU:** `npu` is the RTX for a generic
  bundle and the Intel NPU for an `_Intel_PTL` one. One process uses only one of
  them, whichever loads first.
- **Embeddings:** see
  [EmbeddingGemma 2 on an Intel NPU](/docs/embeddings-and-rag#embeddinggemma-2-on-an-intel-npu).

### Linux

The bundle includes:

- `libLiteRtLm.so`, `libLiteRt.so`, `libStreamProxy.so`
- `libLiteRtWebGpuAccelerator.so` and `libwebgpu_dawn.so`: the GPU
- `libLiteRtLmArtisan.so`, only with `gpu_artisan: true`
- `libLiteRtDispatch_Qualcomm.so`, the `libcdsprpc.so` shim and Qualcomm's QNN
  runtime: Linux arm64 only, with `qualcomm_npu: true`
- NVIDIA's TensorRT-RTX libraries: Linux x64 only, with `nvidia_npu: true`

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

Gemma 4 does not run on Mesa's `llvmpipe` software driver: its buffers are too
small (128 MB). Install a vendor driver before running on the GPU. For headless
use, `Xvfb` is enough as a display.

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

Opening a model takes seconds and happens once. Sessions do not reload the
weights, so they are cheap to create and close.

For independent conversations, use `openSession` or `openChat`. On macOS, and on
the CPU of Linux and Windows, each is a native conversation with its own KV cache
(about 37 MB per idle session for Gemma 4 E2B at `maxTokens: 4096`). On the GPU of
Linux and Windows they replay their history when sessions take turns. Bound the
count with `maxConcurrentSessions` on `getActiveModel` or `openModel`. More:
[Open sessions](/docs/litertlm#open-sessions).

### Several models at once

`getActiveModel` gives the one active model: cached, and rebuilt (the previous
one closed) when a runtime parameter or the active model changes. To hold
several models at once, such as one file on CPU and on GPU, or two files, use
`FlutterEdgeAi.openModel` with an engine that supports it: `LiteRtLmEngine` on
Android, iOS and desktop.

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

To swap the active model, call `model.close()` first, then
`getActiveModel(...)` again. Switching its backend (CPU ↔ GPU) works the same way.

## Known limitations

### Sampling on the CPU (Linux and Windows)

On the GPU of Linux and Windows the model runs on the GPU and the next token is
picked on the CPU, which costs a few milliseconds per token.

### Sampling on the NPU

The NPU decodes greedily whatever `temperature`, `topK`, `topP` or `randomSeed`
you pass, and an explicit value prints a warning. On the CPU and the GPU each
session has its own sampler.

### Audio modality requires LiteRT-LM models

Audio input works with `.litertlm` models that include an audio encoder (Gemma 3n
E2B/E4B, Gemma 4 E2B/E4B). See [Multimodal](/docs/multimodal).

### iOS Simulator: GPU disabled

iOS Simulator's Metal has a 256 MB single-allocation cap that LLM weight tensors
exceed. Use CPU on the simulator, or test on a physical iPhone for GPU validation.

## Troubleshooting

### Engine create fails with no native log on Linux

In **debug builds** LiteRT-LM's native log goes to `litertlm_native.log` in the
system's temporary directory, and is printed after a failed load. In release
builds it goes to the app's own stderr (or the systemd journal).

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

Symptom: the model runs on the CPU although you asked for the GPU. Check that
`dxcompiler.dll` and `dxil.dll` are next to your `app.exe` (Native Assets bundles
them), then update the GPU driver.

### macOS: generation or embedding slows down while the app is in the background

App Nap throttles a macOS app in the background after about a minute, and
on-device models then run several times slower. To embed or generate in the
background, hold an activity for the duration of that work, from the macOS
runner:

```
let activity = ProcessInfo.processInfo.beginActivity(
  options: .userInitiated, reason: "Indexing photos")
// … the work …
ProcessInfo.processInfo.endActivity(activity)
```

An `NSAppSleepDisabled` key in `Info.plist` does not turn App Nap off.

### Model file not found

On desktop the model is downloaded to a `flutter_gemma/` folder in the
platform's standard "app support" directory on macOS and Linux, and in
`%LOCALAPPDATA%` on Windows (see [Troubleshooting → desktop storage](/docs/troubleshooting#desktop-storage-locations)). Use
`FlutterEdgeAi.installModel(...).fromNetwork(...).install()` to download, or
`.fromFile(absolutePath)` if you already have it locally.

### The first GPU load is slow

LiteRT-LM compiles a model's GPU programs at its first GPU load and caches them in
the app's support directory (`getApplicationSupportDirectory()`), as
`<model>.litertlm_<mtime>_<size>_mldrift_program_cache.bin`. Later loads read
them. They are compiled again after an upgrade that changes the native GPU code,
and for a new model file; the old model's cache file stays behind, so delete it if
you need the space.
