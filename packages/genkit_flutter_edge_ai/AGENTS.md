# AGENTS.md

This file provides guidance to coding agents working with this package.

## Commands

```bash
# Get dependencies
flutter pub get

# Run all tests
flutter test

# Run a single test file
flutter test test/converters/response_converter_test.dart

# Static analysis
dart analyze

# Dry-run publish check
dart pub publish --dry-run

# Format code
dart format .
```

## Architecture

This is a **Genkit Dart plugin** that bridges [flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai) (on-device AI inference) into the [Genkit](https://pub.dev/packages/genkit) framework.

### Plugin structure

`flutterEdgeAi(...)` (a `FlutterEdgeAiPluginHandle` call) builds `GenkitFlutterEdgeAiPlugin`, which registers one action per core role under the `flutter-edge-ai/` prefix: `model`, `embedder`, `image-generator`, `speech-to-text`, `text-to-speech`, and `decider/<name>` per registered decider. `resolve()` answers those names only (anything else is NOT_FOUND) and caches the actions; `warmUp(ref)` loads a role ahead of its first request.

### Key abstractions

- **Loaders** (`ModelLoader<T>`, `role_queue.dart`) — one `Future<T> Function()` per role, default core's `FlutterEdgeAi.getActive*()`. Load-time settings live in the app's loader, never in request options. Tests pass fakes through them (`FakeRuntime` in `test/src/fake_runtime.dart` gives the loader tear-offs and `plugin()`).
- **Role queue** (`RoleQueue`) — one FIFO per role, since core holds one active model per role. `runOnLoaded` loads through the loader and, on a closed-model error before anything reached the caller, asks the loader once more.
- **Model action** (`flutter_edge_ai_model.dart`) — `_prepare` validates options and converts messages, media and tools before the request's turn; `_generate` loads, checks `maxOutputTokens` against the loaded context window, opens a chat (no `modelType`: the loaded model's own), refuses media the chat's session does not take (FAILED_PRECONDITION), and runs blocking or streaming. A constrained request's schema is always in the prompt and also goes as `responseFormat` when `refusalFor` returns null (no tools, no thinking); a refusal runs the request again prompt-only, once.
- **Embedder action** (`flutter_edge_ai_embedder.dart`) — each `DocumentData` becomes one `EmbeddingInput` (`converters/embedding_input_converter.dart`: text, images, one audio clip); `embedAll` with the options' `taskType` (nine values) and a cancel token; retried once on a closed embedder.
- **Media roles** (`media_actions.dart`) — image generation (PNG `MediaPart`s, progress chunks in `custom.progress`), speech-to-text (WAV/L16 16 kHz mono in, text out), text-to-speech (WAV out, `audio/L16` chunks when streamed). **Deciders** (`decider_action.dart`) — `DeciderSlot` keeps each named decider, the reply is Jev JSON.
- **Errors** (`runtime_errors.dart`) — `toGenkitError` is the one table for every role; `structuredOutputError` maps structured-output failures. `isNoActiveModel` also matches the plain "No active …" `StateError`s of core 2.9.0 (TODO core 2.9.1).

### Converter layer (`lib/src/converters/`)

Three converters handle the Genkit ↔ flutter_edge_ai type boundary:
- **`request_converter.dart`** — Genkit `Message` → `gemma.Message`. System role is prepended to first user message (flutter_edge_ai has no system role). Media resolution supports `data:` URIs, `file://`, absolute paths, and HTTP URLs.
- **`response_converter.dart`** — `gemma.ModelResponse` → Genkit `ModelResponse`/`ModelResponseChunk`. Handles text, function calls (single and parallel), and reasoning/thinking parts.
- **`tool_converter.dart`** — Genkit `ToolDefinition` → `gemma.Tool`.

### Config options

The per-request options (`FlutterEdgeAiModelOptions`, `FlutterEdgeAiEmbedderOptions`, `FlutterEdgeAiImageOptions`, `FlutterEdgeAiSttOptions`, `FlutterEdgeAiDecideOptions`) are `@Schema()` classes in `flutter_edge_ai_options.dart`, generated via `schemantic` + `build_runner`. `options_parse.dart` refuses a key a schema does not list, naming where a 0.12 option moved.

**`build_runner` note**: Run `dart run build_runner build` in this package (build_runner 2.15 compiles the builders AOT itself and ignores `--delete-conflicting-outputs`). A globally activated build_runner (`dart pub global run`) failed to resolve `schemantic_builder` in the workspace on 2026-12-13; the `upgrade-genkit` skill says the same.

### Testing pattern

`lib/fix_data.yaml` has goldens in `test_fixes/` (excluded from analysis): run `dart fix --compare-to-golden test_fixes` in this package after changing either.

All tests use the fakes in `test/src/fake_runtime.dart` (`FakeRuntime` for the loaders, `FakeInferenceModel`, `FakeInferenceChat`, `FakeEmbeddingModel`, `FakeImageGenerator`, `FakeSpeechRecognizer`, `FakeSpeechSynthesizer`), each extending core's `abstract base` class. They must stay in sync with flutter_edge_ai's signatures when bumping the dependency.

## Lint rules

Uses `flutter_lints` with `prefer_const_constructors`, `prefer_const_declarations`, `avoid_print`, `prefer_single_quotes` enabled. The `example/test/widget_test.dart` has a pre-existing error (`MyApp` not found) — ignore it.
