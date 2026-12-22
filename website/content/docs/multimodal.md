---
title: Multimodal
description: Send image, audio and video input to models with a vision or audio encoder, e.g. Gemma 4 and Gemma 3n.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

flutter_edge_ai supports **text + image** input (vision) and **audio** input with
the right models. Plan for a phone with 6 GB of RAM or more. On a 4 GB phone set
`activationDataType: ActivationDataType.float16`
([why](/docs/troubleshooting#wrong-numbers-on-gpu)).

## Vision (image input)

Vision needs a model with a vision encoder — e.g. **Gemma 4 E2B/E4B**, **Gemma 3n
E2B/E4B** and **FastVLM 0.5B** (every native platform, see the [Model Registry](/docs/registry#fastvlm-0.5b)); [Models](/docs/models) lists which
models take images. The OS built-in model takes images on Android (Gemini Nano —
see [Built-in AI](/docs/builtin-ai)). **Gemma 4** vision runs on every platform:
Android, iOS, desktop, and the Web with the `.litertlm` GPU build
(`LiteRtLmModels.gemma4E2bIt.webGpu`) or the MediaPipe `-web.task` build, which
has no thinking or native Gemma 4 function calling. **Gemma 3n** vision runs on
Android, iOS and desktop (on iOS as `.litertlm` only: MediaPipe `.task` takes no
images there); its web build is text-only. On the
`.litertlm` engine the
text decoder runs on your chosen backend (on GPU: OpenCL on Android, Metal on
Apple, Vulkan/WebGPU on Linux, DX12/WebGPU on Windows), while the **vision
encoder runs where the bundle says** — its declared `backend_constraint`, else
the NPU it is compiled for, else CPU (the Metal/WebGPU delegates can't prepare
its ops) — so image input works on a GPU text backend with no extra config.

### Enabling vision

Set `supportImage: true` when creating the model:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  preferredBackend: PreferredBackend.gpu,   // drives the text decoder
  supportImage: true,
);
```

`preferredBackend` selects the text decoder's backend. Left unset, the vision
encoder follows the bundle ([where a model runs](/docs/litertlm#where-a-model-runs)):
its declared `backend_constraint` (CPU when that allows it; Gemma 3n's vision
encoder declares GPU), else the NPU its section is compiled for, else CPU (the
Metal/WebGPU delegates can't prepare its ops). Set
`preferredVisionBackend` only where the section allows it —
`(await readLiteRtLmBundleInfo(path)).visionEncoder?.backendConstraint` shows what it
declares, and a backend it excludes is refused before the model loads;
`model.activeVisionBackend` says where it runs.

### Sending an image

The flag goes in **two** places: on `getActiveModel` it loads the vision encoder,
on `openChat` the session declares it will send images. `.litertlm` inherits the
model's flag, but MediaPipe `.task` does not — on Android a chat created
without it **drops the image and answers about the text alone**, with no error and
no log in a release build. On iOS a `.task` chat opened with the flag fails: use a
`.litertlm` model there. On web the chat follows the model instead: an image sent
to a model loaded without `supportImage: true` throws `ArgumentError`. Set it in
both places either way.

```dart
// Text + Image
final message = Message.withImages(
  text: "What's in this image?",
  imageBytes: [imageBytes],
  isUser: true,
);

// Image only
final imageMessage = Message.imagesOnly(imageBytes: [imageBytes], isUser: true);

final chat = await model.openChat(supportImage: true);
await chat.addQueryChunk(message);
final response = await chat.generateChatResponse();

// Check if a message contains an image
if (message.hasImage) {
  print('This message contains an image');
}
```

### Vision tokens per image

`visualTokenBudget` on `openChat` or `openSession` sets how many vision tokens
an image may take. A smaller budget can speed up image processing at the cost of
detail. The model file decides which values it takes (Gemma 4 E2B: 70, 140 and
280); left unset, it uses its own default:

```dart
final chat = await model.openChat(supportImage: true, visualTokenBudget: 140);
```

A value the model file does not have, or a budget on a chat without images,
throws `ArgumentError`. This option and [video](#video) need an engine that
supports them; another throws `UnsupportedError`.

<Info>

flutter_edge_ai automatically handles common image formats (JPEG, PNG, etc.) when
using `Message.withImages()` or `Message.withImage()`. The GPU backend speeds up
text decoding; the encoders run where the bundle says
(`model.activeVisionBackend`, `model.activeAudioBackend`): on Gemma 4 image and
audio encoding run on the CPU, on Gemma 3n image encoding runs on the GPU and
audio encoding on the CPU. Neither audio encoder accepts the GPU (see below).

</Info>

## Audio (voice input)

Audio input works with `.litertlm` models that include the audio encoder — e.g.
**Gemma 4 E2B/E4B** and **Gemma 3n** `.litertlm`, and **VibeVoice-ASR** for
transcription (see [Models](/docs/models)).

| Platform | Audio support |
|---|---|
| Android | ✅ Full |
| iOS | ✅ Full (on the Simulator, CPU only) |
| Desktop (macOS/Windows/Linux) | ✅ `.litertlm` only (via FFI) |
| Web | ✅ `.litertlm`: Gemma 4 E2B's GPU export on `@litert-lm/core` 0.21.0 |

Enable audio with `supportAudio: true`:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  preferredBackend: PreferredBackend.gpu,        // text decoder
  supportImage: true,
  supportAudio: true,                            // the encoder follows the bundle
);
```

Sending audio is `Message.withAudio` — and `audioBytes` is a whole WAV file,
16 kHz mono, header included (the opposite of `flutter_edge_ai_speech`, whose
`transcribe` takes raw PCM):

```dart
final chat = await model.openChat(supportAudio: true);
await chat.addQueryChunk(Message.withAudio(
  text: 'What is said in this recording?',
  audioBytes: wavBytes,
  isUser: true,
));
final response = await chat.generateChatResponse();
```

<Warning>

Audio input needs a model that includes the audio encoder: `.litertlm` on
Android, iOS and desktop, and on the web Gemma 4 E2B's GPU export. The Gemma
3n MediaPipe `.task` files carry none (`TF_LITE_AUDIO_ENCODER`), and MediaPipe
on the web takes no audio. Leave
`preferredAudioBackend` unset: the encoder follows the bundle, and the
published Gemma 4 and Gemma 3n audio encoders declare `backend_constraint`
cpu, so `PreferredBackend.gpu` is refused for them
(`(await readLiteRtLmBundleInfo(path)).audioEncoder?.backendConstraint` shows it).
`preferredBackend` only moves the text decoder.

</Warning>

### Order of images, audio and text

The chat template renders a message's parts in the order they arrive, so the
order is chosen by the model type:

- `ModelType.gemma4`: images, then the text, then the audio, as the
  [Gemma 4 model card](https://huggingface.co/google/gemma-4-E2B-it) asks.
  With the audio first it refuses spoken requests ("I don't have any audio
  input") more often.
- Every other type: images, then the audio, then the text.

A model whose template expects another order takes `multimodalOrder`:

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  supportAudio: true,
  multimodalOrder: MultimodalOrder.imagesAudioText, // audio before the text
);
```

`MultimodalOrder.imagesTextAudio` and `MultimodalOrder.imagesAudioText` are the
two presets, and `MultimodalOrder.forModelType(type)` returns the one a type
gets. Any other order is `MultimodalOrder(images:, audio:)`, a `MediaPosition`
(`beforeText`, the default, or `afterText`) for each:

```dart
// The text first, then the images, then the audio.
const textFirst = MultimodalOrder(
  images: MediaPosition.afterText,
  audio: MediaPosition.afterText,
);
```

Media on the same side of the text keep a fixed order, images before audio,
and several images keep the order they were given in. A message with no text
still carries its empty text part, so an audio-only message is the same in
every order.

Only the native `.litertlm` engine reads it.

## Video

`Message.withVideo` sends a video as frames: encoded images in order, like the
images of `Message.withImages`. `fps` is how many frames per second they stand
for; left out, the engine uses its default.

```dart
// frames: List<Uint8List>, one JPEG or PNG per frame
await chat.addQueryChunk(Message.withVideo(
  text: 'What happens in this clip?',
  frames: frames,
  fps: 1,
  isUser: true,
));
final response = await chat.generateChatResponse();
```

flutter_edge_ai does not decode video files: extract the frames first. A chat
refuses the message before it changes anything when its session takes no video.
An empty `frames`, or an `fps` that is not finite and above 0, throws
`ArgumentError`. The message's `type` stays `MessageType.text`, so check
`message.videoFrames.isNotEmpty`. The chat counts each frame as one image when it
estimates the context, so send few frames and a large `maxTokens`.

## Vision and audio with the text model on the NPU

`preferredBackend: PreferredBackend.npu` moves only the text decoder (see
[NPU](/docs/litertlm#npu) for the opt-in and the context size). The encoders keep
their own settings. The public Qualcomm Gemma 4 bundles compile only the text
model for the NPU, so left unset both encoders run on the CPU
([where a model runs](/docs/litertlm#where-a-model-runs)). On Android you can
do better for images: with the public `gemma-4-E2B-it_qualcomm_sm8750.litertlm` the
vision encoder runs about 1.7 times faster on the GPU than on the CPU.

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  preferredBackend: PreferredBackend.npu,        // text decoder
  preferredVisionBackend: PreferredBackend.gpu,  // images ~1.7x faster than CPU
  supportImage: true,
  supportAudio: true,                            // audio encoder stays on CPU
);
```

- **Keep the audio encoder on CPU.** The SM8750 bundle declares no
  `backend_constraint`, so the GPU is not refused at load: the model loads,
  then creating a chat fails with `Failed to create conversation`, because the
  GPU delegate does not support the 5-D `ADD` ops of its audio encoder. The
  `…_qualcomm_qcs8275` bundle declares cpu for its audio encoder, so there the
  GPU is refused before the model loads.
- **`PreferredBackend.npu` for an encoder these bundles do not compile for the
  NPU is refused** before the model loads (`LiteRtLmBundleException`,
  `wrongBackend`).
- **A bundle whose encoders are compiled for the NPU** runs them on the NPU
  and refuses any other backend for them.
- `model.activeVisionBackend` and `model.activeAudioBackend` say where the
  encoders run.

## Web limitations

The web `.litertlm` path (`@litert-lm/core` 0.21.0, early preview) takes images
and audio with Gemma 4 E2B's GPU export (`LiteRtLmModels.gemma4E2bIt.webGpu`,
installed with `WebStorageMode.streaming`): load it with `supportImage` and
`supportAudio`; the vision encoder runs on the GPU and the audio encoder on the
CPU. Without them an image or audio message throws `UnsupportedError`. On the
web `maxNumImages` is the number of images a whole conversation holds (unset:
1), not a message's; an image past it is refused before it is sent.
**MediaPipe `.task` web** models take images too (MediaPipe LLM Inference is
maintenance-only — see [MediaPipe](/docs/mediapipe)). See
[Troubleshooting](/docs/troubleshooting#litert-lm-on-web-early-preview) for the
full web `.litertlm` feature matrix.

## Troubleshooting multimodal

- Ensure the model has a vision (or audio) encoder — see [Models](/docs/models).
- Set `supportImage: true` when creating the model (and `supportAudio: true` for audio).
- Check device memory — multimodal models require more RAM.
- Use the GPU backend for faster text decoding. The vision and audio encoders
  follow the bundle when unset (its `backend_constraint`, else the NPU it is
  compiled for, else CPU); set `preferredVisionBackend`/`preferredAudioBackend`
  only where the section allows it, or the load is refused.
- After `stopGeneration()` on a `.litertlm` model on Android, iOS or desktop the
  chat keeps working, and the images and audio from earlier turns stay in its
  context.
