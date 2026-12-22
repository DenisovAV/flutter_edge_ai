# GGUF text embeddings

Version 0.0.3 adds `LlamaEmbeddingBackend` to the existing llama engine package.
That release requires core 2.5.0 and llamadart
0.15.1 with typed native overflow reporting. The core foundation is
[flutter_edge_ai #685](https://github.com/DenisovAV/flutter_edge_ai/pull/685);
the typed SDK error is [llamadart #1201](https://github.com/leehack/llamadart/pull/1201).
Version 0.0.6 bounded the SDK to `>=0.17.5 <0.17.6` (kept in 0.1.0); 0.2.0 to 0.2.2 target
`^0.20.1` (tested with `0.20.1` / Apple companion `0.20.1`); 0.3.0 targets
`^0.29.0` (tested with `0.29.0` / Apple companion `0.29.0`) 0.4.0 to 0.6.0 `^0.30.0`
(tested with `0.30.0` / Apple companion `0.30.0`) and 0.7.0 `^0.35.0` (tested with
`0.35.0` / Apple companion `0.35.0`).
Full platform qualification of that update is pending.
Source qualification does not replace standalone hosted qualification. Do not
use a dependency override in production.

`flutter_edge_ai_embeddings` remains a tokenizer implementation package. GGUF
carries its own tokenizer; it needs no dependency on that package. Core owns
installation, hosting, queuing, cancellation and close; llamadart owns execution.
The embedding runtime uses its own model/context, independently of chat.

```dart
await FlutterEdgeAi.initialize(
  embeddingBackends: const [LlamaEmbeddingBackend()],
);
await FlutterEdgeAi.installEmbedder()
    .modelFromFile('/models/embeddinggemma-2-Q8_0.gguf')
    .install();
final model = await FlutterEdgeAi.getActiveEmbedder(
  preferredBackend: PreferredBackend.cpu,
);
try {
  final vector = await model.embed(
    EmbeddingInput.text('How can I brew coffee?'),
    taskType: TaskType.retrievalQuery,
  );
  print(vector.length);
} finally {
  await model.close();
}
```

Imports are `package:flutter_edge_ai/flutter_edge_ai.dart` and
`package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart`. An opaque model URL
needs an explicit `.gguf` installed filename. Do not install an external
GGUF tokenizer. Register `LlamaEngineProvider` too when the app also uses chat.

## Qualified profile

The initial native text profile checks `gemma-embedding2` architecture and mean
pooling. It uses all nine core `TaskType` prefixes, the model's own tokenizer and
output projection, and SDK L2 normalization. No second pooling or normalization
is applied. The load probe and every returned vector are checked for the
reported dimension, finite values and unit norm. An invalid load probe fails
with `EmbeddingLoadException`; invalid output during embedding throws
`EmbeddingEngineException`. The adapter never repairs vectors. The pinned Q8_0
fixture returns **768** values; its transformer width is **512**, which must
not be mistaken for output dimension.

The input budget is **1024 tokens including task prefix and special tokens**.
Context, batch and micro-batch are all configured to that size, so an entire
non-causal input fits one forward pass. Oversized input throws core's existing
`EmbeddingInputTooLongException`, retaining the SDK's effective limit and exact
count. It is never truncated; arbitrary inference errors remain engine errors.

Automatic requests reuse the current non-NPU embedder for the same installed
model. Repeating the GPU request that loaded a CPU fallback reuses that open
model, including across intervening CPU/automatic calls; it does not retry GPU
until a rebuild is needed or the model is closed. A CPU model loaded by an
unrelated CPU/automatic request does not suppress the first explicit GPU attempt.
Other explicit CPU/GPU switches replace the current model. The backend declares `{cpu, gpu}` through
`honouredBackends(spec)` and reports actual loaded placement. Unknown placement
is refused. From 0.0.6 the backend refuses explicit GPU embeddings on
Android (every device), iOS simulators and macOS x64/Rosetta before SDK loading
or the qualification probe. The macOS x64 guard is conservative: upstream
reports Intel/AMD Metal corruption, but EG2 corruption has not been measured
here ([llamadart #1597](https://github.com/leehack/llamadart/issues/1597)). With fallback enabled, that refusal
allows one CPU attempt; `backendFallback: false` fails the request. Physical
iOS and macOS arm64 retain GPU support; physical iOS
embedding execution still needs qualification.

Only an explicit GPU attempt that throws the SDK's `LlamaUnsupportedException`
may retry once on CPU. Its warning retains the first error; if CPU also fails,
the final load error includes both failures and preserves the CPU cause and stack.
Automatic requests retain SDK automatic selection and never retry load errors.
An automatic load that requested GPU layers but reports CPU emits one
release-visible warning per new successful load, except on Android (every device), iOS
simulators and macOS x64/Rosetta, where llamadart's automatic placement is CPU by design.
Core continues to report an explicit GPU fallback once when it is loaded; reuse
repeats neither warning.
`activeBackend` always reports the verified loaded placement. Register
`LlamaEmbeddingBackend(backendFallback: false)` for exactly one load attempt;
an explicit placement mismatch fails with `EmbeddingLoadException`. Model
validation failures and worker initialization failures/timeouts are never retried
as GPU availability failures. Other model architectures and pooling conventions,
NPU and image/audio input are refused. Inference remains independently available on the package's existing platforms.

Qualification uses the pinned fixture in `tool/embedding_model.json`. macOS CPU/Metal
have been measured on `llamadart 0.35.0` (2026-12-22), `0.30.0` (2026-12-15) and `0.29.0` (2026-12-14), and with the Android 16 arm64
emulator on `llamadart 0.20.1` (2026-11-19); Linux/Windows CPU and the Pixel 8a diagnostic are historical
`0.15.1` measurements, and iOS embeddings remain unqualified. See the
[per-platform results](platforms.md#embedding-qualification-by-platform).
The dedicated source CI covers Linux/Windows CPU embeddings and Flutter 3.47
resolution. Hosted package qualification remains a separate release gate against
the published core.
Other EG2 quantizations need their own numerical qualification.

## RAG identity and lifecycle

Use the existing RAG `FlutterEdgeAiActiveEmbedder` with an explicit profile ID.
Give GGUF a different ID from LiteRT, even when both return 768 values. Include
weights/hash, quantization, task-prefix convention, pooling, normalization and
any backend distinction your index relies on. Rebuild an index when this identity
changes. The llama package does not own a `RagIndex` or vector store.

`embedAll` uses core's bounded queue. Cancellation stops sending and discards
partial results; already dispatched work can finish. Close waits for in-flight
work and frees the SDK runtime. There is no additional cancellation or lifecycle
API in this adapter.

## Reproducible qualification

Repository development uses the monorepo workspace and the example's
checkout-only core path override.
Resolve llamadart normally from pub.dev; no SDK override is needed. Source CI
stages core, the adapter and the app in a temporary directory and retains only
that core path override. This proves source compatibility; the hosted package
and minimum-SDK gates must independently resolve the published core without it.

From the package directory:

```sh
python3 tool/verify_embeddings.py --model-path /absolute/embeddinggemma-2-Q8_0.gguf --backend cpu
python3 tool/verify_embeddings.py --model-path /absolute/embeddinggemma-2-Q8_0.gguf --backend gpu
# Android: a device id from `adb devices`
python3 tool/verify_embeddings.py --model-path /absolute/embeddinggemma-2-Q8_0.gguf --backend auto --device emulator-5554
python3 tool/verify_embeddings.py --model-path /absolute/embeddinggemma-2-Q8_0.gguf --backend gpu --device emulator-5554
```

The runner checks size/SHA-256, uses canonical `flutter test -d <desktop>` and
requires the named test's machine-reported success. On macOS the sandbox remains
enabled: a loopback server lets core install a verified app-owned model copy.
The test covers dimension, finite unit vectors, retrieval ranking, all task
prefixes, exact overflow, cancellation, refusal preserving a cached model and
three close/reload cycles; the GPU lane also switches CPU → GPU → automatic.
On Android the fixture is served over `adb reverse`; automatic placement must
load on the CPU without the "selected CPU" warning (read from logcat, since
the load runs on core's embedding worker isolate) and `--backend gpu` must be
refused naming Android. The CPU golden floor there is 0.998 instead of 0.999.
No fixture means no qualification. The model is not included in the archive.

Multimodal GGUF embeddings remain a later contribution using the same
`EmbeddingInput` API, an app-owned projector and embedding-specific capability
probes.

## Web

Version 0.4.0 serves the same profile in the browser through llamadart's WebGPU
bridge (llama.cpp compiled to WebAssembly). Register the backend as on native and
install the `.gguf` with `installEmbedder().modelFromNetwork(url)` under
`WebStorageMode.cacheApi` or `none` (the run below used `none`); `WebStorageMode.streaming` hands an OPFS
stream llamadart cannot read and is refused by name. The page must stage the
bridge assets (`dart run llamadart:web_setup --no-index-html`) and be served
cross-origin isolated (COOP `same-origin`, COEP `require-corp`; under a `--wasm` build `flutter run`/`flutter drive` already send COEP `credentialless`, and adding `--web-header` COEP `require-corp` on top makes the bridge's workers time out, so pass no `--web-header` flags there); a page without
either fails the load with `EmbeddingLoadException` carrying llamadart's message.
The model is one byte array in the browser, so use builds below about 2 GB (the
EmbeddingGemma 2 Q8_0 fixture is 310 MB).

Placement is `cpu` (WebAssembly) or `gpu` (WebGPU), and `activeBackend` reports
which. The bridge's device name ("WebGPU, CPU", or the fixed "WebGPU (Web)") says
what it can see, not where the model sits, so the backend never reads it on the
web: it uses the `llamadart.webgpu.n_gpu_layers` the bridge reports for the loaded
model (0 is `cpu`), as llamadart does itself, and only a bridge without that key
falls back to the GPU-active probe. An unreported probe is unknown and the load is
refused, never reported as `cpu`. An explicit `gpu` that llamadart cannot honour
(no WebGPU) retries once on the CPU with a printed WARNING under the default
`backendFallback: true`, and fails with `backendFallback: false`; an automatic
load that ends on the CPU prints the same WARNING as native.
Overflow is structured: the bridge reports the exact token count of an over-long
input and the backend maps it to core's `EmbeddingInputTooLongException`; nothing
is truncated. The text of that report is parsed by llamadart, so the suite checks
it at the boundary (the longest input that fits, then one token more).

Measured on a Mac mini M5 Pro, Chrome 159, `flutter drive -d chrome`,
`llamadart 0.30.0`, bridge `v0.1.103`, EmbeddingGemma 2 Q8_0, WebStorageMode `none`
(2026-12-15). Min cos is over the ten golden texts; times are one load and the range
of one embed. The machine was shared (load average 16-25), so the times are slower
than on SDK 0.29.0 earlier that day (Chrome 158, in brackets); every cosine and
overflow count is the same:

| Build | Placement | Load | Embed | Min cos to ST fp32 | Overflow |
| --- | --- | --- | --- | --- | --- |
| DDC debug | CPU | 8.4 s (5.0) | 248-540 ms (117-230) | 0.99979 | 1024 / 1025 |
| DDC debug | WebGPU | 10.7 s (6.0) | 45-165 ms (38-118) | 0.99990 | 1024 / 1025 |
| dart2js `--release` | CPU | 10.5 s (6.0) | 725-1568 ms (180-520) | 0.99979 | 1024 / 1025 |
| dart2js `--release` | WebGPU | 9.5 s (5.9) | 66-182 ms (37-76) | 0.99990 | 1024 / 1025 |
| dart2wasm `--wasm --release` (no `--web-header`) | CPU | 11.4 s (5.8) | 443-930 ms (183-440) | 0.99979 | 1024 / 1025 |
| dart2wasm `--wasm --release` | WebGPU | 10.3 s (5.8) | 45-106 ms (38-65) | 0.99990 | 1024 / 1025 |

Native CPU on the same Mac: min cos 0.99974 to ST fp32 (equal to the 0.29.0 run to
16 digits), 20-40 ms per text on 0.29.0. Web to
native CPU (against the 0.29.0 native vectors; the 0.30.0 native run gave the same cosines to ST fp32 to 16 digits): min cos 0.99978 (web CPU) and 0.99985 (WebGPU); web CPU to web WebGPU
0.99985. The page without cross-origin isolation was refused by name under DDC
debug and dart2js `--release` (the message there is the example's `index.html`
guard, "Serve the app with COOP same-origin and COEP require-corp headers";
llamadart's own text is the same instruction); it cannot run under wasm, where
Flutter adds COEP itself.

Web vectors are not byte-identical to native ones, so give the browser the same
RAG profile only if cos 0.995 is acceptable; the measured minimum is 0.9998.
`example/integration_test/embedding_web_test.dart` is the suite (Rule 6b: nothing
that can throw sits outside a test body, and a last test fails the run if a test
did not start). Not measured: Safari and Firefox, hardware (non-Apple) WebGPU,
`WebStorageMode.cacheApi` installs, and the isolation refusal under wasm.
