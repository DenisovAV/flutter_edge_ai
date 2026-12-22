---
title: Embeddings & RAG
description: Embed text, images and audio with EmbeddingGemma 2, EmbeddingGemma 1, Gecko or ONNX models across nine task types, and build profile-safe on-device RAG with pluggable SQLite or Qdrant storage.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

Flutter Edge AI separates three concerns:

- **flutter_edge_ai** installs and runs embedding models.
- **flutter_edge_ai_rag** owns instance-scoped retrieval orchestration, stable
  embedding profiles, filters, and **RagIndex**.
- **flutter_edge_ai_sqlite** and **flutter_edge_ai_qdrant** provide
  interchangeable vector stores.
- **flutter_edge_ai_any** (experimental, native) is a store whose documents sync
  between one user's devices; see
  [Synced store](#synced-store-any-sync-experimental).

RAG can borrow the active core embedder, use an application-provided
**RagEmbedder**, or run entirely on precomputed vectors. It does not require an
inference model and is not initialized through **FlutterEdgeAi.initialize()**.

## Custom embedding providers

Core accepts self-contained `.gguf` files without a separate tokenizer.
`LlamaEmbeddingBackend` in `flutter_edge_ai_llama` runs EmbeddingGemma 2 GGUF text
embeddings natively and in the browser. Register it in
`FlutterEdgeAi.initialize(embeddingBackends:)`. Use separate RAG profile IDs for
GGUF and LiteRT vectors, even when the dimensions match. See
[llama.cpp](/docs/llama).

Backend authors declare which explicit requests they support through
`EmbeddingBackendProvider.honouredBackends(spec)`, and report the backend that
loaded through `EmbeddingPassInfo.activeBackend`. A request without
`preferredBackend` reuses the loaded embedder of the same model, unless it runs on
the NPU; an explicit NPU request keeps its own.

`EmbeddingModel.maxInputTokens` is the effective limit of the loaded model,
including task prefixes and special tokens; null means unknown, not unlimited.

## Packages

```
dependencies:
  flutter_edge_ai: ^2.9.5
  flutter_edge_ai_litertlm: ^1.25.1
  flutter_edge_ai_embeddings: ^2.3.3 # tokenizers for .tflite / .onnx models
  flutter_edge_ai_rag: ^1.3.2
  flutter_edge_ai_sqlite: ^2.3.1 # all six platforms, including Web
  # flutter_edge_ai_qdrant: ^2.3.0 # native alternative
```

<Warning>

Upgrade every flutter_edge_ai package together. The minimum versions of each are
in [Migration](/docs/migration).

</Warning>

**flutter_edge_ai_rag** 1.3.2 and **flutter_edge_ai_sqlite** need Flutter 3.47
or later. On Web, `.tflite`
embeddings and SQLite RAG need files copied into your app's **web/** — the
LiteRT.js loader and **rag/sqlite3.wasm**; EmbeddingGemma 2 needs only the
`@litert-lm/core` module script, with its **window.litertLm = m;** line, in
`web/index.html`; see
[Installation → Web](/docs/installation#web).

## Embedding models

| Model | Files | Platforms | Tokenizer | Longest input |
|---|---|---|---|---|
| EmbeddingGemma 2 (text, images, audio) | one `.litertlm` | Android, iOS, macOS, Linux, Windows; Web on WebGPU; per-SoC bundles on [NPUs](#embeddinggemma-2-on-a-qualcomm-npu) | inside the bundle | 1024 tokens |
| EmbeddingGemma 2 GGUF (text) | one `.gguf` | native and Web | inside the file | 1024 tokens |
| EmbeddingGemma 1, Gecko | `.tflite` + tokenizer file | Android, iOS, macOS, Linux, Windows, Web | `flutter_edge_ai_embeddings` | the model's sequence length |
| MiniLM, EmbeddingGemma ONNX | `.onnx` + `tokenizer.json` | native via **flutter_edge_ai_onnx**; Web for WordPiece models | `flutter_edge_ai_embeddings` | the graph's static length, or none |

The `.litertlm` and `.tflite` models run on **LiteRtEmbeddingBackend** from
**flutter_edge_ai_litertlm**, the GGUF one on **LlamaEmbeddingBackend** from
**flutter_edge_ai_llama**, the
ONNX ones on **OnnxEmbeddingBackend** from **flutter_edge_ai_onnx**. LiteRT
EmbeddingGemma (1 and 2) and Gecko produce 768-dimensional vectors;
all-MiniLM-L6-v2 produces 384. A number such as 256 in an artifact name is the
maximum input length in tokens, not the vector dimension. See
[Models](/docs/models#embedding-models) for download links.

## EmbeddingGemma 2

EmbeddingGemma 2 ships as one `.litertlm` bundle that carries its own
tokenizer: install the model alone — no **tokenizerFrom…()** call, and no
**flutter_edge_ai_embeddings** or **embeddingTokenizers:** needed. The
text-only 270m bundle is the one for text; the 440m adds images
([below](#embeddinggemma-2-images)) and the 740m adds audio
([below](#embeddinggemma-2-audio-and-combined-inputs)). The repositories are
not gated.

```dart
const revision = '9be6e8b90982095dc05c2bd162e4b954ee4dbac7';

await FlutterEdgeAi.initialize(
  embeddingBackends: const [LiteRtEmbeddingBackend()],
);
await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-text-270m-litert-lm/resolve/$revision/'
      'embeddinggemma-2-text-270m.litertlm',
    )
    .install();

final embedder = await FlutterEdgeAi.getActiveEmbedder();
final vector = await embedder.embed(
  EmbeddingInput.text('Flutter runs on six platforms.'),
  taskType: TaskType.retrievalDocument,
);
```

- **On the Web** it runs on WebGPU and needs the module script in
  `web/index.html` ([Installation](/docs/installation#web)).
- **Text on every bundle, images on the 440m and the 740m, audio on the
  740m.** **supportImage: true** on the 270m, or **supportAudio: true** on the
  270m or the 440m, is an **EmbeddingLoadException** that names the bundle to
  use. Pick the smallest bundle that takes your input: a larger one loads all its
  encoders and writes all its caches for text alone too.
- **At most 1024 tokens per input**, task prefix, BOS and EOS included. Keep
  chunks at 512 tokens or fewer: memory grows with the input length, by about
  340 MB at 512 tokens and 560 MB at 1024. A longer input throws
  **EmbeddingInputTooLongException** with the exact **actualTokens**. It costs a
  full embedding before it is refused, so split first.
- **Backend.** Natively the CPU, unless you ask for the GPU or the NPU;
  **activeBackend** reports the one that loaded. This bundle refuses
  **PreferredBackend.npu**: the NPU runs the per-SoC bundles
  ([below](#embeddinggemma-2-on-a-qualcomm-npu)). The Web has WebGPU only: a
  browser without it fails with an **EmbeddingLoadException**.
- **Web vectors** are close to the native CPU ones, not identical (cosine 0.99 or
  more for text and images). Searching works across platforms.
- **Disk:** the bundle plus the weight caches the engine writes at its first load:

  | Bundle | Download | Caches |
  |---|---|---|
  | 270m | 165 MB | 71 MB |
  | 440m | 388 MB | 289 MB |
  | 740m | 485 MB | 385 MB |

  The caches live in the app's cache directory. They are never backed up, and are
  written again if the OS clears them. The Web has none.
- **When a cache cannot be created** (a path too long, such as past Windows'
  260 characters, or a directory the app cannot write to), the model still runs,
  loads slower, takes about 290 MB more memory, and the package prints a warning.
  **LiteRtEmbeddingBackend(requireWeightCache: true)** makes it an
  **EmbeddingLoadException** with the directory and the likely causes instead.
  Use it in Windows desktop apps: a release build started from Explorer has no
  console for the warning. One tower's cache missing beside the others stays a
  warning. The flag is ignored on the Web and for a **.tflite** embedder; on the
  NPU it covers only an audio tower that runs on the CPU. Such a refusal comes
  after core has closed the previous embedder, and
  **FlutterEdgeAiActiveEmbedder** repeats the load for every call.
- A disk that fills while a cache is being written ends the process in native
  code; no flag catches that.
- EmbeddingGemma 1 and 2 are different embedding spaces with the same
  dimension: give each its own vector-store location and profile.

### EmbeddingGemma 2 on the GPU

`preferredBackend: PreferredBackend.gpu` runs the text tower of a generic bundle
on the GPU:

| Platform | Bundles on the GPU |
|---|---|
| Linux x64 | 270m, 440m, 740m |
| macOS | 270m, 740m |
| Windows x64 | 270m |

- **Speed:** a short text takes about 10 to 40 ms on the GPU, against 80 to
  200 ms on the CPU of a PC.
- Another bundle on these platforms is an **EmbeddingLoadException**. On Android,
  iOS and Linux arm64 **gpu** is not applied: the CPU runs, with a notice.
- The vision and audio towers stay on the CPU.
- There is no fallback: a GPU that cannot run the bundle fails the load. Ask for
  it only where a real GPU driver is installed; on Linux a software Vulkan driver
  is accepted and very slow.
- GPU vectors are close to the CPU ones (cosine 0.995 or more), not identical:
  give each its own index. A text index and an image index can share one
  embedder.
- Without **preferredBackend**, an embedder that is already loaded is reused, the
  GPU one included.

### EmbeddingGemma 2 at fewer dimensions

EmbeddingGemma 2 is trained with Matryoshka representation learning: the first
128, 256 or 512 values of its 768-d text vector, normalized again, are an
embedding of their own: smaller indexes, faster search. The package has no
option for it, and needs none. Cut the vector the embedder returns and
normalize it:

```dart
import 'dart:math' as math;

List<double> truncateEmbedding(List<double> vector, int dimension) {
  final head = vector.sublist(0, dimension);
  final norm = math.sqrt(head.fold(0.0, (sum, x) => sum + x * x));
  return [for (final x in head) x / norm];
}

final full = await embedder.embed(
  EmbeddingInput.text('Flutter runs on six platforms.'),
  taskType: TaskType.retrievalDocument,
);
final small = truncateEmbedding(full, 256);
```

On the 270m the cut vectors equal LiteRT-LM's own **output_size** and rank
documents as the full ones do. Use this for text only, and only with a
Matryoshka-trained model.

A truncated vector is another embedding space. In RAG, implement
**RagEmbedder** around **FlutterEdgeAiActiveEmbedder**: return the smaller
dimension and a profile id that names the size (for example
**'<your id>-mrl256'**) from **resolveProfile**, and truncate in
**embedDocument** and **embedQuery**. A full-size id would let 256-d and
768-d vectors share a location, and **forActiveModel** ids come from file
names alone, so they cannot tell the sizes apart (see
[Independent text RAG](#independent-text-rag) for the interface).

### EmbeddingGemma 2 images

The 440m bundle has the 270m's text tower (the same text vectors) plus a vision
encoder, so one model embeds text and photos, and a text finds photos. Declare
images when you get
the embedder, and keep the photos in an image index:

```dart
const visionRevision = 'e301f74d5551b0c2641bd5cb4652a76239d5c5f8';
// The text profile id plus the vision budget: image vectors depend on it.
const photosProfileId =
    'embeddinggemma2-litertlm-text-4410a540ce75-prefix-v1-vis140';

await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-text-vision-440m-litert-lm/resolve/$visionRevision/'
      'embeddinggemma-2-text-vision-440m.litertlm',
    )
    .install();

final rag = FlutterEdgeAiRag(providers: const [SqliteVectorStoreProvider()]);
final photos = await rag.open(
  spec: VectorStoreSpec(
    providerId: SqliteVectorStoreProvider.providerId,
    location: photosDbPath,
    documents: EmbeddingModality.image,
  ),
  embedder: FlutterEdgeAiActiveEmbedder(
    profileId: photosProfileId,
    supportImage: true,
  ),
);
await photos.add(
  id: 'photo-1',
  document: EmbeddingInput.image(await uprightAndSmall(photoBytes)), // below
  content: photoPath, // a reference to the photo, never its bytes
);
final hits = await photos.search(query: EmbeddingInput.text('a red bicycle'));
```

**Pass downscaled images.** The engine decodes a photo at full size, which costs
time and memory, and then scales it down to its vision budget anyway. Flutter's
codec downscales straight to the target size:

```dart
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

/// [photo] upright (Flutter applies the EXIF orientation) and at most
/// 1024 px on its long side, as PNG.
Future<Uint8List> uprightAndSmall(Uint8List photo) async {
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(photo),
    getTargetSize: (w, h) => math.max(w, h) <= 1024
        ? const ui.TargetImageSize()
        : w >= h
        ? const ui.TargetImageSize(width: 1024)
        : const ui.TargetImageSize(height: 1024),
  );
  final image = (await codec.getNextFrame()).image;
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  codec.dispose();
  return png!.buffer.asUint8List();
}
```

It also converts what Flutter decodes and the engine does not (WebP; HEIC on
Android), and works on the Web. Keep the original for display; give the model the
result.

- **Formats:** JPEG (its EXIF orientation is honoured natively), PNG, GIF and
  BMP. HEIC, WebP, TIFF and AVIF throw
  **EmbeddingFormatNotSupportedException**. A corrupt file throws
  **EmbeddingEngineException**, and the embedder keeps working. One image per
  vector, unless you send several as one combined input
  ([below](#embeddinggemma-2-audio-and-combined-inputs)).
- **Vision budget:** 140 tokens per image by default.
  **LiteRtEmbeddingBackend(visionTokensPerImage: 70)** is about twice as fast
  with slightly lower fidelity. Any other value is an
  **EmbeddingLoadException**. Text vectors do not depend on it; image stores do,
  so their profile id names it (`-vis140`, `-vis70`). For one request only, see
  [Image budget for one request](#image-budget-for-one-request).
- **Next to an LLM on the Web**, both share the 4 GB of memory of the page's
  `@litert-lm/core` module. When the embedder does not fit,
  **getActiveEmbedder(supportImage: true)** throws an
  **EmbeddingLoadException** that says to close the LLM first.
- **Cost on the CPU:** the first image adds 400 to 500 MB of memory. An image
  takes about 0.35 s on an Apple-silicon Mac and about 2 s on a flagship phone;
  70 tokens take about half.
- A text query over an image index is sent raw (**TaskType.none**), which works
  best.
- The example app's **Image Search** screen does all of this with photos from
  the gallery or bundled sample pictures.

### EmbeddingGemma 2 audio and combined inputs

The 740m bundle has the 440m's text and vision towers (the same text and image
vectors) plus an audio encoder: a text finds a spoken sentence or a sound, and
one vector can hold several parts — a photo with its caption, a clip with a
note.

```dart
const audioRevision = '24d962e906c7d332c6428e71c9676855024569e2';

await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-740m-litert-lm/resolve/$audioRevision/'
      'embeddinggemma-2-740m.litertlm',
    )
    .install();

final embedder = await FlutterEdgeAi.getActiveEmbedder(supportAudio: true);
final clip = await embedder.embed(
  EmbeddingInput.audio(wavBytes),
  taskType: TaskType.retrievalDocument, // prefixes reach text only
);

// Several parts in one vector:
final note = await embedder.embed(
  EmbeddingInput(text: 'kitchen', audio: wavBytes),
  taskType: TaskType.retrievalDocument,
);
```

- **Formats:** WAV, MP3 and FLAC, any sample rate and channel count. Ogg and
  M4A throw **EmbeddingFormatNotSupportedException**; a corrupt file throws
  **EmbeddingEngineException**, and the embedder keeps working. One clip per
  vector.
- **Length:** about 25 tokens per second, so a clip of up to about 40 seconds
  fits. A longer one throws **EmbeddingInputTooLongException**: split long
  recordings.
- **Combined inputs:** **EmbeddingInput(text:, images:, audio:)** always puts the
  text (with its task prefix) first, then the images in order, then the audio.
  Declare every medium you send (**supportImage: true, supportAudio: true**); the
  1024-token cap counts all parts together.
- **Cost:** 0.2 to 0.3 s per 3-second clip on an Apple-silicon Mac's CPU. On the
  Web the first clip takes a few seconds while WebGPU compiles.
- **Audio vectors vary between builds and platforms** more than text and image
  vectors do (by up to 0.05 in cosine). Searching still works across them; do not
  compare audio vectors for equality.
- An audio index keeps the text profile id (audio vectors do not depend on the
  vision budget); a text query over it is sent raw (**TaskType.none**).

### EmbeddingGemma 2 on a Qualcomm NPU

The same repositories hold every bundle a second time, compiled for one SoC's
NPU. Such a bundle runs only on that SoC's NPU:

| NPU | Platform | Bundles | Flag |
|---|---|---|---|
| Qualcomm | Android arm64, Linux arm64 | `…_Qualcomm_<SoC>`: SM8550, SM8650, SM8750, SM8850, QCS8275 | `qualcomm_npu` |
| [Google Tensor](#embeddinggemma-2-on-a-google-tensor-npu) | Android arm64 | Tensor G5, G6 | `google_tensor_npu` |
| MediaTek | Android arm64 | `…_MediaTek_<SoC>`: MT6991, MT6993 | `mediatek_npu` |
| [Intel Panther Lake](#embeddinggemma-2-on-an-intel-npu) | Windows x64 | `…_Intel_PTL` | none |
| Apple Core AI (experimental) | macOS 27 and later on Apple silicon | `embeddinggemma-2-740m_coreai` | none |

```dart
const revision = '9be6e8b90982095dc05c2bd162e4b954ee4dbac7';

await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/'
      'embeddinggemma-2-text-270m-litert-lm/resolve/$revision/'
      'embeddinggemma-2-text-270m_Qualcomm_SM8850.litertlm',
    )
    .install();

final embedder = await FlutterEdgeAi.getActiveEmbedder(
  preferredBackend: PreferredBackend.npu,
);
print(embedder.activeBackend); // PreferredBackend.npu
```

- **The flag** is the one the LLM NPU path uses: set it to **true** under
  **hooks: user_defines: litertlm_dart:** in the app's pubspec
  ([LiteRT-LM → NPU](/docs/litertlm#npu)).
- **Pick the bundle for the device's SoC.** What a bundle is compiled for is read
  from the bundle itself, not from its name. Each build:
  [Model Registry](/docs/registry).
- **Nothing switches backend.** NPU and CPU vectors are not interchangeable, so
  every mismatch is an **EmbeddingLoadException** that says what to do: a per-SoC
  bundle without **npu**, the generic bundle with it, another platform or SoC, an
  app built without the flag, an NPU that cannot be reached. The load embeds one
  test text to find out.
- **An NPU index has its own profile id.** The example app uses the CPU text id
  plus **-npu-&lt;soc&gt;**
  (**embeddinggemma2-litertlm-text-4410a540ce75-prefix-v1-npu-sm8850**, and
  **…-vis140** for an image index). The bundles of one SoC share it: their text
  towers are the same. **FlutterEdgeAiActiveEmbedder.forActiveModel** separates
  them by itself.
- **Speed:** about 5 to 15 ms per text and 0.2 to 0.4 s per image, against 25 to
  50 ms per text on a flagship phone's CPU.
- Text, images and audio as on the CPU. The 740m's audio encoder runs on the CPU,
  except on Core AI.

### EmbeddingGemma 2 on a Google Tensor NPU

Google's `…_Google_Tensor_G5.litertlm` and `…_Google_Tensor_G6.litertlm`
bundles run on a **Pixel with that Tensor generation and Android 16 or later**
(not a `BP2A` build), with **PreferredBackend.npu**, in an app whose pubspec sets
**google_tensor_npu: true**. Install the bundle from its model's repository at the
revision the [Model Registry](/docs/registry) pins (each size has its own), and
load it as above.

The rules are those of [the other NPUs](#embeddinggemma-2-on-a-qualcomm-npu). The
profile id is the CPU text id plus **-npu-tensor_g6** (and **…-vis140** for an
image index), shared by the bundles of one Tensor generation.

### EmbeddingGemma 2 on an Intel NPU

Google's `…_Intel_PTL.litertlm` bundles run on the Intel Panther Lake NPU on
**Windows x64**, with **PreferredBackend.npu**, through the Intel stack every
Windows x64 build already carries. No flag. Install
`embeddinggemma-2-text-270m_Intel_PTL.litertlm` (or the 440m's or the 740m's, each
from its own repository at the revision the [Model Registry](/docs/registry)
pins), and load it as above.

- The rules are those of [the other NPUs](#embeddinggemma-2-on-a-qualcomm-npu): a
  PC without that NPU gets an **EmbeddingLoadException**, never the CPU.
- The load copies the bundle's weights to
  **%TEMP%\litert_ov_bank_&lt;hex&gt;.bin** (75 MB for the 270m), and the close
  deletes them. The next Intel NPU load deletes a file an app left behind.
- The profile id is the CPU text id plus **-npu-ptl** (and **…-vis140** for an
  image index).

## EmbeddingGemma 1 (`.tflite` + tokenizer)

Initialize the backend and the tokenizers:

```dart
await FlutterEdgeAi.initialize(
  embeddingBackends: const [LiteRtEmbeddingBackend()],
  embeddingTokenizers: const [GemmaEmbeddingTokenizers()],
  // EmbeddingGemma 1 is gated; never hard-code the token.
  huggingFaceToken: const String.fromEnvironment('HUGGINGFACE_TOKEN').isEmpty
      ? null
      : const String.fromEnvironment('HUGGINGFACE_TOKEN'),
);
```

Pin both files to an immutable revision. The stable profile used by the vector
store must describe the exact weights, tokenizer, pooling, normalization, and
document/query prefix contract.

EmbeddingGemma 1 is a gated repository: the Hugging Face account behind the
token must accept the Gemma license on the model page before the download
succeeds.

```dart
const revision = '29888fcee3216acadc7e844906e5fe0d79a61875';
const profileId =
    'embeddinggemma-300m-seq256-mp-rev-29888fcee321-'
    'retrieval-prefix-meanpool-l2-v1';

await FlutterEdgeAi.installEmbedder()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/embeddinggemma-300m/'
      'resolve/$revision/embeddinggemma-300M_seq256_mixed-precision.tflite',
    )
    .tokenizerFromNetwork(
      'https://huggingface.co/litert-community/embeddinggemma-300m/'
      'resolve/$revision/sentencepiece.model',
    )
    .install();
```

On native, the `.tflite` and ONNX embedding paths run on the CPU. On the Web they
try WebGPU and can fall back to WASM. The GGUF embedder takes **cpu** or **gpu**
([llama.cpp](/docs/llama)). EmbeddingGemma 2's backends are
[above](#embeddinggemma-2). Read **EmbeddingModel.activeBackend** when the backend
matters; it is null for a `.tflite` model on the Web.

## Embedding API

```dart
final embedder = await FlutterEdgeAi.getActiveEmbedder();

final query = await embedder.embed(
  EmbeddingInput.text('Where does Flutter run?'),
  taskType: TaskType.retrievalQuery,
);
final documents = await embedder.embedAll(
  [for (final chunk in chunks) EmbeddingInput.text(chunk)],
  taskType: TaskType.retrievalDocument,
);
print('${embedder.dimension} dimensions, up to ${embedder.maxInputTokens} tokens');
```

- **taskType** is required and prefixes the text: **retrievalQuery** and
  **retrievalDocument** for search, **none** for no prefix, and
  **questionAnswering**, **factChecking**, **codeRetrieval**,
  **classification**, **clustering**, **sentenceSimilarity**. Native and Web
  apply the same prefix for the same task.
- **embedAll** keeps the input order, fails on the first error and takes a
  **cancelToken**.
- An input longer than **maxInputTokens** — task prefix, BOS and EOS
  included — is never truncated: it fails with
  **EmbeddingInputTooLongException**. A null **maxInputTokens** means the
  loaded pass cannot establish an effective limit; it does not mean unlimited.
- Every error of **embed** and **embedAll** arrives as a failed future and is
  an **EmbeddingException**: a closed model gives **EmbedderClosedException**.
  **getActiveEmbedder()** fails with **EmbeddingLoadException** for a model
  that cannot load, and with **StateError** when no embedder is installed or
  no registered backend can run it. An **EmbeddingInput** with no part or
  empty bytes throws **ArgumentError** when it is built.

### Image budget for one request

`visionTokensPerImage` sets how many tokens each image of one request may take;
left out, the embedder's own budget applies:

```dart
final vector = await embedder.embed(
  EmbeddingInput(images: [photo], visionTokensPerImage: 70),
  taskType: TaskType.none,
);
```

It needs an engine that supports it; another throws `UnsupportedError`. A budget
the model does not take throws `ArgumentError` naming the allowed ones, and so
does a budget on an input without an image. Vectors of one image under two
budgets differ: compare and store together only vectors of one budget, with the
budget in the index's profile id.

## RAG with the active core embedder

Install the embedder first: **open()** resolves the embedder's profile, which
loads the model.

```dart
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';

final rag = FlutterEdgeAiRag(
  providers: const [SqliteVectorStoreProvider()],
);

final index = await rag.open(
  spec: VectorStoreSpec(
    providerId: SqliteVectorStoreProvider.providerId,
    location: databasePath,
    filterSchema: FilterSchema(fields: [
      FilterField(name: 'category', type: FilterFieldType.string),
      FilterField(name: 'year', type: FilterFieldType.number),
      FilterField(name: 'archived', type: FilterFieldType.bool),
    ]),
  ),
  embedder: FlutterEdgeAiActiveEmbedder.forActiveModel(namespace: 'knowledge'),
);

await index.add(
  id: 'doc-1',
  document: EmbeddingInput.text('Flutter runs on six platforms.'),
  metadata: '{"category":"flutter","year":2026,"archived":false}',
);

final hits = await index.search(
  query: EmbeddingInput.text('Where does Flutter run?'),
  topK: 5,
  threshold: 0.3,
  filter: Filter(
    must: [FieldEquals(key: 'category', value: 'flutter')],
    mustNot: [FieldEquals(key: 'archived', value: true)],
  ),
);

await index.flush();
```

**location** is an absolute path on native — a database file for SQLite, a
directory for Qdrant; build it from **getApplicationDocumentsDirectory()** — and
a plain name on Web. path_provider has no Web implementation, so call it only
off-web (see the sample under Independent text RAG).

**add** embeds with the document role and stores the text as the hit's
content; **search** uses the query role. Chunk text below the embedder's
**maxInputTokens**: a longer chunk throws **EmbeddingInputTooLongException**.
Every error of a Future-returning **RagIndex** method arrives as a failed
future.

**FlutterEdgeAiActiveEmbedder** borrows the model returned by
**FlutterEdgeAi.getActiveEmbedder()** and never closes it. It pins the model
that is active when it is created; after switching embedders it throws
**StateError** — open a new index at a new location. A request that failed
because core replaced the model before it ran is retried once.

- **FlutterEdgeAiActiveEmbedder.forActiveModel(namespace:)** derives the
  profile id from the installed file names, so installing a model under other
  file names changes the id and the old location refuses to open. Install with
  revision-qualified **filename:**s so new weights get a new id too.
- **FlutterEdgeAiActiveEmbedder(profileId: profileId)** takes an explicit id
  that versions the weights, tokenizer, pooling, normalization and prefixes.
  Profile ids may not contain control characters.

Queries over text documents use **TaskType.retrievalQuery**; pass
**queryTask:** for another task.

## Batch or vector-only RAG

For precomputed vectors, open a vector-only index with the profile of the
pipeline that produced them:

```dart
final index = await rag.openVectors(
  spec: VectorStoreSpec(
    providerId: SqliteVectorStoreProvider.providerId,
    location: databasePath,
  ),
  profile: EmbeddingProfile(id: profileId, dimension: 768),
);

final embedder = await FlutterEdgeAi.getActiveEmbedder();
final vectors = await embedder.embedAll(
  [for (final document in documents) EmbeddingInput.text(document)],
  taskType: TaskType.retrievalDocument,
);
for (var i = 0; i < documents.length; i++) {
  await index.addVector(
    id: 'doc-$i',
    content: documents[i],
    embedding: vectors[i],
  );
}

final queryVector = await embedder.embed(
  EmbeddingInput.text('search text'),
  taskType: TaskType.retrievalQuery,
);
final hits = await index.searchVector(embedding: queryVector);
```

**addVector** and **searchVector** also work on an index opened with an
embedder, so batch ingest and text search can share one location. A purely
vector-based app never initializes Flutter Edge AI.

## Independent text RAG

Implement **RagEmbedder** when retrieval has its own embedding lifecycle:

```dart
class AppEmbedder implements RagEmbedder {
  AppEmbedder(this.model);

  final MyEmbeddingModel model;

  @override
  Future<EmbeddingProfile> resolveProfile() async =>
      EmbeddingProfile(id: 'my-model-and-pipeline-v1', dimension: 384);

  @override
  Set<EmbeddingModality> get modalities => const {EmbeddingModality.text};

  @override
  Future<List<double>> embedDocument(EmbeddingInput document) =>
      model.embed('document: ${document.text}');

  @override
  Future<List<double>> embedQuery(
    EmbeddingInput query, {
    required EmbeddingModality documentModality,
  }) => model.embed('query: ${query.text}');
}

// kIsWeb: package:flutter/foundation.dart; p: package:path/path.dart.
// path_provider has no Web implementation, so call it only off-web.
final index = await rag.open(
  spec: VectorStoreSpec(
    providerId: SqliteVectorStoreProvider.providerId,
    location: kIsWeb
        ? 'custom-profile-v1.db'
        : p.join(
            (await getApplicationDocumentsDirectory()).path,
            'custom-profile-v1.db',
          ),
  ),
  embedder: AppEmbedder(myEmbeddingModel),
);
```

The index borrows a custom embedder too. Dispose the index before disposing the
embedder.

## Image and audio documents

A location holds documents of one modality, declared in
**VectorStoreSpec.documents** (text by default) and stored with the profile.
An image or audio index needs an embedder whose **modalities** include it; its
documents carry a **content** reference (a URI, file path or asset id), never
the media bytes. A text query over an image index is text-to-image search.
With the active embedder (**FlutterEdgeAiActiveEmbedder(supportImage: true)**
or **supportAudio: true**), an image index needs the EmbeddingGemma 2 440m or
740m bundle ([above](#embeddinggemma-2-images)) and an audio index the 740m
([above](#embeddinggemma-2-audio-and-combined-inputs)). With any other model the index
fails to open with **EmbeddingLoadException**.
A custom **RagEmbedder** can embed media with any model. Cross-modal scores are not on one scale:
mixed corpora use one index per modality.
**RagIndex.add** and **search** refuse an input that sets its own
[image budget](#image-budget-for-one-request) with **ArgumentError**
(flutter_edge_ai_rag 1.3.2).

## Profiles, locations, and migration

One persistent location belongs to exactly one **EmbeddingProfile** and one
document modality. Use a new, profile-versioned location after changing
weights, tokenizer, pooling, normalization, prefixes, or dimensions.
**clear()** deletes documents but keeps the binding.

Stores written by flutter_edge_ai_rag 1.0 (sqlite and qdrant 2.0.x) open
unchanged as text locations. The API changes from rag 1.0 are listed in
[Migration](/docs/migration).

A nonempty database created before 2.0 has no stored profile. Prefer a new
location and re-index. If you can independently verify the exact original
embedding pipeline, explicit adoption is available:

```dart
final index = await rag.openVectors(
  spec: VectorStoreSpec(
    providerId: SqliteVectorStoreProvider.providerId,
    location: legacyPath,
    allowLegacyProfileAdoption: true,
  ),
  profile: EmbeddingProfile(id: verifiedProfileId, dimension: 768),
);
```

The dimension is checked before the profile is persisted. The flag is an
attestation, not automatic detection, and applies to text locations only.

SQLite filter fields are physical **vec0** columns. Changing a schema requires a
new schema-versioned location and re-indexing; opening a database without a
schema and later reopening it with one cannot add columns.

## Filters

**Filter** combines **must** (AND), **should** (OR), and **mustNot** (NOT):

- **FieldEquals** for scalar equality.
- **FieldRange** for inclusive numeric bounds.
- **FieldMatchAny** for set membership.

Only fields declared in **VectorStoreSpec.filterSchema** are filterable. A
condition on an undeclared field throws **ArgumentError**. SQLite names must
match ^[A-Za-z][A-Za-z0-9_]*$ and cannot reuse **id**, **embedding**,
**content**, **metadata**, **distance**, or **k**; this narrower set is portable
to Qdrant.

**removeWhere** removes every document
whose metadata matches a filter and returns how many it removed. Only declared
fields can be used, so re-indexing a file needs a field such as **source** set
on every chunk added from it:

```dart
final removed = await index.removeWhere(
  Filter(must: [FieldEquals(key: 'source', value: 'notes/a.md')]),
);
```

An empty filter throws **ArgumentError** (use **clear()** to remove
everything), and so does one that constrains nothing: a range with no bound,
a range on a non-number field, excluding an empty set. A removed document also
leaves the text index, and a store that does not implement it throws
**UnsupportedError**.

## Text and hybrid search

A text index ranks documents by the words they contain, which finds names,
codes and rare terms an embedding can miss. Open a text location with
**enableTextSearch: true**; SQLite supports it with FTS5 on all six platforms
and qdrant with its own BM25 index, and a
provider without text search fails the open instead of falling back to
vector-only search:

```dart
final index = await rag.open(
  spec: VectorStoreSpec(
    providerId: 'sqlite',
    location: location,
    enableTextSearch: true,
  ),
  embedder: embedder,
);

final byWords = await index.searchText(text: 'invoice 2024-117');
final hits = await index.searchHybrid(text: 'unpaid invoice from March');
```

- **searchText** ranks by the store's text relevance (**relevanceScore**,
  SQLite: BM25), higher first. The text is plain user text, never a query
  syntax.
- **searchHybrid** runs a vector search and a text search and fuses them with
  Reciprocal Rank Fusion (**RrfFusion(k: 60)**). Each result carries
  **rrfScore**, plus **vectorSimilarity**/**vectorRank** and
  **relevanceScore**/**textRank**; a null leg field means the document was
  outside that leg's candidates. **searchHybridVector** takes a precomputed
  vector.
- Scores do not mix: there is no **threshold** on text or hybrid search.
- **filter** applies to both legs, and both legs see the same documents.
- Text documents only. The SQLite tokenizer (**SqliteTextTokenizer.unicode61**,
  **porter**, **trigram**) is set on **SqliteVectorStoreProvider** and fixed
  when the index is created.

## Ownership and durability

**RagIndex** owns its vector store and must be disposed. It borrows its embedder.
The shutdown order is therefore:

```dart
await index.flush();
await index.dispose();
await embedder.close(); // the EmbeddingModel from getActiveEmbedder(), or your custom embedder
```

Keep one app-owned index per persistent location. Make opening single-flight and
share its future across widgets. This is mandatory on Web, where the SQLite
provider holds an exclusive Web Lock for the location until **dispose()**.

**flush()** is required for qdrant-edge, drains IndexedDB for Web SQLite, and is
a no-op for native SQLite. **clear()** and **removeWhere()** are exclusive
operations; **clear()** preserves the binding.

## Choosing a store

| | qdrant-edge | SQLite + sqlite-vec |
|---|---|---|
| Platforms | Android, iOS, macOS, Linux, Windows | Android, iOS, Web, macOS, Linux, Windows |
| Search | HNSW approximate | Exact KNN inside SQLite |
| Text search | BM25, hybrid with RRF | FTS5 (BM25), hybrid with RRF |
| Best fit | Native throughput at larger scale | Web, portability, deterministic exact results |
| Provider ID | qdrant | sqlite |

The providers implement the same RAG contract, so switching storage changes the
registered provider and **VectorStoreSpec.providerId**, not the retrieval
pipeline. qdrant-edge is roughly 5–11× faster at 1k–10k documents; see the
[benchmark report](https://github.com/DenisovAV/flutter_edge_ai/blob/main/docs/benchmarks/rag_sqlite_vec_vs_qdrant.md).

### Synced store: any-sync (experimental)

`flutter_edge_ai_any` is a third provider, `AnyVectorStoreProvider`
(provider ID `any`), over [any-sync](https://github.com/anyproto/any-sync): a
location's documents live in an end-to-end encrypted space that syncs between
one user's devices, and each device keeps its own vector + BM25 index of them,
so search never touches the network. Every public type is experimental.

- **Native only:** Android arm64, iOS arm64 (device and Apple-silicon
  simulator), macOS arm64, Linux x64 and arm64, Windows x64. On the web
  `canHandle` is false and `AnySyncAccount.open` throws.
- **No default network yet.** The app passes a nodeconf; the production
  any-sync network is refused until its terms for third-party apps are known,
  and relays are never enabled. What works is LAN sync between devices of one
  account.
- **Last writer wins** by a hybrid clock, and a document synced from a device
  with another embedding profile is found by text search until a vector is
  written for it.
- **No `removeWhere`:** it throws `UnsupportedError` on this store; remove
  documents by id. `account.deleteLocation(location)` deletes the documents
  of a location this device has, then the location itself; call it on a
  device that is in sync, and read its result for what it deleted.
- **Upgrading from 0.1:** 0.2 opens a 0.1 data directory, after which 0.1
  cannot open it again. Locations 0.1 wrote are refused, not migrated: use a
  new location and add the documents again.

```dart
final account = await AnySyncAccount.open(
  dataDirectory: '$support/any/sdk',
  indexDirectory: '$support/any/index',
  mnemonic: mnemonic,
  deviceKey: deviceKey,
  nodeConfYaml: nodeConf,
);
final space = await account.createSpace('notes');
final location = AnySyncLocation(spaceId: space.id, indexName: 'notes');
final rag = FlutterEdgeAiRag(providers: [AnyVectorStoreProvider(account)]);
final index = await rag.open(
  spec: VectorStoreSpec(
    providerId: AnyVectorStoreProvider.providerId,
    location: location.value,
    enableTextSearch: true,
  ),
  embedder: embedder,
);
```

Its [README](https://pub.dev/packages/flutter_edge_ai_any) lists the sync,
lifecycle and encryption rules to read before relying on it.

**Writing this with a coding assistant?** **dart run skills@ get --all** installs
the **flutter-edge-ai-rag** skill with these profile, ownership, and filter rules.
