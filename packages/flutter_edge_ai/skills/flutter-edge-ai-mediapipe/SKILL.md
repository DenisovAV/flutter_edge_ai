---
name: flutter-edge-ai-mediapipe
description: Use when running .task or .bin models (MediaPipe GenAI, ModelFileType.task or ModelFileType.binary) with flutter_edge_ai_mediapipe on Android, iOS or web, or image embeddings with MediaPipeEmbeddingBackend (Google's Image Embedder, MediaPipeEmbedders). Also use when CocoaPods rejects the iOS platform version, images are ignored in a MediaPipe chat, maxOutputTokens has no effect, or an iOS app is terminated while loading a .task model on the GPU. The .task LLM engine has no macOS, Windows or Linux support — use a .litertlm model there (flutter-edge-ai-inference); the image embedder runs on macOS 15+ (Apple silicon) but not on Windows or Linux.
---

# The MediaPipe engine

## Rules

1. Depend on `flutter_edge_ai` and `flutter_edge_ai_mediapipe`, and import both. The engine package does not re-export core.
2. Declare `fileType: ModelFileType.task` for `.task` files and `ModelFileType.binary` for `.bin` files.
3. An app that includes this package needs iOS 16.0, Android `minSdk` 28 and Flutter 3.47.5 (2.0.0).
4. The `.task` LLM engine has no desktop support. The image embedder runs on macOS 15.0+ on Apple silicon only; Linux and Windows are not run. The build hook refuses Intel macOS and the Intel iOS simulator, and the Android x86_64 emulator is not a host of the embedder.
5. `maxTokens` is the real context limit — small values are not raised as they are on `.litertlm`. `maxOutputTokens` is ignored; stop generation with `session.stopGeneration()`.
6. On Android and iOS, `openChat` inherits the model's audio support but **not** its image support — on Android pass `supportImage: true` to the chat as well, or the image is dropped. On iOS a `.task` model takes no images: opening a chat or session with `supportImage: true` fails, so use a `.litertlm` model (flutter-edge-ai-inference).
7. Upstream MediaPipe LLM Inference is maintenance-only; prefer a `.litertlm` model (flutter-edge-ai-inference) for new work.
8. On iOS, do not load a `.task` model with `PreferredBackend.gpu`: Gemma 3 1B reaches the app's memory limit while loading and iOS kills the app with no crash report. Use `.litertlm`, or `PreferredBackend.cpu`.

## Setup

```sh
flutter pub add flutter_edge_ai flutter_edge_ai_mediapipe
```

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';

await FlutterEdgeAi.initialize(inferenceEngines: [MediaPipeEngine()]);

await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.task,
).fromNetwork(url).install();

final InferenceModel model = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
```

Sessions, chats, streaming and the common traps work as in the flutter-edge-ai-inference skill — except that on web the `openSession` / `openChat` sessions (its concurrent-conversation pattern) share the one loaded model (MediaPipe's JS LlmInference object): their turns run one at a time (a turn waits for the other sessions' turns as long as they run, unless they are stopped), each resends that session's whole conversation, and the sampling and LoRA are the ones the first session loaded the model with (a later session that asks for others gets a one-time printed warning).

Response formats are the exception: MediaPipe does not enforce them on mobile
or Web. `model.structuredOutputSupport` is `none`, `refusalFor(format)` returns a
`ResponseFormatUnsupportedException`, and
`openSession` / `openChat(responseFormat: format)` throw it before opening the
MediaPipe session.

Core's optional calls on MediaPipe (`flutter_edge_ai_mediapipe` 1.4.0):

- `chat.lastTurnMetrics` has `timeToFirstToken` only: from the start of the turn to its first text, with any wait for another session's turn on the same model and without the input added before the turn, except on iOS, which processes that input inside the turn; on Android a chat's token count before the turn is not in it. It is null after a stopped, closed or failed turn; `chat.contextTokens()` is null.
- `chat.lastTurnEnd` is set for a stopped or closed turn and, on Android and iOS, for an input that did not fit (`contextLimit`); it is null for a reply that ran to its end.
- `chat.clone()`: web only; on Android and iOS `UnsupportedError`.
- `repetitionPenalty`, `thinkingTokenBudget`, `visualTokenBudget`, `Message.withVideo`, `toolChoice` / `allowedTools` for one message: `UnsupportedError`.

## iOS

`ios/Podfile`, declared once:

```ruby
platform :ios, '16.0'
use_frameworks! :linkage => :static
```

With Swift Package Manager, also set **iOS Deployment Target** to 16.0 on the Runner target in Xcode. This package ships no Swift package manifest, so the app gets an `ios/Podfile` either way.

Core and the other engines build from iOS 15.0, except `flutter_edge_ai_onnx` (15.1) and `flutter_edge_ai_llama` (16.4). If the app does not use `.task` models, leave this package out and stay on 15.

Large models also need **Extended Virtual Addressing**, **Increased Memory Limit** and **Increased Debugging Memory Limit**, added in Xcode under **Signing & Capabilities**, or the app is killed for memory.

Run `.task` models on `PreferredBackend.cpu` on iOS: on the GPU even Gemma 3 1B is killed for memory while loading, with the entitlements present.

## Images and audio

```dart
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 4096, supportImage: true);
final chat = await model.openChat(supportImage: true);
try {
  await chat.addQueryChunk(
    Message(text: 'Describe this image.', isUser: true, imageBytes: bytes),
  );
  final response = await chat.generateChatResponse();
} finally {
  await chat.close();
}
```

Images work on Android and web. On iOS opening the chat with `supportImage: true` fails with `No registered object with name: LlmVisionInferenceCalculator`; use a `.litertlm` model there. On Android a chat without `supportImage: true` drops the image and the model answers the text alone. On web the chat follows the model: an image sent to a model loaded without `supportImage: true` throws `ArgumentError`.

Audio input works on Android and iOS only with a `.task` that carries an audio encoder. The Gemma 3n `.task` files do not, so for audio use a `.litertlm` model (flutter-edge-ai-inference).

## Image embeddings

```dart
await FlutterEdgeAi.initialize(
  embeddingBackends: [
    MediaPipeEmbeddingBackend(usageLogging: GoogleUsageLogging.acknowledged),
  ],
);
await FlutterEdgeAi.installEmbedder()
    .fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)
    .install();
final embedder = await FlutterEdgeAi.getActiveEmbedder(supportImage: true);
final vector = await embedder.embed(
  EmbeddingInput.image(bytes), // JPEG or PNG bytes
  taskType: TaskType.sentenceSimilarity,
);
```

The embedder is images only (JPEG, PNG), CPU only (`preferredBackend: gpu` throws `EmbeddingLoadException`) and claims only the catalog's models. `GoogleUsageLogging.acknowledged` is required: Google's task code may send usage logs. Hosts: Android arm64 (`minSdk` 28), iOS arm64, macOS 15.0+ Apple silicon, web. On web it needs no `<script>`; `@mediapipe/tasks-vision` is pinned by `mediapipe_core`, self-host by setting the web runtime's base URL (MediaPipeWebRuntime.baseUrl, exported by mediapipe_vision) before the first task, and a CSP must allow its origin and `odml.pa.googleapis.com`. The `mediapipe_vision` `tasks` user define needs no change for `image_embedder`.

## Bounding output

```dart
final session = await model.openSession();
await session.addQueryChunk(Message(text: prompt, isUser: true));
final reply = StringBuffer();
var produced = 0;
await for (final token in session.getResponseAsync()) {
  reply.write(token);
  if (++produced >= 200) {
    await session.stopGeneration();
    break;
  }
}
await session.close();
```

## Web

Load a web build of the model — the `-web.task` file, e.g. `gemma3-1b-it-int4-web.task` rather than `gemma3-1b-it-int4.task`. Mobile `.task` files generally do not run on web, so install a separate URL there.

Add to `web/index.html` `<head>`, before Flutter boots:

```html
<script type="module">
import { FilesetResolver, LlmInference } from 'https://cdn.jsdelivr.net/npm/@mediapipe/tasks-genai@0.10.30';
window.FilesetResolver = FilesetResolver;
window.LlmInference = LlmInference;
</script>
<script src="cache_api.js"></script>
<script src="opfs_helper.js"></script>
```

Pin the version — an unpinned import takes whatever was published last. Copy `cache_api.js` and `opfs_helper.js` from the `flutter_edge_ai` package's `web/` directory into the app's `web/`; find it with `grep -A1 '"name": "flutter_edge_ai"' .dart_tool/package_config.json`.

Web is GPU-only. Models over about 2 GB need OPFS streaming storage:

```dart
await FlutterEdgeAi.initialize(
  webStorageMode: WebStorageMode.streaming,
  inferenceEngines: [MediaPipeEngine()],
);
```

## Android

Text inference runs on `arm64-v8a`, `x86_64` and `armeabi-v7a`. The release build needs `<uses-permission android:name="android.permission.INTERNET"/>` in `android/app/src/main/AndroidManifest.xml` to download a model — Flutter's template declares it only for debug and profile builds.
