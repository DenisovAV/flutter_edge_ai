# flutter_edge_ai_builtin_ai

> **Renamed from [`flutter_gemma_builtin_ai`](https://pub.dev/packages/flutter_gemma_builtin_ai).** Same package, new name:
> swap the dependency and the `package:flutter_gemma_builtin_ai/` imports; nothing on the device
> changes. See the [migration guide](https://flutteredge.ai/docs/migration).

Built-in OS AI engine for [flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai): runs inference
against the **system/browser-provided** on-device model instead of a downloaded model file —
Gemini Nano via ML Kit GenAI (AICore) on Android, Apple Foundation Models on iOS/macOS, Windows AI
Foundry (Phi Silica) on Windows, and the browser's **Prompt API** on Web (Gemini Nano in Chrome,
Phi-4-mini in Edge). Opt-in
package: add it only if you want your app to use whatever model the platform already ships, with no
model file to download or bundle.

Because the platform owns the weights, there's nothing to fetch: installation just records which
built-in model you want to use, and `BuiltInAi.ensureReady()` makes sure the feature itself is
turned on (and downloaded, the first time it's used).

## Teach your AI assistant this package

```bash
dart run skills@ get --all
```

Installs the agent skills `flutter_edge_ai` bundles — this package depends on it, so they come with it. One of them, `flutter-edge-ai-builtin-ai`, covers availability, the user gesture the web arm needs, and falling back to a downloaded model.

## 0.3.0: the native layer moved out

Since **0.3.0** this package is a **thin adapter, not a Flutter plugin**. It declares no
`flutter: plugin:` block, ships no Kotlin/Swift/C++ and no pigeon — the OS backends now come from
[**`flutter_local_ai`**](https://pub.dev/packages/flutter_local_ai), which this package depends on
and maps onto flutter_edge_ai's `InferenceEngineProvider` / `InferenceModel` / `InferenceModelSession`
contracts.

**Your Dart code does not change.** `BuiltInAi`, `BuiltInAiEngine`, `BuiltInAiModels`,
`BuiltInAiAvailability`, `BuiltInAiUnavailableException` and `BuiltInAiHuggingFaceResolver` keep
their names, members and signatures; only the import moves with the rename, from
`package:flutter_gemma_builtin_ai/…` to `package:flutter_edge_ai_builtin_ai/…`. The rest is build-level:

- **`pub get` regenerates the plugin registrants and the `Podfile.lock`** — this package leaves
  them, `flutter_local_ai` enters. CI that runs a frozen `pod install --deployment` fails until the
  lockfile is re-committed.
- **The macOS deployment floor rises from 10.15 to 12.0** (`flutter_local_ai`'s podspec and
  `Package.swift`). A macOS 11 target fails in CocoaPods/SPM resolution with a message that names
  the pod, not this package — raise the Runner's deployment target to 12.0.
- **iOS no longer floors at 15.0 because of this package** (`flutter_local_ai` builds from 13.0),
  but core `flutter_edge_ai` still requires 15.0, so an app's effective floor is unchanged.
- **`package:flutter_gemma_builtin_ai/pigeon.g.dart` is gone** along with the channel it wrapped.
  It was generated plumbing; nothing in the documented API referenced it.
- **Windows is newly supported**, through `flutter_local_ai`'s Windows AI Foundry backend, and
  `BuiltInAiModels` gains `windowsAiFoundry`, `chromePromptApi`, `all` and `forCurrentPlatform`
  alongside the two specs it already had.

## Generation errors since 0.3.7

Since 0.3.7 (`flutter_local_ai` ^0.3.0; 0.4.1 requires ^0.4.0, 0.5.0 ^0.6.0), on Android, generation
failures can be caught as `LocalAiGenerationException` from `package:flutter_local_ai`; its `errorCode` and
`retryDelay` expose the metadata supplied by ML Kit GenAI. On Apple, recognized FoundationModels
generation failures use the same type and expose the native case through `errorCode`; other Apple
errors remain `PlatformException('ERROR')`. On Windows, one-shot `PROMPT_TOO_LONG` and
`GENERATION_BLOCKED` failures retain their codes, while the streaming path currently reports only
the message.

## Supported platforms & OS floors

Every row is a property of the running device, OS and build — not of the package. Probe it with
`BuiltInAi.availability()` before creating a model.

| Platform | Built-in model | Runtime API | Devices & requirements |
|----------|----------------|-------------|------------------------|
| Android | Gemini Nano | ML Kit GenAI / AICore (`genai-prompt` 1.0.0) | Devices on [Google's Prompt API device list](https://developers.google.com/ml-kit/genai#prompt-device). **`minSdk 26`** and **Kotlin 2.3.21** in your app (see [Android setup](#android-setup)). |
| iOS / macOS | Apple Foundation Models | FoundationModels framework | iPhone 15 Pro+, Apple Silicon Macs, Apple Intelligence enabled in **Settings → Apple Intelligence & Siri**. Inference needs **OS 26+** at runtime — below that the plugin reports `unavailableOsTooOld`, so you can still ship a fallback. The plugin itself builds from **iOS 13.0 / macOS 12.0**, so it links and runs on older OSes. |
| Windows | Phi Silica | Windows AI Foundry (Windows App SDK 2.0+) | Windows 11 25H2+ on Copilot+ class hardware (or a supported GPU), in a packaged app. The build resolves the App SDK projection itself; a build that could not reports `unavailableDeviceUnsupported`. See [Windows setup](#windows-setup). |
| Web | Gemini Nano (Chrome), Phi-4-mini (Edge) | **Prompt API** (`self.LanguageModel`) | Desktop Chrome / Chromium-Edge only (on ChromeOS, Chromebook Plus only) — **not** Chrome-Android/iOS, **not** Firefox/Safari. ~22 GB free disk + a GPU with >4 GB VRAM (or a CPU-only path with 16 GB RAM and 4+ cores). See [Web setup](#web-setup). |
| Linux | — | — | No OS built-in model. `availability()` reports `unavailableDeviceUnsupported`; fall back to a downloaded model. |

Vision (image input) requires **OS 27 plus an OS 27 SDK / Swift 6.4 compiler** on Apple platforms —
on OS 26 Apple Foundation Models is text-only, and that OS 27 branch is not device-verified yet.
Android Gemini Nano supports vision on every supported device. **Windows, Web and Apple on OS 26
are text-only**:
creating a model with `supportImage: true` there throws `LocalAiUnsupportedException` rather than
silently dropping the image.

## Quick start

Register the engine at startup, alongside any other engines your app uses:

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_builtin_ai/flutter_edge_ai_builtin_ai.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FlutterEdgeAi.initialize(
    inferenceEngines: const [BuiltInAiEngine()],
  );
  runApp(MyApp());
}
```

Install a built-in model. Built-in models have no file to download, so installation just records
the identity — pass `fileType: ModelFileType.builtIn` and use `.fromBundled(...)` with one of the
ready-made specs' `name`:

```dart
await FlutterEdgeAi.installModel(
  modelType: ModelType.general,
  fileType: ModelFileType.builtIn,
).fromBundled(BuiltInAiModels.geminiNano.name).install();
```

`BuiltInAiModels` carries `geminiNano`, `appleFoundationModels`, `windowsAiFoundry` and
`chromePromptApi` — plus `all`, and `forCurrentPlatform`, which is null on Linux and Fuchsia, where
there is no OS model to install:

```dart
final spec = BuiltInAiModels.forCurrentPlatform;
if (spec == null) {
  // No built-in model on this platform — install a downloaded one instead.
}
```

Each spec is a plain `InferenceModelSpec` whose source is an **identity token, not a file**: the
engine is selected by `fileType == ModelFileType.builtIn` alone, never by the name.

Before creating the model, make sure the OS feature is actually ready — this also drives the
Android on-device download the first time the feature is used. It can be a sizeable system
download, so ask the user first:

```dart
await BuiltInAi.ensureReady(
  onProgress: (percent) => print('Preparing built-in AI: $percent%'),
);
```

On web, call `ensureReady()` straight from a tap handler while the model still has to be
downloaded: outside a user gesture the browser refuses to start the download, and `ensureReady()`
throws a `BuiltInAiUnavailableException` with status `downloadable`
(`LocalAiUserActivationRequiredException`). The same call succeeds from a tap. Everywhere,
`ensureReady()` throws a `TimeoutException` once `timeout` (10 minutes by default) passes.

Then load and use the model exactly like any other flutter_edge_ai engine:

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096);
final session = await model.openSession();
await session.addQueryChunk(const Message(text: 'Hello!', isUser: true));
final response = await session.getResponse();
await session.close();
```

## Feature parity vs. downloaded-model engines

| Feature | Android (Gemini Nano) | iOS / macOS (Apple FM) | Windows (AI Foundry) | Web (Chrome Prompt API) |
|---------|------------------------|-------------------------|----------------------|--------------------------|
| Streaming responses | ✅ incremental | ✅ incremental | ⚠️ one final chunk | ✅ incremental |
| Vision (image input) | ✅ | ✅ OS 27 + OS 27 SDK (text-only on OS 26) | ❌ | ❌ |
| Audio and video input | ❌ | ❌ | ❌ | ❌ |
| Function calling | ✅ (prompt-based) | ✅ (prompt-based) | ✅ (prompt-based) | ✅ (prompt-based) |
| Thinking mode | ❌ | ❌ | ❌ | ❌ |
| `sizeInTokens` | ✅ native token count | ✅ on OS 26.4+, built with Xcode 26.4+ (estimate otherwise) | ❌ estimate | ✅ `measureContextUsage` |
| `maxOutputTokens` | ✅ | ✅ | ❌ ignored | ❌ ignored (warns once) |
| `topP` | ✅ (sampling mode) | ❌ ignored (top-k wins) | ✅ | ❌ ignored |
| `randomSeed` | ❌ ignored | ❌ ignored | ❌ ignored | ❌ ignored |
| LoRA weights | ❌ | ❌ | ❌ | ❌ |
| Concurrent sessions (`openSession`) | ✅ | ✅ | ✅ | ✅ |

`sizeInTokens` on Apple needs BOTH conditions. `SystemLanguageModel.tokenCount` is
`@available(iOS 26.4, macOS 26.4)`, so the declaration is absent from earlier SDKs —
a package built with Xcode 26.1 cannot call it at all, and one built with 26.4+ still
falls back when RUNNING on an older OS. Where no tokenizer is reachable — that case, and
Windows, which exposes none at all — the count is a `text.length / 4` estimate.

On Web, `sizeInTokens` needs an **open session** (the Prompt API measures usage against one) and
uses `measureContextUsage`, falling back to the legacy `measureInputUsage` on older Chrome builds.

Audio and video input, LoRA, and `loraPath` throw `UnsupportedError` — the OS models expose none of them.
`enableThinking` is accepted for API parity and ignored, with a one-time log warning.

An unset `temperature` or `topK` is sent as `0.8` or `1`, `flutter_local_ai`'s own defaults, so
the OS model decodes greedily unless you pass a `topK` above 1 — on Android, Apple and Windows; a
Chrome web page ignores both and samples with Chrome's own settings. Android and Windows
apply `topP` in sampling mode. `temperature: 0` is greedy whatever `topK` comes with it. A `temperature` or `topP` without
`topK`, an ignored `topP`, and any `randomSeed` are each reported once, in release builds too.

"Prompt-based" function calling means tool definitions are woven into the prompt (by core
`InferenceChat`) rather than using a native structured tool-calling API. Native tool declarations
are deliberately **not** forwarded to the OS runner: handing the same tools to both would run two
competing tool loops for one turn. Pass `supportsFunctionCalls: true` to `openChat` along with
the `tools`: it defaults to `false` here. Gemini Nano handles single-turn calls; multi-turn agent
chaining is not supported on Web (see `flutter_edge_ai_agent`).

### What a turn reports, and copying a chat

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

### Typed responses (`responseFormat`)

`openSession(responseFormat:)` and `openChat(responseFormat:)` are wired to `flutter_local_ai`'s
schema call on Apple Foundation Models (`GenerationSchema`), Chrome's Prompt API
(`responseConstraint`) and Windows AI Foundry (`GenerateStructuredJsonResponseAsync`). Each
platform is enabled only after a device run of
`example/integration_test/builtin_ai_structured_test.dart`. **None has had one yet**, so today
every platform refuses a format with a `ResponseFormatUnsupportedException` that says so; read
`model.structuredOutputSupport` or `model.refusalFor(format)` before opening. Android always
refuses one: ML Kit GenAI takes a schema only as a compile-time type.

Where it is enabled:
- The reply arrives as **one chunk** once it is complete (`StructuredDelivery.buffered`): there is
  no streamed structured call.
- The schema keywords enforced are `type`, `properties`, `required`, `items`, `minItems`,
  `maxItems` and `enum` (plus the annotations `description`, `title`, `examples`).
  `additionalProperties`, `const` and the numeric and length bounds are refused with their path.
- Also refused: an `enum` that is not all strings, a `null` type and an array without `items`
  (`flutter_local_ai` rejects them), and an `enum` with a non-`string` type (the model answers an
  enum with a string, which that type would reject). On Apple, an object with no properties is
  refused too (`ResponseFormat.jsonObject()` included), because its `GenerationSchema` can only
  produce `{}`.
- On Apple a format cannot be combined with `maxOutputTokens`: Apple caps the reply
  (`maximumResponseTokens`) without saying it did, and a capped reply may come back malformed, so
  such a turn could not be reported as cut short. Chrome and Windows apply no output cap.
  `refusalFor(format)` does not see `maxOutputTokens`: it can return null on Apple while
  `openSession(responseFormat: format, maxOutputTokens: …)` (or `openChat`) refuses the pair.
- Apple Foundation Models adds the schema to the prompt itself (`includeSchemaInPrompt` defaults to
  true); flutter_edge_ai adds nothing to the prompt.
- A stop and a close end the turn with an `IncompleteStructuredOutputException`
  (`TurnEnd.stopped`, `closed`) once the platform call has settled. A full context window fails the
  turn with the platform's own error (Apple `LocalAiGenerationException` with `contextSizeExceeded`
  or `exceededContextWindowSize`, Windows `PlatformException` `PROMPT_TOO_LONG`, Chrome the Prompt
  API's error); it is not reported as a refused input that left the session untouched, because
  Windows keeps the overflowing prompt in its transcript and FoundationModels does not document
  whether it does. Open a new session after one.
- On Windows a reply the platform reports as off-schema (`STRUCTURED_OUTPUT_INVALID`) reaches core's
  check, which raises `NonConformingStructuredOutputException` with its text.

### Reaching what flutter_edge_ai's interface has no slot for

Native tool calling from `flutter_local_ai` is available on Apple Foundation Models and
experimental on compatible Android Gemini Nano 4 devices in on-device-only sessions. It is
separate from `InferenceChat`'s prompt-based tool loop: the adapter never passes tools to the
native session, so a native tool session is a separate conversation with its own history.

Gate on `LocalAi.capabilities()`, not `Platform.isX`, and check `supportsToolCalling` and
`supportsStructuredOutput` independently. Android can support native tool calls without
supporting schema-constrained output. Open a native session with tool declarations through
`BuiltInAiModel.localAiModel` when tool calling is available. App-owned native sessions count
toward the model's `maxConcurrentSessions` and close when core closes the model.

For a session your app opens via `localAiModel.openSession(...)`, `session.features()` reports
whether prewarming, snapshot export/restore, and summary-based compaction are available. Do not
restore or compact a session managed by `InferenceChat`: the native transcript changes without
updating the chat's history or `contextWindow`. The adapter always creates on-device-only models.

Both native accessors are **`@experimental`** and return `flutter_local_ai` types that may change
with a future breaking release of that package.

## Android setup

`flutter_local_ai` declares **`minSdk 26`** (the ML Kit GenAI / AICore floor) — raise your app's
`android/app/build.gradle(.kts)` `minSdk` to 26 or the manifest merger fails with a
`uses-sdk:minSdkVersion` conflict. Use **Kotlin 2.3.21**, the Kotlin Gradle Plugin that
`flutter_local_ai` puts on its buildscript classpath (the ML Kit Prompt API 1.0.0 artifact itself
carries Kotlin 2.0 metadata), and the current `compilerOptions` DSL:

```kotlin
kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11)
    }
}
```

`flutter_local_ai` 0.5.0 and later bring in `firebase-ai` and `firebase-ai-ondevice` on Android.
They add network permissions and Firebase's initialization provider to the app manifest. The
adapter does not use either Firebase inference route.

Let the Prompt API resolve its own common and coroutine dependencies rather than pinning older
versions. Since 0.2.0, `flutter_local_ai` no longer applies the Kotlin Gradle Plugin itself (Flutter
3.44+ does), but it still puts KGP 2.3.21 on its buildscript classpath. On AGP 9,
`android.builtInKotlin=true` fails for any app with a plugin that still applies KGP itself, which is
nearly every app today (`shared_preferences`, `background_downloader`): keep
`android.builtInKotlin=false`, which is what Flutter's migrator writes.

## Windows setup

Nothing to configure to *build*: `flutter build windows` resolves the Windows App SDK's C++/WinRT
projection itself — from the local NuGet cache, or downloaded from nuget.org into the build tree —
through `flutter_local_ai`. When it cannot (no network and no cache) the build prints a
`flutter_local_ai:` warning and the app reports `unavailableDeviceUnsupported`, so it still compiles
and your fallback runs. The environment variables `FLUTTER_LOCAL_AI_WINDOWS_AI` (`AUTO` by default,
`ON`, `OFF`) and `FLUTTER_LOCAL_AI_NUGET_DOWNLOAD=OFF` steer it; see
[`flutter_local_ai`'s Windows setup](https://pub.dev/packages/flutter_local_ai).

Running needs Windows 11 25H2+ on a Copilot+ PC (or a supported GPU) and a packaged app — see
[Microsoft's setup guide](https://learn.microsoft.com/en-us/windows/ai/apis/get-started). The
package needs identity and the `systemAIModels` capability; an unpackaged run (a plain
`flutter run`) cannot reach Windows AI and reports `unavailableOther`. This path still needs Windows
device validation.

## Web setup

Unlike `flutter_edge_ai_litertlm`'s web arm, there is **no CDN `<script>` tag to add to
`web/index.html`** — the Chrome Prompt API is a bare global (`self.LanguageModel`) the browser
itself exposes; there is nothing to load.

- **Chrome**: since **Chrome 148** the Prompt API is available to ordinary web pages — no
  origin-trial token and no `chrome://flags` entry.
- **Microsoft Edge**: open `edge://flags`, enable **Prompt API for on-device language model** and
  restart. The model is Phi-4-mini, not Gemini Nano; it downloads on first use. Verified on stable
  Edge 151 on macOS; Edge Dev 154–155 exposes the API but cannot run the model.

`BuiltInAi.availability()` reports `unavailableDeviceUnsupported` on any browser/version where the
feature isn't on — always probe before creating a model rather than assuming it's available.

On web pages Chrome ignores the numeric sampling parameters (`temperature`, `topK`) and logs a
deprecation warning: they work in Chrome Extensions only, and a page's session samples with
Chrome's own settings. Its `tools`
option is behind an experimental flag and does not route reliably, so tool declarations are never
handed to it natively.

## Troubleshooting

`BuiltInAi.availability()` / `BuiltInAi.ensureReady()` report a `BuiltInAiAvailability` status
(surfaced via `BuiltInAiUnavailableException.status` when `ensureReady()` fails). The enum is shared
across every platform, and no platform but Windows AI Foundry produces all seven values: ML Kit
has no "too old" or "switched off" state, Apple never says `downloadable` (the OS fetches its own
assets, so a model that isn't ready reports `downloading`), and Chrome reports four states with no
reason attached.

| Status | Meaning | User-facing remedy | Web notes |
|--------|---------|---------------------|-----------|
| `available` | Ready to use now. | — | — |
| `downloadable` | Feature exists but isn't downloaded yet. | Call `BuiltInAi.ensureReady()` — it triggers the download and reports progress via `onProgress`. | On Web, call it from a user gesture; it reports a *real* percentage from the browser's `downloadprogress` event. |
| `downloading` | A download is already in progress. | Call `BuiltInAi.ensureReady()` and wait; it polls until ready or the `timeout` elapses. | Same on Web. |
| `unavailableDeviceUnsupported` | This device/browser doesn't have AICore (Android), Apple Intelligence hardware (Apple), a configured App SDK (Windows), or the Prompt API (Web) — and always on Linux, which has no OS model. | Fall back to a bundled model — the device can't run the built-in one. | Also returned when `'LanguageModel' in self` is `false` — wrong browser, wrong platform, Chrome before 148, or Edge without its flag (see [Web setup](#web-setup)). |
| `unavailableOsTooOld` | The OS version is below what the built-in model requires. | Prompt the user to update the OS, or fall back to a bundled model. | Never returned on Web. |
| `unavailableDisabled` | The feature exists but is turned off. | Ask the user to enable it: Apple Intelligence in **Settings → Apple Intelligence & Siri** (iOS/macOS), or the Windows AI feature in Windows Settings. | Only Apple and Windows report it. ML Kit has no "switched off" state, so Android folds this into `unavailableOther`; Chrome folds it into `unavailableDeviceUnsupported`/`unavailableOther`. |
| `unavailableOther` | Unclassified failure — including a probe that timed out, and an unpackaged Windows app. | Fall back to a bundled model; check device/console logs for detail. | Chrome's `'unavailable'` maps here — the browser doesn't report *why* (disk floor, VRAM). |

`availability()` never throws and never hangs — a probe that doesn't return within
`BuiltInAi.debugProbeTimeout` resolves to `unavailableOther`. `ensureReady()` throws
`BuiltInAiUnavailableException` immediately for every `unavailable*` status (no download is
attempted); it only drives a download from `downloadable`/`downloading`.

`FlutterEdgeAi.getActiveModel(...)` throws the same exception when the OS model isn't
`available` — readiness is a precondition of model creation, not something it waits out.
