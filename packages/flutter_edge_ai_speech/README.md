# flutter_edge_ai_speech

> **Renamed from [`flutter_gemma_speech`](https://pub.dev/packages/flutter_gemma_speech).** Same package, new name:
> swap the dependency and the `package:flutter_gemma_speech/` imports; nothing on the device
> changes. See the [migration guide](https://flutteredge.ai/docs/migration).

On-device speech for [flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai) — STT,
TTS, voice activity detection and a `VoiceSession` voice loop — via the LiteRT C
API + `dart:ffi`. Opt-in package: add it only if your app needs speech-to-text,
text-to-speech, detecting speech in a microphone stream, or a push-to-talk voice
loop.

This package depends on `litertlm_dart`, which owns the shared `libLiteRtLm`
native bundle and exposes the LiteRT C API bindings (`LiteRtBindings`) used here,
and on `flutter_edge_ai_litertlm` for the catalog's NPU targets (`^1.25.0` on
the 0.8.x line).

**0.8.0** takes `litertlm_dart` `^0.21.0` (`native-v0.21.0`, LiteRT-LM
`v0.21.0`) and `flutter_edge_ai_litertlm` `^1.25.0`. The measurements below
were taken on `native-v0.20.1-a` unless they say otherwise.

## Status

- **STT** works end-to-end for **moonshine-tiny** (raw-PCM seq2seq), **Whisper**
  and **Parakeet** (log-mel) via `LiteRtSttBackend`. A seq2seq model's decoder
  is read from the file: the catalog's stateless one (token ids and a mask), or
  a stateful one (one token, a step and the KV cache), as litert-torch exports
  Whisper today. The two gave the same tokens for one checkpoint (Whisper tiny
  and base f32, on Linux x64 CPU and GPU (Vulkan), macOS CPU and Metal, the iOS
  simulator and an Android phone with an Adreno 616, CPU and GPU); separately
  quantized exports need not.
  An export whose KV outputs are out of order fails at the first
  transcription. A bare `.tflite` loads (litert-torch's `asr_model.tflite`,
  kept with `--keep_temporary_files`), and so does a Whisper `.litertlm`
  container (litert-torch's `model.litertlm`, litert-community's
  `whisper_tiny_30s_i8*.litertlm`): its model section is copied once to the
  app's cache, its metadata must say Whisper, and any input setting or prompt
  it states must be STT's (16 kHz, 30 s, 80 mel bins, the English prompt),
  and it still needs `tokenizer.json` (run on Linux x64 CPU and GPU and the
  Adreno 616 phone, CPU and GPU).
- **TTS** works end-to-end for **Matcha** (`litert-community/Matcha-TTS`, 22050 Hz
  — a 3-graph LiteRT pipeline: encoder → CFM decoder → HiFi-GAN vocoder,
  producing 16-bit PCM, plus a neural G2P graph for words missing from its
  dictionary), **Qwen3-TTS** and **Inflect-Nano-v2** (both 24000 Hz) via
  `LiteRtTtsBackend`; `kokoro`/`supertonic` are follow-ons.

Both backends are pure factories (`canHandle` always `true`) — the *model* is
selected per-install via `SttModelType` / `TtsModelType`, not the backend.

## Teach your AI assistant this package

```bash
dart run skills@ get --all
```

Installs the agent skills `flutter_edge_ai` bundles — this package depends on it, so they come with it. One of them, `flutter-edge-ai-speech`, covers STT and TTS model choice, the 16 kHz mono PCM input contract, and the Whisper output language — which is a property of a *transcription*, not of the loaded model.

## Usage

```dart
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';

await FlutterEdgeAi.initialize(
  sttBackends: [LiteRtSttBackend()],
  ttsBackends: [LiteRtTtsBackend()],
);

// Text-to-speech (Matcha): install the registry's bundle once (pinned to a
// Hugging Face commit), then synthesize.
await FlutterEdgeAi.installTts().fromCatalog(LiteRtSpeechModels.matchaTts.bundle)
    .install();

final synth = await FlutterEdgeAi.getActiveTts();
final pcm = await synth.synthesize('Hello world.'); // Uint8List, 16-bit PCM
print(synth.sampleRate); // 22050
await synth.close();
```

A recognizer's or synthesizer's `close()` frees its native model even
mid-request: requests that have not started fail with a `StateError`, the one in
flight finishes, and `close()` returns once the model is freed, printing a
warning if that takes over 30 s. Before 0.5.5 such a close could leave the model
resident.

A voice can also ship with the app: `fromAsset(directory)` and
`fromFile(directory)` take a directory laid out like the Hugging Face repo, and
`fromBundled()` (Android and iOS only) takes native resources named
`<type>__<file>` (`matcha__config.json`). See
[Voice files shipped with the app](https://flutteredge.ai/docs/speech#voice-files-shipped-with-the-app).

Speech-to-text installs a model and a tokenizer; a catalog build carries both:

```dart
await FlutterEdgeAi.installStt().fromCatalog(LiteRtSpeechModels.whisperTiny.f32)
    .install();
```

`LiteRtSpeechModels` (with `flutter_edge_ai` 2.5.5) lists every
speech-to-text and text-to-speech build, each pinned to a Hugging Face commit;
`installStt().fromCatalog(…)` and `installTts().fromCatalog(…)` install one,
and their other sources still install your own files. Every build, and where each has
been run: [Model Registry](https://flutteredge.ai/docs/registry).

`installStt().fromHuggingFace(repo)` and `installTts().fromHuggingFace(repo)`
(with `flutter_edge_ai` 2.9.0) take a catalog repo's id instead: they install
the variant `CatalogModel.variantFor` picks for this platform, as
`fromCatalog` of it does, and print which one. A build compiled for an NPU, or
a repo outside the catalog, goes through `fromCatalog` or the files' own URLs
(`modelFromNetwork(…).tokenizerFromNetwork(…).ofType(…)`,
`fromNetwork(baseUrl).ofType(…)`).

`transcribe` takes raw 16 kHz mono 16-bit little-endian PCM (`Uint8List`), not a
WAV file. Each model has a fixed window — 5 s for moonshine and Parakeet, 30 s
for Whisper; shorter audio is zero-padded and longer audio is silently
truncated.

### Speech-to-text models on phones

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

### Streaming speech-to-text (Parakeet)

Parakeet CTC also transcribes audio as it arrives: its recognizer's
`streaming` is not null (it is null for moonshine and Whisper, whose
`transcribeStream` fails with `UnsupportedError`).

```dart
final recognizer = await FlutterEdgeAi.getActiveStt();

await for (final update in recognizer.transcribeStream(microphonePcm16kMono)) {
  transcript.write(update.confirmedDelta); // final from here on
  showTail(update.unconfirmed);            // may still change
  if (update.endpoint) { /* the utterance is complete */ }
}
// At a voice activity detector's end of utterance: await recognizer.flush();
```

It runs the batch model over 5 s windows that overlap
(`StreamingLatency.lowLatency`: a window every 1.25 s; `balanced`: every 2.5
s) and merges their words by time, with the windowing and merging of LiteRT-LM
Omni (`third_party/litert_lm_omni/`), with three changes to the merge measured
on LibriSpeech. On 87 test-clean streams of about 60 s (93 min), fed in 100 ms
chunks on a Mac CPU with `parakeet_ctc_0.6b_5s_i8.tflite`: 2.65% WER at
`lowLatency` (0.13 s of compute per second of audio), 2.63% at `balanced`
(0.08 s), against 5.33% for plain 5 s chunks. Those streams were used to tune
the merge; on the next minute of each chapter (80 streams, 85 min), held out
from it: 2.52% and 2.31%. Those numbers are the Mac CPU with the int8 build.
On the Mac's Metal GPU the f32 build streams the example's 8.8 s clip in 0.66
s (int8 did not load on the GPU before `litertlm_dart` 0.20.1+1). `lowLatency`
does four times the work of a batch transcription and `balanced` twice. On
phone CPUs (int8, `example/integration_test/stt_streaming_realtime_test.dart`:
45 s fed at microphone pace) one 5 s window took 235 ms on a Galaxy S24
(SM8650) and 661 ms on a Galaxy A34 (Dimensity 1080), and both presets kept up
to the end, every sentence transcribed; a slower phone, or one throttled by
heat, can fall behind at `lowLatency`, and the stream then ends with
`SpeechStreamOverrunException`: `balanced` halves the work. Builds compiled
for an NPU do not stream. One stream runs at a time; `transcribe` calls made
meanwhile wait their turn. Audio that arrives faster than the model keeps up
with is held up to `TranscribeStreamOptions.maxBufferedAudio` (10 s), then the
stream fails with `SpeechStreamOverrunException`; raise it to stream a file
faster than real time. Audio must already be 16 kHz mono (record at 16 kHz, or
resample).

### Speech-to-text output language (Whisper)

Whisper's shipped checkpoints are multilingual. The output language is one token
in the decoder's seed prompt, rebuilt per transcription — so it is a per-call
knob, and switching it never reloads the model:

```dart
final recognizer = await FlutterEdgeAi.getActiveStt(language: 'de');
final german = await recognizer.transcribe(germanPcm);

// Same recognizer, one call in French.
final french = await recognizer.transcribe(frenchPcm, language: 'fr');
```

Codes are Whisper's own, without the delimiters (`'en'`, `'de'`, `'uk'`);
default `'en'`. The setting changes what the model WRITES, not what it hears —
`'en'` on German audio returns an English translation, not an error. moonshine
and Parakeet have no language token and throw `ArgumentError` rather than
ignoring the value.

## Voice activity detection

`VoiceActivityDetector` finds speech in 16 kHz mono 16-bit PCM with
[Silero VAD](https://github.com/snakers4/silero-vad) (v6.3, MIT), which ships
with this package as a 1.25 MB asset: nothing to install or download. It runs
on the CPU in a worker isolate of its own, so it never waits behind
speech-to-text or blocks the UI isolate. Native platforms only.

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

Positions are sample indices from the first sample of the stream (16 kHz),
with `start`/`end` getters as `Duration`s. A start is reported once the
speech has lasted `VadOptions.minSpeech` (250 ms), timed back to where it
began. A pause shorter than `minSilence` before that counts towards it, so
the start can come up to (less than) `minSpeech + minSilence` plus two
32 ms frames (914 ms by default) after the voice began: to hand the whole utterance to
speech-to-text, keep that much audio, plus `speechPad` and one input chunk.
An utterance ends after `minSilence` (600 ms) of silence, at `maxUtterance`
(30 s), or when the input ends. The thresholds, the hysteresis
and the padding follow Silero's reference iterator; all of them are
`VadOptions` fields. `probabilities(pcm)` returns the raw speech probability
of every 32 ms frame for a policy of your own. One `detect` stream or
`probabilities` call holds the model at a time (a stream from when it is
listened to); `close()` ends a running stream with a `StateError`.

The model is copied once into the app's cache directory (kept out of
iCloud and Android Auto Backup; a purge by the OS costs one copy at the next
`create`), because LiteRT opens models by path, and checked against its
SHA-256 there. That needs the Flutter binding (`rootBundle`,
`path_provider`): in a plain Dart program or a background isolate without
it, pass `create(modelPath:)` a copy of the `.tflite`. The asset is part of
every app that depends on this package, web builds included (where it is
never downloaded), whether or not the app uses the detector.

Silero detects any voice, not only the user's. On LibriSpeech speech with
known pauses (40 streams per condition, macOS CPU) it missed no utterance and
started on no noise, in quiet and in white noise down to 10 dB SNR, and ended
an utterance a median 0.62-0.68 s after the speech stopped (`minSilence`,
0.6 s, counts from the end of the first silent 32 ms frame, as in Silero's
iterator). With other talkers in the background, three
at -15 dB or one at -10 dB, as a reply playing without echo cancellation
would be, it stayed in speech for seconds at a time. Barge-in needs the microphone's echo
cancellation, or the microphone off while the reply plays.

## Voice loop

`VoiceSession` chains STT → LLM → TTS into one push-to-talk turn with barge-in.
The loop also needs an LLM: add `flutter_edge_ai_litertlm`, pass
`inferenceEngines: [LiteRtLmEngine()]` to `initialize`, and install a
`.litertlm` model.
`VoiceSession.fromChat` wraps an `InferenceChat`. A chat with tools is supported
— pass `onToolCall` and the turn runs through the tool loop; it throws only if a
tools-enabled chat arrives without a handler. Use `VoiceSession.custom` for an
`AgentSession`/MCP responder. `runTurn` takes recorded PCM and streams back
`VoiceEvent`s.

```dart
final recognizer = await FlutterEdgeAi.getActiveStt();
final synthesizer = await FlutterEdgeAi.getActiveTts();
final model = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
final chat = await model.openChat(
  tokenBuffer: 256,
  maxOutputTokens: 128,
); // no tools, short replies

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
// Barge-in: await session.interrupt();

await chat.close();
await model.close();
await recognizer.close();
await synthesizer.close();
```

`VoiceSession` does not own these handles; run this cleanup from the feature's
async teardown.

`VoiceSession` owns no microphone or player — the app captures PCM
(`package:record`) and plays the reply (the example's own
`AudioConverter.pcmToWav` helper + `package:just_audio`), exactly as the example
`stt_screen`/`tts_screen` do.

### Audio turns: the model hears the recording

A model with an audio encoder (Gemma 4 or Gemma 3n E2B/E4B, as `.litertlm`) can take the recording itself.
`runAudioTurn` skips speech-to-text: it wraps the PCM in a WAV header,
`fromChat` sends that to the chat, and the reply is spoken as in `runTurn`. Load the
model and create the chat with `supportAudio: true`:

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

await chat.close();
await model.close();
await recognizer.close();
await synthesizer.close();
```

Barge-in and the one-turn-at-a-time rule work as in `runTurn`; the complete and
interrupted events carry an empty transcript, and a recording under 2 bytes (a
push-to-talk tap) completes without asking the model. After a barge-in a
`.litertlm` chat keeps what was said in earlier audio turns with
`flutter_edge_ai_litertlm` 1.15.0 and later; with 1.14.0 and earlier, and
on the NPU, it rebuilds its conversation from text and forgets it. `openChat` takes
`supportAudio` from the model unless you pass it on native `.litertlm`, MediaPipe
Android/iOS and `flutter_edge_ai_llama` models; other engines default it to
false. On a chat whose
`supportAudio` is false, `runAudioTurn` throws a `StateError`. With
`VoiceSession.custom`, pass `respondToAudio` to the `VoiceResponder`: it gets
the recording as that WAV, which `AgentSession.ask(audioBytes:)` takes as is.
Audio input is native-only.

## Platforms

| Platform | STT | TTS |
|----------|-----|-----|
| Android / iOS | ✅ FFI (Android: `arm64-v8a`, `minSdk 30`) | ✅ FFI (Android: `arm64-v8a`, `minSdk 30`) |
| macOS / Linux / Windows | ✅ FFI | ✅ FFI |
| Web | ❌ stub `UnsupportedError` | ❌ stub `UnsupportedError` |

The grid is where the package runs, not where each model has been run:
Parakeet CTC (2.35 GB) is documented on desktop only and Qwen3-TTS on macOS
only. Per build and platform: https://flutteredge.ai/docs/registry.

On macOS the app needs the same setup as every LiteRT-LM feature, see
[Desktop → macOS](https://flutteredge.ai/docs/desktop#macos): a macOS 14.0
deployment target, and with Swift Package Manager off the `post_install` block
in `macos/Podfile` (with it on, from `flutter_edge_ai_litertlm` 1.19.0, nothing
more). Without the companion libraries STT and TTS fail to load, and the error
says so ([#689](https://github.com/DenisovAV/flutter_edge_ai/issues/689)).

No `hook/build.dart` of its own — the native library is bundled by
`litertlm_dart`'s Native Assets hook and shared with `flutter_edge_ai_litertlm`.
