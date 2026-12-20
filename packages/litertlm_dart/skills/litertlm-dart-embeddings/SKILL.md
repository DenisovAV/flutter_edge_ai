---
name: litertlm-dart-embeddings
description: Use when computing embeddings with litertlm_dart — EmbeddingEngine, EmbeddingEngineConfig, EmbeddingGemma 2 .litertlm bundles (270m, 440m, 740m), text with images and audio in one vector, task prefixes, cacheDir, the GPU or a per-SoC NPU bundle, EmbeddingOptions (outputSize, normalize, insertSpecialTokens, visionTokensPerImage), maxInputLength, or semantic search over the vectors. Also use when EmbeddingEngine.create throws ArgumentError about cacheDir, an input throws EmbedderInputTooLongException, images or audio are refused, a UI freezes while embedding, or NPU vectors do not match CPU ones.
---

# Embeddings with litertlm_dart

## Rules

1. Import `package:litertlm_dart/litertlm_dart.dart` only.
2. Natively `EmbeddingEngineConfig.cacheDir` is required: one weight cache per bundle, in a directory that is not backed up. A null one is an `ArgumentError`. On the web a set one is refused. On Windows keep it short and ASCII: a cache file path of 260 characters or more leaves the engine without a weight cache (a printed warning; with `requireWeightCache: true` an `EmbedderLoadException` when no cache file can be written (on the GPU, already when its cache path is too long); one tower's missing file stays a warning).
3. Write the task prefix into the text yourself, as the model card gives it (`task: search result | query: ...`). Nothing adds one.
4. `EmbeddingEngine` runs on the isolate that creates it: the load and every `computeEmbedding` block that isolate. Natively, in an app with a UI, create, use and close it inside one long-lived worker isolate (`Isolate.spawn` and a `SendPort`); never `Isolate.run` per call, which loads the model again each time. The web has no such isolate: see litertlm-dart-web.
5. An input over `info.maxInputTokens` is an `EmbedderInputTooLongException`. It is never truncated: split the text yourself.
6. Keep one index per bundle: an NPU bundle's vectors and the generic bundle's are in different spaces.
7. Close the engine with `close()`.

## Embed

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final embedder = await EmbeddingEngine.create(
  EmbeddingEngineConfig(
    modelPath: embeddingModelPath,
    cacheDir: cacheDir,
    visionBackend: const Backend.cpu(), // takes images; null: text only
  ),
);
print(
  '${embedder.info.dimension} dimensions, '
  '${embedder.info.maxInputTokens} tokens at most',
);
final query = await embedder.computeEmbedding([
  Content.text('task: search result | query: a red apple'),
]);
final photo = await embedder.computeEmbedding([Content.imageBytes(imageBytes)]);
await embedder.close();
```

`computeEmbedding` takes at most one text part (its prefix in front), any image parts and at most one audio part, and returns one `Float32List` for all of them. Media go as bytes only (`Content.imageBytes`, `Content.audioBytes`): `Content.imageFile`, `Content.audioFile`, a tool response, an empty list and contents the engine was not loaded for are an `ArgumentError`.

## On a worker isolate

Natively the load and each request block the isolate that runs them. Keep one engine in one long-lived isolate:

```dart
import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:litertlm_dart/litertlm_dart.dart';

final replies = ReceivePort();
// The entry point: in an app, a top-level or static function.
await Isolate.spawn((List<Object> args) async {
  final reply = args[0] as SendPort;
  final requests = ReceivePort();
  reply.send(requests.sendPort);
  final embedder = await EmbeddingEngine.create(
    EmbeddingEngineConfig(
      modelPath: args[1] as String,
      cacheDir: args[2] as String,
    ),
  );
  await for (final text in requests) {
    if (text == null) break; // null closes the engine and ends the worker
    reply.send(await embedder.computeEmbedding([Content.text(text as String)]));
  }
  await embedder.close();
  requests.close();
}, [replies.sendPort, embeddingModelPath, cacheDir],
    onError: replies.sendPort); // a failed load arrives as [error, stack]

final responses = StreamIterator(replies);
Future<Object?> next() async {
  await responses.moveNext();
  // onError's message: the worker failed (a failed load, say).
  if (responses.current case [final String error, final String? stack]) {
    throw RemoteError(error, stack ?? '');
  }
  return responses.current;
}

final worker = await next() as SendPort;
worker.send('task: search result | query: red apples');
final vector = await next() as Float32List;
worker.send(null);
await responses.cancel();
```

## Which bundle, which tower

- Text: every EmbeddingGemma 2 bundle. Images: the bundles with a vision encoder (440m, 740m). Audio: the bundle with an audio encoder (740m). Declaring a tower the bundle does not have is refused at load.
- Image formats JPEG, PNG, GIF, BMP; audio WAV, MP3, FLAC.
- The text tower runs on the CPU, on the NPU for a per-SoC bundle (and only there), and on the GPU (`EmbeddingEngineConfig(backend: Backend.gpu(), ...)`) on Linux x64, Windows x64 and macOS arm64 for the bundles supported there; elsewhere the GPU is refused. Nothing moves to another backend on its own.
- The vision tower runs on the CPU, on the NPU beside an NPU text tower, or on the GPU beside a GPU text tower on macOS arm64; the audio tower runs on the CPU, or on the NPU for Apple Core AI 740m.
- `embedder.info.modalities` (`EmbedderModality`) is what the loaded engine takes; `embedder.info.activeBackend` where the text tower runs.

## Options

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final embedder = await EmbeddingEngine.create(
  EmbeddingEngineConfig(
    modelPath: embeddingModelPath,
    cacheDir: cacheDir,
    maxInputLength: 512, // the 512-token text signature
  ),
);
final short = await embedder.computeEmbedding(
  [Content.text('task: search result | query: red apples')],
  // Matryoshka: the first 256 values, L2-normalised again.
  options: const EmbeddingOptions(outputSize: 256),
);
```

- `EmbeddingOptions.outputSize` (1 to the dimension) keeps the first values and normalises them; `normalize: false` returns the vector as the model computed it.
- `insertSpecialTokens: false` leaves out BOS, EOS and the media boundary tokens; the vector then differs.
- `visionTokensPerImage` per request: 70 or 140, at most the engine's own (`EmbeddingEngineConfig.visionTokensPerImage`, 140 when null, or 70). `EmbeddingEngineConfig.minVisionTokensPerImage` sets the smallest prepared vision signature (at most `visionTokensPerImage`; 0 prepares them all). On the NPU and on the web a request takes only the engine's own budget unless it is set.
- `EmbeddingEngineConfig.maxInputLength` picks the text signature: the engine takes inputs up to the smallest signature at or above it, and that is `info.maxInputTokens` (300 gives 512 on the 270m). Null is 1024. Above the bundle's largest signature it is refused at load.
- `EmbeddingEngineConfig.activationDataType` sets the text and vision towers' activation type on the GPU only; `int16` and `int8` are refused there.

## NPU bundles

A per-SoC bundle (`…_Qualcomm_<SoC>.litertlm`, `…_Intel_PTL.litertlm`, …) runs with `backend: Backend.npu()`; the generic bundle never runs on the NPU, and a per-SoC bundle never runs elsewhere. Its vectors are not the CPU ones: keep one index per bundle. The NPU's platform rules and build options are in litertlm-dart-setup.

## Errors

| Exception | When |
|---|---|
| `EmbedderLoadException` | the embedder could not load |
| `EmbedderInputTooLongException` | an input over the limit; `maxInputTokens` is the limit, `actualTokens` (an `int?`) the input's length when known |
| `EmbedderEngineException` | a loaded embedder failed a request |

All extend `LiteRtLmException`.

## Web

On the web the engine runs on WebGPU only (`backend` defaults to `Backend.gpu()`; passing `Backend.cpu()` is refused) and refuses `cacheDir`; see litertlm-dart-web.
