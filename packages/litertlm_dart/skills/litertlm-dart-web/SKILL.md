---
name: litertlm-dart-web
description: Use when running litertlm_dart in a browser (Flutter web, dart2js or dart2wasm) over @litert-lm/core — the window.litertLm script in web/index.html, Gemma 4's GPU export, a model URL instead of a path, WebGPU, images and audio on the web, EmbeddingGemma 2 on the web, or browser tests with dart test -p chrome. Also use when the page says window.litertLm is not set, the first send fails with "Environment was not initialized during streaming", a blob URL over 2 GB fails, a conversation refuses sends after a stop, ContextFullException repeats on the web, an embedding engine refuses Backend.cpu or cacheDir, or a native-only call throws UnsupportedError in the browser.
---

# litertlm_dart on the web

The same `Engine`, `Conversation` and `EmbeddingEngine` run in a browser over `@litert-lm/core` 0.21.0, which the page loads itself. The API is in litertlm-dart-inference; this skill is what differs.

## Rules

1. Import `package:litertlm_dart/litertlm_dart.dart` only.
2. Load exactly `@litert-lm/core` 0.21.0 in `web/index.html` and hand the whole module over once as `window.litertLm`.
3. Leave `backend` unset (defaults to `Backend.gpu()` on the web) or pass `backend: Backend.gpu()` to `EngineConfig` and `EmbeddingEngineConfig`. Passing `Backend.cpu()` fails Gemma 4's GPU export at the first send, and is refused outright for embeddings.
4. `modelPath` is a URL the page can fetch (`blob:`, `https:`), never a file path.
5. For Gemma 4 E2B use its GPU export `gemma-4-E2B-it-gpu.litertlm` of 2026-11-11 (2.34 GB). Pass an `https:` URL the page can fetch: a `blob:` URL of more than 2 GB fails in Chrome.
6. Media goes as bytes (`Content.imageBytes`, `Content.audioBytes`); a file path is refused.

## The page

```html
<script type="module">
window.litertLmReady = (async () => {
  const m = await import('https://cdn.jsdelivr.net/npm/@litert-lm/core@0.21.0/+esm');
  window.litertLm = m;
  return m;
})();
</script>
```

Each member the package calls (`Engine`, `EmbeddingEngine`, `Backend`) is read from that module when it is called. A page without `window.litertLm` is refused quoting the line to add — a `StateError` from `Engine.create`, an `EmbedderLoadException` from `EmbeddingEngine.create`; a module without a member this release calls is refused naming it. A self-hosted or bundled runtime (`import * as m from '@litert-lm/core';` in the app's own module) is handed over with the same lines. Another version, when the page fetched it by a versioned URL, is reported once with `print`.

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final engine = await Engine.create(
  EngineConfig(modelPath: url, backend: const Backend.gpu()),
);
final conversation = await engine.createConversation();
final reply = await conversation.sendMessage(Message.user('Hello!'));
print(reply.text);
```

## What differs from native

- **A stop mid-reply is a rebuild.** On `@litert-lm/core` 0.21.0 any `cancel()` marks the underlying conversation cancelled permanently (so it refuses every later send, history read, token count and clone), and the next message goes to a new conversation built from the preface and the exchanges recorded so far (a stopped reply kept as natively). A turn the runtime fails is rebuilt without the failed message. A history holding a part it cannot replay ends the conversation with a `TurnFailedException` that says to open a new one. In a browser without WebAssembly JSPI (Chrome before 137, Firefox before 153, Safari before 27) a stop mid-reply makes the page unusable for LiteRT-LM until it is reloaded.
- **A message that does not fit** fails with `ContextFullException` and is left out; the next, shorter one is answered. When the history alone fills the window, every later turn fails the same way: start a new conversation. A reply that fills the window ends normally, so the turn after it is the one refused.
- **A stuck stop.** A stopped generation that does not end within 30 s makes the page unusable for LiteRT-LM: that turn, `close()` and every later call fail and say so. Reload the page.
- **Tool results go as user text**: `Tool <name> returned: <JSON>`, one per line, in one user message. `Tool.execute` and the manual loop work as natively; `ToolChoice` other than `ToolChoice.auto` is refused.
- **Per conversation only:** `extraContext`. A per-message `maxOutputTokens` is refused; use `ConversationConfig.maxOutputTokens`. `@litert-lm/core` 0.21.0 accepts `thinkingConfig` (`enableThinking` and `thinkingTokenBudget`) on both `ConversationConfig` and per-message `sendMessage`/`sendMessageStream`, though on Gemma 4 enabling thinking mid-conversation after Turn 0 prefilled without `<|think|>` does not turn thinking on (matching native).
- **The sampler** of the model file cannot be read: without a `samplerConfig` a conversation samples with 0.8 / 40 / 0.95 / seed 1. Each conversation and each `Session` gets its own sampler, as natively (measured on WebGPU only).
- **Images and audio** need a `visionBackend` and an `audioBackend`. `maxNumImages` counts the images of the whole conversation (unset: 1 with a vision encoder); an image past it is refused before it is sent. `EngineConfig.visualTokenBudget` needs a `visionBackend` (else an `ArgumentError`) and is not checked against the bundle (unset: 280); `ConversationConfig.visualTokenBudget` is refused.
- **The context window** (`maxNumTokens`) is passed as given (unset: the bundle's, 8192 for the GPU export). No 1024 floor, no float32 rule.
- **Sessions** (`Engine.createSession`) take text only, decode whole replies and do not stream.
- **Response formats** are a `ConstraintUnsupportedException` at `createConversation`.
- **Refused** (`UnsupportedError` or `ArgumentError`): the NPU, `cacheDir`, `activationDataType`, speculative decoding, `chatTemplate`, `enableToolCallStreaming`, `renderMessageIntoString`, `renderPrefaceIntoString`, `loraRank`, `audioLoraRank`, repetition penalties, no-repeat n-grams, suppressed tokens, LoRA, `selectedSignatures`, `tokenize`/`detokenize`, `scoreTargets`, `benchmark()`, `Conversation.getBenchmarkInfo()`, `readBundleInfo`, `readBundleGenericData`, `ModelSync`, `Content.videoFrames`.

## Embeddings on the web

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final embedder = await EmbeddingEngine.create(
  EmbeddingEngineConfig(
    modelPath: url,
    backend: const Backend.gpu(), // WebGPU only
    visionBackend: const Backend.gpu(), // takes images
  ),
);
final vector = await embedder.computeEmbedding([
  Content.text('task: search result | query: red apples'),
]);
await embedder.close();
```

- The worker-isolate rule of litertlm-dart-embeddings does not apply: on the web the engine runs in the page's `@litert-lm/core` module.
- WebGPU only: a page without WebGPU is refused before anything loads. `Backend.cpu` loads the bundles but too slowly to use (110–225 s, then 9–12 s per short text, measured on 0.20.0), so it is refused.
- `cacheDir` and `requireWeightCache` are refused (the web keeps no weight cache), and so is `activationDataType`.
- Images on the 270m and audio on the 270m or the 440m are refused from the bundle's header. The vision tower runs on the text tower's backend; the audio tower on `Backend.gpu()` or `Backend.cpu()`.
- A request's `visionTokensPerImage` can only be the engine's own, unless `EmbeddingEngineConfig.minVisionTokensPerImage` is set.
- An LLM and an embedder share the page's WebAssembly module (4 GB) and WebGPU device: their calls take turns and their memory adds up.

## Tests

litertlm_dart's own browser suites run with `dart test -p chrome` (and `-c dart2wasm`) over a stub runtime, not a model.
