# Image generation (experimental)

`LlamaImageGeneratorProvider` runs text-to-image through llamadart's image
runtime (stable-diffusion.cpp, stable-diffusion-native v0.5.0 in llamadart
0.30.0 and 0.35.0) for core's experimental image generation role. Core installs the files,
queues the generations, applies the defaults, owns `close()` and encodes PNGs
(`GeneratedImage.toPng()`); the provider loads the model and runs it.

## Setup

The image runtime is opt-in. Bundle it per platform in the app's root
`pubspec.yaml` (a list replaces llamadart's default, so keep `llama_cpp` when the
app also chats):

```yaml
hooks:
  user_defines:
    llamadart:
      llamadart_native_runtimes:
        default: [llama_cpp]
        platforms:
          android: [llama_cpp, stable_diffusion]
          linux: [llama_cpp, stable_diffusion]
          windows: [llama_cpp, stable_diffusion]
      llamadart_stable_diffusion_backends:
        platforms:
          linux: [vulkan]
          windows: [vulkan]
```

Without `llamadart_stable_diffusion_backends` the image runtime follows
`llamadart_native_backends`. `libstable-diffusion.so` adds 51.3 MB to an Android
arm64 APK; in the example's release APK it is 16 KB page-aligned (every `LOAD`
segment at `0x4000`, `zipalign -P 16` passes) and needs only `libc`, `libm` and
`libdl`. Android x86_64 has no image runtime. Image generation has not run on
iOS or macOS: they need a companion package this provider does not set up, so do
not name `stable_diffusion` for them in the hook. Without the runtime the load
fails with `ImageGenUnsupportedException`, naming the key to set.

## Install and generate

There is no catalog yet: install the files by hand. The first file is the main
model (a checkpoint or a diffusion model), the others its components. Each has
its role (llamadart's `ImageModelRole` name), or none to have llamadart read it
from the file; a role llamadart does not know is refused when the model loads,
after the download (a provider can only claim or decline a spec before it).
SD-Turbo is `sd_turbo-f16-q8_0.gguf` from `Green-Sky/SD-Turbo-GGUF`
with TAESD's `diffusion_pytorch_model.safetensors` from `madebyollin/taesd`
(llamadart refuses `taesd_decoder.safetensors`):

```dart
await FlutterEdgeAi.initialize(
  imageGenerators: [const LlamaImageGeneratorProvider()],
);
await FlutterEdgeAi.installImageGenerator()
    .fromNetwork(sdTurboUrl, role: const ModelFileRole('checkpoint'))
    .fromNetwork(taesdUrl,
        filename: 'taesd.safetensors', role: const ModelFileRole('taesd'))
    .install();
final generator = await FlutterEdgeAi.getActiveImageGenerator(
  defaults: const ImageGenConfig(
      width: 512, height: 512, steps: 1, guidanceScale: 1),
);
final task = generator.generate(TextToImageRequest(prompt: 'a red fox'));
final [image] = await task.result;
final png = image.toPng();
```

`LlamaImageGeneratorProvider(threads:)` sets the runtime's CPU threads (0, the
default, lets it choose).

## Backends

| Request | Where it runs |
| --- | --- |
| unset | llamadart's choice on Linux x64 (Vulkan when bundled); the CPU elsewhere, macOS included, where llamadart's own choice would be Metal |
| `cpu` | everywhere the runtime loads |
| `gpu` | Linux x64 only; refused by name elsewhere until it has run there |
| `npu` | refused |

A GPU request that llamadart loads on the CPU is refused, never run there.
`activeBackend` reports `cpu` or `gpu`, and `activeDevice` llamadart's backend
name (`CPU`, `Vulkan0`). llamadart's image runtime does not report the device's
description.

## Limits

- **Linux and Windows: a cancel takes effect when the current generation
  finishes.** There `cancel()` lets the running generation (all `count` images)
  finish, discards it, and ends the task with `ImageGenCancelledException`.
  Stopping llamadart's image runtime throws a C++ exception; in a Flutter app on
  Linux, `libflutter_linux_gtk.so` exports its own `_Unwind_RaiseException`,
  which loads before the system `libgcc_s` and aborts the process on it
  (`terminate called after throwing an instance of 'sd::dgl::Error'`). This is
  Flutter's [#196402](https://github.com/flutter/flutter/issues/196402): since
  Flutter 3.50.0 the Linux engine exports its own libunwind; the fix
  ([#196451](https://github.com/flutter/flutter/pull/196451)) is on master and in
  the 3.52 beta, not in 3.50.x stable. Any other error the runtime throws as an
  exception would still abort the same way. An app can avoid it by linking
  `gcc_s` ahead of the engine in its `linux/runner/CMakeLists.txt` (a package
  cannot set this for the app):

  ```cmake
  target_link_options(${BINARY_NAME} PRIVATE
    "LINKER:--no-as-needed" "-lgcc_s" "LINKER:--as-needed")
  ```

  With that line, and the provider switched to an immediate cancel for that
  run, a cancel in the example app on Linux took 258 ms and passed (RTX 3050,
  Vulkan, Flutter 3.50.0, 2026-12-17). The provider still
  runs the generation to its end on Linux, with or without it. A Flutter cancel
  has not run on Windows, so it waits there too. `close()` waits
  for the running generation the same way, which with a large `count` or on a
  slow CPU can pass core's 60-second close warning; the close still ends when the
  generation does. On Android a cancel or close stops the running generation
  before it finishes (llamadart reports it cancelled), but not at once: on a
  Galaxy S24 CPU, during the sampling of a four-step image, `cancel()` took
  10.6 s and `close()` 11.0 s, about what a whole one-step image takes there
  (13 s; see Measured).
- **One generation per isolate.** llamadart runs one load or generation at a time
  per isolate and does not guard across isolates: do not run a second image
  generator in another isolate.
- **Memory.** llamadart's memory check stays on: it needs the weights plus a
  quarter plus 512 MiB (SD-Turbo F16/Q8_0 + TAESD: 2.87 GiB; SDXS-512 Q8_0:
  1.29 GiB), and refuses a model above the budget with
  `ImageGenMemoryException` on Android, Linux, iOS and macOS. On Windows, on a
  GPU that does not report its memory, or with the `SD_VK_DEVICE` environment
  variable set, llamadart never refuses a load. On Linux a Vulkan load is refused only above the free
  memory of every discrete GPU plus `MemAvailable`. On Android the budget is the larger of
  `MemAvailable` and half of `MemTotal` less the app's own memory, so on a 6 GB
  phone SD-Turbo fits only when `MemAvailable` is at least 2.87 GiB, and beside a
  chat model rarely; on an 8 GB phone it fits while the app, chat model included,
  stays under about 0.8 GiB, or when `MemAvailable` allows it. These follow from
  the rule; they were not measured on those phones.
- **CPU features.** On Android llamadart refuses a CPU without Armv8.2
  dot-product and fp16 on every core, before reading a file.
- **No content filter** runs on prompts or images.
- **Determinism.** The same seed gives the same pixels on one device and backend;
  a batch of `count` images is image `i` of seed `seed + i`.

## Licences

A model's licence binds the app that ships it. SD-Turbo's, the Stability AI
Community License (https://stability.ai/community-license), is free only to
individuals and organisations under US$1M in annual revenue (above that, an
Enterprise licence from Stability AI), requires registering with Stability AI
for commercial use, and binds every use to Stability AI's Acceptable Use Policy.
An app that distributes it gives users a copy of the licence, keeps its attribution notice in a NOTICE file
("This Stability AI Model is licensed under the Stability AI Community License,
Copyright © Stability AI Ltd. All Rights Reserved") and shows "Powered by
Stability AI". TAESD is MIT. SDXS-512 is OpenRAIL++.

## Measured (llamadart 0.30.0, 2026-12-16 and 2026-12-17)

These runs used llamadart 0.30.0. Image generation has not been run on
llamadart 0.35.0, which pins the same stable-diffusion-native v0.5.0.

`example/integration_test/image_generation_smoke_test.dart`, SD-Turbo F16/Q8_0 +
TAESD, 512 × 512, guidance 1; one step, and four for the cancelled and the
closed generation, so a fast GPU cannot finish before them. On Linux a cancel
and a close wait for the running generation (see Limits), so their times are a
four-step image's:

| Host | Load | warmUp | First image | Warm image | Cancel in sampling | Close in sampling | RSS after load / after close |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Linux x64 CPU (i5-12450H) | 3.4 s | 0 s | 5.8 s | 5.5 s | 18.0 s | 19.0 s | 2.29 / 0.60 GiB |
| RTX 3050 Laptop, Vulkan | 2.9 s | 1.1 s | 0.45 s | 0.43 s | 1.2 s | 1.3 s | 2.12 / 0.77 GiB |
| Intel ADL GT2, Vulkan | 2.8 s | 11.1 s | 5.2 s | 6.3 s | 14.9 s | 16.4 s | 0.61 / 0.68 GiB |
| Linux x64, backend unset | 2.6 s, Vulkan0 | 1.1 s | 0.47 s | 0.45 s | 1.3 s | 1.4 s | 2.10 / 0.73 GiB |
| Galaxy S24 (SM8650, Android 14), backend unset: CPU | 2.4 s | 0 s | 13.4 s | 13.1 s | 10.6 s | 11.0 s | 2.25 / 0.54 GiB |

On each of these five, the same seed twice gave identical pixels, and a batch of
two gave the pixels of single images of seeds 42 and 43; the cancelled and the
closed tasks ended with `ImageGenCancelledException`, a generation after the
cancel gave the first image's pixels again, and two queued generations ran in
order. Pixel equality was recorded only there (Linux x64, CPU and both Vulkan
GPUs, and the Galaxy S24 CPU, each against itself). The Galaxy S24 run
(DDP `e1q-34`, 2026-12-17) went through the example's `androidTest` runner
under `am instrument`, a debug build whose `libstable-diffusion.so` is
byte-identical to the release APK's; no native crash or `terminate` was logged.
Without `IMAGE_MODEL_DIR` on Linux the test reports a skip.

On a vivo 1933 (Snapdragon 712, Armv8.0, Android 11) the test passes through
`flutter test` and through the example's `androidTest` runner under
`am instrument`: llamadart refuses the CPU (`requires Armv8.2 dot-product and
fp16 (asimddp, fphp, asimdhp)`), surfaced as `ImageGenUnsupportedException`.

Run it with:

```sh
cd example
flutter test integration_test/image_generation_smoke_test.dart -d linux \
  --dart-define=IMAGE_MODEL_DIR=/path/to/models --dart-define=IMAGE_BACKEND=gpu
```

Without `IMAGE_MODEL_DIR` it runs only where llamadart refuses the device
(Android x86_64, or with `IMAGE_EXPECT_UNSUPPORTED=<text>`), which needs no
model.
