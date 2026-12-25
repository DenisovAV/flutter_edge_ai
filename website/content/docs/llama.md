---
title: llama.cpp
description: Run local GGUF chat, EmbeddingGemma 2 text embeddings and experimental text-to-image with Flutter Edge AI.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

`flutter_edge_ai_llama` provides optional GGUF inference, text embeddings and
experimental text-to-image, powered by
[llamadart](https://pub.dev/packages/llamadart). The adapter registers through
core's existing provider APIs; core does not depend on it or bundle llama.cpp.

## Try the example

The package needs Flutter **3.47 / Dart 3.12**, core **2.9.4+** and llamadart
**^0.35.0** (Apple companion **0.35.0**). From the repository root:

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

`openSession(responseFormat: ...)` and `openChat(responseFormat: ...)` ask
llamadart's grammar to constrain every reply, and core validates the complete
JSON value again. Check `model.structuredOutputSupport` and
`model.refusalFor(format)` first. Formats work on macOS arm64 with CPU or Metal,
and in Chrome on macOS in a dart2wasm build using WebGPU. Other hosts, browsers,
build modes and backends refuse them. The capability advertises the core dialect, but `refusalFor` rejects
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

The connector selects `ModelFileType.gguf` by its declared type. Engine imports and Web URL resolution use core's public engine
libraries. Core restores the paired LoRA after restart and refuses restoration
if its adapter is missing. LoRA is not supported on the Web.

## Add it to your app

```
dependencies:
  flutter_edge_ai: ^2.9.6
  flutter_edge_ai_llama: ^0.7.0
```

The [package setup guide](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/README.md#add-it-to-your-app)
shows the dependency YAML. Apple apps use iOS 16.4+ / macOS 14+ and the direct
`llamadart_llama_cpp_flutter: 0.35.0` SwiftPM companion.

## Select llama.cpp only

Put this in the **consuming application's** pubspec, or its workspace root:

```
hooks:
  user_defines:
    llamadart:
      llamadart_native_runtimes: [llama_cpp]
```

Dependency settings do not propagate. llamadart `^0.35.0` omits its LiteRT-LM
when this connector or Flutter Edge AI LiteRT-LM is in the app graph. Keep the
explicit selection as defence in depth; selecting both LiteRT-LM owners is rejected. The monorepo configures llama.cpp for its own workspace tests; that
does not suppress another engine package's independently owned runtime.
Apple Flutter apps add `llamadart_llama_cpp_flutter: 0.35.0` directly and enable
SwiftPM. To keep an app
llama.cpp only, omit the separate LiteRT-LM engine and companion dependencies.

In an Apple workspace, declare the companion directly in the
app member and put hook settings at the workspace root. Run `flutter pub get`
from the root, then build from the app directory. The hook discovers the
member's companion. Keep companion choices consistent across app members using
llamadart; ambiguous or mixed Flutter/Dart setups warn and retain hook-bundled assets.
See the [workspace setup](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/platforms.md#apple-workspaces).

EmbeddingGemma 2 GGUF text embeddings (native and web) register through core's embedding
SPI as `LlamaEmbeddingBackend` in this same engine package. The dedicated
`flutter_edge_ai_embeddings` package remains tokenizer-only: GGUF carries its
own tokenizer. Use separate GGUF and LiteRT RAG profile IDs; matching dimensions do
not make their vectors interchangeable.
See the [embedding design](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/embeddings.md).
Explicit GPU embeddings on Android (every device) and on iOS simulators fall back to CPU by
default. Register `LlamaEmbeddingBackend(backendFallback: false)` to refuse
those requests before loading. The same applies to macOS x64 and Rosetta; macOS
arm64 uses Metal.
Automatic requests keep SDK automatic selection.
Embeddings are text only. They run in the browser too (WebAssembly CPU and WebGPU; bridge assets and cross-origin isolation required).

## Image generation

`LlamaImageGeneratorProvider` (experimental) runs text-to-image through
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

There is no catalog: install the files by hand. SD-Turbo is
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

Where it runs (times: SD-Turbo with TAESD, 512 × 512, one step):

| Platform | Backend | Warm image |
| --- | --- | --- |
| Linux x64 | CPU | about 5 s |
| Linux x64 | Vulkan (the default) | under 1 s on a discrete GPU, about 6 s on an integrated one |
| Android arm64, Armv8.2+ | CPU | about 13 s |
| Android arm64 Armv8.0, Android x86_64 | refused | — |
| Windows x64 | CPU (`gpu` is refused) | — |
| Web | not supported | — |

iOS and macOS need a companion package the provider does not set up.

- **Cancel and close.** On Linux and Windows a cancel or close lets the running
  generation finish, then discards it: stopping the runtime throws a C++
  exception, which aborts a Flutter 3.50 app on Linux
  ([flutter#196402](https://github.com/flutter/flutter/issues/196402)). On
  Android a cancel or close stops the running generation before it finishes
  (llamadart reports it
  cancelled), but not at once: it can take about as long as a one-step image.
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

## Chat options and turn reports

From 0.6.0 a GGUF chat supports:

- [Turn reports](/docs/getting-started#turn-outcomes-and-chat-history):
  `lastTurnEnd`, `lastTurnMetrics` and `contextTokens()`. All chats of a model
  share one context and replay their history, so `inputTokens` includes history
  that was not cached. On the web a value is null where the bridge does not say.
- [`clone()`](/docs/getting-started#copying-a-chat).
- [`toolChoice` and `allowedTools`](/docs/function-calling#tool-choice-for-one-message)
  for one message.
- [`thinkingTokenBudget`](/docs/thinking-mode#a-budget-per-session) for text
  input, when the runtime reports llama.cpp's reasoning-budget sampler. It caps
  each reasoning block, on the reasoning tags llamadart recognises; GPT-OSS,
  Harmony and Muse templates refuse it.
- [`repetitionPenalty`](/docs/getting-started#sampling) from 0.001 to 100,
  natively over the last 64 tokens. Unset, llamadart's own 1.1 applies. The
  prompt does not count in a conversation with an image or audio, or when tools
  or a response format attach a grammar, LFM2's automatic tool calls excepted.

`visualTokenBudget` and `Message.withVideo` throw `UnsupportedError`.

## Capabilities

The adapter implements tools, thinking, independent histories, native LoRA,
and projector-backed image/audio input. Each requires a
compatible model, template and runtime; unsupported combinations fail clearly.
Projector installation and
pairing remain application-owned. Web LoRA is unsupported. Chat on the
Qualcomm Hexagon NPU of an Android arm64 phone is experimental from 0.7.0, has
no backend fallback, and needs the app to package llamadart's DSP skeletons; see
[Hexagon NPU](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/platforms.md#hexagon-npu).

Web installation buffers a byte array; use models below about 2 GB and avoid streaming OPFS mode. See the
[support matrix](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/platforms.md)
for setup and capability limits.

With llamadart `^0.35.0`, adding `flutter_edge_ai_litertlm` keeps the SDK on
llama.cpp automatically. Retain the root `[llama_cpp]` selection as defence in
depth; explicitly selecting both LiteRT-LM owners fails with an actionable error.
On Apple the direct `llamadart_llama_cpp_flutter` companion dependency is required too.
Both native libraries load in one app. Web LoRA is rejected, even on a bridge that
supports adapters.
The package README provides Web asset setup using `dart run llamadart:web_setup --no-index-html` and `tool/validate_web_build.py`.
