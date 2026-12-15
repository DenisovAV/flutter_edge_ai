# Step 4 — fine-tune the model on these tools

Not a Flutter app. This directory holds the two inputs a
[litetune](https://litetune.dev) run needs, for the four
tools the rest of this codelab declares:

```text
tools.json    the four declarations, the same ones lib/tools.dart holds
raw.jsonl     90 prompt -> tool-call rows to train and score on
```

The commands below were run end to end on 2026-12-15 with litetune from GitHub
at commit `67309eb6`, on an Apple M5 Pro, on CPU. Install that commit, not
0.11.2 from PyPI: on this codelab 0.11.2's `verify --scorer tool-call` stops
with `failed_harness` (exit 4), because LiteRT-LM 0.20 no longer logs the line
it used to tell a malformed FunctionGemma call from a runtime failure. The fix
is part of [litetune #189](https://github.com/DenisovAV/litetune/pull/189),
whose merge commit is the pinned one; until a release carries it, use that
commit. It still calls itself 0.11.2 in `litetune --version`. Its verifier runs
LiteRT-LM 0.20.0 and its converter the 0.18.0 builder. The completed Flutter
app declares `flutter_edge_ai_litertlm: ^1.23.0`, which on 2026-12-15 resolves
to 1.24.1 and runs LiteRT-LM 0.20.2 through `litertlm_dart` 0.20.2+1; the
verifier version is not the app runtime. The project source is on
[GitHub](https://github.com/DenisovAV/litetune).

Converted with litetune 0.3.0 on Python 3.10 or 3.11? Convert again: with a
relative `--output-dir`, as below, that version wrote a bundle without its GPU
activation key, and on the GPU it answers wrong.

`tool/check_codelabs.sh` discovers step apps by their `pubspec.yaml`. There is
none here on purpose, so this directory is not analyzed, tested or built — it
is data and commands.

## What you need

**Access to the base model, requested before you start.** Three of the five
commands below name `google/functiongemma-270m-it`, and that repository is
gated with **manual** approval — an anonymous fetch of its `config.json`
returns `401`, and a person grants access rather than a checkbox, so it can
take hours or days. Request it on
[the model page](https://huggingface.co/google/functiongemma-270m-it), then
`hf auth login` (or export `HF_TOKEN`) once it is granted. Without it command 1
fails on the tokenizer download and you never reach command 2. Nothing else in
this codelab needs a token: the `.litertlm` the app downloads comes from the
ungated `sasha-denisov/function-gemma-270M-it`.

```bash
# Remove a litetune from PyPI first: it is also 0.11.2, so pip would keep it.
pip uninstall -y litetune
pip install "litetune @ git+https://github.com/DenisovAV/litetune@67309eb6c980036eb5a63d64ee1f6958891dd371"
# Must print the git+...@67309eb6... URL, not litetune==0.11.2.
pip freeze | grep litetune
```

`litetune --version` cannot tell the two apart; `pip freeze` can. That needs
`git` on the `PATH`, and nothing else: each stage builds its own environment
the first time it runs, from a git install as from PyPI.
**Linux, macOS or Windows**, Python 3.10–3.12.
`convert` specifically needs Linux x86_64 or an Apple Silicon Mac; Windows runs
`prepare`, `tune`, `verify` and `bundle`, but not `convert`. Python 3.13 runs
`prepare`, `tune` and `bundle` but not `convert` or `verify`, because the export
toolchain pins `numpy==2.0.2` and that stops publishing wheels after 3.12. On
Linux also `sudo apt-get install -y libvulkan1`, or every invocation — `--help`
included — dies in under a second.

The run above used uv's Python 3.11.

By default, `tune` and the float-reference side of `verify` choose CUDA, then
Apple's Metal (`mps`), then CPU. The commands below set
`LITETUNE_DEVICE=cpu` for a reproducible 270M run; CPU is workable at that
size. `convert` always runs on CPU, while the converted side of `verify` has
its own `--backend` flag. The stage environments are cached and they are
large: on that run `convert`'s alone took 1.7 GB. `litetune env` shows what is
on disk and `litetune env --clean` removes it.

This is alpha software, and it states what it has measured: six models end to
end — `google/functiongemma-270m-it` with the tool-call scorer, plus
`google/gemma-3-270m-it`, `google/gemma-3-1b-it`, `Qwen/Qwen3-0.6B`,
`Qwen/Qwen2.5-0.5B-Instruct` and `google/gemma-4-E2B-it` with `exact-text` on a
77-way intent task. The first is exactly the model and the task this codelab is
on.

**You can skip this step.** The app in `complete/` works on the stock
FunctionGemma and on Gemma 4 without any of it.

## The five commands

Run them from this directory. Each is separate because each fails differently.

```bash
# Keep this tutorial's measurements reproducible. Unset it to let litetune
# auto-select CUDA, then MPS, then CPU.
export LITETUNE_DEVICE=cpu

# 1. Split, and reject rows that cannot be scored. Seconds.
litetune prepare --data raw.jsonl --output-dir data --context-length 1024 \
                 --tokenizer google/functiongemma-270m-it \
                 --base-model google/functiongemma-270m-it \
                 --declarations tools.json

# 2. Fine-tune. One epoch at 1e-5, a twentieth of the default rate; see
#    "How hard to train" below. On a CPU add --dtype float32, as this run did.
litetune tune --model google/functiongemma-270m-it --data data/train.jsonl \
              --output-dir tuned --method lora --epochs 1 \
              --learning-rate 1e-5 --dtype float32 \
              --prompt-mode runtime_rendered --declarations tools.json

# 3. Convert, sweeping recipes rather than trusting a default.
litetune convert litertlm --model tuned/model --output-dir artifacts \
                          --train-metrics tuned/metrics.json \
                          --recipe dynamic_wi8_afp32 --recipe weight_only_wi8_afp32

# 4. Measure what the conversion cost, against the float twin, once per
#    recipe, each into its own manifest. On this run `convert` named both
#    artifacts model.litertlm; if yours prints another name, use that.
#    The prompt mode comes from the record `tune` left beside the checkpoint.
litetune verify --model artifacts/weight_only_wi8_afp32/model.litertlm \
                --reference tuned/model --data data/heldout.jsonl \
                --declarations tools.json --scorer tool-call \
                --backend cpu --json > manifest-weight_only.json
litetune verify --model artifacts/dynamic_wi8_afp32/model.litertlm \
                --reference tuned/model --data data/heldout.jsonl \
                --declarations tools.json --scorer tool-call \
                --backend cpu --json > manifest-dynamic.json

# 5. Package one artifact with what was measured about it. --verify-manifest
#    must be the manifest of the same file as --model: for a tool-call bundle
#    nothing checks that they match.
litetune bundle --output-dir bundle \
                --model artifacts/weight_only_wi8_afp32/model.litertlm \
                --declarations tools.json --prompt-mode runtime_rendered \
                --base-model google/functiongemma-270m-it \
                --base-model-revision <commit-sha> \
                --adapter tuned/adapter \
                --train-metrics tuned/metrics.json \
                --verify-manifest manifest-weight_only.json
```

`<commit-sha>` is the 40-character commit of `google/functiongemma-270m-it`
that `tune` trained on. `bundle` refuses `main`, and nothing checks the value
you give, so a wrong one goes into the bundle silently. `tune` above downloads
the repository's `main`, and Hugging Face's cache writes the commit that `main`
pointed to into
`~/.cache/huggingface/hub/models--google--functiongemma-270m-it/refs/main`
(`$HF_HOME/hub/…` if you set `HF_HOME`, `$HF_HUB_CACHE/…` if you set that).
Read it right after `tune`: any later download of `main` rewrites that file.
On this run it was `39eccb091651513a5dfb56892d3714c1b5b8276c`. To pin it up
front instead, pass the same sha to `tune --revision`; this run did not.

`bundle` passes and prints notes that are expected here:

- *`--wire-convention` was not given*: it records the order in which a tool's
  properties were rendered. Only `multiply` has more than one, and `a`, `b`
  are already in sorted order, so either convention renders these four the
  same.
- *measurements not made: `base_float`*: the untuned base in float, which a
  training gain is measured against. The commands do not measure it; the
  stock comparison below was a separate `verify` run.
- *status inconclusive*: no run manifest was given to `bundle`, so its
  `manifest.json` lists no stages. What was measured is in `report.json`.

`--prompt-mode runtime_rendered`, and `tools.json` passed to every stage, because
that is how this app calls the model: the declarations go to LiteRT-LM, which
renders them and parses the call back out. Train the other mode — `prerendered`,
where the application writes the declarations into the prompt text — and the
model is served a prompt it never saw. The value must be the **same** everywhere;
the wrong one produces a fluent wrong answer rather than an error.

`tools.json` is these four declarations in the shape `complete/lib/tools.dart`
sends them. `prepare` refuses shapes the runtime and the model's own chat
template render differently, which is why no declaration here carries an empty
`properties` map, and why every `multiply` row sends numbers rather than the
strings they used to be.

`--recipe` has no default, and litetune's own line for why is worth keeping:
*"A sweep of one is not a comparison."*

## Then open it in the app

Command 3 above — not the codelab's Step 3 — already gives you a `.litertlm`
per recipe under `artifacts/<recipe>/`.
Run `complete/`, choose **Open a .litertlm from disk**, and paste the absolute
path. Nothing in `lib/` changes — it is a `.litertlm`, and the app opens it the
way it opens the two it downloads.

Both recipes write `model.litertlm`, and the app names a model from disk by
its file name, so give each a name of its own before you open the second one —
for example `functiongemma-tuned-weight_only.litertlm` and
`functiongemma-tuned-dynamic.litertlm`.

On macOS the app is sandboxed, so a path under `~/Downloads` or in a scratch
directory is not readable from inside it. Copy the file into the app's own
documents directory — `~/Library/Containers/dev.fluttergemma.functioncalling/Data/Documents/`
— and paste that path.

## What this run actually measured

On 2026-12-15, with the pinned commit, on an Apple M5 Pro on CPU, every command
above exited 0: `prepare` 51s, `tune` 133s, `convert` 176s for both recipes,
`verify` 76s and 32s, `bundle` under a second. Those times include the first
download of the base model and building each stage's environment; the first
`verify` also built `tune`'s a second time, because this run moved litetune's
environment directory after `tune`. The held-out split is 18 rows, scored
through the runtime's tool path: a call counts only when the operation name
and every argument match.

"Grammar" is the runtime's constrained decoding: with it on, LiteRT-LM holds
any call the model writes to the form of a declared tool (the model can still
answer in prose). Bare LiteRT-LM
leaves it off unless the application turns it on, and `litetune verify` scores
both. The Flutter app turns it on: natively (Android, iOS, macOS, Windows,
Linux) `litertlm_dart` enables constrained decoding on every conversation that
has tools (`packages/litertlm_dart/lib/src/ffi/litert_lm_client.dart`), and
`complete/` always opens its chat with its four tools. So the first column is
what the app runs, and the second is the model on its own. On the web the
runtime keeps the grammar off
(`packages/litertlm_dart/lib/src/web/engine_web.dart`), but `complete/` cannot
open a file from disk there.

| right call (name and every argument), of 18 | grammar on: the app | grammar off: the model alone |
|---|---|---|
| the published FunctionGemma this codelab downloads | 14 | 11 |
| tuned here, `weight_only_wi8_afp32` | 18 | 16 |
| tuned here, `dynamic_wi8_afp32` | 18 | 17 |

The grammar-on column is the closest measurement of the app, not a run of it:
the verifier runs Google's LiteRT-LM 0.20.0 wheel and its tool-call grammar,
while the app's native library builds its grammar with LLGuidance.

The float checkpoint `tune` wrote scores 16 of 18 on the same rows, with no
runtime and no grammar, so neither recipe scored below it on these 18 rows;
litetune's interval on each difference (±0.15 for `weight_only`, ±0.11 for
`dynamic`) is wider than the difference itself.

What training fixes, with the grammar on: the stock model answers two
`get_device_info` questions (*"am I on a phone or a desktop?"*, *"am I running
this on the web?"*) with a refusal in prose, reads *"compute 144 * 12"* as a
colour change, and swaps the arguments of *"quick, 33 times 3"*. The tuned
models get all four right. With the grammar off the stock model also writes
three calls the runtime's parser refuses (two `get_device_info`, one
`multiply`). One epoch does not fix all of that spelling: the two
`weight_only` misses with the grammar off are `get_device_info` calls the
parser refuses. With the grammar on, which is what the app runs, both come out
right.

## How hard to train, and why gently is enough

One epoch at 1e-5 is a twentieth of litetune's default, and on this task it
already gets every call right with the grammar on. Two stronger settings, each
through `tune`, `convert` and `verify` on the same split, scored the same way
(name and every argument, of 18):

| setting | `weight_only`, grammar on | `dynamic`, grammar on | `weight_only`, grammar off | `dynamic`, grammar off | float checkpoint |
|---|---|---|---|---|---|
| 1 epoch at 1e-5 (the commands above) | 18 | 18 | 16 | 17 | 16 |
| 3 epochs at 1e-5 | 18 | 18 | 18 | 17 | 17 |
| 1 epoch at 1e-4 | 17 | 17 | 16 | 17 | 16 |

At 1e-4 one argument goes wrong in every mode, on both recipes and in the
float checkpoint: *"quick, 33 times 3"* becomes 3 × 3. That row picks the
right tool, so by tool name alone 1e-4 would read 18 with the grammar on.
Three epochs at 1e-5 trained to the same bytes on a second run and scored the
same. With the grammar off its two extra `weight_only` rows are the refused
`get_device_info` calls, and 18 rows cannot resolve a difference of two; with
the grammar on, it ties one epoch. The commands stay at one epoch: nothing here
measured what the extra epochs cost outside the four tools.

FunctionGemma is an action model: `google/mobile-actions`, the corpus it was
tuned on, is 9654 rows (8693 train, 961 eval) of *developer, user, call* and
**not one** row where the assistant writes a sentence after a tool result.
Ending a turn at the call is what this model is for. If you want a model that
*talks* about what the tool returned, that is Gemma 4's job, and `complete/`
ships it.

Either way the app stays correct: it renders the tool's own result rather than
waiting for the model to describe it, which is why the screen repaints whether
or not a sentence follows.

## Check the model you got, not the number

`verify` scores tool calls. Before you ship the artifact, ask it one thing that
is not one:

> hello, who are you?

with no tools in the session, and *"make the background blue"* with them. You
are looking for a model that still behaves like the base did where you did not
train it — the base's own answers are the bar, not a chat model's. If the first
answer is worse than the stock model's, the rate was too high for what you
gained; halve it and convert again.

18 held-out rows is also too few to resolve anything: litetune says so on every
run, and the interval it prints spans more than the difference it measures.
Treat the pipeline as rehearsed and the numbers as a direction, then bring your
own data.
