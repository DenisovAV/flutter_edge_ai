# Troubleshooting litertlm_dart

Each entry: what you see, why, what to do.

## Loading

**`LiteRtLmLibraryException`.** libLiteRtLm did not load, or is not a build this release drives. The target may have no build: an Intel Mac, an x86_64 iOS simulator or Android emulator, or Windows ARM64 builds green and fails here (use an Apple-silicon Mac, an arm64 device or emulator image, Windows x64). Another package in the app may bundle its own `libLiteRtLm` through a build hook: keep one. In a plain Dart program, build with `dart build cli` (not `dart compile exe`, which runs no build hooks) and move the whole `bundle/` directory.

**`LiteRtLmBundleException` before any engine exists.** The file is not a `.litertlm` this release reads, is incomplete (a download that stopped early), or cannot run as asked: an NPU-compiled model on the GPU or the CPU, a model asked for an NPU it is not compiled for, or an NPU this package has no dispatch for on this platform: Qualcomm runs on Android arm64 and Linux arm64 only, Intel on Windows x64 only, Google Tensor and MediaTek on Android arm64 only. `problem` (`LiteRtLmBundleProblem`) says which; `readBundleInfo(path)` shows the file's sections, NPU stamp and completeness.

**`LiteRtLmEngineCreateException`.** LiteRT-LM refused the engine. `nativeMessage` is LiteRT-LM's own reason when it gave one ("Main backend constraint mismatch. Model requires one of [npu] but Main backend is gpu"), `nativeCode` its status code.

**`NpuDispatchUnavailableException`.** The NPU cannot be reached on this device: no dispatch stack in the build (the vendor's option — `qualcomm_npu`, `google_tensor_npu`, `mediatek_npu` — is not set), no Qualcomm FastRPC or DSP on the device, or a dispatch directory that could not be prepared. The message says which. Per platform:

- Android: `Backend.npu()` without a `dispatchDir` is this exception (the app prepares the directory). With one, this package cannot read the build's asset manifest, so a stack the build left out shows up when the app's copy finds no libraries, or as `LiteRtLmEngineCreateException`.
- Linux arm64 (Qualcomm): the stack missing from the build's `lib/` (set `qualcomm_npu: true`), the user not in the `fastrpc` group (`sudo usermod -aG fastrpc $USER`, then log in again), or `libcdsprpc.so.1` missing (on Ubuntu the `qcom-fastrpc1` package).
- Windows x64 (Intel): Intel's dispatch library (LiteRtDispatch.dll) not in the dispatch directory.

**A `*-gpu.litertlm` bundle is refused.** It is a GPU_ARTISAN bundle: add `gpu_artisan: true` under `hooks: user_defines: litertlm_dart:` and load it with `Backend.gpu()`.

**The build fails naming a define.** It is under an old key: move it under `litertlm_dart:`.

## Android

**The GPU or the NPU is refused, the CPU works.** The manifest lacks the `<uses-native-library android:required="false">` entries: `libOpenCL.so`, `libOpenCL-car.so`, `libOpenCL-pixel.so` and `libvndksupport.so` for the GPU; `libcdsprpc.so` for Qualcomm; `libedgetpu_litert.so` and `libedgetpu_util.so` for Google Tensor; MediaTek's NeuroPilot libraries for MediaTek. The full block, inside `<application>`, is in [android-manifest.md](android-manifest.md).

**The first GPU load is slow on some Adreno GPUs, every cold start.** A compiled kernel allows fewer work items per work group than the device (Galaxy S25 Ultra at float32, Galaxy A05s). `Engine.create` lowers a process-wide OpenCL work-group limit and creates the engine again: one extra load per cold start (8.3 s against 5.5–6.1 s at float16 on a Galaxy S25 Ultra at 4096 tokens). The limit stays lowered for the process; only the native log says so (`Creating the engine again … OpenCL work groups are now limited to N work items`).

**A GPU model loaded through the raw LiteRT C API is refused on an Adreno 610 (up to 0.20.1).** Up to 0.20.1 a model loaded through `litert_bindings.dart` got no such retry (Galaxy A05s). From 0.20.1+1 (`native-v0.20.1-a`) LiteRT's compiled-model create retries too, and kernels such as `flash_sdpa` keep a lower limit of their own (32 work items on the A05s): the model loads after one retry, with one WARNING in the native log. Update rather than falling back to the CPU.

**The second message on the MediaTek NPU.** Every turn there runs in a fresh native conversation that replays the history, because a conversation answers its second message empty (MT6989, LiteRT-LM #4256). Expect each turn to prefill the whole history. That works only while the whole prompt fits one prefill chunk (128 tokens for Gemma 3 1B `…_mt6989`): a longer history or message gets an answer that may ignore the question, and a WARNING naming LiteRT-LM #4256 is printed after the first such turn. Keep the context short, or use a generic (non-NPU) build of the model on the CPU or the GPU.

## All GPUs

**The first GPU load after an upgrade is slow.** The GPU program and weight caches are keyed by the native build; a build with other pins or GPU code (such as 0.20.0 → 0.20.1) rebuilds them once. Later loads restore them.

**A Gemma 4 GPU load is slower above a 2,048-token context.** Gemma 4 runs float32 on the GPU there (its float16 positions stop being distinct). On low-RAM phones set `activationDataType: ActivationDataType.float16` to opt out, accepting worse long prompts.

## macOS

**A Podfile `post_install` phase about LiteRT-LM fails.** Nothing needs staging any more. A `[flutter_gemma] Setup LiteRT-LM macOS` block that runs the hook's `stage_macos_companions.sh` keeps building (the hook replaces that script, only when it is one of its own, with a no-op that says the block can be removed, and fails the build when an old stager is there and cannot be replaced); the older inline block of the same name that copies `libGemmaModelConstraintProvider.dylib` itself fails: remove that build phase from the Podfile's `post_install` and from the Runner target's build phases.

**A host `flutter test` fails at the native-assets build with `gpu_artisan: true`** ("install_name_tool: … larger updated load commands do not fit"). It happens when the app's directory path is longer than 36 bytes (characters, for an ASCII path): Flutter rewrites the library's install name to `<app>/build/native_assets/macos/libLiteRtLmArtisan.dylib`, and Google's library has 64 bytes free in its header, too few for a name over 87 bytes. flutter/flutter#194802 fixes it in Flutter (on master since 2026-11-16, in no stable or beta release yet). Until then: a shorter app path, `dart test` for tests that need no Flutter, a Linux host, or `gpu_artisan: false` for the tests. `flutter run`, `flutter build macos`, integration tests with `-d macos` and plain Dart programs are not affected.

## Windows

**Intel GPU prefill is about twice as slow as with 0.19** (Gemma 4 12B; E2B 1.1–1.4x), decode unchanged. The build keeps Intel GPUs off the int8 dot-product path, on which Gemma 4 12B answers with empty text (LiteRT-LM #4083).

## Plain Dart programs

**`dart compile exe` cannot find libLiteRtLm.** It runs no build hooks; use `dart build cli`.

**The moved program cannot find its libraries.** Move the whole `build/cli/<os>_<arch>/bundle/` directory: `lib/` holds the libraries beside the program.

**The temporary directory fills.** Each `dart run` and `dart test` copies the libraries there (about 40 MB on macOS, more on Linux and Windows).
