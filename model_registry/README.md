# Model registry

The models this project offers, one file per model, each pinned to the exact
Hugging Face files it installs. The example app, the packages' generated
catalogs and the website's model lists are generated from it, so a model is
added or changed here and nowhere else.

Scope today: the LiteRT family. Every `.litertlm` (LLMs and EmbeddingGemma 2)
and every `.tflite` (EmbeddingGemma 1 and Gecko embedders, speech-to-text,
text-to-speech) in the repositories below. The schema already admits `task`,
`gguf`, `onnx` and `builtIn` files; their catalogs come later.

## Layout

| Path | What | Written by |
|---|---|---|
| `models/<id>.yaml` | a model and its variants | hand |
| `derived/<sha256>.json` | facts read from a file's bytes | `inspect_bundle_test.dart` |
| `snapshots/<package>.json` | where each variant runs on each host, as the package answers | the package's catalog test |
| `published/<package>/<version>.json` | the frozen fields a release shipped | the release |
| `hosts.yaml` | the platforms the website shows a status for, in its column order | hand |
| `documented_claims.yaml` | what the docs and release notes say works, with the source | hand |
| `evidence/<date>_<host>_<device>.json` | what a recorded integration run passed, and on which native build | `registry.dart evidence` |
| `pub_dev.yaml` | the catalog packages' versions on pub.dev and the native build they bundle | `registry.dart pin` |

Generated from it, checked in, never edited by hand:
- `packages/flutter_edge_ai_litertlm/lib/src/catalog/generated/litert_catalog.g.dart`:
  `LiteRtLmModels` and `LiteRtEmbedders`, a class per model with a getter
  per variant (`LiteRtLmModels.gemma4E2bIt.npuSm8750`). A withheld variant
  stays, `@Deprecated` with its reason, and runs nowhere (empty
  `backendsHere`); a backend withheld from it is in none of its answers.
- `packages/flutter_edge_ai_speech/lib/src/catalog/generated/speech_catalog.g.dart`:
  `LiteRtSpeechModels`, speech-to-text and text-to-speech in one namespace
  (`LiteRtSpeechModels.moonshineTiny.f32`). A TTS bundle's files are what
  `fromCatalog` installs; the package's test checks that they hold the
  type's manifest at the URLs core fetches it from, each under its URL's
  file name.
- `website/content/docs/registry.md` (the site's Model Registry page) and
  `website/web/models.json` (the same data): every variant, and on every
  host and backend one status:

  | Status | From |
  |---|---|
  | verified | a run under `evidence/` on the `litertlm_dart` compatibility line (major.minor) of the packages on pub.dev (`pub_dev.yaml`; see "What pub.dev ships") |
  | stale | the same, on another `litertlm_dart` line, native build or package version (on the web, another adapter or `litertlm_dart` version) |
  | documented | a claim in `documented_claims.yaml` |
  | untested | the package's snapshot runs it there and nothing says more |
  | refused | the snapshot does not run it there: a native backend the package rules out, or an NPU build on its vendor's platform |
  | withheld | `withhold`: the variant is deprecated and runs nowhere; every cell it would run on gives the reason |
  | broken | `withhold_backends`, or a broken claim, with its issue |

  A combination that does not exist (an NPU build on another vendor's
  platform, a web export on a phone, a native build on the web) has no cell.

## An entry

```yaml
id: gemma-4-e2b-it            # the file name; lowercase words joined by - or .
kind: llm                     # llm | embedder | stt | tts
package: flutter_edge_ai_litertlm
display_name: Gemma 4 E2B
family: gemma4                # open string: the site's secondary filter
arch_class: matformer-ple     # open string: dense, vision-language, encoder, ...
license: apache-2.0
license_url: https://www.apache.org/licenses/LICENSE-2.0
model_type: gemma4            # llm only: core ModelType
capabilities: {image: true, audio: true, function_calls: true, thinking: true}
runtime: {max_tokens: 4096, preferred_backend: gpu}
variants:
- slug: npu-sm8750            # unique in the model; the variant id is <id>/<slug>
  file_type: litertlm
  file:
    repo: litert-community/gemma-4-E2B-it-litert-lm
    revision: b3ca0d2f076785a8f4b2219ddbd2bdb99954eae1   # a commit, never main
    path: gemma-4-E2B-it_qualcomm_sm8750.litertlm
    sha256: 41dd675f...       # the LFS oid at that revision
    size: 3016294400
    install_filename: gemma-4-E2B-it_qualcomm_sm8750.litertlm
  target: {npu: {vendor: qualcomm, soc: SM8750}}   # as the compiler stamped it
  fixed_max_tokens: 4096      # the KV-cache length the build is compiled for
  runtime: {preferred_backend: npu}
  example: [gemma4_E2B_litertlm]   # the example enum values that install it
```

`target` says what a build is compiled for:

| `target` | The build | `litertlm_dart` user_define an app sets |
|---|---|---|
| `generic` (the default; leave it out) | CPU and GPU through `litertlm_dart`'s own library | none |
| `{gpu: {runtime: artisan}}` | a text model only LiteRT-LM's GPU artisan executor runs (Google's prebuilt library, the GPU only); `runtime` names the GPU runtime, `artisan` the only one so far | `gpu_artisan: true` |
| `{npu: {vendor, soc}}` | one NPU; `vendor` is `qualcomm`, `google-tensor`, `mediatek` or `intel`, `soc` as the compiler stamped it | `qualcomm_npu`, `google_tensor_npu` or `mediatek_npu: true`; none for `intel` |

A GPU target is for a native `.litertlm` LLM that prefers `gpu`; an NPU
target needs `preferred_backend: npu`, and only an NPU target may prefer it.
The site prints the user_define on the variant's card, after its install
snippet and on the models page, for a build that is not withheld and runs
on some host; `models.json` (schema 2, which replaced `npu` with `target`
and `user_define`) carries `target` for every build and `user_define` for
each one that needs it. The generated Dart catalog carries them as
`npuTarget` and `gpuArtisan`.

Per kind:

- **llm**: `model_type`, `capabilities` and `runtime` on the model. A variant
  may override `capabilities` and `runtime`, and a web bundle sets
  `web_bundle: true`.
- **embedder**: `modalities` on the model. A variant has `rag_profile_id`
  (and `image_rag_profile_id` when the model embeds images), `dimension` and
  `max_input_tokens`. A `.tflite` variant also has a `tokenizer` artifact; a
  `.litertlm` one carries its own. An NPU variant has
  `preferred_backend: npu`.
- **stt**: `stt_type` on the model; each variant has a `file` and a
  `tokenizer`.
- **tts**: `tts_type` on the model; its one variant lists `files`: what
  `fromCatalog` installs (from `flutter_edge_ai` 2.9.0). It holds the type's
  `TtsModelType.manifest` and may add files the package's profile reads.

Optional on any variant:
- `withhold: {reason, issue}`: the package offers it on no backend.
- `withhold_backends: {gpu: {reason, issue}}` does the same for one backend,
  for every kind of model.
- `deprecated: {reason, use}`: its getter is `@Deprecated`.

### A shipped variant is never removed

A variant's getter is public API of its package: an app that names
`LiteRtLmModels.gemma4E2bIt.npuSm8750` breaks at compile time if it goes.
So a variant that a release has shipped is never deleted or renamed: one
that must stop being offered is withheld (`withhold`, or `withhold_backends`
for a backend), which keeps its getter, marks it `@Deprecated` and empties
its `backendsHere`. `check` refuses a release snapshot under `published/`
whose variant is gone, and a package whose CHANGELOG has released a catalog
without a `published/` snapshot for that version.

A variant no release has shipped yet is not public API: a build known to be
broken is removed instead, and never enters the catalog (the Gemma 3
Qualcomm NPU builds of LiteRT-LM#3508, and the ones beside them nobody had
run, before the first catalog release).

`gated: auto | manual` on an artifact is the repository's Hugging Face gating.

## Frozen fields

Once a release ships a variant, these never change for its id:
- `install_filename`: an installed model is found by it;
- `sha256`;
- for a bundle, each file's url (recorded from 2.9);
- `rag_profile_id` and `image_rag_profile_id`: a stored index is bound to them.

Changing one strands what users already have.

New bytes mean a new variant, with a new slug, a new install file name and,
for an embedder, a new profile id. Then deprecate the old variant. A variant
added to an existing family follows the family's pattern:
- file names: `<stem>__rev-<12 hex of the revision>`;
- EmbeddingGemma 2 profile ids: `-npu-<soc>`, and `-vis140` for the image
  tower.

One exception: a bundle (a variant with `files`, today text-to-speech) may
gain files instead of becoming a new variant, in the release of its package
that requires `flutter_edge_ai` 2.9.0 or later (a pre-release of 2.9.0
counts). Every file it shipped keeps its install name, its sha256 and its url
(snapshots record a bundle's urls from 2.9; core takes a file from another
url for another source), and each name is listed once. From 2.9.0
`fromCatalog` installs exactly the files a variant lists; up to 2.8 a TTS
variant had to list exactly its type's manifest, so an older core would
refuse the longer list. `check` reads that floor from the package's
`pubspec.yaml` and refuses the grown bundle while it allows an older core,
saying why. An app that installs the grown bundle over the voice the earlier
one made active gets a new installation, made active, and the old one goes
after it. Inflect-Nano-v2's bundle is to gain its fixed-length GPU graphs
this way, in the speech release that requires core 2.9.0.

## Facts read from the bytes

The `target`, `fixed_max_tokens` and the container format are read from the
file, not taken from its name. File names on Hugging Face follow no single
pattern, and once a file named `tensor_g6` held a Tensor G5 build.

```sh
cd packages/litertlm_dart
INSPECT_FILES=<json list of {sha256, url, size}> \
INSPECT_OUT=../../model_registry/derived \
HF_TOKEN=<token, for gated repositories> \
  dart test test/catalog/inspect_bundle_test.dart
```

It runs the package's own readers over HTTP range requests (a few hundred
kilobytes per file) and writes `derived/<sha256>.json` for each file:
- the compiler's NPU stamp;
- for a `.litertlm`, also its sections (a `tf_lite_artisan_text_decoder` is
  a GPU_ARTISAN build), `LlmMetadata.max_num_tokens` and
  `kv_cache_length`, the static KV-cache length its decode graph is compiled
  for: the longest `kv_cache_k_`/`kv_cache_v_` input. It is what `check`
  compares with an NPU build's `fixed_max_tokens`. A sliding-window layer or a
  hybrid model's convolution or recurrent state is not read as the length.
  Where the graph carries a magic dimension (a prime above 10, such as 32003
  or 32771, which LiteRT-LM resizes at load), `kv_cache_length` is null and
  `kv_cache_magic_dimension` names it.

## Evidence

The integration tests that the release runs print one line per check that
passed, naming the registry build by the sha256 of the file they installed
(`packages/flutter_edge_ai/example/integration_test/registry_evidence.dart`):

```
FEA_EVIDENCE v2 {"variant":"gemma-4-e2b-it/generic","host":"macos_arm64","backend":"gpu","check":"text"}
```

`backend` is the backend that ran the check's part of the model: for a
`vision` or `audio` check the encoder's own (Gemma 4's audio encoder runs on
the CPU in a GPU run). v1 lines recorded the text model's backend there, so
`evidence` refuses them, and a `schema_version: 1` evidence file counts no
`vision` or `audio` check. The vision and audio checks assert what the
bundled fixtures hold and record nothing for a staged file of unknown content.

Today, every native suite whose expectations show a `.litertlm` or `.tflite`
model working records each check it passed, on the backend the model reports.
A line means "this check passed", not "the whole run passed": a suite records
right after a check's expectations, before its teardown (`close()`), so a run
whose later test or teardown fails keeps the lines of the checks that passed.
A build of several files (a `.tflite` embedder or speech model and its
tokenizer, a TTS bundle) counts only when every file the test loaded is pinned.
A suite that downloads a model takes its URL from the catalog
(`LiteRtLmModels.….files.first.url`, `pinnedRepoUrl` for a bundle), never
`resolve/main`: once a repository moves, `main` serves other bytes and the run
records nothing. A staged file counts only if it holds the pinned bytes.
Speech reports no backend; its suites run on `--dart-define=SPEECH_BACKEND=cpu|gpu`
(default `cpu`), which it uses or fails, and record that:

- Gemma 4 E2B, FunctionGemma and Gemma 3 1B: `litertlm_ffi_test.dart` (text on
  CPU and GPU, vision and audio on the backend their encoder ran on, and the
  staged NPU bundle), `agent_with_model_test.dart`,
  `desktop_chat_test.dart`, `desktop_thinking_test.dart`,
  `embed_then_generate_447_test.dart`, `embed_then_generate_447_eg2_test.dart`,
  `gemma4_function_calling_test.dart`, `genai_primitives_test.dart`,
  `generate_with_tools_test.dart`, `hf_fileless_install_device_test.dart`,
  `issue318_maxtokens_test.dart`,
  `litertlm_functiongemma_gpu_activation_test.dart`,
  `litertlm_native_tools_test.dart`, `litertlm_open_model_test.dart`,
  `litertlm_open_sessions_test.dart`, `litertlm_stop_rewind_test.dart`,
  `litertlm_structured_output_test.dart`, `litertlm_thinking_budget_test.dart`,
  `sequential_gemma4_test.dart`, `system_instruction_test.dart`,
  `thinking_mode_test.dart`, `voice_agent_test.dart` and `voice_tools_test.dart`;
- Qwen3.5 and other registry builds, one variant and one backend per run:
  `litertlm_registry_variant_test.dart`;
- other LLMs (Gemma 3n, Qwen3, Qwen2.5, SmolLM3, Phi-4, FastVLM,
  TranslateGemma): `android_full_test.dart`, `community_models_smoke_test.dart`,
  `desktop_crash_regression_test.dart`, `desktop_full_test.dart`,
  `desktop_thinking_all_models_test.dart`, `desktop_thinking_qwen3_test.dart`,
  `ffi_test.dart`, `ios_01_gpu_gemma3_1b.dart`, `ios_device_test.dart`,
  `ios_engine_test.dart`, `ios_gpu_seed_test.dart`, `ios_litertlm_test.dart`,
  `litertlm_inference_decider_test.dart` (Qwen3 option scoring),
  `phi4_smoke_test.dart`, `qwen25_smoke_test.dart`,
  `sentencepiece_nul_piece_test.dart`, `sequential_litertlm_test.dart`,
  `smollm3_smoke_test.dart`, `translate_gemma_smoke_test.dart` and
  `translategemma_gpu_probe_test.dart`;
- embedders: `embeddinggemma2_test.dart`, `embeddinggemma2_audio_test.dart`,
  `embeddinggemma2_gpu_test.dart`, `embeddinggemma2_gpu_towers_test.dart`,
  `embeddinggemma2_npu_test.dart`, `desktop_embedding_test.dart`,
  `embedding_dual_model_test.dart`, `embedding_golden_test.dart`,
  `embedding_score_comparison_test.dart`, `embedding_stability_test.dart` and
  `rag_0_15_2_smoke_test.dart`;
- speech: `stt_moonshine_test.dart`, `parakeet_ctc_test.dart`,
  `stt_int8_test.dart`, `whisper_tiny_test.dart`, `whisper_language_test.dart`,
  `voice_loop_test.dart`, `tts_smoke_test.dart`, `tts_matcha_test.dart`,
  `tts_robustness_test.dart`, `inflect_public_test.dart` and
  `qwen3_tts_test.dart`.

An `npu` line names the NPU vendor the engine chose
(`"npu_vendor": "nvidia"`, from `npuVendorOf(model)` in
`registry_evidence.dart`; the registry's names are `qualcomm`,
`google-tensor`, `mediatek`, `intel`, `apple-core-ai` and `nvidia`), and the
evidence file keeps it as `npu_vendors: {variant: vendor}`. A generic build's
NPU cell must name one, and only a vendor that compiles a generic build on the
device there (NVIDIA on Linux x64 and Windows x64); an NPU build's cell may
name only its target's vendor. Every line also names its process
(`"process": <pid>`): one evidence run is one host, not one process (it may
join several logs, and one `flutter test` log may hold several app launches),
and `evidence` refuses a process whose `npu` lines ran on two vendors (named,
else the build's target), since LiteRT's NPU dispatch is process-wide. Lines
written before `process` are not compared. The site marks a generic build's
NPU cell there "NVIDIA, on-device compile" and shows it as its own NVIDIA
column in the models table; no speed is shown (the TensorRT for RTX SLA §2.13
restricts disclosing benchmark data).

A vision or audio check that only asserts a non-empty answer records nothing,
nor do benchmarks, memory and lifecycle suites, MediaPipe and ONNX runs.

On the web no file is hashed: the bytes live in the browser's Cache API or
OPFS. A web check counts only for a build installed with
`installModelFromCatalog` or `fromCatalog`, every file of it from the
variant's catalog URL, pinned to a Hugging Face commit, and downloaded by
this run (`integration_test/registry_evidence_web.dart`). Core reuses bytes
already on the page (an OPFS file is found by its name alone, whatever URL it
came from), so a recording suite uninstalls the variant's files and removes
any OPFS file of their names and Cache API entry of their URLs before the
install, fails when a copy is left, and records only when the install stored
every file again (`integration_test/web_fresh_install.dart`). A local copy,
any other URL, or bytes the page already held record nothing. Its line says so:

```
FEA_EVIDENCE v2 {"variant":"gemma-4-e2b-it/web-gpu","host":"web","backend":"gpu","check":"text","pinned_by":"catalog_url"}
```

and its evidence file says `"file_check": "catalog_url"`. `evidence` refuses
a web line without `pinned_by` and a native line with one, and `check`
refuses a web file without `file_check` and a native file with one, so a web
run never stands in for a native one. The web suites that record:
`litertlm_web_test.dart` (Gemma 4 E2B `web-gpu`), `web_eg2_test.dart`
(EmbeddingGemma 2 270m and 440m), `web_eg2_audio_test.dart` (the 740m) and
`web_litertjs_catalog_test.dart` (EmbeddingGemma 300M and Gecko on LiteRT.js,
whose backend is what the page's bundle reports: WebGPU with the whole graph
on it is `gpu`, WASM is `cpu`). They run under `flutter drive`; Rule 6b of
the repository's AGENTS.md applies (nothing that can fail in `setUp`).

Turn a run's log into an evidence file at the commit that ran, then generate:

```sh
cd packages/flutter_edge_ai/example
flutter test integration_test/litertlm_ffi_test.dart -d macos 2>&1 | tee /tmp/run.log
cd ../../../tool/model_registry
dart run bin/registry.dart evidence --device "MacBook Pro M4 Pro" /tmp/run.log
dart run bin/registry.dart generate
```

A run is one host. The file records the commit, the package versions (core,
the catalog packages and `litertlm_dart`), the log's sha256 (and `--log-url`
when the log is published) and the native build: the sha256 of the host's
archive in `litertlm_dart/hook/build.dart`, or on the web the adapter and
`litertlm_dart` versions (`flutter_edge_ai_litertlm@<v>+litertlm_dart@<v>`).
When the log bytes cannot be copied from the machine that retains
them, `log_sha256` is null and `log_location` names that machine; never
substitute a hash of a report or copied evidence lines. A cell is verified
while the packages ship the same `litertlm_dart` compatibility line
(major.minor, e.g. 0.20.x), whichever version of its own package the run
used; after the line moves it is stale until the next run.
`evidence` refuses a log from more than one host or from a simulator,
uncommitted changes under `packages/*/lib`, `hook` or `native`, a cell the
package's snapshot does not run there, and a workspace `litertlm_dart` whose
version is not on its native release's engine version (`0.20.1+1` on
`native-v0.20.1-a` is; a hook moved to `native-v0.21.0` before the version
bump is not), for a native run; a web run is judged by its exact adapter and
`litertlm_dart` versions.
Only `evidence` and `pin` refuse that; `check` refuses a moved hook only while
the workspace `litertlm_dart` is the pinned version (below).

## What pub.dev ships

The site describes what an app gets when it resolves the catalog packages from
pub.dev, not the workspace. An app resolves the newest `litertlm_dart` the
published `flutter_edge_ai_litertlm` allows (one version up to 1.23.0,
`^0.20.1+1` from 1.23.1, `^0.20.2+1` from 1.24.0, `^0.21.0` from 1.25.0), and that version's hook names one native release and
one archive per host, so the published adapter and the newest `litertlm_dart`
it allows decide the native build.
`pub_dev.yaml` records it:

```yaml
packages:
  flutter_edge_ai_litertlm: 1.21.3
  flutter_edge_ai_speech: 0.6.2
litertlm_dart: 0.19.1+4
native_release: native-v0.19.1-c
archives:          # host: the sha256 of that litertlm_dart's archive
  macos_arm64: 698c48bc...
```

A cell is verified when a run passed on the pinned compatibility line;
natively the run's own package version does not decide (an adapter 1.23 run
verifies 1.24 on the same line: what its release changes is the release
review's to judge). Natively the compatibility line is
`litertlm_dart`'s major.minor (`compatibilityLine`): a run on 0.20.1 or
0.20.1+1 holds for a pin on 0.20.2, whichever archive each bundles, so a native
rebuild (`-a`) or a new upstream patch on the line keeps its evidence; a run on
a release newer than the pin (0.20.2 for a pin on 0.20.1+1, `+N` compared as
pub does) does not count until the pin reaches it. This is
a policy, not a proof: the line's Dart API compatibility (AGENTS.md) says
nothing about native results (`native-v0.20.1` gave wrong Matcha output on
Metal, fixed in `-a`), so the rule stands only together with the release
review. Which cells a release on the line really changes, and so must run
again on its bytes, is decided in its release review (AGENTS.md, Rule 8), not
by this rule: for a release on a new upstream version within the line,
`release-check` stays green on earlier runs, its `ON OTHER ENGINE` and `ON
OTHER BYTES` lines list the candidates, and Rule 8's device runs are the gate.
A version on no line (`0.21.0-dev.1`) counts as none recorded. The native tag still follows the upstream version: `pin` and
`check` refuse a `native_release` that is not `native-v<engine>` or a rebuild
of it. A run that recorded no `litertlm_dart`
(files written before it was recorded) must match `archives[host]`, and a web
run the pinned adapter and `litertlm_dart` versions both: the web runs
`@litert-lm/core`, pinned in `litertlm_dart`, and the adapter's LiteRT.js, and
from adapter 1.23.1 a `litertlm_dart` release reaches an app without an
adapter release. Runs on another compatibility line are kept and
read as stale until the release that ships it moves the pin. A cell's note
names the run's `litertlm_dart`, and its native release when the pin or the
workspace names that archive. `generate` and `check` read only this file,
never the network. `check` refuses a pin without a version for a package with
a catalog, without an archive for a native host, with a `native_release` not
on its `litertlm_dart`'s engine version (`pin` refuses to write one), or, when
the workspace's `litertlm_dart` is the pinned version, with a tag or archive
its hook does not name.

The pin moves in the release commit of the package, never by hand:

```sh
dart run bin/registry.dart pin flutter_edge_ai_litertlm   # also litertlm_dart and its native build
dart run bin/registry.dart pin flutter_edge_ai_speech     # its version only
dart run bin/registry.dart pin litertlm_dart              # litertlm_dart released alone
dart run bin/registry.dart generate
```

`pin flutter_edge_ai_litertlm` and `pin litertlm_dart` take the workspace's
`litertlm_dart` and refuse when a pinned package that depends on it (the
adapter, speech), read from the workspace at its pinned version, does not
allow it; `pin litertlm_dart` also refuses when the workspace adapter is not
the pinned one, whose published constraint is the one apps resolve with. Web
runs are judged by the adapter and `litertlm_dart` versions together
(`flutter_edge_ai_litertlm@<v>+litertlm_dart@<v>`): the web runtime lives in
`litertlm_dart`.
`release-check` refuses until the pin names the version being published.

A `litertlm_dart` released alone reaches every app on a published adapter
that allows it, without an adapter release, so it has its own check:

```sh
dart run bin/registry.dart pin litertlm_dart
dart run bin/registry.dart generate
dart run bin/registry.dart release-check litertlm_dart --scratch <dir>   # needs the network
```

It refuses while anything under `model_registry/`, `tool/model_registry/` or
`packages/litertlm_dart/` is uncommitted, a generated file is stale, the pin
does not name the workspace `litertlm_dart` and its native build, a package
with critical cells that depends on `litertlm_dart` is missing from
`runtimeConsumers` (`lib/compat.dart`), or a critical cell (the adapter's and
speech's) is not verified as the site judges it: natively a run on any
`litertlm_dart` of the same compatibility line, not newer than the pin, holds
(0.20.1+1 for 0.20.2), on the
web only one on the same adapter and `litertlm_dart`. Both `release-check`
forms print an `ON OTHER BYTES` line for each verified
critical cell with a check that passed only on another native archive than
the one the pin ships (a run on `native-v0.20.1` for `native-v0.20.1-a`),
naming the checks and the runs, and count them on the "ready to publish"
line; the release PR body quotes them. Both forms also print, without
changing the exit code, an `ON OTHER ENGINE` line for each verified cell of
the packages judged (critical or not) with a check that passed only on runs
whose `litertlm_dart` names another upstream engine of the line (a run on
0.20.1+1 for 0.20.2). `release-check litertlm_dart` then
takes every version on
pub.dev of `flutter_edge_ai_litertlm` and `flutter_edge_ai_speech` whose
constraint allows the new `litertlm_dart`: `dart pub unpack`, the workspace
`litertlm_dart` as an override, `flutter analyze lib` with pub.dev's other
dependencies; then its tests from its publish commit (the oldest first-parent
commit whose pubspec has that version, whose `lib/` must be byte for byte
pub.dev's), in that commit's package, its siblings and `model_registry`, with
the workspace `litertlm_dart` beside them: `flutter test`, and its browser
suites under `--platform chrome` with and without `--wasm`. A pinned version
that pub.dev lists and whose constraint allows the new `litertlm_dart` must be
among those checked. Any failure, and any step that cannot run or runs past
30 minutes, is a reason not to publish. The unpacked trees and builds go under
`--scratch`, which is required and must lie outside the repository: give it
a disk with room. `evidence` refuses a run while a local
`packages/litertlm_dart/native/litert_lm/prebuilt/<host>/` holds a file (the
hook would have bundled it instead of the release archive the run is recorded
against) unless `--allow-local-prebuilt` says it is that archive's content.

```sh
dart run bin/registry.dart pub-check
```

asks pub.dev (network; the weekly live workflow runs it): every pinned package
must be its latest version, the newest `litertlm_dart` on pub.dev (not
retracted) that the latest adapter allows must be the pinned one, an app with
any other pinned package that depends on `litertlm_dart` must resolve the same
one, every pinned package that depends on the adapter must allow the pinned
adapter, and that version's published hook must name the pinned tag and archives.

Each command takes only its own options (`--registry` with any, `--scratch`
only with `release-check litertlm_dart`, `--device`, `--log-url`, `--date`,
`--allow-dirty` and `--allow-local-prebuilt` only with `evidence`) and only
its operands (none for `check`, `generate`, `live` and `pub-check`, one
package for `freeze`, `pin` and `release-check`, one or more logs for
`evidence`); anything else, a valued option without its value or an option
given twice is refused with exit code 64.

## Check

```sh
cd tool/model_registry
dart run bin/registry.dart generate   # write the generated files
dart run bin/registry.dart check      # validate; fail on a stale one
dart test
```

The Dart names come from the ids: words join in lowerCamelCase, and a word
that starts with a digit after a digit is kept apart with `_`
(`gemma-4-e2b-it` is `gemma4E2bIt`, `qwen3-0.6b` is `qwen3_0_6b`).

After a registry change that moves where a variant runs, write the snapshot
again:

```sh
cd packages/flutter_edge_ai_litertlm
UPDATE_GOLDENS=1 flutter test test/catalog/litert_catalog_test.dart
```

`check` fails on:
- an unknown key or a missing required one;
- a revision that is not a 40-hex commit, or any Hugging Face URL that
  resolves `main`;
- a duplicate id or slug;
- an NPU LLM build without `fixed_max_tokens`;
- an NPU target or compiled context that the bytes contradict;
- a `target` that is not `generic`, `{gpu: {runtime: artisan}}` or
  `{npu: {vendor, soc}}`, or a variant that writes `npu:` or `gpu_artisan:`
  itself;
- a GPU_ARTISAN target the bytes contradict (a native file with a
  `tf_lite_artisan_text_decoder` and no such target, or the target on a file
  without one), on a web bundle, on a file that is not `.litertlm`, on a kind
  other than an LLM, or on a variant that does not prefer `gpu`;
- an NPU target on a TTS model;
- a `.litertlm` or NPU file that was never read;
- a native file that is not a LiteRT-LM container;
- one install file name for two different files (names that differ only by
  case are one name: macOS and Windows file systems ignore case);
- an install name that is not a portable file name (a path separator, a
  control character or one of `<>:"|?*`, a comma, a trailing dot or space, a
  Windows device name);
- one profile id with two dimensions;
- a withheld variant without an issue;
- an id or slug whose Dart name is not an identifier, is a reserved word, or
  clashes;
- a generated file that is not what `generate` writes;
- a frozen field changed after a release, or a published variant deleted
  (a bundle that only gained files passes while its package requires
  `flutter_edge_ai` 2.9.0 or later);
- a claim on a variant, host or backend that does not exist, on a withheld
  variant, or on a cell the package's snapshot does not run;
- an evidence file that is malformed, names an unknown host or variant or a
  withheld one, a cell the package's snapshot does not run, or a cell a broken
  claim says fails;
- a claim whose source is neither `"PR #<n> ..."` nor
  `website/content/docs/<page>.md@<commit>:<line>[-<line>]`, with that commit
  an ancestor of HEAD and those lines in the page at it (quote a pull request
  source: ` #` starts a YAML comment), a broken claim without its issue, or a
  `litertlm_dart` that is not a release version. A broken native claim may name
  the `litertlm_dart` release it was made on (`litertlm_dart: 0.20.2`): a run
  on an earlier release of that line then no longer conflicts with it (the
  cell shows broken), while a run on the same or a newer release, on another
  line, or a claim without the field still does.
  Pin a docs line to a commit on `origin/main`: a commit of a pull request
  branch is not an ancestor of main once the branch is squash-merged, and
  main's `check` then fails;
- a snapshot under `snapshots/` without an answer for a host of
  `hosts.yaml`, for any variant, or with no variant at all;
- a host whose native build the litertlm hook cannot name, or a hook that is
  gone;
- a package whose CHANGELOG released its catalog (a `## X.Y.Z` section naming
  the model catalog, or any version after the oldest `published/` snapshot)
  without that version's snapshot, a missing CHANGELOG, or a release heading
  in another form than `## X.Y.Z`;
- Cyrillic text.

`dart test` proves each of those rules fails its own fixture, and that this
directory passes.

## Release

`flutter_edge_ai_litertlm` and `flutter_edge_ai_speech` ship catalogs
generated from here. Before either is published:

```sh
cd tool/model_registry
dart run bin/registry.dart freeze flutter_edge_ai_litertlm     # published/<package>/<version>.json
dart run bin/registry.dart pin flutter_edge_ai_litertlm        # pub_dev.yaml
dart run bin/registry.dart generate
dart run bin/registry.dart release-check flutter_edge_ai_litertlm
```

`freeze` records the frozen fields the version ships, which `check` then holds
every later change to. Once the package's CHANGELOG heading names the version
in its pubspec, `check` reports that version's snapshot missing until `freeze`
writes it; `freeze`, `generate`, `evidence` and `release-check` let that one
problem pass (`release-check` still refuses until the snapshot is written), so
the release skill's order works: bump, rename the heading, record, freeze,
pin, generate, commit, release-check. `freeze` lets every package's pending
snapshot pass, so litertlm and speech bumped together freeze in either order;
`release-check` lets only its own pass. A snapshot git ever held is a shipped
one, never written again (and when git cannot say, it is treated as one). `release-check` passes when the registry and every
generated file are current, the frozen fields are written, and every cell
`release_critical.yaml` lists for the package is verified: a run under
`evidence/` on the compatibility line the moved pin names (the rule above),
since that line last moved, `pub_dev.yaml` names
the version, and nothing under `model_registry/`, `tool/model_registry/` or
the package is uncommitted (an example app's `pubspec.lock`, which any
`pub get` rewrites, aside). A release or a native rebuild on the same
compatibility line keeps its evidence. The release skill makes a green
`release-check` at the HEAD being published a required step before
`dart pub publish` of either package; nothing enforces it beyond that.

CI runs `check` and `dart test` on every pull request (`model-registry` in
`.github/workflows/test.yml`). Weekly, `model-registry-live.yml` runs

```sh
HF_TOKEN=<token> dart run bin/registry.dart live
```

which asks Hugging Face for every pinned file: an LFS or Xet file must redirect
with the registry's sha256 and size, a plain git file is fetched and hashed. A
missing file, other bytes at the commit or no answer fails it; a gated
repository the token cannot read is listed as `noAccess`.
