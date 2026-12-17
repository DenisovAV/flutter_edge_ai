---
title: llama.cpp
description: Run local GGUF chat, EmbeddingGemma 2 text embeddings (native, and web from 0.4.0) and experimental text-to-image (0.5.0) with Flutter Edge AI.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

`flutter_edge_ai_llama` provides optional GGUF inference. Version 0.0.3 adds
native text embeddings (and 0.4.0 the same profile in the browser), and 0.5.0
experimental text-to-image, powered by
[llamadart](https://pub.dev/packages/llamadart). The adapter registers through
core's existing provider APIs; core does not depend on it or bundle llama.cpp.

## Try the example

The package minimum is Flutter **3.47 / Dart 3.12**, with core **2.9.2+**, which needs 3.47 (0.2.1 ran on Flutter 3.44 with core 2.9.0).
Versions 0.5.0 and 0.4.0 target llamadart **^0.30.0** (tested on **0.30.0** / Apple companion
**0.30.0** / Web bridge **v0.1.103**; 0.3.0 used **0.29.0** / **0.29.0** / **v0.1.103**, 0.2.0 to 0.2.2 used **0.20.1** / **0.20.1** / **v0.1.86**, 0.1.0 shipped on **0.17.5** / **0.17.3** with
typed overflow reporting and the 2.6 session and response-format integration, and
0.0.3 to 0.0.5 used **0.15.1**). Connector CI uses
Flutter 3.47.1 for reproducible checks. From the repository root:

```
cd packages/flutter_edge_ai_llama/example
python3 ../tool/fetch_test_model.py
flutter pub get
flutter run -d macos
```

Click **Choose model**, select `packages/flutter_edge_ai_llama/tool/fixtures/chat.gguf`,
and wait for **Ready**. Send “Say hello in one sentence.” The verified download
is about 145 MB; this small model is for trying the integration.

The example also has Android, iOS, Linux, Windows and Web runners. Android downloads from a GGUF URL. iOS and desktop copy a selected `.gguf`
into app-owned storage; the installed model restores after restart. The UI focuses on text chat, cancellation and a usable phone
layout. See the
[package README](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/README.md)
for the Web asset preparation and hosting headers. After upgrading `llamadart`
or this connector, rerun `dart run llamadart:web_setup --no-index-html` from
your app to refresh its staged Web assets.

## Stream a chat response

```dart
import 'package:flutter/widgets.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FlutterEdgeAi.initialize(
    inferenceEngines: const [LlamaEngineProvider()],
  );

  await FlutterEdgeAi.installModel(
    modelType: ModelType.general,
    fileType: ModelFileType.gguf,
  ).fromFile('/absolute/path/to/chat.gguf').install();

  final model = await FlutterEdgeAi.getActiveModel(maxTokens: 2048);
  try {
    final chat = await model.openChat(maxOutputTokens: 128);
    await chat.addQuery(Message.text(text: 'Hello!', isUser: true));
    await for (final response in chat.generateChatResponseAsync()) {
      if (response is TextResponse) print(response.token);
    }
  } finally {
    await model.close();
  }
}
```

Replace the file path with your downloaded instruction-tuned GGUF. `maxTokens`
is the whole conversation context; `maxOutputTokens` limits one response. Stop
a plain stream with `await chat.stopGeneration()`; a plain interrupted turn is
discarded. In a chat opened with `responseFormat`, text is delivered
incrementally, and a turn that emitted text keeps its input and partial reply in
the chat history when it reaches the output limit, fills the context during
decoding, is stopped, or is closed. The stream then ends with
`IncompleteStructuredOutputException` carrying the partial text and `TurnEnd`.
A prompt that does not fit the context is different: it fails with
`ContextLimitException`, and none of that turn is kept.

### Structured JSON output

This section requires core 2.6.0 and `flutter_edge_ai_llama` 0.1.0.

`openSession(responseFormat: ...)` and `openChat(responseFormat: ...)` ask
llamadart's grammar to constrain every reply, and core validates the complete
JSON value again. Check `model.structuredOutputSupport` and
`model.refusalFor(format)` first. That release enables formats only on macOS
arm64 with CPU or Metal, and in Chrome on macOS in a dart2wasm build using
WebGPU; that web check ran on llamadart 0.29.0 only and was not re-run on 0.30.0,
which 0.4.0 uses. Other hosts, browsers, build modes and backends refuse them until
qualified. The capability advertises the core dialect, but `refusalFor` rejects
schemas that llamadart's GBNF converter cannot express, including
`minimum`/`maximum` on `number`, some one-sided integer bounds, length or item
bounds above 2000, `enum`/`const` combined with another assertion, or an
`enum`/`const` value that does not match the declared `type`.

```dart
final format = ResponseFormat.jsonSchema({
  'type': 'object',
  'properties': {'answer': {'type': 'string'}},
  'required': ['answer'],
  'additionalProperties': false,
});
final refusal = model.refusalFor(format);
if (refusal != null) throw refusal;
final chat = await model.openChat(responseFormat: format);
try {
  // Use the structured chat.
} finally {
  await chat.close();
}
```

Core restores installed models during initialization; conversation history
starts fresh. On Web, use `.fromNetwork(modelUrl)` with the assets and headers
described in the package guide.

The connector selects `ModelFileType.gguf` by its declared type. MediaPipe does not
claim that type. Engine imports and Web URL resolution use core's public engine
libraries. Core restores the paired LoRA after restart and refuses restoration
if its adapter is missing; Web LoRA execution remains unsupported.

## Add it to your app

Version 0.0.2 is published with llamadart 0.15.0 (0.0.1 used 0.13.1).
Version 0.0.3 adds native embeddings with llamadart 0.15.1; 0.0.4 and 0.0.5
change only the docs; 0.0.6 moves to llamadart 0.17.5; 0.1.0 adopts core 2.6;
0.2.0 updates to llamadart `^0.20.1`; 0.3.0 moves to llamadart `^0.29.0` (tool-call and
chat-template behaviour now follows llamadart 0.29.0); 0.4.0 moves to `^0.30.0`, whose
tool-call grammars hold more arguments to their schema; 0.5.0 adds experimental
text-to-image on the same llamadart:

```
dependencies:
  flutter_edge_ai: ^2.9.3
  flutter_edge_ai_llama: ^0.5.0
```

Core 2.6.0 supplies the engine session SPI, embedding SPI and typed tool history.

The [package setup guide](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/README.md#add-it-to-your-app)
shows the dependency YAML. Apple apps use iOS 16.4+ / macOS 14+ and the direct
`llamadart_llama_cpp_flutter: 0.30.0` SwiftPM companion (`0.29.0` on 0.3.0, `0.20.1` on 0.2.x, `0.17.3` on 0.1.0).

## Select llama.cpp only

Put this in the **consuming application's** pubspec, or its workspace root:

```
hooks:
  user_defines:
    llamadart:
      llamadart_native_runtimes: [llama_cpp]
```

Dependency settings do not propagate. llamadart `^0.30.0` omits its LiteRT-LM
when this connector or Flutter Edge AI LiteRT-LM is in the app graph. Keep the
explicit selection as defence in depth; selecting both LiteRT-LM owners is rejected. The monorepo configures llama.cpp for its own workspace tests; that
does not suppress another engine package's independently owned runtime.
Apple Flutter apps add `llamadart_llama_cpp_flutter: 0.30.0` directly and enable
SwiftPM. To keep an app
llama.cpp only, omit the separate LiteRT-LM engine and companion dependencies.

In an Apple workspace, declare the companion directly in the
app member and put hook settings at the workspace root. Run `flutter pub get`
from the root, then build from the app directory. The hook now discovers the
member's companion. Keep companion choices consistent across app members using
llamadart; ambiguous or mixed Flutter/Dart setups warn and retain hook-bundled assets.
See the [workspace setup and qualification scope](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/platforms.md#apple-workspaces).

EmbeddingGemma 2 GGUF text embeddings (native, and web from 0.4.0) register through core's embedding
SPI as `LlamaEmbeddingBackend` in this same engine package. The dedicated
`flutter_edge_ai_embeddings` package remains tokenizer-only: GGUF carries its
own tokenizer. Version 0.4.0 requires core 2.9.2+ and targets `^0.30.0` (0.3.0 used
0.29.0, 0.2.x used 0.20.1, 0.1.0 used 0.17.5; 0.0.3 introduced the backend on core 2.5.0's SPI). Use separate GGUF and LiteRT RAG profile IDs; matching dimensions do
not make their vectors interchangeable.
See the [embedding design and qualification](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/embeddings.md).
Embedding execution has been measured on macOS CPU/Metal (llamadart 0.15.1,
0.17.5 (#764), 0.20.1, 0.29.0 and 0.30.0) and Linux/Windows CPU (0.15.1, and in CI on 0.30.0, min cosine to Sentence Transformers fp32
0.99966 / 0.99968). Android has an
ARM64 emulator gate (0.20.1), an x86_64 emulator CI gate on 0.30.0 (min cosine 0.99970) plus a maintainer Pixel 8a CPU/Vulkan diagnostic
(0.15.1); physical Android qualification and iOS embedding execution remain
unqualified. See the
[per-platform embedding evidence](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/platforms.md#embedding-qualification-by-platform).
Explicit GPU embeddings on Android (every device) and on iOS simulators fall back to CPU by
default. Register `LlamaEmbeddingBackend(backendFallback: false)` to refuse
those requests before loading. From 0.0.6 the same
refusal and CPU fallback policy applies to macOS x64/Rosetta, as a conservative guard
for upstream-reported Intel/AMD Metal corruption; macOS arm64 Metal is unaffected.
Automatic requests keep SDK automatic selection.
Media embeddings remain unavailable in the initial profile. From 0.4.0 the same text profile runs in the browser (WebAssembly CPU and WebGPU, bridge assets and cross-origin isolation required; see `doc/embeddings.md`).

## Image generation

`LlamaImageGeneratorProvider` (experimental, 0.5.0) runs text-to-image through
llamadart's `stable_diffusion` runtime (stable-diffusion.cpp) for core's experimental image
generation role: core installs the files, queues generations, applies the
defaults and owns `close()`; the provider loads the model and runs it. The
runtime is opt-in, per platform, in the app's root pubspec (a list replaces
llamadart's default, so keep `llama_cpp` when the app also chats):

```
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

There is no catalog yet: install the files by hand. SD-Turbo is
`sd_turbo-f16-q8_0.gguf` from `Green-Sky/SD-Turbo-GGUF` with TAESD's
`diffusion_pytorch_model.safetensors` from `madebyollin/taesd`:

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
final [image] = await generator
    .generate(TextToImageRequest(prompt: 'a red fox'))
    .result;
final png = image.toPng();
```

The image generation API is `@experimental`, so the analyzer reports
`experimental_member_use` where an app calls it. `toPng()` encodes on the
calling isolate; run it off the UI isolate (`Isolate.run(image.toPng)`).

What ran (SD-Turbo F16/Q8_0 + TAESD, 512 × 512, one step; llamadart 0.30.0):

| Platform | Backend | Warm image | Status |
| --- | --- | --- | --- |
| Linux x64 | CPU (i5-12450H) | 5.5 s | Seed repeat, batch, cancel and close in sampling, queue (2026-12-16) |
| Linux x64 | Vulkan (RTX 3050 Laptop / Intel ADL GT2) | 0.43 s / 6.3 s | Same checks; an unset backend picks Vulkan (2026-12-16) |
| Android arm64, Armv8.2+ | CPU (Galaxy S24, SM8650) | 13.1 s | Same checks (2026-12-17, DDP, `am instrument`) |
| Android arm64, Armv8.0 | — | — | Refused by llamadart (`requires Armv8.2 dot-product and fp16`) |
| Android x86_64 | — | — | No runtime; refused |
| Windows x64 | CPU (`gpu` refused) | — | Not run |
| iOS, macOS, Linux arm64 | — | — | Not run; iOS and macOS need a companion package the provider does not set up |
| Web | — | — | Not supported |

- **Cancel and close.** On Linux and Windows a cancel or close lets the running
  generation finish, then discards it: stopping the runtime throws a C++
  exception, which aborts a Flutter 3.50 app on Linux
  ([flutter#196402](https://github.com/flutter/flutter/issues/196402)). On
  Android a cancel or close stops the running generation before it finishes
  (llamadart reports it cancelled), but not at once: on a Galaxy S24 CPU, during the sampling of a four-step image,
  `cancel()` took 10.6 s and `close()` 11.0 s, about what a whole one-step
  image takes there (13 s).
- **Memory.** llamadart refuses a model above its memory budget (the weights,
  plus a quarter of the weights, plus 512 MiB; 2.87 GiB for SD-Turbo + TAESD)
  with `ImageGenMemoryException`. On Windows, on a GPU that does not report
  its memory, or with `SD_VK_DEVICE` set, it never refuses a load; on Linux a
  Vulkan load is refused only above the free memory of every discrete GPU
  plus `MemAvailable`.
- **Size.** `libstable-diffusion.so` adds 51.3 MB to an Android arm64 APK; it
  is 16 KB page-aligned in a release APK.
- **Licence.** SD-Turbo's Stability AI Community License binds the app that
  ships it: free only under US$1M annual revenue (an Enterprise licence from
  Stability AI above that), registration for commercial use, every use bound
  by Stability AI's Acceptable Use Policy, and a copy of the licence, its
  attribution notice and "Powered by Stability AI" shipped with the app.
  TAESD is MIT.

Setup, backends, limits and licences in full:
[image generation](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/image_generation.md).

## Capabilities and qualification

Version 0.4.0 pins llamadart `^0.30.0` and exact Apple companion `0.30.0` (tested on SDK
`0.30.0`, companion `0.30.0`, native artifacts `v1.1.1-5`, and Web bridge
`v0.1.103`; 0.3.0 used `0.29.0` / `0.29.0` / `v1.1.1-4` / `v0.1.103`, 0.2.0 to 0.2.2 used `0.20.1` / `0.20.1` / `v1.0.0-2` / `v0.1.86`, 0.1.0 used `0.17.5` / `0.17.3` / `v0.8.0-1` / `v0.1.79`).
Full platform qualification of these pins is pending; earlier qualification
evidence does not qualify the updated pair.

The adapter implements tools, thinking, independent histories, native LoRA,
and projector-backed image/audio input. Each requires a
compatible model, template and runtime; unsupported combinations fail clearly.
Projector installation and
pairing remain application-owned. NPU and Web LoRA are unsupported.

CI covers CPU chat/lifecycle on desktop, Android/iOS simulators and Web worker/Wasm.
Physical Android ARM64 and iOS devices, hardware WebGPU, native GPUs, oldest
supported OS versions and advanced model/media/LoRA combinations still need qualification.
App Store submission and mixed Apple workspace configurations are unvalidated.
Web installation buffers a byte array; use models below about 2 GB and avoid streaming OPFS mode. See the
[support matrix](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/platforms.md)
for setup, capability limits and qualification.

With llamadart `^0.30.0`, adding `flutter_edge_ai_litertlm` keeps the SDK on
llama.cpp automatically. Retain the root `[llama_cpp]` selection as defence in
depth; explicitly selecting both LiteRT-LM owners fails with an actionable error.
On Apple the direct `llamadart_llama_cpp_flutter` companion dependency is required too. From
`flutter_edge_ai_litertlm` 1.19.0 LiteRT-LM keeps SwiftPM on as well, and both
native libraries load in one app; running both engines' models in one app is
not qualified. Web LoRA is not wired
by this connector and is rejected, even on a bridge that supports adapters.
The package README provides Web asset setup using `dart run llamadart:web_setup --no-index-html` and `tool/validate_web_build.py`.
