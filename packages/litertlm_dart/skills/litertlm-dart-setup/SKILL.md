---
name: litertlm-dart-setup
description: Use when adding litertlm_dart to a Flutter app or a plain Dart program (CLI, server, dart test), pinning its version, building for Android, iOS, macOS, Linux or Windows, shipping a dart build cli bundle, turning on an NPU (qualcomm_npu, google_tensor_npu, mediatek_npu) or GPU_ARTISAN bundles (gpu_artisan) under hooks user_defines, or setting dispatchDir. Also use when libLiteRtLm does not load, the build hook fails, the GPU or NPU is refused on Android, a define under an old key fails the build, a macOS Podfile phase about LiteRT-LM fails, dart compile exe cannot find the library, the first GPU load after an upgrade is slow, or a *-gpu.litertlm bundle is refused. The API itself is in litertlm-dart-inference; the browser in litertlm-dart-web.
---

# Setting up litertlm_dart

## Rules

1. Pin the upstream patch: `litertlm_dart: '>=0.20.1 <0.20.2'`. `dart pub add` writes `^0.20.1`, which for a 0.x version also takes later 0.20.x releases; those follow newer LiteRT-LM releases and may change the Dart API.
2. The build hook downloads and bundles the native libraries for the target: nothing to install by hand on any platform, and no define for the CPU and the GPU except GPU_ARTISAN bundles (`*-gpu.litertlm`, `gpu_artisan: true`).
3. Build options go under `hooks: user_defines: litertlm_dart:` in the pubspec of the app or program you build — the workspace root's if it is a workspace member.
4. One `libLiteRtLm` per app: another package that bundles its own through a build hook leaves which build runs undefined.
5. Plain Dart programs ship with `dart build cli`, never `dart compile exe` (it runs no build hooks, so it cannot bundle LiteRT-LM).

## Add it

```yaml
dependencies:
  litertlm_dart: '>=0.20.1 <0.20.2'
```

| Release | Runs |
|---|---|
| Native | LiteRT-LM 0.20.1, the package's own build `native-v0.20.1` |
| Web | `@litert-lm/core` 0.20.0 (see litertlm-dart-web) |

The package version is the upstream LiteRT-LM version it is built from: `0.20.1`, then `0.20.1+1`, `0.20.1+2`. Within one upstream version the Dart API stays compatible.

The hook fetches the build for Android arm64, iOS, macOS arm64, Linux x64/arm64 and Windows x64 (SHA256-verified) and caches it per release under `~/Library/Caches/litertlm_dart/native/` (macOS), `~/.cache/litertlm_dart/native/` (Linux) or `%LOCALAPPDATA%\litertlm_dart\native\` (Windows).

## Platforms

- **Android:** the GPU and the NPU load vendor libraries Android hands out only when the app's manifest declares them, each as `<uses-native-library android:name="..." android:required="false"/>`: `libOpenCL.so`, `libOpenCL-car.so`, `libOpenCL-pixel.so` and `libvndksupport.so` for the GPU, `libcdsprpc.so` for the Qualcomm NPU, `libedgetpu_litert.so` and `libedgetpu_util.so` for Google Tensor, and MediaTek's NeuroPilot libraries for MediaTek. For `Backend.npu`, pass a `dispatchDir` holding one vendor's dispatch libraries, copied out of the APK by the app.
- **iOS and macOS:** nothing. The iOS Simulator runs the CPU only: its Metal caps one allocation at 256 MB, below LLM weights. The hook bundles the LiteRtLm and StreamProxy libraries (plus LiteRtLmArtisan with `gpu_artisan: true`); the tool-call constraints and the Metal accelerator are inside `libLiteRtLm`.
- **Linux and Windows:** nothing. `Backend.npu()` without a `dispatchDir` loads the dispatch from where the build puts it (beside an app's executable, or among a plain Dart program's code assets): Intel's on Windows x64, Qualcomm's on Linux arm64 with `qualcomm_npu: true`.

An NPU load either runs on the NPU or fails by name; it never moves to the CPU. The bundle must be the one compiled for that NPU:

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

try {
  final engine = await Engine.create(
    EngineConfig(modelPath: modelPath, backend: Backend.npu()),
  );
  await engine.close();
} on NpuDispatchUnavailableException catch (e) {
  print(e.message); // no dispatch stack, no FastRPC/DSP, or no dispatch dir
} on LiteRtLmBundleException catch (e) {
  print('${e.problem}: ${e.message}'); // the file is not for this NPU
}
```

## Build options

```yaml
hooks:
  user_defines:
    litertlm_dart:
      qualcomm_npu: true       # bundle Qualcomm's QNN runtime (Android, Linux arm64)
      google_tensor_npu: true  # Google Tensor G5/G6
      mediatek_npu: true       # MediaTek Dimensity
      gpu_artisan: true        # Google's prebuilt LiteRT-LM, for GPU_ARTISAN bundles
```

- `gpu_artisan` bundles Google's prebuilt LiteRT-LM 0.20.1 library. A bundle whose text model is a `tf_lite_artisan_text_decoder` (litert-community's `*-gpu.litertlm`, Gemma 4 26B A4B among them) loads through it on `Backend.gpu()` only; every other bundle stays on this package's build. Without the define such a bundle is refused with the line to add. On it a tool choice other than auto and LoRA are refused, a stopped turn is rebuilt from the history, Gemma 4's float32 rule above 2,048 tokens is not applied, a reply cut short by the context window cannot be told from a complete one, and its conversations share one native conversation by replay. On Android it adds 17.6 MB to each arm64 APK; its licence and notices are in the package's NOTICES file. `gpu_artisan_zip: <path>` and `gpu_artisan_ios_zip: <path>` build offline from local copies of Google's zips.
- A define under an old key fails the build with the line to move: put it under `litertlm_dart:`. `macos_companions` is obsolete and ignored, with a warning.

## In a plain Dart program

`dart run`, `dart test` and `dart build cli` bundle the native libraries through the build hook, as a Flutter build does, on macOS, Linux (x64 and arm64) and Windows, with every backend an app has. A backend that cannot run is refused by name, never moved to the CPU.

```sh
dart run bin/litertlm_chat.dart gemma-4-E2B-it.litertlm   # the package's example/cli
dart build cli    # build/cli/<os>_<arch>/bundle/: bin/ + lib/, movable
```

- Move the whole `bundle/` directory, not `bin/` alone: `lib/` holds the native libraries (on Linux the program itself is `lib/libdartaot*.so`, run by the executable in `bin/`).
- Each `dart run` and `dart test` copies the libraries into the temporary directory: about 40 MB on macOS, more on Linux and Windows, whose libraries include the Intel NPU stack and the DirectX shader compiler. A `dart build cli` bundle carries the same.
- On Linux and Windows the GPU accelerator and Dawn load with LiteRT-LM whatever the backend; they need no GPU to load.

## Troubleshooting

Symptoms and fixes per platform are in [references/troubleshooting.md](references/troubleshooting.md).
