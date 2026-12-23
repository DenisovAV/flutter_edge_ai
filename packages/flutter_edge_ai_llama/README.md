# Flutter Edge AI llama.cpp engine

Run local GGUF chat models through Flutter Edge AI, powered by
[llamadart](https://pub.dev/packages/llamadart). Register the provider, install
a model, then use the usual Edge AI chat API.

The package has runners for Android, iOS, macOS, Windows, Linux and Web.
Tools, thinking, response formats, images/audio and native LoRA require
compatible models and runtimes. See [advanced usage](doc/advanced_usage.md) and the
[platform qualification matrix](doc/platforms.md) for their limits.

Version 0.0.2 is published with llamadart 0.15.0 (0.0.1 used 0.13.1).
Version 0.0.3 adds native text embeddings with llamadart 0.15.1.
Version 0.0.6 moved to llamadart 0.17.5; 0.1.0 kept that runtime pair with core 2.6 sessions and response formats.
Version 0.7.0 targets llamadart `^0.35.0` with exact Apple companion `0.35.0` and Web bridge `v0.1.114`. Version 0.6.0 adds turn reports, chat copies, per-message tool choice, a thinking budget and a repetition penalty ([advanced usage](doc/advanced_usage.md#turn-reports)) on 0.4.0's runtime pair (llamadart 0.30.0). Version 0.5.0 keeps that pair and adds experimental text-to-image ([image generation](doc/image_generation.md)). Version 0.4.0 targets llamadart `^0.30.0` with exact Apple companion `0.30.0` and Web bridge `v0.1.103`, and adds EmbeddingGemma 2 text embeddings in the browser (0.3.0 used `^0.29.0`, companion `0.29.0`, the same bridge; 0.2.0 to 0.2.2 used `^0.20.1`, companion `0.20.1`, bridge `v0.1.86`).

The minimum is Flutter **3.47**, with core **2.9.4+**, which needs it (0.2.1 ran on Flutter 3.44 / Dart 3.12 with core 2.9.0).
Version 0.7.0 moves the SDK constraint to **^0.35.0** (tested on SDK **0.35.0**, Apple companion
**0.35.0**, native llama.cpp **v1.2.0-2**, and Web bridge **v0.1.114**; 0.4.0 to 0.6.0 used
**0.30.0** / **0.30.0** / **v1.1.1-5** / **v0.1.103**, 0.3.0 used
**0.29.0** / **0.29.0** / **v0.1.103**, 0.2.0 to 0.2.2
used **0.20.1** / **0.20.1** / **v0.1.86**, 0.1.0 shipped
on **0.17.5** / **0.17.3**, and 0.0.3 to 0.0.5 used **0.15.1** / **0.15.0**). The 0.35.0 runs covered macOS (CPU chat, explicit Metal loads, native structured output on CPU and Metal, and embeddings on CPU and Metal) and Chrome 159 on macOS (WebAssembly CPU chat, the WebGPU structured-output check, and EmbeddingGemma 2 on WebAssembly CPU and WebGPU in DDC, dart2js and dart2wasm builds); connector CI on 0.35.0 ran the CPU chat lifecycle on Linux, Windows and the Android emulator and CPU embeddings on the emulator. The 0.30.0 runs covered macOS (CPU chat, explicit Metal loads, embeddings and native structured output on CPU and Metal) and, on the web, EmbeddingGemma 2 text embeddings in Chrome 159 on macOS, on WebAssembly CPU and WebGPU, under DDC, dart2js and dart2wasm builds. On 0.30.0, connector CI ran the CPU chat lifecycle on the Android emulator, the iOS simulator, Linux, Windows and in Chrome on Linux, and CPU embeddings on Linux, Windows and the Android emulator (min cosine to Sentence Transformers fp32 0.99966, 0.99968 and 0.99970; floors 0.999, 0.999 and 0.998); the WebGPU structured-output check ran on 0.29.0 and 0.35.0 (not on 0.30.0), so web response formats rest on the 0.35.0 run
(see [platforms](doc/platforms.md)). Connector CI uses Flutter
3.47.1 / Dart 3.13.1 for reproducible checks. Native EmbeddingGemma 2 text embeddings are described in
[the embedding guide](doc/embeddings.md). macOS CPU/Metal (llamadart 0.15.1,
0.17.5 (#764), 0.20.1, 0.29.0, 0.30.0 and 0.35.0) and Linux/Windows CPU (0.15.1, and in CI on 0.30.0) have been measured; Android has an
ARM64 emulator gate (0.20.1), an x86_64 emulator CI gate (0.30.0 and 0.35.0) plus a maintainer Pixel 8a diagnostic (0.15.1) and iOS remains unqualified. See the [per-platform evidence](doc/platforms.md#embedding-qualification-by-platform).
Explicit GPU embeddings on Android (every device) and on iOS simulators fall
back to CPU by default; `backendFallback: false` refuses those requests before
loading.
From 0.0.6, explicit GPU embeddings are also refused on
macOS x64/Rosetta, using the same CPU fallback policy; macOS arm64 Metal is unaffected.
Register it with
`FlutterEdgeAi.initialize(embeddingBackends: const [LlamaEmbeddingBackend()])`
and install the `.gguf` alone with
`FlutterEdgeAi.installEmbedder().modelFromFile(path).install()`; no tokenizer
file.
Media embeddings are deferred; the browser runs the same text profile from 0.4.0.

Version 0.7.0 adds an experimental NPU path for chat on Android arm64, with no
backend fallback:
llama.cpp on the Qualcomm Hexagon NPU, with DSP skeletons the app packages
(`LlamaEngineProvider(hexagonAssetsDir:)`; see [Hexagon NPU](doc/platforms.md#hexagon-npu)).
Qwen3-0.6B Q4_K_M has run on a Galaxy S24, S25 Ultra and S26+; nothing else is qualified.

## Try a chat in a few minutes

From a source checkout at `packages/flutter_edge_ai_llama/`:
The development runners below are repository tools and are not shipped in the
pub archive; [browse or clone the source](https://github.com/DenisovAV/flutter_edge_ai/tree/main/packages/flutter_edge_ai_llama) first.

```sh
python3 tool/fetch_test_model.py
cd example
flutter pub get
flutter run -d macos
```

The downloader verifies a pinned **SmolLM2-135M-Instruct-Q8_0** GGUF
(about 145 MB) and prints its path: `tool/fixtures/chat.gguf`.
This small model is useful for checking the integration; its answers are
limited compared with larger instruction-tuned models. You can also download
the [model file directly](https://huggingface.co/bartowski/SmolLM2-135M-Instruct-GGUF/resolve/09816acd5d99df7be770d85ea30822623dab342c/SmolLM2-135M-Instruct-Q8_0.gguf).

1. Click **Choose model** and select the downloaded `chat.gguf`.
2. Wait for **Ready**, then send “Say hello in one sentence.”
3. Try a follow-up, **Stop** during a response, or **New chat** to clear history.
4. Restart the app: it reloads the installed model and starts a fresh conversation.

On Android, paste the direct model URL above into **GGUF model URL** and use
**Load URL**. On iOS and desktop, the picker copies the model into app-owned
storage, preserving the external original. Allow disk space for both copies. Model download and first-build
runtime downloads need a network connection; native generation uses local files.
The demo requests a 2,048-token context and 128-token response limit.

For another native platform, run `flutter devices` and replace `macos` with the
device ID, `linux`, or `windows` on a compatible host. The example already
configures Apple SwiftPM and llama.cpp-only packaging; Android/Linux/Windows
select CPU libraries. Its deployment floors are iOS 16.4, macOS 14 and Android
API 28. Passing builds do not qualify every device or GPU.

### Run in a browser

From the example directory, prepare the runtime files before launching. After
updating the package or `llamadart`, rerun `dart run llamadart:web_setup --no-index-html`
to refresh the staged Web runtime files for the resolved SDK:

```sh
cd example
flutter pub get
dart run llamadart:web_setup --no-index-html
flutter run -d chrome \
  --web-header Cross-Origin-Opener-Policy=same-origin \
  --web-header Cross-Origin-Embedder-Policy=require-corp
```

With `--wasm`, leave out both `--web-header` flags. Flutter 3.50 already serves a
Wasm build with COOP `same-origin` and COEP `credentialless`. An extra COEP value
makes the header `credentialless, require-corp`, and Chrome then blocks the
runtime's workers.

Paste the direct model-file URL above into **GGUF model URL** and click
**Load URL**. The host must allow CORS and cross-origin resource access. If a
remote host blocks the request, serve the downloaded fixture locally with
`python3 tool/serve_web_fixture.py --model-path tool/fixtures/chat.gguf` in a
second terminal from the package directory, then use
`http://127.0.0.1:8098/chat.gguf`.

`llamadart:web_setup` verifies the pinned llama.cpp bridge files and stages
them under the example's origin. For deployment, build with
`python3 tool/verify.py build --platform web` and host `example/build/web` with
the same COOP/COEP headers on HTML, worker and Wasm responses. `_headers` is
included for hosts that support it. Use models below approximately **2 GB**:
core's `cacheApi` and `none` install paths buffer one byte array, and browser memory
can impose a lower limit. Memory64 runtime assets do not remove that storage limit.
Do not select `WebStorageMode.streaming`: its OPFS handle is unsupported by this
connector, even if the download completes. Choose the storage mode before installing.

## Add it to your app

Version 0.7.0 requires llamadart `^0.35.0` (0.4.0 to 0.6.0: `^0.30.0`; 0.3.0: `^0.29.0`; 0.2.2 and earlier: `^0.20.1`).

**Migrating from 0.6.x:** move the Apple companion `llamadart_llama_cpp_flutter` from `0.30.0` to `0.35.0` and llamadart to `^0.35.0` (see [platforms](doc/platforms.md#llamadart-035-behaviour-changes)).

**Migrating from 0.5.x:** move core to `^2.9.4`.

**Migrating from 0.4.x:** image generation is opt-in (`LlamaImageGeneratorProvider` and the `stable_diffusion` runtime, see [image generation](doc/image_generation.md)).

**Migrating from 0.3.x:** move the Apple companion `llamadart_llama_cpp_flutter` from `0.29.0` to `0.30.0` and llamadart to `^0.30.0`; tool-call grammars follow llamadart 0.30.0 (see [platforms](doc/platforms.md#llamadart-030-behaviour-changes)).

**Migrating from 0.2.x:** as above, and tool-call and chat-template behaviour follows llamadart 0.29.0 onward (see [platforms](doc/platforms.md#llamadart-029-behaviour-changes)).
Use these hosted dependencies:

```yaml
dependencies:
  flutter:
    sdk: flutter
  flutter_edge_ai: ^2.9.4
  flutter_edge_ai_llama: ^0.7.0
  # Add directly for iOS/macOS SwiftPM linkage:
  llamadart_llama_cpp_flutter: 0.35.0

hooks:
  user_defines:
    llamadart:
      llamadart_native_runtimes: [llama_cpp]
```

Merge the hook settings into your **application's** pubspec, or its workspace
root. Dependency settings do not propagate. llamadart `^0.35.0` omits its LiteRT-LM
when this connector or Flutter Edge AI LiteRT-LM is in the dependency graph.
Keep the explicit setting as defence in depth. Explicitly selecting llamadart's
LiteRT-LM beside `flutter_edge_ai_litertlm` fails the native build with an
actionable collision error. On Apple the llama.cpp companion is required too.
Version 0.7.0 bounds llamadart to `^0.35.0` and selects exact Apple companion `0.35.0`
(tested with SDK `0.35.0`, companion `0.35.0`, native artifacts `v1.2.0-2` (llama.cpp v1.2.0), and
Web bridge `v0.1.114`). Full platform qualification of this pair is pending (see the
[platform matrix](doc/platforms.md)). The companion requires SDK `>=0.35.0 <0.36.0`.
The Apple build hook validates its SwiftPM package. For Web, stage and check your
app's bridge assets against its resolved SDK using `dart run llamadart:web_setup --no-index-html`
and `tool/validate_web_build.py`.
Android apps must exclude `armeabi-v7a`: llama.cpp supplies arm64-v8a and x86_64.
For fat APKs and app bundles, clear inherited `ndk.abiFilters` before setting
those two ABIs. With `--split-per-abi`, let Flutter own the filters and pass
`--target-platform android-arm64,android-x64`; combining explicit NDK filters
with ABI splits is an Android Gradle Plugin conflict. The example uses API 28
as a conservative floor; older Android versions remain unqualified.

Also omit `flutter_edge_ai_litertlm` and `llamadart_litert_lm_flutter` to keep
the app llama.cpp only. Core itself bundles no inference runtime.

On Apple platforms, run `flutter config --enable-swift-package-manager` before
building your app, then use deployment targets
iOS **16.4+** / macOS **14+**, matching the example's Xcode configuration.
The direct companion dependency links the matching llama.cpp XCFramework.
On iOS enable `com.apple.developer.kernel.extended-virtual-addressing` and
`com.apple.developer.kernel.increased-memory-limit`; see the example entitlements.
From `flutter_edge_ai_litertlm` 1.19.0 LiteRT-LM keeps SwiftPM on as well, and
both native libraries load in one app; running both engines' models in one app
is not qualified.
The Apple metadata fix from
[llamadart-native #110](https://github.com/leehack/llamadart-native/issues/110)
is carried forward from 0.17.3 (`v0.8.0-1`) into `0.20.1` (`v1.0.0-2`); `0.29.0`
(`v1.1.1-4`), `0.30.0` (`v1.1.1-5`) and `0.35.0` (`v1.2.0-2`) have not been rechecked for it. App Store submission remains **unvalidated**.

In an Apple workspace, declare
`llamadart_llama_cpp_flutter: 0.35.0` directly in the **app member's** dependencies
and put the `hooks` selection in the **workspace root**. Run `flutter pub get`
from the root, then build from the app directory. The SDK discovers the member
and uses its SwiftPM companion instead of bundling a second runtime.
All apps using llamadart in the workspace must select the same companions.
If the hook warns that it cannot choose a consistent setup, fix those declarations or use
separate workspaces. See the [tested workspace scope](doc/platforms.md#apple-workspaces).
For the historical 0.0.6 release, the verified native `v0.8.0-1` Windows x64
archive included app-local Visual C++ runtime DLLs; this evidence does not cover
`v1.0.0-2`, `v1.1.1-4`, `v1.1.1-5`, `v1.2.0-2` or Windows arm64. Older/custom bundles follow the SDK's
redistributable diagnostics. See the [archive evidence and combined-app limitation](doc/platforms.md#consumer-setup).
See [platform setup](doc/platforms.md#consumer-setup) for backend selection.

### Stream a response

Replace the model path with an existing instruction-tuned GGUF. This is a
minimal API example; a Flutter UI displays the streamed tokens instead of
printing them.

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

Declare `ModelFileType.gguf`; routing uses the declared type, including for
extensionless paths or URLs. Other file types are handled by their own engines.
On Web, replace
`.fromFile(...)` with `.fromNetwork(modelUrl)` and prepare the assets/headers above.

Core restores the installed imported model during initialization. Load it
with `getActiveModel`; conversation history starts fresh. No connector-specific
restore call is needed.

`maxTokens` is the whole context budget (prompt, history and response).
`maxOutputTokens` optionally limits one response; omitted values use the remaining
rendered context; an explicit cap is reduced to the room available. Chats trim
old complete turns using `tokenBuffer`, preserving the system instruction,
latest input and complete tool pairs. Trimming commits only with a successful turn.
`fullHistory` retains committed turns across trimming and close; replay it into
a replacement chat to recover a conversation.
Truncated tool turns and empty answers fail without committing
partial history. Completed tool results survive cancellation or an error. Stop with
`await chat.session.stopGeneration()`; an interrupted turn is discarded so the
conversation can continue. Close the model when your feature is finished.

## Contribution scope

This contribution provides inference and a native EmbeddingGemma 2 text
[embedding backend](doc/embeddings.md) in the same package (the web from 0.4.0). Media
embeddings remain a follow-up.

The connector uses core 2.3's public `engine.dart` / `engine_web.dart` APIs.
Dedicated GGUF identity removes the routing conflict with MediaPipe. Core restores
paired LoRA adapters after restart and refuses restoration if an adapter is missing.
They shipped in core 2.3.2; typed tool history requires core 2.4.0; the embedding contribution raised the minimum to 2.5.0; response formats and the session SPI raise 0.1.0 to core 2.6.0.

## Troubleshooting

| What you see | What to check |
| --- | --- |
| No engine handles the model | Declare `ModelFileType.gguf` and register `LlamaEngineProvider`. |
| Model loading fails | Check the model path, available memory, and that the file is a complete, compatible GGUF. |
| Context budget exceeded | Start a new chat, shorten the prompt, or increase `maxTokens` if memory permits. Old complete chat turns are trimmed; a single oversized input still needs shortening. |
| Reply ends early | Increase `maxOutputTokens`; the demo explicitly caps replies at 128 tokens; omit the cap for longer replies. |
| Browser worker/model request fails | Prepare the assets, use COOP/COEP headers, and check model-host CORS. OPFS handles are unsupported; use cacheApi or network URLs. |
| GPU request is rejected | Check that the packaged backend and device support GPU offload. CPU is the baseline; unknown offload is reported as unknown. |

## More details

- [Full documentation](https://flutteredge.ai/docs/llama).
- [Advanced API usage](doc/advanced_usage.md): tools, thinking, independent chats, media and LoRA.
- [Image generation](doc/image_generation.md): experimental text-to-image, its setup, backends, limits and licences.
- [Platform setup and qualification](doc/platforms.md): current capabilities, setup requirements and qualification gaps.
- [Example walkthrough](example/README.md): first run and a short showcase sequence.
- [Contributor checks](doc/development.md): tests, builds and package validation.

## Web setup from an installed package

Stage the checksum-verified bridge assets from your app's resolved `llamadart`
SDK into `<app-root>/web/webgpu_bridge` without overwriting your `index.html`:

```sh
dart run llamadart:web_setup --no-index-html
```

Rerun this command after upgrading `llamadart` or this connector, or run
`dart run llamadart:web_setup --no-index-html --check` from your app to verify
staged assets offline against the resolved SDK.

The installed package includes `tool/validate_web_build.py` and the example's
Web files. Find its `rootUri` in your app's `.dart_tool/package_config.json`
(resolve it relative to that file). Copy `example/web/cache_api.js`,
`cache_api.LICENSE` and `_headers` into your app's `web/` directory, and load
`cache_api.js` inside the `<head>` of `web/index.html`. Hosts that ignore
`_headers` need equivalent server configuration. Use the module bootstrap in `example/web/index.html`: after confirming
`window.crossOriginIsolated` (failing closed otherwise), it fetches
`webgpu_bridge/manifest.json` with `cache: 'no-store'`, reads the staged
`release_tag`, and appends `?v=<tag>` to the module import and every configured
module, core, worker, Wasm, and mem64 URL before Flutter starts. Reading the
staged manifest keeps the bootstrap compatible across `llamadart` SDK patch
updates without mixing cached old and new runtime files.
The validator checks the built `webgpu_bridge` bytes against your app's resolved
`llamadart` SDK via `dart run llamadart:web_setup --check --no-index-html --web-dir`,
verifies in Node.js that the bootstrap fetches the local manifest with
`cache: 'no-store'` and appends `?v=<tag>` matching `manifest.json` to the
module import and all configured runtime URLs (rejecting stale or mixed
versions), and permits extra headers while checking the required wildcard
isolation rules, storage helper interface and license. A customized storage
helper also needs browser tests; static interface checks do not prove its
behavior.
Release validation requires Dart and Node.js. Build with
`flutter build web --wasm`, then run from your app:

```sh
python3 <package-root>/tool/validate_web_build.py <app-root>/build/web
```

Serve the app,
worker and Wasm responses with COOP `same-origin` and COEP `require-corp`.
Model hosts need CORS. See the example `_headers` file for compatible hosts.
Vulkan is included by default on supported Android/Linux/Windows targets.
Android automatic selection uses CPU; Linux/Windows use Vulkan where available.
The example's root hooks select CPU-only bundles. Android bundles support
arm64-v8a and x86_64; 32-bit armeabi-v7a is unsupported.
