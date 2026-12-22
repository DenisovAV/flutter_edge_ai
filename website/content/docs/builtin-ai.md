---
title: Built-in AI
description: Run the device's own OS/browser AI as an engine — Gemini Nano (Android + Chrome), Phi-4-mini (Edge), Apple Foundation Models (iOS/macOS) and Phi Silica (Windows) — with no model to download, plus the availability-probe → open-model fallback pattern.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

flutter_edge_ai's engines are **pluggable**: you register them in
`FlutterEdgeAi.initialize(...)`, and the registry picks one per model by its
declared `ModelFileType`. One of those engines is `flutter_edge_ai_builtin_ai` —
it runs the model the **operating system (or browser) already ships**, so there
is **nothing to download**: installation only records which built-in model you
want, and the platform owns the weights.

## Runtimes & devices

| Platform | Built-in model | Runtime | Minimum devices |
|----------|----------------|---------|-----------------|
| Android | **Gemini Nano** | ML Kit GenAI / AICore | [Google's Prompt API device list](https://developers.google.com/ml-kit/genai#prompt-device) (`minSdk 26`) |
| iOS / macOS | **Apple Foundation Models** (Apple Intelligence) | FoundationModels framework | iOS 26+ / macOS 26+ on iPhone 15 Pro+, Apple Silicon Macs — Apple Intelligence enabled |
| Windows | **Phi Silica** | Windows AI Foundry (Windows App SDK) | Windows 11 25H2+ on a Copilot+ PC (or a supported GPU), in a packaged app |
| Web | **Gemini Nano** in Chrome, **Phi-4-mini** in Edge | **Prompt API** (`self.LanguageModel`) | Desktop Chrome 148+; Microsoft Edge with a flag (see [Web setup](#web-setup)) |

> **Note:** in Chrome the Prompt API *is* Gemini Nano — the browser runs the same
> on-device model, exposed through a JS API. Edge implements the same API with
> Microsoft's own model, Phi-4-mini: the same calls, a different model. **Linux
> has no OS built-in model** — there `availability()` reports
> `unavailableDeviceUnsupported` and you fall back to a downloaded model
> (see [the fallback pattern](#the-fallback-pattern)). A Windows build that could not resolve the Windows App SDK
> reports `unavailableDeviceUnsupported` too.

Availability is a runtime property of the device/OS/browser — never assume it at
build time; always probe with `BuiltInAi.availability()` /
`BuiltInAi.ensureReady()` before creating the model.

## Setup

Add the package and register `BuiltInAiEngine()` at startup, alongside any other
engines your app uses:

```
dependencies:
  flutter_edge_ai: ^2.9.4
  flutter_edge_ai_builtin_ai: ^0.6.0   # OS/browser built-in AI
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: const [BuiltInAiEngine()],
);
```

> **Android:** the package's native layer, `flutter_local_ai`, declares
> `minSdk 26` (the ML Kit GenAI / AICore floor) — raise your app's
> `android/app/build.gradle(.kts)` `minSdk` to 26 or the manifest merger fails.
> It needs Kotlin 2.3.21. On AGP 9 keep `android.builtInKotlin=false`, which is
> what Flutter's migrator writes: `true` fails for any app with a plugin that
> applies the Kotlin Gradle Plugin itself, which is nearly every app.
>
> **Apple:** iOS 13.0 / macOS 12.0 or later. A macOS app below 12.0 fails at
> `pod install`.
>
> **Windows:** nothing to configure to build — see the package README's
> Windows setup for the environment switches and runtime requirements.

## Install a built-in model

Built-in models have no file to fetch, so installation just records the
identity — pass `fileType: ModelFileType.builtIn` and use one of the ready-made
specs from `BuiltInAiModels`:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.general,
  fileType: ModelFileType.builtIn,
).fromBundled(BuiltInAiModels.geminiNano.name).install();
```

`BuiltInAiModels` carries `geminiNano` (Android), `appleFoundationModels`
(iOS/macOS), `windowsAiFoundry` (Windows) and `chromePromptApi` (web), plus
`all` and `forCurrentPlatform` — the spec for the running platform, or `null` on
Linux. They are plain `InferenceModelSpec`s you can also reference directly when
building your own model list.

## Probe availability (and download, if needed)

`BuiltInAi.availability()` reports whether the OS model is ready.
`BuiltInAi.ensureReady()` makes sure the feature is on — and drives the on-device
download the first time it is used (Android, Windows and web), reporting progress:

```dart
final status = await BuiltInAi.availability();
// available · downloadable · downloading · unavailable* (device/OS/disabled/other)

await BuiltInAi.ensureReady(
  onProgress: (percent) => debugPrint('Preparing built-in AI: $percent%'),
);
// Throws BuiltInAiUnavailableException for any unavailable* status.
```

**On web, call `ensureReady()` from a user gesture** — straight from a button's
tap handler, with no other `await` in front of it. While the model still has to
be downloaded, the browser refuses to start the session that downloads it unless
the user has interacted with the page (`NotAllowedError: Requires a user gesture
when availability is "downloading" or "downloadable"`). Chrome and Edge both
enforce this.

## The fallback pattern

The point of a pluggable engine: **use the built-in model when the device
supports it (zero download, private, fast); otherwise fall back to a downloaded
open model** — through the same API, without rewriting the app.

The fallback below registers a second engine, so add its package too — e.g.
`flutter_edge_ai_litertlm` (for `LiteRtLmEngine`), or `flutter_edge_ai_mediapipe` /
`flutter_edge_ai_onnx`:

```dart
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: const [
    BuiltInAiEngine(),   // flutter_edge_ai_builtin_ai
    LiteRtLmEngine(),    // flutter_edge_ai_litertlm — the fallback
  ],
);

// Does this device have a usable built-in model? (null spec: Linux)
final spec = BuiltInAiModels.forCurrentPlatform;
final builtInReady = spec != null &&
    await BuiltInAi.availability() == BuiltInAiAvailability.available;

if (builtInReady) {
  // Built-in: nothing to download.
  await FlutterEdgeAi.installModel(
    modelType: ModelType.general,
    fileType: ModelFileType.builtIn,
  ).fromBundled(spec.name).install();
} else {
  // Fallback: install any model a registered engine runs — see /docs/models.
  // Gemma 4 from litert-community is public — no token needed.
  await FlutterEdgeAi.installModel(
    modelType: ModelType.gemma4,
    fileType: ModelFileType.litertlm,
  ).fromNetwork(
    'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/main/gemma-4-E2B-it.litertlm',
  ).install();
}

// From here the code is identical regardless of which engine backs the model:
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
final session = await model.openSession();
await session.addQueryChunk(const Message(text: 'Hello!', isUser: true));
final response = await session.getResponse();
await session.close();
```

## Capabilities & limits

| Feature | Android (Gemini Nano) | iOS / macOS (Apple FM) | Windows (Phi Silica) | Web (Chrome Prompt API) |
|---------|------------------------|-------------------------|----------------------|--------------------------|
| Streaming | ✅ | ✅ | ⚠️ one final chunk | ✅ |
| Function calling | ✅ prompt-based | ✅ prompt-based | ✅ prompt-based | ✅ prompt-based |
| Vision (image input) | ✅ | ⚠️ OS 27 + an OS 27 SDK only; text-only on OS 26 | ❌ | ❌ |
| Audio · Video · Thinking · LoRA | ❌ | ❌ | ❌ | ❌ |
| `sizeInTokens` | ✅ native count | ✅ on OS 26.4+, built with Xcode 26.4+ (estimate otherwise) | ❌ estimate | ✅ `measureContextUsage` |
| `maxOutputTokens` | ✅ | ✅ | ❌ ignored | ❌ ignored (warns once) |

- **Function calling is prompt-based** — tool definitions are woven into the
  prompt by core `InferenceChat` on every platform. Native tool calling (Apple Foundation
  Models, and experimentally Gemini Nano 4 on compatible Android devices in
  on-device-only sessions)
  remains available through the experimental `BuiltInAiModel.localAiModel` /
  `BuiltInAiSession.localAiSession` escape hatch. On Web, Chrome's native
  Prompt-API tool use is still experimental, so it also uses the prompt path.
  Gemini Nano handles single-turn calls; multi-turn agent chaining is not
  supported on Web (see [Agent Skills](/docs/agent)).
- **Response formats are refused on every built-in platform.** `openSession` and
  `openChat` with `responseFormat:` throw `ResponseFormatUnsupportedException`;
  `model.structuredOutputSupport` and `model.refusalFor(format)` say so before you
  open a session. The structured APIs of `flutter_local_ai` itself are reachable
  through the experimental escape hatch.
- **`sizeInTokens` on Apple needs two things at once.**
  `SystemLanguageModel.tokenCount` is `@available(iOS 26.4, macOS 26.4)`, so the
  declaration is missing from earlier SDKs entirely — a build on Xcode 26.1
  cannot reference it, and a build on 26.4+ still falls back when running on an
  older OS. Either way the count comes from `flutter_local_ai`'s `text.length / 4` estimate.

- **Windows and web are text-only.** `supportImage: true` there fails when the
  model is created, not when the first image is sent.
- **Edge** runs Phi-4-mini with a context window of 9216 tokens; streaming,
  stopping and `measureContextUsage` work through the same calls.

## What a turn reports, and copying a chat

| | Android (Gemini Nano) | iOS / macOS (Apple FM) | Windows (Phi Silica) | Web (Prompt API) |
|---|---|---|---|---|
| `lastTurnEnd` | `stopped` and `closed` only | `stopped` and `closed` only | `stopped` and `closed` only | `stopped` and `closed` only |
| `lastTurnMetrics` | `timeToFirstToken` only | `timeToFirstToken` only | null: the reply comes whole | `timeToFirstToken` only |
| `contextTokens()` | null | null | null | the browser's count |
| `chat.clone()` | ✅ | ✅ | ❌ `UnsupportedError` | ❌ `UnsupportedError` |

The OS models give no finish reason and no token counts for a turn. A turn that
ran to its end therefore has a null `lastTurnEnd`, also when `maxOutputTokens`
cut it, and the token counts and the speed in `lastTurnMetrics` are always null.
`timeToFirstToken` runs from the start of the turn to the first text, including
any wait for another session's turn on the same model and leaving out the
messages added before the turn. A stopped, closed or failed turn has no metrics.
Cancelling a turn's stream stops the model too, as `stopGeneration()` does.

`clone()` opens a second OS session with the same options and gives it a
snapshot of the conversation. After a turn, `flutter_local_ai`'s native host
holds the messages queued for the next one (Android: its transcript past the
turn's start; Apple: `pendingText` and `pendingImages`), exports no snapshot
while it holds them (`SESSION_HAS_PENDING_INPUT`) and has no call that takes
them back: clone a chat before you add the next message, or it throws
`UnsupportedError`. A chat with no turn yet is copied with its queued
messages. A message that reached the native host only in part (its image was
added, its text failed), or input the host still holds after a failed turn, is a
`StateError` until the next turn. While Apple's model still unwinds a stopped turn,
`clone()` waits up to 5 seconds, then throws `flutter_local_ai`'s
`LocalAiSessionBusyException`. `contextTokens()` throws `StateError` while a
turn of the session runs.

Refused with `UnsupportedError` on every platform: `thinkingTokenBudget`,
`visualTokenBudget`, `repetitionPenalty`, `toolChoice` or `allowedTools` for one
message, and `Message.withVideo`.

## Web setup

There is **no CDN `<script>` tag** — the Chrome Prompt API is a browser global
(`self.LanguageModel`). What it needs is a browser that ships it:

- **Chrome:** Chrome 148+ ships the Prompt API to web pages — no origin-trial
  token and no `chrome://flags` entry. Floor: desktop Chrome on Windows,
  macOS 13+, Linux or ChromeOS Plus; 22 GB free disk; a GPU with more than
  4 GB VRAM, or 16 GB RAM and 4 CPU cores. Chrome ignores sampling parameters
  on web pages — `temperature` and `topK` work in Chrome Extensions only
  ([Prompt API docs](https://developer.chrome.com/docs/ai/prompt-api)); a page
  gets a deprecation warning and Chrome's own sampling — so do not rely on a
  session's sampling settings on the web.
- **Microsoft Edge:** open `edge://flags`, enable **Prompt API for on-device
  language model** and restart. The model is Phi-4-mini, not Gemini Nano, and
  needs Windows 10/11 or macOS 13.3+, 20 GB free disk and 5.5 GB VRAM; it
  downloads on first use. Some Edge Dev builds expose the API but cannot run the
  model ([MSEdgeExplainers#1392](https://github.com/MicrosoftEdge/MSEdgeExplainers/issues/1392)).

`BuiltInAi.availability()` reports `unavailableDeviceUnsupported` on any
browser/version without the Prompt API, and `unavailableOther` when the API is
there but the browser cannot run the model — always probe before creating a model.

See the [`flutter_edge_ai_builtin_ai` package](/docs/packages) for the full API.

**Writing this with a coding assistant?** `dart run skills@ get --all` installs [`flutter-edge-ai-builtin-ai`](/docs/package-skills), the skill that teaches it availability, the user gesture the web arm needs, and falling back to a downloaded model.
