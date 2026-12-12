---
title: Speech
description: On-device speech for flutter_edge_ai — transcribe audio and synthesize speech fully offline. moonshine / Whisper / Parakeet STT + Matcha / Qwen3 / Inflect TTS, plus a voice loop, via the LiteRT C API and dart:ffi.
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

`flutter_edge_ai_speech` is an opt-in satellite package that adds **on-device
speech** — speech-to-text and text-to-speech — to flutter_edge_ai. It runs
**selectable** models locally through the LiteRT C API + `dart:ffi` — no cloud,
no streaming a mic to a server.
You choose the model with `SttModelType` / `TtsModelType` and a profile-driven,
model-agnostic pipeline resolves the matching runtime, so it isn't tied to one
model. **moonshine**, **Whisper**, and **Parakeet** STT and **Matcha**,
**Qwen3-TTS** (multilingual) and **Inflect-Nano-v2** (fast) TTS work end-to-end
today. `TtsModelType.kokoro` and `TtsModelType.supertonic` have no pipeline:
using either throws `UnimplementedError`.

<Info>

Speech is a separate package so apps that don't need it don't ship the model or
the extra native surface. Its native libraries come from
<code>litertlm_dart</code>, which owns the shared <code>libLiteRtLm</code>
bundle that <code>flutter_edge_ai_litertlm</code> uses too — no separate native
download.

</Info>

## Install

Add the core and the speech package. `flutter_edge_ai_speech` pulls in
`litertlm_dart` (which owns the shared `libLiteRtLm` native bundle) and
`flutter_edge_ai_litertlm` transitively. Add `flutter_edge_ai_litertlm`
yourself only when you also run `.litertlm` inference, and never
`litertlm_dart`: `flutter_edge_ai_litertlm` and `flutter_edge_ai_speech`
constrain the version they need.

```
dependencies:
  flutter_edge_ai: ^2.9.0
  flutter_edge_ai_speech: ^0.7.4
```

## Register the backend

STT is opt-in: pass `LiteRtSttBackend()` to `initialize()`. The backend is a
pure factory — the *model* is chosen per-install via `SttModelType`, not by the
backend.

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';

await FlutterEdgeAi.initialize(
  sttBackends: const [LiteRtSttBackend()],
);
```

## Install a model + transcribe

Install moonshine-tiny (model + tokenizer) once, then transcribe raw PCM. The
recognizer is created lazily by `getActiveStt()`.

```dart
// One-time install (downloads to the app's local storage).
await FlutterEdgeAi.installStt()
    .modelFromNetwork(
      'https://huggingface.co/litert-community/moonshine-tiny/resolve/main/moonshine_tiny_5s_f32.tflite',
    )
    .tokenizerFromNetwork(
      'https://huggingface.co/moonshine-ai/moonshine/resolve/main/ctranslate2/tiny/tokenizer.json',
    )
    .ofType(SttModelType.moonshine)
    .install();

final recognizer = await FlutterEdgeAi.getActiveStt();

// pcm: 16 kHz mono 16-bit little-endian PCM bytes (Uint8List) — e.g. the data
// chunk of a WAV, or frames from a recorder. moonshine-tiny handles up to ~5 s.
final transcript = await recognizer.transcribe(pcm);
print(transcript); // "She had ... watch for all year."

await recognizer.close();
```

A catalog build installs the model and its tokenizer pinned to a Hugging Face
commit (`LiteRtSpeechModels`, from `flutter_edge_ai_speech` 0.5.13):

```dart
await FlutterEdgeAi.installStt()
    .fromCatalog(LiteRtSpeechModels.whisperTiny.f32)
    .install();
```

`installTts().fromCatalog(LiteRtSpeechModels.matchaTts.bundle)` does the same
for a voice. Every build, and where it has run: [Model Registry](/docs/registry).

`installStt().fromHuggingFace(repo)` and `installTts().fromHuggingFace(repo)`
(with `flutter_edge_ai` 2.9.0) take a catalog repo's id instead: they install
the variant `CatalogModel.variantFor` picks for this platform, as
`fromCatalog` of it does, and print which one. A build compiled for an NPU, or
a repo outside the catalog, goes through `fromCatalog` or the files' own URLs
(`modelFromNetwork(…).tokenizerFromNetwork(…).ofType(…)`,
`fromNetwork(baseUrl).ofType(…)`).

### Output language (Whisper)

Whisper's shipped checkpoints are multilingual, and the output language is one
token in the decoder's seed prompt. The install above is moonshine, which has no
language token — `language:` throws `ArgumentError` on it. Install Whisper first:

```dart
await FlutterEdgeAi.installStt()
    .modelFromNetwork('https://huggingface.co/litert-community/whisper-tiny/resolve/main/whisper_tiny_30s_f32.tflite')
    .tokenizerFromNetwork('https://huggingface.co/openai/whisper-tiny/resolve/main/tokenizer.json')
    .ofType(SttModelType.whisper)
    .install();
```

Then set a default, or override a single call:

```dart
final recognizer = await FlutterEdgeAi.getActiveStt(language: 'de');
final german = await recognizer.transcribe(germanPcm);

// Same recognizer, one call in French — nothing is reloaded.
final french = await recognizer.transcribe(frenchPcm, language: 'fr');
```

`getActiveStt` returns a process-wide singleton, and calling it again with a new
`language` retargets that recognizer rather than rebuilding it — so you never
need to `close()` just to change language. Calling it with **no** `language`
clears the default you set earlier, back to the checkpoint's own `'en'`.

The code is Whisper's own, without the delimiters (`'en'`, `'de'`, `'uk'`), and
it defaults to `'en'`. It changes what the model WRITES, not what it hears:
asking for `'en'` on German audio returns an English translation, not an error.
An unknown or malformed code throws `ArgumentError`, as does any language on
moonshine or Parakeet — neither has a language token to set.

The moonshine repos are public, so no HuggingFace token is required. For gated
models pass a token to `initialize(huggingFaceToken: ...)` or per source
(`.modelFromNetwork(url, token: ...)`).

## Audio format

`transcribe()` takes **raw 16 kHz mono 16-bit little-endian PCM** (`Uint8List`)
— moonshine-tiny consumes samples directly, with no mel frontend. Configure your
recorder for 16 kHz / mono / 16-bit PCM. Starting from a WAV file, locate its
`data` chunk instead of skipping a fixed 44 bytes: recorders add `LIST`, `fact`
or padding chunks, and on iOS a multi-kilobyte `FLLR` block, so a fixed skip
feeds header bytes in as audio.

Each model also has a fixed window — 5 s for moonshine and Parakeet, 30 s for
Whisper. Shorter audio is zero-padded; **longer audio is silently truncated**, so
a 40-second clip on Whisper returns the first 30 seconds with no error. Split
long recordings yourself.

### Models on phones

Measured on a Galaxy S23 (Snapdragon 8 Gen 2, Adreno 740, 8 GB), one 5 s
window, steady state over repeated transcriptions
([#747](https://github.com/DenisovAV/flutter_edge_ai/issues/747)):

| File | Backend | Per window | Anonymous memory |
|------|---------|------------|------------------|
| `moonshine_tiny_5s_f32.tflite` | GPU | ~0.25 s | ~0.44–0.68 GB |
| `moonshine_tiny_5s_f32.tflite` | CPU | ~0.8 s | ~0.36 GB |
| `parakeet_ctc_0.6b_5s_i8.tflite` | CPU | ~1.5 s | ~0.83 GB |
| `parakeet_ctc_0.6b_5s_f32.tflite` | CPU | ~2.4 s | ~2.4 GB |
| `parakeet_ctc_0.6b_5s_f32.tflite` | GPU | does not load | — |

- Parakeet f32 does not load on the GPU of that phone: the system kills the
  app during `getActiveStt`, before the first transcription. Use the int8 file
  from the same repository, `parakeet_ctc_0.6b_5s_i8.tflite`, on the CPU: it
  transcribed the same text as the f32 file.
- On the GPU, speech-to-text, Matcha and Inflect ask LiteRT for fp32; Qwen3
  keeps LiteRT's defaults. At LiteRT's default (fp16), moonshine f32 returned NaN
  logits at its first decode step on Adreno 740; with the fp32 request it
  transcribes the same text as on the CPU, about three times faster. Whisper
  tiny gave the same text in both modes, with no NaN: 4.6–5.0 s per 30 s window
  with the request over two runs, ~4.7 s without it in one run on an
  experimental build. For speech-to-text measured on Adreno 740 only, not on
  Mali, Metal or WebGPU.
- The int8 (`_i8`) files compile on the GPU from `litertlm_dart` 0.20.1+1
  (`native-v0.20.1-a`, which `flutter_edge_ai_litertlm` 1.23.1 allows:
  `flutter pub upgrade`); before it they failed there (LiteRT status 3).
  Measured on macOS Metal (an M-series Mac): moonshine, whisper and parakeet
  int8 transcribe word for word as on the CPU. On a Galaxy A05s (Adreno 610),
  a Galaxy S25 Ultra (Adreno 830) and a Pixel 8a (Mali-G715), with this
  package's next release: moonshine int8 gives the f32 model's transcript,
  whisper tiny int8 is one split word and one substitution away from the
  CPU's; parakeet int8 matched the CPU on the S25 Ultra and the Pixel 8a. On
  an earlier build of `native-v0.20.1-a` Android's low-memory killer stopped
  parakeet int8 on a Galaxy A05s (4 GB) and on the GPU of a Galaxy S23
  (8 GB): on such a phone run it on the CPU. Not run on an iPhone.
- Matcha TTS on the GPU needs `flutter_edge_ai_speech` 0.7.2 with
  `litertlm_dart` 0.20.1+1 (`native-v0.20.1-a`): up to `native-v0.20.1` its
  decoder gave wrong values on the GPU, without an error. It runs its text
  encoder, decoder and vocoder there with the fp32 request, and its neural
  G2P (`dp_g2p_matcha_fp16.tflite`, the fallback for words missing from its
  dictionary) always on the CPU: the Metal and Adreno 740 GPU delegates
  refuse ops of that graph, INT64 casts and reshapes among them (LiteRT
  status 504, which failed every GPU load of Matcha before). Measured on
  `native-v0.20.1-a`: on macOS Metal the same audio as the CPU (corr
  1.00000), five sentences in 0.17–0.34 s against 1.9–3.8 s, while at
  LiteRT's default (fp16) the decoder gave NaN there; on the GPU of a Galaxy
  A05s (Adreno 610), a Galaxy S25 Ultra (Adreno 830) and a Pixel 8a
  (Mali-G715), with an earlier build of this release that did not yet have
  the checks below, the CPU's audio (correlation 1.0000). Not run on an
  iPhone or the iOS simulator. On any backend, a NaN or an infinity in
  Matcha's graph outputs fails the synthesis with a `StateError` naming the
  graph, instead of reaching the audio; wrong finite values are not
  detected, so on a GPU family not listed here compare the audio with
  `PreferredBackend.cpu`. With an older version run Matcha on the CPU:
  6.9–8.0 s for a sentence of 3.4 s over three runs on a Galaxy S23's CPU.
- Inflect-Nano-v2 runs on the GPU only from its fixed-length graphs (#923): a
  GPU delegate refuses the pair that takes any length. The catalog's
  `LiteRtSpeechModels.inflectNanoV2.bundle` installs both sets (about 50 MB:
  the any-length pair the CPU runs and the fixed-length set the GPU runs),
  with `flutter_edge_ai` 2.9.0 or later. An install without them (`fromNetwork`
  and the other sources install the type's manifest) is refused on the GPU,
  naming the files; on the CPU it runs as before. Measured with the catalog
  bundle on macOS Metal (Mac mini M5 Pro, 2026-12-11): five sentences, each
  correlating 0.9994-0.9999 with the CPU's audio, at the same length.
  On the GPU its neural G2P (Matcha's) still runs on the CPU, and a clause
  longer than the GPU text encoder takes (512 token ids, about 40 words
  without punctuation) is spoken in parts split at word boundaries, each part
  normalized on its own. On the GPU a NaN or an infinity in its graph
  outputs, a phoneme of more than 1024 frames or of none, a part of more
  than 8192 frames, or a scale or mean that would overflow the float32
  latent fails the synthesis with a `StateError` naming the graph. On the
  CPU, as before, a NaN sample becomes silence, a phoneme's duration is
  clamped to 1024 frames (one that overflows is 1 frame, one that underflows
  is dropped) and a clause is cut at 8192 frames (about 87 s). Wrong finite
  values are not detected. Inflect's catalog bundle on the Android GPU, measured
  2026-12-12: each of five sentences correlates 0.9994-0.9999 with the CPU's
  audio on a Mali-G715 (Pixel 8a) and an Adreno 610 (Galaxy A05s); on the
  Adreno 610 the GPU is 2-4 times slower than the CPU.
- On an Adreno 610 (Galaxy A05s) a GPU speech model loads from
  `litertlm_dart` 0.20.1+1 after one retry with a lower OpenCL work-group
  limit (its `flash_sdpa` kernel at 32 work items), with one WARNING in the
  native log. Before it the load failed with a `StateError`
  (`LiteRtCreateCompiledModel … failed on the gpu`).

## Streaming speech-to-text (Parakeet)

Parakeet CTC also transcribes audio as it arrives. Its recognizer's
`streaming` is not null; for moonshine and Whisper it is null and
`transcribeStream` fails with `UnsupportedError` when listened to.

```dart
final recognizer = await FlutterEdgeAi.getActiveStt();

await for (final update in recognizer.transcribeStream(microphonePcm16kMono)) {
  transcript.write(update.confirmedDelta); // final from here on
  showTail(update.unconfirmed);            // may still change
  if (update.endpoint) { /* the utterance is complete */ }
}
// At a voice activity detector's end of utterance: await recognizer.flush();
```

The batch model reads overlapping 5 s windows (`StreamingLatency.lowLatency`:
a window every 1.25 s, the default; `balanced`: every 2.5 s) and their words
are merged by time. On LibriSpeech test-clean (int8, Mac CPU) that is 2.65%
WER at `lowLatency` and 2.63% at `balanced`, against 5.33% for plain 5 s
chunks; 2.52% and 2.31% on audio held out from tuning the merge. At
microphone pace one 5 s window takes 235 ms on a Galaxy S24 and 661 ms on a
Galaxy A34 (CPU, int8), so both presets keep up; on the Mac's Metal GPU the
f32 build streams 8.8 s in 0.66 s.

- Audio must already be 16 kHz mono 16-bit PCM: record at 16 kHz, or
  resample. The recognizer copies what it keeps of a chunk, so a recorder
  may reuse its buffer, and stopping the recorder stays the app's job.
- One stream runs at a time; `transcribe` calls made meanwhile wait their
  turn between two windows.
- Audio that piles up faster than the model keeps up with is held up to
  `TranscribeStreamOptions.maxBufferedAudio` (10 s), then the stream ends
  with `SpeechStreamOverrunException`; `balanced` halves the work.
- `flush()` closes an utterance without ending the stream: the next update
  with `endpoint` true confirms everything heard before it.

## Voice activity detection

`VoiceActivityDetector` finds speech in 16 kHz mono 16-bit PCM with Silero
VAD v6.3 (MIT), which ships with `flutter_edge_ai_speech` as a 1.25 MB asset:
nothing to install or download. It runs on the CPU in a worker isolate of
its own. Native platforms only.

```dart
final vad = await VoiceActivityDetector.create();
await for (final event in vad.detect(microphonePcm16kMono)) {
  switch (event) {
    case VadSpeechStart(:final startSample): /* speech began */
    case VadSpeechEnd(:final startSample, :final endSample, :final reason):
      /* the utterance is pcm[2 * startSample, 2 * endSample) */
  }
}
await vad.close();
```

A start is reported once the speech has lasted `VadOptions.minSpeech`
(250 ms), timed back to where it began, and at most about 0.9 s after it with
the defaults: keep that much audio, plus `speechPad` and one chunk, to hand
the whole utterance to speech-to-text. An utterance ends after `minSilence`
(600 ms) of silence, at `maxUtterance` (30 s), or when the input ends.
`probabilities(pcm)` returns the raw probability of every 32 ms frame. On
LibriSpeech with known pauses it missed no utterance and started on no noise
down to 10 dB SNR, and ended an utterance a median 0.62-0.68 s after the
speech; measured on a Mac, a Galaxy S24 and a Galaxy A34 (0.2-0.8 ms per
frame). Silero hears any voice: barge-in needs the microphone's echo
cancellation, or the microphone off while the reply plays.

## Text-to-speech (Matcha)

TTS is opt-in the same way: pass `LiteRtTtsBackend()` to `initialize()`, then
install a voice and synthesize. **Matcha** (`litert-community/Matcha-TTS`) runs a
3-graph LiteRT pipeline (text-encoder → CFM decoder → HiFi-GAN vocoder), with a
neural G2P graph for words missing from its dictionary, fully
on-device and returns 16-bit PCM at 22050 Hz.

```dart
await FlutterEdgeAi.initialize(
  ttsBackends: const [LiteRtTtsBackend()],
);

// One-time install of the Matcha bundle (downloads to the app's local storage).
await FlutterEdgeAi.installTts()
    .fromNetwork('https://huggingface.co/litert-community/Matcha-TTS/resolve/main/')
    .ofType(TtsModelType.matcha)
    .install();

final synth = await FlutterEdgeAi.getActiveTts();
final pcm = await synth.synthesize('Hello world.'); // Uint8List, 16-bit PCM
// Wrap with a 44-byte WAV header (synth.sampleRate == 22050, mono) to play it.
await synth.close();
```

The Matcha repo is public, so no HuggingFace token is required. Synthesis is
deterministic on a given arch — byte-identical on arm64, with imperceptible
low-float-bit divergence on x86_64.

### Qwen3-TTS (multilingual)

A second TTS family is selectable via `TtsModelType.qwen3` — an autoregressive
codec-LM (`litert-community/Qwen3-TTS-12Hz-0.6B-Base`, ~1.9 GB) that speaks 10
languages plus `'auto'` detection, picked with `getActiveTts(language:)`. Unlike
STT, the language is fixed when the synthesizer is created — `synthesize()` takes
no language — and `getActiveTts` returns a singleton, so asking it for a different
language throws `StateError` until you `close()` the current one (Matcha and
Inflect ignore the language, but this check applies to them too). Same
install/synthesize API as Matcha, but heavier: CPU-only, 24 kHz output, RTF≈3
(~3 s of compute per 1 s of audio), and needs a 6 GB-RAM-class device.

```dart
// A pinned revision: the repo's main branch has moved these files to legacy/.
await FlutterEdgeAi.installTts()
    .fromNetwork('https://huggingface.co/litert-community/Qwen3-TTS-12Hz-0.6B-Base/resolve/5ad41057956abe19b6a3b78e677a0356ea606663/')
    .ofType(TtsModelType.qwen3)
    .install();

// language is a full lowercase name from qwen3SupportedLanguages ('english',
// 'german', … 10 of them) or 'auto' — not an ISO code, and ignored by Matcha.
final synth = await FlutterEdgeAi.getActiveTts(language: 'french');
final pcm = await synth.synthesize('Bonjour le monde.'); // Uint8List, 16-bit PCM
await synth.close();   // close before asking for another language
```

### Inflect-Nano-v2 (fast)

For snappy spoken replies, `TtsModelType.inflect` selects Inflect-Nano-v2 — a
tiny VITS voice (`sasha-denisov/inflect-nano-v2-litert`) and the fastest of the
three: it synthesizes much faster than it speaks. English-only; it reuses
Matcha's phonemizer bundle, so those G2P files are fetched cross-repo
automatically — about 36 MB in all, of which its own two networks are 8 MB.
The catalog's `LiteRtSpeechModels.inflectNanoV2.bundle` adds the fixed-length
graphs the GPU runs: about 50 MB.

```dart
await FlutterEdgeAi.installTts()
    .fromNetwork('https://huggingface.co/sasha-denisov/inflect-nano-v2-litert/resolve/main/')
    .ofType(TtsModelType.inflect)
    .install();

final synth = await FlutterEdgeAi.getActiveTts();
final pcm = await synth.synthesize('Hello there!'); // Uint8List, 16-bit PCM @ 24 kHz
await synth.close();
```

### Voice files shipped with the app

`fromNetwork` is one of five sources for the same bundle. `fromCatalog`
installs a pinned build; the other three take it from the app or the device, and a voice installed from any of them is active
again after a restart:

| Source | Where the files are | Copied into app storage | Platforms |
|---|---|---|---|
| `fromAsset('assets/tts/matcha/')` | Flutter assets | yes | Android, iOS, desktop |
| `fromFile('/path/to/matcha')` | a directory on disk | no, used in place | Android, iOS, desktop |
| `fromBundled()` | native resources | once on Android, not on iOS | Android, iOS |

```dart
// pubspec.yaml lists the directory: flutter: assets: [assets/tts/matcha/]
await FlutterEdgeAi.installTts()
    .fromAsset('assets/tts/matcha/')
    .ofType(TtsModelType.matcha)
    .install();
```

- **Layout.** An asset or file directory mirrors the Hugging Face repo: Qwen3's
  tables stay in `tables/` and its demo voice in `voices/`, and Inflect's four
  Matcha G2P files sit next to its own two. Flutter does not include asset
  subdirectories recursively, so list each one in `pubspec.yaml`.
- **Bundled names.** Each resource is the file name prefixed with the type —
  `matcha__config.json`, `qwen3__tokenizer.json` — in
  `android/app/src/main/assets/models/` on Android and in the Runner target on
  iOS.
- An incomplete bundle fails, naming every missing file, before it replaces the
  voice you have. If a switch fails partway (a lost connection), the voice stays
  inactive until `install()` is run again, rather than mixing two bundles.
- `fromFile` uses your files in place, and they stay yours: `uninstallTts()`
  leaves them where they are, and so does installing from another source later.
- **App updates.** A bundled voice is current after an update: Android copies
  it again from the new APK, iOS reads the bundle. An asset install of the same
  directory is kept as it was, so ship a changed voice in a new asset directory.
  iOS moves the app's data directory on update, so an app that uses `fromFile`
  should call `install()` at launch; it only registers the files again.
- An asset install keeps two copies, one in the app package and one in app
  storage, so for the 1.9 GB Qwen3 bundle prefer `fromNetwork` or `fromFile`.
- TTS does not run on web, so `install()` throws `UnsupportedError` there.

## Voice loop

`VoiceSession` chains STT → LLM → TTS into one push-to-talk turn — transcribe,
generate a chat reply, synthesize it — streamed back as `VoiceEvent`s. Build
one with `VoiceSession.fromChat`, which wraps an `InferenceChat`. A tools-free
chat is the plain speech-to-speech loop; pass `onToolCall` to run function calls
inside a spoken turn (see [Tool calling](#tool-calling-in-the-voice-loop) below).

The loop needs an LLM as well as the two speech models: add
`flutter_edge_ai_litertlm`, register `inferenceEngines: [LiteRtLmEngine()]` in
`initialize`, and install a `.litertlm` model (see [LiteRT-LM](/docs/litertlm)) —
otherwise `getActiveModel` throws a `StateError` — `No active inference model set`
when no model is installed, or `No inference engine can handle this model
(ModelFileType.litertlm)…` when the engine is not registered.

```dart
final recognizer = await FlutterEdgeAi.getActiveStt();
final synthesizer = await FlutterEdgeAi.getActiveTts();
final chat = await (await FlutterEdgeAi.getActiveModel(maxTokens: 1024))
    .openChat(tokenBuffer: 256, maxOutputTokens: 128); // no tools, short replies

final session = VoiceSession.fromChat(
  recognizer: recognizer, chat: chat, synthesizer: synthesizer);

await for (final event in session.runTurn(pcm16kMono)) {
  switch (event) {
    case VoiceTranscriptEvent(:final text): /* show */
    case VoiceReplyTextEvent(:final chunk): /* stream */
    case VoiceReplyAudioEvent(:final pcm, :final sampleRate): /* play */
    case VoiceTurnInterruptedEvent(): /* stop player */
    case VoiceTurnCompleteEvent(): case VoiceErrorEvent(): break;
  }
}
```

A failed stage — transcribe, generate or synthesize — arrives as a stream
error, so the `await for` throws: wrap it in `try`/`catch`. `VoiceErrorEvent`
is reserved in this release and never emitted; its `case` is there because the
switch must be exhaustive.

`VoiceSession` owns no microphone or player — the app captures and plays PCM
itself, same as the STT/TTS sections above. For barge-in, call
`await session.interrupt()` while a turn is in flight: it stops generation,
bounded-drains the reply stream, and the turn ends with a
`VoiceTurnInterruptedEvent` instead of `VoiceTurnCompleteEvent`.

### Streaming audio (lower time-to-first-audio)

By default the reply is synthesized in one shot after the LLM finishes — a single
`VoiceReplyAudioEvent(isFinal: true)`. Pass `streamAudio: true` to synthesize
clause-by-clause, overlapped with the LLM stream, so the first audio plays much
sooner: the turn emits a series of `VoiceReplyAudioEvent(isFinal: false)` chunks
followed by a zero-byte `isFinal: true` marker. The player must play the chunks
in order; per-clause synthesis has slightly flatter prosody at the clause joins
than synthesizing the whole reply at once.

```dart
final session = VoiceSession.fromChat(
  recognizer: recognizer, chat: chat, synthesizer: synthesizer,
  streamAudio: true,
);
```

### Tool calling in the voice loop

When the chat has tools, pass `onToolCall` — the turn is driven through core's
`InferenceChat.generateChatResponseWithTools` (run tool → feed the result back →
final answer, capped by `maxToolTurns`, cancelled on barge-in). `onToolCall` is
your tool implementation, exactly as in a text chat; only the final spoken answer
is synthesized.

```dart
final chat = await (await FlutterEdgeAi.getActiveModel(maxTokens: 1024))
    .openChat(tools: myTools, supportsFunctionCalls: true,
                toolChoice: ToolChoice.auto, maxOutputTokens: 128);

final session = VoiceSession.fromChat(
  recognizer: recognizer, chat: chat, synthesizer: synthesizer,
  onToolCall: (call) async => runMyTool(call), // returns the tool result map
);
```

For the full agent (skills / MCP), wrap an `AgentSession` in a `VoiceResponder`
and use `VoiceSession.custom`; `AgentSession.ask(…, isCancelled:)` makes barge-in
halt the agent loop before the next tool.

### Audio turns: the model hears the recording

A model with an audio encoder (Gemma 4 E2B/E4B) can take the recording itself,
not a transcript of it. `runAudioTurn` skips speech-to-text: the PCM goes to the
chat as audio, and the reply streams and is spoken exactly as in `runTurn`.

```dart
final model = await FlutterEdgeAi.getActiveModel(
  maxTokens: 4096,
  supportAudio: true, // loads the audio encoder
);
final chat = await model.openChat(supportAudio: true, maxOutputTokens: 128);
final session = VoiceSession.fromChat(
  recognizer: recognizer, chat: chat, synthesizer: synthesizer);

await for (final event in session.runAudioTurn(pcm16kMono)) {
  // the events of runTurn, without VoiceTranscriptEvent
}
```

- **Same turn, no STT.** There is no `VoiceTranscriptEvent`;
  `VoiceTurnCompleteEvent` and `VoiceTurnInterruptedEvent` carry an empty
  transcript. `streamAudio`, `interrupt()` and its bounded drain, a tools chat
  with `onToolCall`, and the one-turn-at-a-time `StateError` work as in
  `runTurn`. A recording under 2 bytes (a push-to-talk tap) completes with an
  empty `VoiceTurnCompleteEvent` without asking the model, as an empty
  transcript does. The recognizer is still required, and `runTurn` still uses
  it.
- **Barge-in keeps the recordings (`flutter_edge_ai_litertlm` 1.15.0).**
  After an interrupted reply, a `.litertlm` chat is rewound to before the
  stopped turn and keeps what was said in earlier audio turns. With 1.14.0 and
  earlier, and on the NPU, it rebuilds its conversation from the turns' text,
  and an audio turn has none: the model keeps its own replies but loses what
  was said.
- **The format.** `runAudioTurn` takes the same 16 kHz mono 16-bit PCM as
  `runTurn`. `runAudioTurn` adds the WAV header, because a `.litertlm` model
  decodes an audio file, not bare samples.
- **The flags.** `supportAudio` on `getActiveModel` creates the engine with its
  audio encoder. `openChat` takes it from the model unless you pass it, and
  the chat's flag is what `fromChat` checks: on a chat whose `supportAudio` is
  false, `runAudioTurn` throws a `StateError`.
- **Native only.** No web engine takes audio input.
- **A custom responder.** `VoiceResponder` takes an optional `respondToAudio`
  next to `respond`. It gets the recording as that WAV, ready for a `.litertlm`
  chat: an `AgentSession` takes it as is, with
  `respondToAudio: (wav) => agentTokens(agent.ask('', audioBytes: wav))`,
  where `agentTokens` is whatever maps your agent's events to text.

## Platform support

| Platform | Support |
|---|---|
| Android | ✅ FFI |
| iOS | ✅ FFI |
| macOS | ✅ FFI |
| Windows | ✅ FFI |
| Linux | ✅ FFI |
| Web | ❌ (the web arm is a stub that throws `UnsupportedError`) |

On macOS the app needs the same setup as every LiteRT-LM feature, see
[Desktop → macOS](/docs/desktop#macos): a macOS 14.0 deployment target, and
with Swift Package Manager off the `post_install` block in `macos/Podfile` (with
it on, from `flutter_edge_ai_litertlm` 1.19.0, nothing more). Without the
companion libraries STT and TTS fail to load, and the error says so
([#689](https://github.com/DenisovAV/flutter_edge_ai/issues/689)).

On Android, speech (STT + TTS), like everything backed by `libLiteRtLm`, is **arm64-only** and
requires **minSdk 30** — see
[Installation → Android architecture](/docs/installation#android-architecture-support).

On Windows, speech needs the litertlm fix from `flutter_gemma_litertlm` 1.7.0, which
every `flutter_edge_ai_litertlm` release has — earlier versions fail with
`CreateTensorBufferFromHostMemory` status 3. See
[Troubleshooting](/docs/troubleshooting#windows-embeddings-and-speech-fail-with-status-3).

## Model support

| Model | Task | Input | Status |
|---|---|---|---|
| **moonshine-tiny** | STT | raw PCM (seq2seq) | ✅ end-to-end |
| **Whisper / Parakeet** | STT | log-mel | ✅ end-to-end |
| **Matcha** | TTS | text (Glow-TTS + CFM) | ✅ end-to-end |
| **Qwen3-TTS** | TTS | text (AR codec-LM, 10 langs + `auto`) | ✅ end-to-end |
| **Inflect-Nano-v2** | TTS | text (VITS, English) | ✅ end-to-end |
| kokoro / supertonic | TTS | text | no pipeline: `UnimplementedError` |

Both pipelines are profile-driven (`SttModelProfile` / `TtsModelProfile`), so
adding a new model family is a new profile rather than a new backend.

**Writing this with a coding assistant?** `dart run skills@ get --all` installs [`flutter-edge-ai-speech`](/docs/package-skills), the skill that teaches it STT and TTS model choice, the 16 kHz mono PCM input contract, and the per-transcription output language.
