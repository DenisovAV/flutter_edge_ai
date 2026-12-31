## 0.12.0
- Native: image and audio input for ORT-GenAI lfm2_vl (images) and gemma4 folders (#1097).
- Native: speech-to-text for Whisper ORT-GenAI folders (`OnnxSttBackend`); needs flutter_edge_ai 2.9.7.

## 0.11.2
- macOS: apps build again with code signing on; ONNX Runtime's signature is replaced (#1062).

## 0.11.1
- Errors and docs no longer suggest MediaPipe `.task` inference, removed in flutter_edge_ai_mediapipe 2.0.0.

## 0.11.0
- Chats report their exact turn end, metrics and context tokens; needs core 2.9.4.
- `repetitionPenalty` on `openSession`/`openChat`, native and web.
- Web: `chat.clone()`, and a turn cut at `maxOutputTokens` ends `outputLimit`.
- `tokensPerSecond` no longer counts the first token, which its time excludes.
- Native: later turns keep the previous reply's end marker and no longer repeat the template's opening.
- A video message is refused before it is queued.
- An Android library with an invalid program header offset fails the build by name.
- Build hook retries downloads on HTTP 429, 5xx and network errors.

## 0.10.3
- A replayed chat history is sent by role, with the call's narration; needs core 2.9.2 and Flutter 3.47.
- Web: Gemma 3 no longer throws on a replayed reply.

## 0.10.2
- Core owns the close of models and sessions: implements `closeModel`/`closeSession`; needs core 2.9.0.
- **Breaking:** `OnnxInferenceModel` and `OnnxSession` are `base` classes: extend them, do not implement them.
- WebGPU on macOS, off on Android (Adreno 750 crash, Mali-G715 3.5x slower); LiteRT-LM's backend order (#945).
- **Breaking for `GenAiClient` implementers:** backend fallback and an honest `activeBackend` (#945).
- `loraPath` loads ORT-GenAI `.onnx_adapter` LoRA adapters per session on native hosts (#944).
- A local `native/onnx_genai/prebuilt/` override added after the first build is now used.
- A local prebuilt override missing a library fails the build.
- Android arm64's ORT-GenAI is built with guidance; response formats stay refused there (#859).
- A refused image or audio message leaves the chat unchanged (`validateMessage`); needs core 2.9.0.
- `OnnxEmbeddingBackend` declines an `.onnx` embedder without a tokenizer file.

## 0.10.1
- Response formats on Linux x64 (#858).

## 0.10.0
- `OnnxHuggingFaceResolver` declares the `inference` role.
- Bundle ORT-GenAI 0.20.0 and ONNX Runtime 1.32.0 (iOS: 1.30.0, needs iOS 15.1); telemetry off (#810).
- Response formats on Windows x64.

## 0.9.3
- Download ONNX Runtime and ORT-GenAI from this repository's mirror while Microsoft's releases are gone.

## 0.9.2
- Require `flutter_edge_ai` >=2.6.0 <2.7.0.

## 0.9.1
- Web: closing a model releases its Transformers.js pipeline (#800).

## 0.9.0
- `responseFormat` uses ORT-GenAI guidance on macOS arm64 (#195).
- Web `openSession`/`openChat` are independent; cancelling a stream is turn-scoped (#703).
- Require `flutter_edge_ai` ^2.6.0.

## 0.8.0
- Native `openSession` / `openChat` open independent sessions, capped at 2 on phones; **breaking** for `GenAiClient` implementers (#703).
- Bundle ORT-GenAI 0.17.0 (was 0.14.0) on every host, with its telemetry switched off (#704).
- Require `flutter_edge_ai` >=2.3.0 <2.6.0.

## 0.6.0
- Windows ARM64: bundle ORT and ORT-GenAI archives for both engines (#326).
- A closed GenAI client fails through the returned Future (#718).

## 0.5.10
- README: what `activeBackend` reports, natively and on the web.

## 0.5.9
- README: which part of genai_config.json the engine reads.

## 0.5.8
- **Breaking:** require `flutter_edge_ai` ^2.3.0; `OnnxEmbeddingForwardPass` is now `OnnxEmbeddingPass`.

## 0.5.7
- `close()` sets `isClosed` at once; a second call waits for the teardown.
- Require `flutter_edge_ai` ^2.2.1.

## 0.5.6
- Sampling values reach ORT-GenAI and Transformers.js; web no longer forces greedy (#572).
- Require `flutter_edge_ai` ^2.2.0.

## 0.5.5
- Closing an ONNX text model mid-generation no longer leaks its native model.

## 0.5.4
- ONNX embedder no longer leaks its session when loading fails.

## 0.5.3
- Allow `code_assets` 2.x, which other native plugins now require (#603).

## 0.5.2
- Require `flutter_edge_ai` 2.x.

## 0.5.1
- Renamed from `flutter_gemma_onnx`.
- Fix web text generation failing with `NoSuchMethodError` on every call.
- Web setup pins `onnxruntime-web` 1.30.0 and Transformers.js 4.3.0.

## 0.5.0
- Native inference `activeBackend` reports null instead of echoing the requested backend.

## 0.4.0
- No longer depends on `flutter_gemma_embeddings`; asks core for a tokenizer, so register `embeddingTokenizers:`.

## 0.3.3
- Prefer `pooler_output` over `last_hidden_state`; re-index corpora from any graph exposing both.
- Refuse a SigLIP2 `tokenizer.json` instead of embedding it with Gemma's convention.
- Require `flutter_gemma_embeddings` 2.1.0, which fixes `flutter build web` for the web embedding arm.

## 0.3.2
- `OnnxHuggingFaceResolver` installs an ORT-GenAI model directory from a Hugging Face repo — lists the repo, picks a CPU execution-provider folder, downloads the whole bundle (#454).

## 0.3.1
- Fix a rebuilt native library not reaching the build.
- Fail the build on an unusable runtime — a failed download, a checksum mismatch, or an Android minSdk below 24 — instead of bundling nothing.

## 0.3.0

- Add web text generation via Transformers.js (`@huggingface/transformers`) — `OnnxEngine` web arm (WebGPU/WASM, HF-repo-id models).
- Fix iOS embeddings: probe ORT `GetApi` down from v27 (the ORT inside onnxruntime-genai predates 1.27).
- Fix Windows embeddings: pass the model path to `OrtCreateSession` as UTF-16 (`ORTCHAR_T` is `wchar_t` on Windows).
- Device-verify embeddings on macOS + Linux + Windows + Android + iOS (unified `onnx_embedding_device_test`).

## 0.2.0

- Add web support for `OnnxEmbeddingBackend` via onnxruntime-web (WebGPU/WASM, WordPiece models).
- `OnnxEngine` (text generation) declines on web for now — Transformers.js support is a fast-follow.

## 0.1.0

- Initial release: `OnnxEngine` — ORT-GenAI text generation over `dart:ffi`, macOS/Linux/Windows/Android/iOS arm64.
- Add `OnnxEmbeddingBackend`: plain ONNX Runtime embedding forward pass over `dart:ffi` (no ORT GenAI).
- Fix ORT/GenAI co-location via `ORT_LIB_PATH` (dladdr) — no Podfile/packaging step needed.
- Harden `GenAiFfiClient` lifecycle: cancel/stop/close races can no longer wedge the mutex or hang a caller.
- Platform-gate both engines to macOS/Linux/Windows/Android arm64 + iOS arm64; other hosts fail loud, not with a confusing native error.
- Add `OrtClient`/`OrtFfiClient`: injectable ORT 1.27.0 C API seam, fake-testable with zero dlopen.
- Verified against real all-MiniLM-L6-v2 (WordPiece) and EmbeddingGemma-300M-ONNX (SentencePiece) models on macOS.
