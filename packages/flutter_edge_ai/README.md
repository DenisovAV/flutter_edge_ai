# Flutter Edge AI

[![CI Tests](https://github.com/DenisovAV/flutter_edge_ai/actions/workflows/test.yml/badge.svg)](https://github.com/DenisovAV/flutter_edge_ai/actions/workflows/test.yml)
[![Release Build](https://github.com/DenisovAV/flutter_edge_ai/actions/workflows/release.yml/badge.svg)](https://github.com/DenisovAV/flutter_edge_ai/actions/workflows/release.yml)
[![pub package](https://img.shields.io/pub/v/flutter_edge_ai.svg)](https://pub.dev/packages/flutter_edge_ai)

On-device AI for Flutter on Android, iOS, Web, macOS, Windows and Linux. Run
any model a registered engine supports
([models](https://flutteredge.ai/docs/models)), or the model the operating
system already ships, with text, vision, audio, function calling, embeddings,
RAG and speech — no server, no cloud. The core is small: you add only the
runtimes and stores your app uses.

<p align="center">
  <img src="https://flutteredge.ai/images/readme-banner.png" alt="Flutter Edge AI — on-device LLMs in your Flutter app">
</p>

> **Formerly `flutter_gemma`.** Through 1.11.4 this package shipped as
> `flutter_gemma`. Version 2.0 also moves RAG out of core into
> `flutter_edge_ai_rag`, and 2.3.0 changes the embedding API. See the
> [migration guide](MIGRATION.md).

📖 Full documentation: **[flutteredge.ai](https://flutteredge.ai)**

## Features

- **Pluggable engines:** LiteRT-LM (`.litertlm`), ONNX Runtime, llama.cpp (`.gguf`), and the OS's own models (Gemini Nano, Apple Foundation Models, Windows AI Foundry, Chrome Prompt API).
- **Multimodal:** image and audio input on the models that support it.
- **Function calling** and **thinking mode** on the models that support them.
- **CPU, GPU and NPU** backends — Qualcomm on Android and Linux arm64, Google
  Tensor and MediaTek on Android (all opt-in), and Intel on Windows; on Linux
  x64 and Windows x64, opt-in `nvidia_npu`, an NVIDIA RTX GPU (compute
  capability 8.6–8.9 or 12.x) through TensorRT-RTX, which compiles a generic
  `.litertlm` on the device at its first load.
- **Embeddings and on-device RAG:** text, image and audio embeddings (EmbeddingGemma 2 and 1, Gecko, ONNX models, Google's MediaPipe Image Embedder — [models](https://flutteredge.ai/docs/models)) with nine task types, stored in Qdrant Edge or SQLite + `sqlite-vec`, payload filters included.
- **Speech:** on-device STT, TTS and a push-to-talk voice loop.
- **Agent skills:** `SKILL.md` tools the model invokes through function calling.
- **Model management:** installs from the network, assets, bundled files or local paths; Hugging Face installs in one call; retries, typed download errors, LoRA weights (natively, on `.litertlm` models exported with LoRA inputs and on GGUF models through llama.cpp).
- **Genkit** integration for on-device and hybrid cloud flows.

## Packages

Core registers no engine. Add `flutter_edge_ai` plus what your app needs:

| You want to… | Add |
|---|---|
| Run any `.litertlm` model, and LiteRT embeddings | [`flutter_edge_ai_litertlm`](https://pub.dev/packages/flutter_edge_ai_litertlm) |
| Run GGUF chat and EmbeddingGemma 2 text embeddings (native; web from 0.4.0) through llama.cpp | [`flutter_edge_ai_llama`](https://pub.dev/packages/flutter_edge_ai_llama) |
| Run ONNX models — text generation and embeddings | [`flutter_edge_ai_onnx`](https://pub.dev/packages/flutter_edge_ai_onnx) |
| Use the model built into the OS or browser | [`flutter_edge_ai_builtin_ai`](https://pub.dev/packages/flutter_edge_ai_builtin_ai) |
| Image embeddings with Google's MediaPipe Image Embedder | [`flutter_edge_ai_mediapipe`](https://pub.dev/packages/flutter_edge_ai_mediapipe) |
| Tokenizers for text embeddings (needed for `.tflite` / `.onnx` embedders; an EmbeddingGemma 2 `.litertlm` carries its own) | [`flutter_edge_ai_embeddings`](https://pub.dev/packages/flutter_edge_ai_embeddings) |
| On-device RAG | [`flutter_edge_ai_rag`](https://pub.dev/packages/flutter_edge_ai_rag) + [`flutter_edge_ai_qdrant`](https://pub.dev/packages/flutter_edge_ai_qdrant) (native) or [`flutter_edge_ai_sqlite`](https://pub.dev/packages/flutter_edge_ai_sqlite) (all six platforms), or [`flutter_edge_ai_any`](https://pub.dev/packages/flutter_edge_ai_any) (experimental, native: syncs one user's documents between their devices) |
| Speech-to-text, text-to-speech, voice loop | [`flutter_edge_ai_speech`](https://pub.dev/packages/flutter_edge_ai_speech) |
| Agent skills over function calling | [`flutter_edge_ai_agent`](https://pub.dev/packages/flutter_edge_ai_agent) |
| Memory a model costs, read from the OS | [`flutter_edge_ai_diagnostics`](https://pub.dev/packages/flutter_edge_ai_diagnostics) |
| Genkit, and on-device/cloud routing | [`genkit_flutter_edge_ai`](https://pub.dev/packages/genkit_flutter_edge_ai), [`genkit_hybrid`](https://pub.dev/packages/genkit_hybrid) |

## Supported platforms

| Engine | Android | iOS | Web | macOS | Windows | Linux |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| LiteRT-LM (`.litertlm`) | ✅ | ✅ | ⚠️ preview ¹ | ✅ | ✅ | ✅ |
| MediaPipe image embedder ² | ✅ | ✅ | ✅ | ✅ | — | — |
| ONNX Runtime | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| llama.cpp (`.gguf`) ³ | ✅ | ✅ ⁴ | ✅ | ✅ ⁴ | ✅ | ✅ |
| Built-in AI | ✅ | ✅ | ✅ | ✅ | ✅ | — |

¹ Web `.litertlm` runs on `@litert-lm/core` 0.21.0: text, function calling and thinking, and images and audio with Gemma 4 E2B's GPU export loaded with `supportImage`/`supportAudio` (without them an image or audio message throws `UnsupportedError`).

² `flutter_edge_ai_mediapipe` 2.0.0: image embeddings (Google's Image Embedder) on Android arm64, iOS arm64, macOS 15.0+ on Apple silicon and the web; Linux and Windows are not run. Its `.task` LLM engine was removed in 2.0.0: run `.litertlm` models with `flutter_edge_ai_litertlm`. The frozen 1.4.x line keeps the `.task` engine.

³ Through llamadart; CI covers the CPU lifecycle — see its [qualification matrix](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_llama/doc/platforms.md).

⁴ iOS 16.4+ and macOS 14+, with Flutter's Swift Package Manager on and the `llamadart_llama_cpp_flutter` companion. From `flutter_edge_ai_litertlm` 1.19.0 LiteRT-LM needs no Podfile on macOS either, and both libraries load in one Swift Package Manager app; running both engines' models in one app is not qualified. See the [`flutter_edge_ai_llama` README](https://pub.dev/packages/flutter_edge_ai_llama).

LiteRT-LM ships `arm64` on Android, iOS and macOS, `x86_64` on Windows and `x86_64` / `arm64`
on Linux; on Linux ONNX is `x86_64` only. Details, GPU backends and per-feature limits:
[installation](https://flutteredge.ai/docs/installation#platform--architecture-support).

## Installation

```yaml
dependencies:
  flutter_edge_ai: ^2.9.6
  flutter_edge_ai_litertlm: ^1.26.0   # or any other engine from the table
```

Core 2.9.1 needs Flutter 3.47 (Dart 3.13); an app on Flutter 3.44 to 3.46
resolves core 2.9.0. `flutter_edge_ai_mediapipe` 2.0.0 needs Flutter 3.47.5.

> **Upgrade every flutter_edge_ai package together.** Minimum versions with
> core 2.3.0: `flutter_edge_ai_litertlm` 1.13.0 · `flutter_edge_ai_embeddings`
> 2.3.0 · `flutter_edge_ai_onnx` 0.5.8 · `flutter_edge_ai_mediapipe` 1.2.2 ·
> `flutter_edge_ai_builtin_ai` 0.3.5 · `flutter_edge_ai_speech` 0.5.6 ·
> `flutter_edge_ai_agent` 0.2.9 · `flutter_edge_ai_rag` 1.1.0 ·
> `flutter_edge_ai_sqlite` 2.1.0 · `flutter_edge_ai_qdrant` 2.1.0 ·
> `genkit_flutter_edge_ai` 0.9.1. An older engine or store fails to compile
> against 2.3.0; see the [migration guide](MIGRATION.md). With core 2.4.0,
> `getActiveModel(multimodalOrder:)` and `activeVisionBackend` /
> `activeAudioBackend` need `flutter_edge_ai_litertlm` 1.14.0, and Genkit tool
> call ids need `genkit_flutter_edge_ai` 0.10.0; older versions compile against
> 2.4.0 but ignore them. Core 2.9.0 owns the close of every role, so its
> engines need the releases made with it: `flutter_edge_ai_litertlm` 1.24.0 ·
> `flutter_edge_ai_mediapipe` 1.3.2 · `flutter_edge_ai_onnx` 0.10.2 ·
> `flutter_edge_ai_builtin_ai` 0.4.4 · `flutter_edge_ai_llama` 0.2.1 ·
> `flutter_edge_ai_speech` 0.7.4; an older one fails to compile against 2.9.0.
> `flutter_edge_ai_mediapipe` 2.0.0 needs core 2.9.5 and Flutter 3.47.5, and is
> a major release: `flutter pub upgrade` keeps an app on 1.4.x, and 2.0.0
> removes the `.task` engine (see its [MIGRATION.md](https://github.com/DenisovAV/flutter_edge_ai/blob/main/packages/flutter_edge_ai_mediapipe/MIGRATION.md)).
> Run `flutter pub upgrade`, not only `flutter pub upgrade flutter_edge_ai`.

Then complete the platform setup below.

## Platform setup

### iOS

Set the deployment target to **15.0** (**16.4** with `flutter_edge_ai_llama` ⁴) and link
pods statically in `ios/Podfile`:

```ruby
platform :ios, '15.0'
use_frameworks! :linkage => :static
```

For large models add `com.apple.developer.kernel.extended-virtual-addressing`,
`com.apple.developer.kernel.increased-memory-limit` and
`com.apple.developer.kernel.increased-debugging-memory-limit` to
`Runner.entitlements`. The iOS Simulator runs on CPU only.

### Android

Release builds need `<uses-permission android:name="android.permission.INTERNET"/>`
in `android/app/src/main/AndroidManifest.xml` to download models (Flutter's
template adds it only to the debug and profile manifests). Anything backed by
LiteRT — `.litertlm`, LiteRT embeddings, speech — needs `minSdk 30` and is
`arm64-v8a` only. `flutter_edge_ai_mediapipe` 2.0.0 needs `minSdk 28`
(Google's vision libraries). `flutter_edge_ai_builtin_ai` needs `minSdk 26` (and macOS
12.0). The GPU and NPU `uses-native-library` entries still merge in from the
plugin manifest automatically.

### Web

Copy `cache_api.js` and `opfs_helper.js` from this package's `web/` folder into
your app's `web/` and load them inside the `<head>` of `index.html`, then add
the script for each engine you use:

```html
<script src="cache_api.js"></script>
<script src="opfs_helper.js"></script>
```

The LiteRT-LM, ONNX, web embeddings and SQLite snippets are in the
[web setup guide](https://flutteredge.ai/docs/installation#web). LiteRT-LM
runs on WebGPU; ONNX also runs on CPU (WASM). The MediaPipe image embedder
needs no script.

### macOS

macOS 14 or later: set the app's deployment target to 14.0 (Xcode → Runner
target → General → Minimum Deployments, and `platform :osx, '14.0'` in
`macos/Podfile` if the app has one).

From `flutter_edge_ai_litertlm` 1.22.0 that is all, with Swift Package
Manager on or off: `libLiteRtLm` carries the tool-call constraints and the
Metal accelerator itself, so no companion library is staged ([details](https://flutteredge.ai/docs/desktop#macos)).

Up to 1.21.3 an app with Swift Package Manager off
(`enable-swift-package-manager: false` under `flutter: config:` in
`pubspec.yaml`) got them from the `post_install` block of `macos/Podfile`
below. An app that has it keeps building on 1.22.0, its script now a no-op,
and can remove it.

```ruby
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

```ruby
target.build_configurations.each { |c| c.build_settings['MACOSX_DEPLOYMENT_TARGET'] = '14.0' }
```

Flutter 3.47.8 builds the same Podfile without it (measured on Xcode 27.1,
2026-10-28).

Add to `macos/Runner/DebugProfile.entitlements` and `Release.entitlements`:

```xml
<key>com.apple.security.network.client</key>
<true/>
```

Up to 1.21.3, with Swift Package Manager off, also add
`com.apple.security.cs.disable-library-validation`: the Podfile block signed the
companion libraries ad hoc, which Hardened Runtime refuses without it.

`flutter_edge_ai_mediapipe` 2.0.0 needs macOS 15.0 on Apple silicon: set the
deployment target to 15.0 and add `ARCHS = arm64` and `EXCLUDED_ARCHS = x86_64`
to `macos/Runner/Configs/AppInfo.xcconfig` (see its
[README](https://pub.dev/packages/flutter_edge_ai_mediapipe)).

### Windows and Linux

Nothing to add: the native libraries are downloaded and bundled at build time.
GPU on Linux needs a vendor Vulkan driver (NVIDIA, AMD or Intel) — Mesa's
`llvmpipe` is not enough for Gemma 4.

Run one copy of the app at a time on Windows and Linux. Their
`shared_preferences` rewrites its whole file from what it read at start, so a
second copy can erase the install records of a model the first one installed
meanwhile, and a later start then deletes that model's files as unrecorded.

## Quick start

### Initialization

Register the engines you added, once, in `main()`:

```dart
import 'package:flutter/widgets.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FlutterEdgeAi.initialize(
    inferenceEngines: const [LiteRtLmEngine()],
    // Gated Hugging Face models need a token; never hard-code it.
    huggingFaceToken: const String.fromEnvironment('HUGGINGFACE_TOKEN').isEmpty
        ? null
        : const String.fromEnvironment('HUGGINGFACE_TOKEN'),
  );
  runApp(const MyApp());
}
```

### Install a model

Once per device; installed models survive restarts, `fromFile` ones included.
Installing a name again from another source replaces it; core never deletes a
file you installed with `fromFile`.

```dart
// A build from the model catalog (2.5.5): model type, file type, a
// commit-pinned URL, its install name and size come with it.
await FlutterEdgeAi.installModelFromCatalog(LiteRtLmModels.gemma4E2bIt.generic)
    .withProgress((progress) => print('Downloading: $progress%'))
    .install();

// Your own file: say which engine runs it.
await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.litertlm, // selects the engine — declare it
).fromNetwork(
  'https://huggingface.co/litert-community/Gemma3-1B-IT/resolve/d448835d84411a08f577e25f3afebe528402d73b/Gemma3-1B-IT_multi-prefill-seq_q4_ekv4096.litertlm',
).withProgress((progress) => print('Downloading: $progress%')).install();
```

`FlutterEdgeAi.catalog` lists every build the registered packages offer
(`LiteRtLmModels`, `LiteRtEmbedders`, `LiteRtSpeechModels`), each pinned to a
Hugging Face commit; every build and where it has been run is on the
[Model Registry](https://flutteredge.ai/docs/registry).
`litert-community/Gemma3-1B-IT` is gated: accept its license on Hugging Face, then pass your token with `--dart-define=HUGGINGFACE_TOKEN=…`.

### Chat

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 2048);
final chat = await model.openChat();

await chat.addQueryChunk(Message.text(text: 'Explain quantum computing', isUser: true));

// Stream the reply token by token:
final reply = StringBuffer();
await for (final response in chat.generateChatResponseAsync()) {
  if (response is TextResponse) reply.write(response.token);
}

await model.close();
```

### Structured JSON replies (2.6.0)

A response format is fixed for an independent `openSession` / `openChat`
session; the legacy `createSession` / `createChat` methods do not take one. Ask
the loaded model before opening it:

```dart
final format = ResponseFormat.jsonSchema({
  'type': 'object',
  'properties': {
    'answer': {'type': 'string'},
    'confidence': {'type': 'number', 'minimum': 0, 'maximum': 1},
  },
  'required': ['answer', 'confidence'],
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

`model.structuredOutputSupport` reports whether this loaded
engine/platform/backend enforces a format, the enforced keywords, and whether
delivery is `incremental` or `buffered`. Core validates the complete reply in
addition to the engine's constraint: an unsupported format throws
`ResponseFormatUnsupportedException`; a generation that ends with
`TurnEnd.outputLimit`, `contextLimit`, `stopped` or `closed` throws
`IncompleteStructuredOutputException`; a normally ended reply that is not
exactly one matching JSON value throws
`NonConformingStructuredOutputException`. Incremental engines deliver their
text chunks before the final validation error; buffered engines deliver one
complete chunk. A prompt that never fits the context fails with
`ContextLimitException` instead. A format cannot be combined with tools or
`enableThinking: true`.

### Sessions and turn history

`createSession()` and `createChat()` remain available in 2.6.0 but are
deprecated and will be removed in 3.0.0. They use the model's legacy singleton
lane: a later create normally closes and replaces the previous session or chat.
`openSession()` and `openChat()` return detached, independent conversations;
keep each handle and close it yourself.
`model.sessions` lists the live legacy and detached sessions.

`maxConcurrentSessions` usually caps detached sessions; built-in AI instead
applies it to every live underlying session, including the legacy lane. Native
ONNX defaults the detached cap to 2 on Android and iOS.

Native `.litertlm` sessions have one conversation and KV cache each on macOS
CPU/Metal, Linux and Windows CPU, Android Adreno/Mali, Qualcomm or Google
Tensor NPUs on Android, and Intel NPUs on Windows. Linux Vulkan, Windows D3D12,
iOS, Android CPU/PowerVR/MediaTek, and unverified Linux arm64 accelerators use
virtual sessions that replay full messages, including image and audio parts,
into one shared conversation. On the web each session has its own
`@litert-lm/core` conversation, which takes images and audio with Gemma 4
E2B's GPU export (¹). Hybrid models such as LFM2 rebuild from full messages when recovery
is needed and never rewind.

Native-backed sessions cost memory while idle. Gemma 4 E2B on an M5 Pro added
36.8 MiB of RSS per idle session at `maxTokens: 4096`, from the third session
onward; the first two reused freed memory. Set `maxConcurrentSessions` on
`getActiveModel` or `openModel` to bound the count. ONNX Web keeps independent
replayable histories over its shared browser model.

For a core-managed chat turn, any engine error removes the staged turn before
the error reaches the app. `ContextLimitException` specifically means the input
was refused and nothing was committed; a clean `TurnEnd.contextLimit` can
instead mean decoding filled the window, in which case the partial exchange
stays. A clean stopped turn stays after it produced text and is removed if it
produced none. Current plain GGUF hook-backed chats own their transcript and
roll a stopped or cancelled turn back even after text; structured GGUF turns use
core's guarded path and keep the partial reply.

Engines that can report an end use `TurnEnd.endOfSequence`, `outputLimit`,
`contextLimit`, `stopped`, or `closed`; `EngineTurn.end` can be null on an engine
that cannot distinguish them. A structured session reports every
non-`endOfSequence` end as `IncompleteStructuredOutputException`.

After a turn, `chat.lastTurnEnd` says how it ended, `chat.lastTurnMetrics` has
its tokens, time to first token and decode speed, and `chat.contextTokens()` is
the number of tokens in the context. Each is null where the engine does not
report it. `chat.clone()` copies a chat with its history and context on an engine
that supports it; another throws `UnsupportedError`:

```dart
await chat.generateChatResponse();
if (chat.lastTurnEnd == TurnEnd.outputLimit) print('cut at maxOutputTokens');
print('${chat.lastTurnMetrics?.tokensPerSecond} tokens/s');
print('${await chat.contextTokens()} of ${chat.maxTokens} tokens');

final branch = await chat.clone(); // independent; close both
```

`getActiveModel` returns the same model while the active model and its
arguments stay the same. Another model, or other arguments, builds a new one
and closes the previous handle. A model whose `close()` has started is not
returned again: `getActiveModel` waits for that close to finish
(`model.isClosed` is then true), then builds a new model. With no model installed it throws
`NoActiveModelError`, a `StateError`.

To keep several models loaded at once, such as one file on CPU and GPU, open
them with `FlutterEdgeAi.openModel(spec, …)` on a spec from
`installModel(…).install(activate: false)`, with `LiteRtLmEngine`
(`flutter_edge_ai_litertlm` 1.16.0) on Android, iOS and desktop. Each call
builds a model the app owns and closes; see
[Desktop → Several models at once](https://flutteredge.ai/docs/desktop#several-models-at-once).
A decision model has the same: `FlutterEdgeAi.openDecisionModel(installationId)`
(experimental) opens one beside the active one. While an opened model is open,
the uninstall of its files is refused.

Sampling left unset comes from the model: the sampler a native `.litertlm` file
ships, else the defaults its family publishes (`SamplingParams.forModelType`),
else `topK: 40`. Pass `topK: 1` for greedy decoding. What each engine reads,
and where an engine keeps the first session's values:
[Sampling](https://flutteredge.ai/docs/getting-started#sampling).

### Saving a conversation

`MessageTranscriptCodec` writes a list of messages, such as `chat.fullHistory`,
as versioned JSON and reads it back; a decoded message is `==` to the one saved
when its tool-call arguments are JSON values. It saves the messages only, not
the chat's system instruction, tools or response format: open the chat with
your own configuration and replay the messages. The model's context is rebuilt
from them, not restored.

```dart
import 'dart:convert';

const codec = MessageTranscriptCodec();
final json = jsonEncode(await codec.encode(chat.fullHistory));
// later, on a chat opened with the same system instruction, tools and
// supportImage/supportAudio (a session refuses media it was not opened for):
final messages = await codec.decode(jsonDecode(json));
await chat.clearHistory(replayHistory: messages);
```

Replay what `fullHistory` returned, not a display list: `systemInfo` and
`thinking` messages are not model input, and the llama engine refuses
`systemInfo`. Numbers come back as JSON numbers: compiled to JavaScript, `1.0`
reads as `1`, and integers past 2^53 lose precision. `encode` throws
`ArgumentError` for a tool-call argument JSON cannot hold (a `BigInt`, a
`DateTime`, NaN, a non-string key, a cycle).

Media is written inline as base64, which makes the JSON about a third larger
than the media. Pass `writeMedia` to store each buffer yourself and return a
reference, and `readMedia` to resolve it on decode. The writer gets the media
type and the field's path, such as `messages[3].images[0]`; the path changes
when a message is deleted, so build the reference from a content hash of the
bytes such as SHA-256 (not `bytes.hashCode`, which hashes the object), or the
path plus an id new for each save. Decoding is strict: an unknown format
version, a missing or an extra key is a `FormatException`. The codec writes the
lowest version that holds the messages: 3 with a video (2.9.4), 2 with a
`Message.narration` (2.9.2), else 1. It reads all three; an older build refuses
a version it does not know.

A tool call's `Message.narration` (2.9.2) is what the model wrote before the
call in the same turn. It reaches the model on replay through core's prompt
formatting (built-in AI, and the `.bin`, `.tflite` and `.task` files that run
only on the frozen `flutter_edge_ai_mediapipe` 1.4.x; not for Gemma 4 and
Llama) and through the engine releases core 2.9.2 ships with:
`flutter_edge_ai_litertlm` 1.24.1, `flutter_edge_ai_onnx` 0.10.3 and
`flutter_edge_ai_llama` 0.2.2. An older engine replays the call without it.

A long chat is trimmed: core drops the oldest messages the model holds and
rebuilds its session, while `fullHistory` keeps every message.
`chat.contextWindow` (experimental) says what the model still holds: `start` is
the first index of `history` it holds, `messages` is `history[start..]` and
`forgotten` is what came before; `start` is `null` when the engine cannot say
(llama, and the browser's Prompt API once a session reported a context
overflow, or its overflow report failed; a trim or `clearHistory` opens a new session whose start is known
again unless that happens to it too). To restore a window after the process
died, save its `history` (with `MessageTranscriptCodec`) and `start`, open the
chat again with the same `systemInstruction` and tools, and call
`clearHistory(replayHistory: history.sublist(start ?? 0))`.
Reading `chat.contextWindow` throws what the engine's hooks throw.
`chat.contextWindowChanges` is an asynchronous broadcast stream with a snapshot
after each trim that dropped messages, each single-turn model's reset and each
`clearHistory` (also when `start` stays 0, and also when it throws after
resetting the history), its `kind` saying which; a rebuild that fails can move
`contextWindow` without one. Nothing is sent while `start` is unknown, so on
llama, and on the browser's Prompt API after an overflow or a failed report,
an app that saves from events also saves after its own `clearHistory`. A browser whose Prompt
API session exposes neither `oncontextoverflow` nor `onquotaoverflow` never
reports an overflow, so there `start` stays known even after it evicted. What a trim dropped is the previous snapshot's
`start` to this one's. `openChat(systemInstruction:)` stays outside
the history and is never trimmed; `addQueryChunk`'s `prefix` flag no longer
pins a message.

### Decide (experimental)

Pick one of N options — an intent, an action, a screen, a tool — for an input,
or abstain when none fits. Every embedding model can do it:

```dart
// ignore_for_file: experimental_member_use
final embedder = await FlutterEdgeAi.getActiveEmbedder();
final decider = await embedder.createDecider(options: [
  DeciderOption('set_timer', examples: [
    EmbeddingInput.text('set a timer for ten minutes'),
    EmbeddingInput.text('wake me in half an hour'),
  ]),
  DeciderOption('call_contact', examples: [
    EmbeddingInput.text('call mum'),
    EmbeddingInput.text('ring Alex on his mobile'),
  ]),
]);
final answer = await decider.choose(
  DeciderInput(EmbeddingInput.text('remind me in 20 minutes')),
);
print(answer.choice ?? 'none of these (${answer.abstainReason})');
```

Options and inputs are embedded with `TaskType.sentenceSimilarity`; an option
is the centroid of its examples (and description). The decider abstains when the
input's best cosine is below a threshold cross-fitted on the options' own
examples. Store a fitted decider with `toArtifact()` and restore it with
`loadDecider` — pinned to its embedding space, so a CPU-fitted decider is never
loaded onto an NPU bundle. Measured with EmbeddingGemma 2 on CLINC150 and
HWU64, the numbers and their limits:
[Decisions](https://flutteredge.ai/docs/decisions).
`InferenceModel.createDecider(question:, options:, calibration:)` is the
language-model kind, with answers of the same shape: a small `.litertlm` tuned
for the decision by LiteTune carries the question, options, temperature and
threshold in the file; pass the question and the options, with
`InferenceDeciderCalibration.fromModel()` for the rest. Each option's id is
scored as the model's reply, natively, on the CPU (`flutter_edge_ai_litertlm`
1.16.0) or the GPU (1.19.1; not the NPU). It answers Choice, Noul (`answer.noul`, P(yes)) and Score
(`answer.expectedLevel`) questions.

## Three things that fail quietly

- **`maxTokens` is the context window**, not the reply length: prompt, history
  and answer together. `.litertlm` needs at least 1024. Cap the reply with
  `openChat(maxOutputTokens: …)` (`.litertlm`).
- **`Message.isUser` defaults to `false`.** A user message without
  `isUser: true` gets an empty answer.
- **`fileType` picks the engine**, not the file name. `installModel` defaults
  to `ModelFileType.task`, which runs only on the frozen
  `flutter_edge_ai_mediapipe` 1.4.x, so a `.litertlm` must say
  `ModelFileType.litertlm`.

## Supported models

Any model a registered engine runs. Which models run on which engine and
platform, the `ModelType` to install each with, function calling, thinking,
vision and audio support, and download links:
[models](https://flutteredge.ai/docs/models).

Embedding models: EmbeddingGemma 1 and Gecko (`.tflite` plus a tokenizer,
every platform) and EmbeddingGemma 2 (one `.litertlm` file: text, images on
the 440m and 740m bundles, audio on the 740m, and several parts in one vector
with `EmbeddingInput(text:, images:, audio:)`, natively and on the Web), all
through `flutter_edge_ai_litertlm`; MiniLM-class
`.onnx` models through `flutter_edge_ai_onnx`; and Google's MediaPipe Image
Embedder (images only, CPU) through `flutter_edge_ai_mediapipe` 2.0.0. Download links, sizes, formats
per platform, embedding and speech models:
[models](https://flutteredge.ai/docs/models).

Core 2.5.0 lets embedding providers accept self-contained `.gguf` files without
a separate tokenizer. The opt-in `LlamaEmbeddingBackend` in
`flutter_edge_ai_llama` 0.0.3 runs native EmbeddingGemma 2
text embeddings through llamadart (in the browser too from 0.4.0). Give GGUF its own RAG vector profile;
equal dimensions do not make GGUF and LiteRT vectors interchangeable.
`flutter_edge_ai_embeddings` supplies tokenizers only and owns no runtime.
Providers declare capabilities with
`EmbeddingBackendProvider.honouredBackends(spec)` and report the loaded
accelerator through `EmbeddingPassInfo.activeBackend`. Automatic requests reuse
the current non-NPU embedder for the same model. Repeated explicit CPU/GPU
requests reuse the model they loaded, including a fallback, until a rebuild is
needed or the model is closed; the fallback warning is printed once per load.
Core keeps ownership of
the model cache, worker and close lifecycle. Existing providers keep their
CPU/NPU cache behavior.

## Going further

- [Getting started](https://flutteredge.ai/docs/getting-started) — sessions, system instructions, removing models
- [Models](https://flutteredge.ai/docs/models) — model sources, Hugging Face installs
- [Function calling](https://flutteredge.ai/docs/function-calling) · [Multimodal](https://flutteredge.ai/docs/multimodal) · [Thinking mode](https://flutteredge.ai/docs/thinking-mode)
- [Embeddings & RAG](https://flutteredge.ai/docs/embeddings-and-rag) · [Decisions](https://flutteredge.ai/docs/decisions) · [Speech](https://flutteredge.ai/docs/speech) · [Agent skills](https://flutteredge.ai/docs/agent)
- [Built-in AI](https://flutteredge.ai/docs/builtin-ai) · [ONNX Runtime](https://flutteredge.ai/docs/onnx) · [Genkit](https://flutteredge.ai/docs/genkit) · [Memory diagnostics](https://flutteredge.ai/docs/diagnostics)
- [Desktop](https://flutteredge.ai/docs/desktop) · [Troubleshooting](https://flutteredge.ai/docs/troubleshooting)
- Fine-tune a small model and convert it to `.litertlm` with [litetune](https://litetune.dev) (alpha).

## Teach your AI assistant this package

`flutter_edge_ai` ships agent skills that teach Claude Code, Codex, Cursor and
other coding assistants this API:

```bash
dart run skills@ get --all
```

## Built something with flutter_edge_ai?

See what others ship on the [showcase](https://flutteredge.ai/showcase), and
[add your app](https://flutteredge.ai/showcase/submit): it takes a couple of
minutes, and the listing links to your app's Google Play or App Store page.

## Links

- [Migration guide](MIGRATION.md) · [Changelog](CHANGELOG.md) · [Desktop support](DESKTOP_SUPPORT.md)
- [Example app](example/) · [Issues](https://github.com/DenisovAV/flutter_edge_ai/issues) · [Contributing](CONTRIBUTING.md)
