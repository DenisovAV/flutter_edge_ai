# Image generation (experimental)

`LlamaImageGeneratorProvider` runs text-to-image through llamadart's image
runtime (stable-diffusion.cpp, stable-diffusion-native v0.5.0 in llamadart
0.30.0) for core's experimental image generation role. Core installs the files,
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
arm64 APK. Android x86_64 has no image runtime, and Apple platforms need a
companion package this provider does not set up yet. Without the runtime the
load fails with `ImageGenUnsupportedException`, naming the key to set.

## Install and generate

There is no catalog yet: install the files by hand, each with its role
(llamadart's `ImageModelRole` name), or with none to have llamadart read it from
the file. SD-Turbo is `sd_turbo-f16-q8_0.gguf` from `Green-Sky/SD-Turbo-GGUF`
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

- **Linux: a cancel aborts the app.** llamadart's image runtime stops a cancelled
  generation by throwing a C++ exception; Flutter's `libflutter_linux_gtk.so`
  exports its own `_Unwind_RaiseException` and loads before the system
  `libgcc_s`, so the exception is unwound by Flutter's unwinder and the process
  aborts (`terminate called after throwing an instance of 'sd::dgl::Error'`). The
  same cancel works in plain Dart, and in the app with the system `libgcc_s`
  preloaded (`LD_PRELOAD=/lib/x86_64-linux-gnu/libgcc_s.so.1`). Any other error
  the runtime throws as an exception would abort the same way. Android's engine
  exports no unwind symbols; Windows has not been run.
- **One generation per isolate.** llamadart runs one load or generation at a time
  per isolate and does not guard across isolates: do not run a second image
  generator in another isolate.
- **Memory.** llamadart's memory check stays on: it needs the weights plus a
  quarter plus 512 MiB (SD-Turbo F16/Q8_0 + TAESD: 2.87 GiB; SDXS-512 Q8_0:
  1.29 GiB), and refuses a model above the budget with
  `ImageGenMemoryException`. On Android the budget is the larger of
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
Community License, requires registering with Stability AI for commercial use
(https://stability.ai/community-license); an app that distributes it gives
users a copy of the licence, keeps its attribution notice in a NOTICE file
("This Stability AI Model is licensed under the Stability AI Community License,
Copyright © Stability AI Ltd. All Rights Reserved") and shows "Powered by
Stability AI". TAESD is MIT. SDXS-512 is OpenRAIL++.

## Measured (llamadart 0.30.0, 2026-12-15)

`example/integration_test/image_generation_smoke_test.dart`, SD-Turbo F16/Q8_0 +
TAESD, 512 × 512, one step, guidance 1:

| Host | Load | warmUp | First image | Warm image | Cancel in sampling | RSS after load / after close |
| --- | --- | --- | --- | --- | --- | --- |
| Linux x64 CPU (i5-12450H) | 2.5 s | 0 s | 6.5 s | 6.0 s | 4.1 s | 2.33 / 0.62 GiB |
| RTX 3050 Laptop, Vulkan | 2.3 s | 1.0 s | 0.45 s | 0.42 s | 0.25 s | 2.04 / 0.75 GiB |
| Intel ADL GT2, Vulkan | 1.9 s | 10.3 s | 5.1 s | 4.4 s | 3.5 s | 0.63 / 0.68 GiB |
| Linux x64, backend unset | 1.9 s, Vulkan0 | 1.0 s | 0.45 s | 0.42 s | 0.25 s | 2.03 / 0.73 GiB |

Each run also checked the same seed twice (identical pixels), a batch of two
against single images of seeds 42 and 43 (identical), a generation after the
cancel, and two queued generations. The Linux runs preloaded the system
`libgcc_s` (see Limits); without it every run aborted at the cancel.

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
