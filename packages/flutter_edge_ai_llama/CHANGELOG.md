# Changelog

## 0.7.0

- Update llamadart to ^0.35.0 (companion 0.35.0, llama.cpp v1.2.0-2, Web bridge v0.1.114).
- Experimental Hexagon NPU chat on Android arm64 (`hexagonAssetsDir`).

## 0.6.0

- Chats report `lastTurnEnd`, `lastTurnMetrics` and `contextTokens()`; needs core 2.9.4.
- `chat.clone()` copies a GGUF chat.
- `toolChoice` and `allowedTools` for one message.
- `thinkingTokenBudget` and `repetitionPenalty` per chat or session.

## 0.5.0

- Experimental text-to-image through llamadart's image runtime: `LlamaImageGeneratorProvider` (#866).

## 0.4.0

- EmbeddingGemma 2 GGUF text embeddings on the web, on CPU and WebGPU, with exact overflow counts.
- Update llamadart to ^0.30.0 (Apple companion 0.30.0, native llama.cpp v1.1.1-5).

## 0.3.0

- Update llamadart to ^0.29.0 (Apple companion 0.29.0, Web bridge v0.1.103); tool-call and chat-template behaviour follows it.
- `ToolChoice.none` sends no tools until the history has tool turns; K2 Horizon and Muse Spark refuse string `enum`/`const`/`pattern`/length constraints.

## 0.2.2
- A replayed tool call keeps the model's narration before it; needs core 2.9.2 and Flutter 3.47.

## 0.2.1
- Core owns the close of models and sessions: implements `closeModel`/`closeSession`; needs core 2.9.0.

## 0.2.0

- Update llamadart to ^0.20.1 with compatible Apple and Web runtimes.
- README links the full documentation; the showcase link is in the core README only.

## 0.1.0

- `responseFormat` on `openSession`/`openChat`, enforced by llamadart's grammar (#195).
- Require `flutter_edge_ai` ^2.6.0.

## 0.0.6

- Update llamadart to 0.17.5 with matching Apple and Web runtimes (#764).
- Require `flutter_edge_ai` >=2.5.0 <2.6.0.

## 0.0.5

- Docs: on the web, load `cache_api.js` inside the `<head>` of `web/index.html` (#728).

## 0.0.4

- Docs: LiteRT-LM keeps Swift Package Manager on from litertlm 1.19.0 (#689).

## 0.0.3

- Add native EmbeddingGemma 2 GGUF text embeddings; requires core 2.5.0 and llamadart 0.15.1.

## 0.0.2
- Upgrade llamadart to 0.15.0 with matching Apple and Web runtimes.

## 0.0.1

- Add llama.cpp-powered GGUF inference through llamadart.
