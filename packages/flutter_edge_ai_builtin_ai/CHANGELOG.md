## 0.6.0
- Chats report a stopped or closed turn and the time to the first text; needs core 2.9.4.
- Web: `chat.contextTokens()` is the browser's own count.
- `chat.clone()` on Android, iOS and macOS.
- A video message is refused before anything is sent.
- Cancelling a turn's stream stops the model too, not only the stream.
- Needs Flutter 3.47.

## 0.5.0
- Require `flutter_local_ai` ^0.6.0 and recognize Android `topP` support.

## 0.4.4
- Core owns the close of models and sessions: implements `closeModel`/`closeSession`; needs core 2.9.0.
- **Breaking:** `BuiltInAiModel` and `BuiltInAiSession` are `base` classes: extend them, do not implement them.
- A refused image or audio message leaves the chat unchanged (`validateMessage`); needs core 2.9.0.
- On the web, a chat's context window start is unknown after a context overflow (#950); needs core 2.9.0.

## 0.4.3
- `BuiltInAiHuggingFaceResolver` declares the `inference` role.

## 0.4.2
- Require `flutter_edge_ai` >=2.6.0 <2.7.0.

## 0.4.1
- Require `flutter_local_ai` ^0.4.0: no launch crash on Apple OS older than 26.

## 0.4.0
- Sessions open through core's `openEngineSession`; `openChat` takes the model's own type and image support.
- `responseFormat` wired to Apple, Chrome and Windows schemas; each refused until its device run.
- `getResponse`/`getResponseAsync` on a closed session fail asynchronously instead of throwing.
- Require `flutter_edge_ai` ^2.6.0.

## 0.3.8
- Require `flutter_edge_ai` >=2.3.0 <2.6.0.

## 0.3.7
- Require `flutter_local_ai` ^0.3.0; generation failures expose `PlatformException` details.

## 0.3.6
- README: Chrome 148 and later need no origin trial; sampling defaults per platform.

## 0.3.5
- Require `flutter_edge_ai` ^2.3.0 (imports its engine library).

## 0.3.4
- `close()` sets `isClosed` at once and releases the OS model before its listeners fire.
- Require `flutter_edge_ai` ^2.2.1.

## 0.3.3
- Sampling parameters are nullable; unset ones keep `temperature: 0.8, topK: 1` (#572).
- Require `flutter_edge_ai` ^2.2.0.

## 0.3.2
- **Breaking:** `createChat(isThinking:)` is `enableThinking`; require `flutter_edge_ai` ^2.1.0.

## 0.3.1
- Require `flutter_edge_ai` 2.x.

## 0.3.0
- Renamed from `flutter_gemma_builtin_ai`.
- **Breaking:** a pure-Dart adapter over `flutter_local_ai` ^0.2.1; the `BuiltInAi*` API is unchanged.
- **Breaking:** no longer a plugin; re-lock `Podfile.lock`, and macOS apps need a 12.0 target.
- **Breaking:** requires Flutter 3.44 / Dart 3.12; `pigeon.g.dart` is gone.
- Windows support through Windows AI Foundry (Phi Silica).
- `supportImage: true` where there is no vision fails at model creation.
- `localAiModel` / `localAiSession` expose native tools and structured output (`@experimental`).

## 0.2.2
- Windows/Linux: `availability()` reports `unavailableDeviceUnsupported` instead of throwing.

## 0.2.1
- Add `BuiltInAiHuggingFaceResolver` (auto-registered from `BuiltInAiEngine`) so `resolveHuggingFace` reports that built-in OS models have no Hugging Face file (#454).
- fix: iOS/macOS builds failed on Xcode below 26.4 — `SystemLanguageModel.tokenCount` is absent from those SDKs and `#available` cannot gate a missing declaration (#460).

## 0.2.0
- Web support: Gemini Nano via the Chrome Prompt API (desktop Chrome/Edge).

## 0.1.1
- Android plugin no longer applies KGP — Flutter's Gradle plugin does (#440).
- iOS floor lowered to 15.0 — every Foundation Models call is `#available`-guarded (#441).

## 0.1.0
- Initial release: Gemini Nano (Android) + Apple Foundation Models (iOS/macOS) engine
