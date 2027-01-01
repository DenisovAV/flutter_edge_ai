---
name: flutter-edge-ai-builtin-ai
description: Use when running the device's own model with flutter_edge_ai_builtin_ai — Gemini Nano on Android or in desktop Chrome, Phi-4-mini in Microsoft Edge, Apple Foundation Models on iPhone, iPad and Mac, Phi Silica on Windows — with nothing to download or bundle, or when falling back to a downloaded model where it is missing. Also use when BuiltInAiUnavailableException or a TimeoutException is thrown, availability reports "downloadable", web throws LocalAiUserActivationRequiredException outside a user gesture, the Android build fails the manifest merge on minSdk, or the model is missing in Chrome. For models the app downloads itself, use flutter-edge-ai-inference.
---

# The built-in OS model

## Rules

1. The OS owns the weights, but the model is still installed — as an identity: `fileType: ModelFileType.builtIn` with `.fromBundled(...)`. The app downloads nothing.
2. Call `BuiltInAi.ensureReady()` before `getActiveModel()`, from a user action: the first call downloads the model and can take minutes, and on web the browser refuses to start that download without a user gesture. Call it straight from the tap handler, with no slow `await` in front of it. It throws `TimeoutException` after `timeout` — 10 minutes by default.
3. On web, `ensureReady` called outside a user gesture throws a `BuiltInAiUnavailableException` whose `status` is `BuiltInAiAvailability.downloadable` — in the log, `LocalAiUserActivationRequiredException: Chrome only starts the Gemini Nano download inside a user gesture…`, a subclass. The browser can run the model; it is waiting for a tap. Check `e.status == BuiltInAiAvailability.downloadable` first, ask the user to tap, and call `ensureReady` again from that tap handler. Do not fall back to a download here — the fallback below would fetch gigabytes the browser was about to provide.
4. Catch `BuiltInAiUnavailableException` with any other `status` and fall back to a downloadable model.
5. Android apps need `minSdk 26`, or the manifest merge fails, and Kotlin 2.3.21. On AGP 9 keep `android.builtInKotlin=false` (what Flutter's migrator writes): `true` fails for any app with a plugin that still applies the Kotlin Gradle Plugin itself, which is nearly every app today.
6. Linux has no built-in model: `BuiltInAiModels.forCurrentPlatform` is null there and `BuiltInAi.availability()` reports `BuiltInAiAvailability.unavailableDeviceUnsupported`. Windows runs Phi Silica through Windows AI Foundry on Copilot+ hardware, in a packaged app; a Windows build that could not resolve the Windows App SDK reports the same unavailable state, so the fallback below covers it.

## Setup with a fallback

```sh
flutter pub add flutter_edge_ai flutter_edge_ai_builtin_ai flutter_edge_ai_litertlm
```

```dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

await FlutterEdgeAi.initialize(
  inferenceEngines: [BuiltInAiEngine(), LiteRtLmEngine()],
  // The web fallback below is over 2 GiB; only streaming storage holds it.
  webStorageMode: WebStorageMode.streaming,
);

final spec = BuiltInAiModels.forCurrentPlatform; // null on Linux

Future<InferenceModel> downloadGemma() async {
  // 2.6 GB (2.34 GB on web) — ask first. The catalog build is pinned to a
  // Hugging Face commit; natively its size is checked before activation.
  await FlutterEdgeAi.installModelFromCatalog(
    kIsWeb
        ? LiteRtLmModels.gemma4E2bIt.webGpu
        : LiteRtLmModels.gemma4E2bIt.generic,
  ).install();
  return FlutterEdgeAi.getActiveModel(maxTokens: 1024);
}

InferenceModel model;
if (spec == null) {
  model = await downloadGemma();
} else {
  try {
    // The first await in the tap handler: on web the browser starts the
    // download only inside a user gesture, so nothing slow may run before it.
    // onProgress reports real percentages on Android and the web; Apple
    // downloads nothing and reports none — ensureReady just waits.
    await BuiltInAi.ensureReady(onProgress: (int percent) => print('$percent%'));
    await FlutterEdgeAi.installModel(
      modelType: ModelType.general,
      fileType: ModelFileType.builtIn,
    ).fromBundled(spec.name).install();
    model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
  } on BuiltInAiUnavailableException catch (e) {
    if (e.status == BuiltInAiAvailability.downloadable) {
      // Web, called outside a user gesture. The browser can run the model:
      // show an "Enable AI" button and call ensureReady from its handler.
      return;
    }
    model = await downloadGemma();
  } on TimeoutException {
    model = await downloadGemma();
  }
}
```

The latest install is the one `getActiveModel` loads, so the fallback replaces the built-in model. Sessions and chats then work as in the flutter-edge-ai-inference skill.

## Checking before offering the feature

```dart
final availability = await BuiltInAi.availability();
final usable = availability == BuiltInAiAvailability.available ||
    availability == BuiltInAiAvailability.downloadable ||
    availability == BuiltInAiAvailability.downloading;
```

`downloadable` and `downloading` mean "not yet" — `ensureReady` finishes the job. The `unavailable*` states describe the device now, not forever:

| State | Meaning |
| --- | --- |
| `BuiltInAiAvailability.unavailableDeviceUnsupported` | the hardware cannot run it — and on web, that the browser exposes no Prompt API at all, including desktop Chrome before 148 |
| `BuiltInAiAvailability.unavailableOsTooOld` | an OS update would enable it; on Apple the floor is OS 26 |
| `BuiltInAiAvailability.unavailableDisabled` | the user can turn it on in system settings (Apple Intelligence on Apple devices) |
| `BuiltInAiAvailability.unavailableOther` | anything else: a probe that timed out after 20 seconds, or Chrome's reasonless "unavailable", which in practice is its disk and VRAM floor — worth asking again later |

## Platforms

| Platform | Model | Needs |
| --- | --- | --- |
| Android | Gemini Nano (AICore) | a device on [Google's Prompt API device list](https://developers.google.com/ml-kit/genai#prompt-device); `minSdk 26` |
| iOS, macOS | Apple Foundation Models | iOS 26+ / macOS 26+ on an iPhone 15 Pro or newer, or an Apple Silicon Mac, with Apple Intelligence on; below OS 26 it reports `unavailableOsTooOld`. flutter_local_ai builds from iOS 13 / macOS 12; with core the app needs iOS 15.0 and a macOS 12.0 deployment target — 14.0 with `flutter_edge_ai_litertlm`, as in the fallback above |
| Windows | Phi Silica (Windows AI Foundry) | Windows 11 25H2+ on a Copilot+ PC or a supported GPU, in a packaged app. Streams one final chunk and ignores `maxOutputTokens` |
| Web | Gemini Nano (Chrome Prompt API) | desktop Chrome 148+ — not mobile browsers, Firefox or Safari |
| Web | Phi-4-mini (Edge Prompt API) | Microsoft Edge with the Prompt API flag on; some Edge Dev builds expose the API but cannot run the model |

Images work on Android, one per message, and only when asked for: pass `supportImage: true` to `getActiveModel` (`getActiveModel(maxTokens: 4096, supportImage: true)`); chats from `openChat` and sessions inherit it. An image sent to a model loaded without it throws `UnsupportedError`. Windows and web are text-only, and Apple is text-only on OS 26: `supportImage: true` there fails when `getActiveModel` creates the model, not mid-conversation — so do not build an image path there.

## Web

There is no script to add: the Prompt API is part of the browser.

- Chrome 148 and later — the Prompt API is available to ordinary web pages: no origin-trial token and no `chrome://flags` entry.
- Microsoft Edge — enable `edge://flags` → "Prompt API for on-device language model" and restart. Both browsers use `BuiltInAiModels.chromePromptApi`, which is what `forCurrentPlatform` returns on web: the spec names the API, and the browser picks the model.
- Sampling — on web, `topP` and `maxOutputTokens` are ignored (warned once); on web pages Chrome ignores `temperature` and `topK` too (they work in Chrome Extensions only) and logs a deprecation warning, so a `topK: 1` there is not greedy.

## Trade-offs

No choice of weights, no LoRA, and capabilities that vary by OS version. The right pick when zero download and zero disk matter more than choosing the model.

Core's optional calls (`flutter_edge_ai_builtin_ai` 0.6.0):

- `chat.lastTurnEnd` is `stopped` or `closed`, and null for a turn that ran to its end: the OS gives no reason, not even for a reply cut at `maxOutputTokens`.
- `chat.lastTurnMetrics` has `timeToFirstToken` only (from the start of the turn, waits for another session's turn included, messages added before it not), and is null on Windows and after a stopped, closed or failed turn.
- Cancelling a turn's stream stops the model too.
- `chat.contextTokens()` is the browser's count on web, null elsewhere.
- `chat.clone()` works on Android, iOS and macOS. After the first turn, clone before adding the next message: `flutter_local_ai`'s native host holds a queued message and exports no snapshot then, so with one queued it throws `UnsupportedError`, as on Windows and web.
- `thinkingTokenBudget`, `visualTokenBudget`, `repetitionPenalty`, `toolChoice` / `allowedTools` for one message and `Message.withVideo` throw `UnsupportedError`.

Tool calls go through the prompt on every platform. `responseFormat` is not
supported: `model.structuredOutputSupport.isSupported` is false and
`openSession` / `openChat(responseFormat: ...)` throw
`ResponseFormatUnsupportedException` on every platform. The platform-native tool
and structured APIs that `flutter_local_ai` exposes are reachable through
`BuiltInAiModel.localAiModel` / `BuiltInAiSession.localAiSession`
(`@experimental`).
