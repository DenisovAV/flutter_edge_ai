---
name: litertlm-dart-setup
description: Use when adding litertlm_dart to a Flutter app or a plain Dart program (CLI, server, dart test), pinning its version, building for Android, iOS, macOS, Linux or Windows, shipping a dart build cli bundle, turning on an NPU (qualcomm_npu, google_tensor_npu, mediatek_npu) or GPU_ARTISAN bundles (gpu_artisan) under hooks user_defines, or setting dispatchDir. Also use when libLiteRtLm does not load, the build hook fails, the GPU or NPU is refused on Android, a define under an old key fails the build, a macOS Podfile phase about LiteRT-LM fails, dart compile exe cannot find the library, the first GPU load after an upgrade is slow, or a *-gpu.litertlm bundle is refused. The API itself is in litertlm-dart-inference; the browser in litertlm-dart-web.
---

# Setting up litertlm_dart

## Rules

1. Import `package:litertlm_dart/litertlm_dart.dart` only.
2. Depend on `litertlm_dart: ^0.20.1+1` or any later 0.20.x (`dart pub add` writes the newest). The 0.20.x line is one compatibility line: no 0.20.x release breaks the Dart API, and a breaking change waits for 0.21.0. A later 0.20.x may follow a newer LiteRT-LM patch release with a new native build; `'>=0.20.1+1 <0.20.2'` stays on LiteRT-LM 0.20.1 (a later 0.20.1+N may still bring a rebuilt native build).
3. The build hook downloads and bundles the native libraries for the target: nothing to install by hand on any platform, and no define for the CPU and the GPU except GPU_ARTISAN bundles (`*-gpu.litertlm`, `gpu_artisan: true`).
4. Build options go under `hooks: user_defines: litertlm_dart:` in the pubspec of the app or program you build — the workspace root's if it is a workspace member.
5. One `libLiteRtLm` per app: another package that bundles its own through a build hook leaves which build runs undefined.
6. Plain Dart programs ship with `dart build cli`, never `dart compile exe` (it runs no build hooks, so it cannot bundle LiteRT-LM).

## Add it

```yaml
dependencies:
  litertlm_dart: ^0.20.1+1
```

| Release | Runs |
|---|---|
| Native | LiteRT-LM 0.20.2, the package's own build `native-v0.20.2-a` |
| Web | `@litert-lm/core` 0.20.0 (see litertlm-dart-web) |

The package version is the upstream LiteRT-LM version it is built from: `0.20.1`, then `0.20.1+1`; `0.20.2` on LiteRT-LM 0.20.2, then `0.20.2+1` (`native-v0.20.2-a`; native: Android archive only). Across the whole 0.20.x line the Dart API stays compatible.

The hook fetches the build for Android arm64, iOS (devices and the Apple-silicon simulator), macOS arm64, Linux x64/arm64 and Windows x64 (SHA256-verified). Nothing else has a build: an Intel Mac, an x86_64 simulator or emulator and Windows ARM64 build green and then fail at the first load with `LiteRtLmLibraryException`. The hook caches the build per release under `~/Library/Caches/litertlm_dart/native/` (macOS), `~/.cache/litertlm_dart/native/` (Linux) or `%LOCALAPPDATA%\litertlm_dart\native\` (Windows).

## Platforms

- **Android:** arm64-v8a only, API 30 and later (`minSdk = 30`). The GPU and the NPU load vendor libraries Android hands out only when the app's manifest declares them inside `<application>`; the full block is in [references/android-manifest.md](references/android-manifest.md).
- **Android NPU:** pass `Backend.npu(dispatchDir:)` with a directory holding one vendor's libraries only, copied by the app's own platform code from `lib/arm64-v8a/` of its base APK or its ABI config split:
  - Qualcomm (`qualcomm_npu: true`): `libLiteRtDispatch_Qualcomm.so`, `libQnnHtp.so`, `libQnnSystem.so` and `libQnnHtpV73Stub.so`/`libQnnHtpV73Skel.so`, the same pair for V75, V79 and V81.
  - Google Tensor (`google_tensor_npu: true`): `libLiteRtDispatch_GoogleTensor.so`.
  - MediaTek (`mediatek_npu: true`): `libLiteRtDispatch_MediaTek.so` and `libmtk_litert_dispatch_legacy.so`.

  The app's `nativeLibraryDir` holds them only with `extractNativeLibs="true"`, and then holds every vendor the app ships: pass it only when the build sets a single NPU option.
- **iOS:** an app that loads an LLM declares the `com.apple.developer.kernel.increased-memory-limit` and `com.apple.developer.kernel.extended-virtual-addressing` entitlements (macOS has neither). The Simulator's Metal caps one allocation at 256 MB: a model that needs a larger one fails at create on `Backend.gpu()` (Gemma 3 1B measured); use `Backend.cpu()` for it. (Gemma 4 E2B and 26B A4B `-gpu` answered on the Simulator's GPU through GPU_ARTISAN.)
- **iOS and macOS:** nothing else. The hook bundles the LiteRtLm and StreamProxy libraries (plus LiteRtLmArtisan with `gpu_artisan: true`); the tool-call constraints and the Metal accelerator are inside `libLiteRtLm`.
- **Windows:** nothing. `Backend.npu()` without a `dispatchDir` loads Intel's dispatch from where the build puts it (beside an app's executable, or among a plain Dart program's code assets).
- **Linux:** nothing for the CPU and the GPU. The Qualcomm NPU on Linux arm64 (`qualcomm_npu: true`; not run on a board on 0.20.1) also needs the user in the `fastrpc` group (`sudo usermod -aG fastrpc $USER`, then log in again) and Qualcomm's `libcdsprpc.so.1` (on Ubuntu the `qcom-fastrpc1` package); `Backend.npu()` without a `dispatchDir` loads the dispatch from the build's own directory.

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

- `gpu_artisan` bundles Google's prebuilt LiteRT-LM 0.20.1 library. A bundle whose text model is a `tf_lite_artisan_text_decoder` (litert-community's `*-gpu.litertlm`, Gemma 4 26B A4B among them) loads through it on `Backend.gpu()` only; every other bundle stays on this package's build. Without the define such a bundle is refused with the line to add. On it a tool choice other than auto and LoRA are refused, a stopped turn is rebuilt from the history, Gemma 4's float32 rule above 2,048 tokens is not applied, it keeps no turn-end record (a message that does not fit is recognised from LiteRT-LM's error text, and a reply the window cut short reads as a natural end; neither build reports how a reply ended through the public API), and its conversations share one native conversation by replay. On Android it adds 17.6 MB (uncompressed) to each arm64 APK; on iOS its floor is iOS 15. Not run through this package on Linux. Its licence and notices are in the package's NOTICES file. `gpu_artisan_zip: <path>` and `gpu_artisan_ios_zip: <path>` build offline from local copies of Google's zips.
- A define under an old key fails the build with the line to move: put it under `litertlm_dart:`. `macos_companions` is obsolete and ignored, with a warning.

## In a plain Dart program

`dart run`, `dart test` and `dart build cli` bundle the native libraries through the build hook, as a Flutter build does, on macOS, Linux (x64 and arm64) and Windows, with every backend an app has. A backend that cannot run is refused by name, never moved to the CPU.

```sh
cd example/cli   # in the package's source
dart run bin/litertlm_chat.dart gemma-4-E2B-it.litertlm
dart run bin/litertlm_chat.dart --backend gpu gemma-4-E2B-it.litertlm
dart build cli    # build/cli/<os>_<arch>/bundle/: bin/ + lib/, movable
```

- Move the whole `bundle/` directory, not `bin/` alone: `lib/` holds the native libraries (on Linux the program itself is `lib/libdartaot*.so`, run by the executable in `bin/`).
- With Dart 3.14 and later each `dart run` and `dart test` copies the libraries into the temporary directory: about 40 MB on macOS, 96 MB on Linux and 243 MB on Windows (the Intel NPU stack and the DirectX shader compiler), measured on native-v0.19.1-c, which also carried a constraint provider that no longer ships. A `dart build cli` bundle carries the same.
- On Linux and Windows the GPU accelerator and Dawn load with LiteRT-LM whatever the backend; they need no GPU to load.

## Troubleshooting

Symptoms and fixes per platform are in [references/troubleshooting.md](references/troubleshooting.md).
