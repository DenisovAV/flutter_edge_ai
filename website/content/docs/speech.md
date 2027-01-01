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
**Qwen3-TTS** (multilingual) and **Inflect-Nano-v2** (fast) TTS work end-to-end.
`TtsModelType.kokoro` and `TtsModelType.supertonic` have no pipeline:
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
  flutter_edge_ai: ^2.9.7
  flutter_edge_ai_speech: ^0.8.2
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

A Whisper exported as an ORT-GenAI folder runs through `OnnxSttBackend` of
`flutter_edge_ai_onnx` instead, on macOS arm64, Linux x64 and Android arm64
so far, with the same recognizer API: see
[ONNX Runtime](/docs/onnx#speech-to-text--onnxsttbackend).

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
commit (`LiteRtSpeechModels`):

```dart
await FlutterEdgeAi.installStt()
    .fromCatalog(LiteRtSpeechModels.whisperTiny.f32)
    .install();
```

`installTts().fromCatalog(LiteRtSpeechModels.matchaTts.bundle)` does the same
for a voice. Every build, and where it has run: [Model Registry](/docs/registry).

`installStt().fromHuggingFace(repo)` and `installTts().fromHuggingFace(repo)`
take a catalog repo's id instead: they install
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
(`.modelFromNetwork(url, token: ...)`); [where each token is
sent](/docs/getting-started#where-the-hugging-face-token-goes).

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

A Whisper `.tflite` you export yourself with litert-torch has a stateful decoder
(one token, a step and the KV cache) instead of the catalog's stateless one; it
installs with `modelFromFile(…)`/`modelFromNetwork(…)` and `SttModelType.whisper`
like any other. The file is litert-torch's `asr_model.tflite`, which
`litert_torch.generative.export_hf … --task=automatic_speech_recognition` keeps
only with `--keep_temporary_files=True`. The decoder is read from the file at
load; an export whose KV outputs are out of order fails at the first
transcription. The `.litertlm` container litert-torch writes beside it loads
too, and so do litert-community's `whisper_tiny_30s_i8*.litertlm`: its model
section is copied once to the app's cache and reused, its metadata must say
Whisper, and any input setting or prompt it states must be STT's (16 kHz,
30 s, 80 mel bins, the English prompt), and `tokenizer.json` is still
installed beside it (run on Linux x64 CPU and GPU and the Adreno 616 phone,
CPU and GPU).
For Whisper tiny and base f32 the stateful export gave the catalog
file's tokens on Linux x64 CPU and GPU (Vulkan), macOS CPU and Metal, the iOS
simulator and an Android phone with an Adreno 616 (CPU and GPU); Windows and the
NPU builds were not run with it.

### Models on phones

Typical cost on a flagship phone, for one 5 s window
([#747](https://github.com/DenisovAV/flutter_edge_ai/issues/747)):

| File | Backend | Per window | Memory |
|------|---------|------------|------------------|
| `moonshine_tiny_5s_f32.tflite` | GPU | ~0.25 s | ~0.44–0.68 GB |
| `moonshine_tiny_5s_f32.tflite` | CPU | ~0.8 s | ~0.36 GB |
| `parakeet_ctc_0.6b_5s_i8.tflite` | CPU | ~1.5 s | ~0.83 GB |
| `parakeet_ctc_0.6b_5s_f32.tflite` | CPU | ~2.4 s | ~2.4 GB |

- **Parakeet on a phone:** use the int8 file on the CPU. It gives the same text as
  the f32 file. On the GPU, the f32 file and, on phones with 8 GB of memory or
  less, the int8 file take so much memory that the system ends the app during
  `getActiveStt`.
- **Matcha on the GPU** is several times faster than on the CPU. Its neural G2P
  always runs on the CPU.
- **Inflect-Nano-v2 on the GPU** needs the catalog's
  `LiteRtSpeechModels.inflectNanoV2.bundle` (about 50 MB), which adds the
  fixed-length graphs the GPU runs. Another install is refused on the GPU, naming
  the missing files. A clause of more than about 40 words without punctuation is
  spoken in parts. On a low-end GPU the CPU is faster.
- **A bad number on the GPU** (a NaN or an infinity in a Matcha or Inflect graph)
  fails the synthesis with a `StateError` that names the graph. Use
  `PreferredBackend.cpu` then.
- On low-end Adreno GPUs the first load is tried twice, with a WARNING in the
  native log.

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
are merged by time. On English read speech that is about 2.6% word errors, against
5.3% for plain 5 s chunks. The int8 build keeps up with a microphone on a phone's
CPU; on a slow or hot phone use `balanced`, which does half the work.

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
`probabilities(pcm)` returns the raw probability of every 32 ms frame. A frame
takes under 1 ms. Silero hears any voice: barge-in needs the microphone's echo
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

The Matcha repo is public, so no HuggingFace token is required. The same text gives
the same audio every time on one device.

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
is reserved and never emitted; its `case` is there because the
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

A model with an audio encoder (Gemma 4 or Gemma 3n E2B/E4B, as `.litertlm`) can take the recording itself,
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
- **Barge-in keeps the recordings.** After an interrupted reply, a `.litertlm`
  chat keeps the interrupted turn and what was said in earlier audio turns.
- **The format.** `runAudioTurn` takes the same 16 kHz mono 16-bit PCM as
  `runTurn`. `runAudioTurn` adds the WAV header, because a `.litertlm` model
  decodes an audio file, not bare samples.
- **The flags.** `supportAudio` on `getActiveModel` creates the engine with its
  audio encoder. `openChat` takes it from the model unless you pass it, and
  the chat's flag is what `fromChat` checks: on a chat whose `supportAudio` is
  false, `runAudioTurn` throws a `StateError`.
- **Native only**, like the rest of this package.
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

On macOS the app needs a macOS 14.0 deployment target, see
[Desktop → macOS](/docs/desktop#macos).

On Android, speech (STT + TTS), like everything backed by `libLiteRtLm`, is **arm64-only** and
requires **minSdk 30** — see
[Installation → Android architecture](/docs/installation#android-architecture-support).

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
