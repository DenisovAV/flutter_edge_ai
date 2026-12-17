author: Sasha Denisov
summary: Fine-Tuning for the Edge: Train a Small Model on Your Laptop and Run It in Flutter
id: fine-tuning-for-the-edge
categories: flutter, ai, fine-tuning, litetune
environments: ios, macos
status: Published

# Fine-Tuning for the Edge: Train a Small Model on Your Laptop and Run It in Flutter

## Overview
Duration: 3

### What you'll do

You will fine-tune a small language model on your own laptop, on the CPU, and
then run it in a Flutter app on a phone. Your fine-tuned model never leaves
your machines.

The pipeline has four commands, all from [LiteTune](https://litetune.dev)
0.12.0:

1. **prepare** splits your rows into a training set and a held-out set, and
   checks that every row fits the context window.
2. **tune** trains a LoRA adapter and merges it into the model.
3. **convert** writes a `.litertlm` file, the format LiteRT-LM runs on the
   device.
4. **verify** runs the `.litertlm` on the held-out rows, which training never
   saw, and counts the wrong answers.

You run `convert` and `verify` on the untuned base model too, so you can see
what fine-tuning changed on the same rows.

The app is in
[DenisovAV/fine-tuning-for-the-edge](https://github.com/DenisovAV/fine-tuning-for-the-edge).
It is a Flutter app built on
[flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai) and
[flutter_edge_ai_litertlm](https://pub.dev/packages/flutter_edge_ai_litertlm),
with one screen per track, and it opens the `.litertlm` files you produce.

### Three tracks

Pick one. Each track trains a different model for a different kind of output.

| Track | Base model | The model learns to | App screen |
|---|---|---|---|
| Tool calls | `google/functiongemma-270m-it` | call one of four app functions with the right arguments | Assistant |
| Answers | `Qwen/Qwen3.5-0.8B` | name the emotion of a sentence in one word, one of six | Journal |
| JSON | `LiquidAI/LFM2.5-350M` | fill a form from a request: JSON by one schema, `null` for anything not said | Forms |

### What it takes

These are the results and times of one run of this codelab on a MacBook Pro
with an Apple M4 Pro, on the CPU. The scores are right answers on the held-out
rows, for the base model and for the fine-tuned one, both converted to
`.litertlm`:

| Track | Held-out rows | Base | Fine-tuned | prepare, tune, convert and verify of the fine-tuned model |
|---|---|---|---|---|
| Tool calls | 18 | 9 | 16 | about 4 minutes |
| Answers | 120 | 49 | 91 | about 38 minutes, 30 of them in `tune` |
| JSON | 120 | 0 | 102 | about 19 minutes: `tune` 7 min 14 s, `verify` 10 min 20 s |

The times leave out the base model's own `convert` and `verify`, which you
also run. The answers run shared the CPU with other builds, so yours may be
faster.

For tool calls, the score is the model alone. `verify` also measures it with
the runtime's tool-call grammar, which the native app turns on; Step 4 of the
[function-calling codelab](/codelabs/function-calling-flutter-gemma) reports
both.
In the app on an iPhone 17 Pro, a reply took 0.4 to 1.4 seconds.

### What you'll need

* A Mac with Apple Silicon, or a Linux x86_64 machine. `convert` runs only on
  these two. On Linux, install `libvulkan1` first
  (`sudo apt-get install -y libvulkan1`), or every `litetune` command fails.
* Disk space: LiteTune builds an environment for each stage the first time it
  runs, about 0.7 GB for training and 1.7 GB for `convert`, plus the base model,
  the tuned checkpoint and the `.litertlm` files. `litetune env` shows what its
  environments take, and `litetune env --clean` removes them.
* For the app: a Mac with Flutter and Xcode, and an iPhone with a cable or the
  Mac itself.
* For the tool-call track only, access to `google/functiongemma-270m-it` on
  Hugging Face. The next step explains it.

## Set up LiteTune
Duration: 10

### Python and a virtual environment

LiteTune runs on Python 3.10 to 3.12. Create a Python 3.11 environment in a new
folder. This codelab uses
[uv](https://docs.astral.sh/uv/getting-started/installation/) to create it; on
a Mac with Homebrew, `brew install uv` installs it.

```bash
mkdir edge-tuning
cd edge-tuning
uv venv --python 3.11 --seed .venv
source .venv/bin/activate
```

If you already have Python 3.11, `python3.11 -m venv .venv` does the same.

Install LiteTune into that environment, not with pipx or `uv tool`, so that no
other copy on your `PATH` shadows it:

```bash
pip install litetune==0.12.0
litetune --version
```

The last line must print `litetune 0.12.0`.

### Run on the CPU

By default `tune` and the float side of `verify` pick CUDA, then Apple's Metal,
then the CPU. This codelab runs on the CPU, as the run above did:

```bash
export LITETUNE_DEVICE=cpu
```

Run every later command in this terminal. A new terminal loses the activated
environment and this variable: if you open one, go back to `edge-tuning`, run
`source .venv/bin/activate` and the `export` line again.

### Hugging Face access

Only the tool-call track needs a token. `google/functiongemma-270m-it` is gated
with manual approval: a person grants access, so it can take hours. Request it
on [the model page](https://huggingface.co/google/functiongemma-270m-it). Once
it is granted, create an access token in your Hugging Face settings and export
it:

```bash
export HF_TOKEN=paste_your_token_here
```

`Qwen/Qwen3.5-0.8B` and `LiquidAI/LFM2.5-350M` are not gated, so the answers
and JSON tracks need no token.

## Pick a track
Duration: 2

Each track works in a folder of its own inside `edge-tuning`. Run the block of
your track from `edge-tuning`. The answers and JSON tracks also set `BASE` to
their base model, so that the commands in the later steps are the same for
both.

**Tool calls.** Uses the data of the function-calling codelab. Its commands
differ a little from the other two tracks, and each later step lists them
separately.

```bash
mkdir tools
cd tools
```

**Answers.** One word, one of six emotions.

```bash
mkdir answers
cd answers
export BASE=Qwen/Qwen3.5-0.8B
```

**JSON.** Four forms, one JSON schema each.

```bash
mkdir forms
cd forms
export BASE=LiquidAI/LFM2.5-350M
```

You can do all three tracks. To switch, `cd ..` back to `edge-tuning`, then run
the block of the next track, which also sets `BASE` again.

## Get the data
Duration: 5

Every track ends up with one file, `raw.jsonl`: one row per line, each a
prompt and the answer the model should give.

### Tool calls

The data comes from Step 4 of the
[function-calling codelab](/codelabs/function-calling-flutter-gemma). It is two
files in the flutter_edge_ai repository:

* `tools.json`, the four tool declarations the app sends to the model
* `raw.jsonl`, 90 rows of a request and the tool call it should produce

Download both into the `tools` folder:

```bash
curl -fLO https://raw.githubusercontent.com/DenisovAV/flutter_edge_ai/main/codelabs/function-calling-flutter-gemma/step_04_finetune/tools.json
curl -fLO https://raw.githubusercontent.com/DenisovAV/flutter_edge_ai/main/codelabs/function-calling-flutter-gemma/step_04_finetune/raw.jsonl
wc -l raw.jsonl
```

`wc` prints 90. A row looks like this:

```json
{"prompt": "what platform are you running on?", "target": {"name": "get_device_info", "args": {}}}
```

### Answers and JSON

These two datasets are not hosted here. A script downloads each one from its
source and writes `raw.jsonl`. The scripts are in the app's repository,
[DenisovAV/fine-tuning-for-the-edge](https://github.com/DenisovAV/fine-tuning-for-the-edge).
Clone it into `edge-tuning`, next to your track folders, unless you already
did for another track. You need it for the app later as well:

```bash
git clone https://github.com/DenisovAV/fine-tuning-for-the-edge.git ../fine-tuning-for-the-edge
```

The repository's README lists what the scripts need installed.

**Answers** use [dair-ai/emotion](https://huggingface.co/datasets/dair-ai/emotion):
English sentences, each labelled with one of six emotions. Its licence is
unclear (the dataset card says "other"), which is why this codelab downloads it
rather than hosting a copy. `make_data.py` takes 100 sentences per emotion, 600
rows. The target of each row is the emotion as one word.

```bash
python ../fine-tuning-for-the-edge/make_data.py
wc -l raw.jsonl
```

**JSON** uses Google's
[Schema-Guided Dialogue dataset](https://github.com/google-research-datasets/dstc8-schema-guided-dialogue)
(DSTC8, CC BY-SA 4.0). `make_sgd.py` takes 150 requests for each of four forms,
`ReserveRestaurant`, `BookAppointment`, `TransferMoney` and `ReserveCar`: 600
rows. Each row carries the form's JSON schema, and its target is the filled
form. A field the request does not mention is `null`.

```bash
python ../fine-tuning-for-the-edge/make_sgd.py
wc -l raw.jsonl
```

For both tracks, `wc` prints 600.

## Prepare
Duration: 2

`prepare` splits `raw.jsonl` into `data/train.jsonl` and `data/heldout.jsonl`.
By default it holds out a fifth of the rows: 18 of 90 for tool calls, 120 of
600 for answers and JSON. It measures every row with the base model's tokenizer
and names any row longer than the context length, instead of cutting it.

### Tool calls

```bash
litetune prepare --data raw.jsonl --output-dir data --context-length 1024 --tokenizer google/functiongemma-270m-it --base-model google/functiongemma-270m-it --declarations tools.json
```

With `--declarations`, `prepare` rejects any row that calls a tool `tools.json`
does not declare, or whose arguments contradict the declaration.

### Answers and JSON

```bash
litetune prepare --data raw.jsonl --output-dir data --context-length 512 --tokenizer $BASE --base-model $BASE
```

**Exit code 4 here is expected.** In LiteTune 0.12.0, `prepare` on these text
and JSON rows ends with exit code 4, `could_not_check`. It is a known quirk of
this release: the split is still written in full. Check the line counts and go
on:

```bash
wc -l data/train.jsonl data/heldout.jsonl
```

For answers and JSON you should see 480 and 120 rows.

## Tune
Duration: 30

`tune` trains a LoRA adapter on `data/train.jsonl` and writes the merged model
to `tuned/model`, with `tuned/metrics.json` beside it, which records how it was
trained.

`--prompt-mode runtime_rendered` means the prompts are plain text and the
runtime applies the model's own chat template. That is how the app calls the
model, so train the same way. `--dtype float32` is for a CPU run.

The first `tune` also builds LiteTune's training environment and downloads the
base model, so it takes longer than later runs.

### Tool calls

One epoch at a learning rate of 1e-5, the setting of the function-calling
codelab, whose Step 4 explains why that gentle setting is enough:

```bash
litetune tune --model google/functiongemma-270m-it --data data/train.jsonl --output-dir tuned --method lora --epochs 1 --learning-rate 1e-5 --dtype float32 --prompt-mode runtime_rendered --declarations tools.json
```

### Answers and JSON

Two epochs at LiteTune's default LoRA learning rate, 2e-4. About 30 minutes for
answers and 7 minutes for JSON on the M4 Pro:

```bash
litetune tune --model $BASE --data data/train.jsonl --output-dir tuned --method lora --epochs 2 --dtype float32 --prompt-mode runtime_rendered
```

A training run that finishes is not yet a good model, and a lower loss is not
evidence either. The number that counts comes from `verify`.

## Convert
Duration: 8

`convert litertlm` writes one `.litertlm` per quantization recipe, into
`artifacts/<recipe>/model.litertlm`. `--train-metrics` tells it which model
family the checkpoint came from, so it applies that family's export settings.
`--recipe` has no default: you choose it. This codelab uses
`dynamic_wi8_afp32`, 8-bit weights with float activations.

The first `convert` builds the export environment, about 1.7 GB, which takes a
few minutes.

### Tool calls

The function-calling codelab converts with two recipes and compares them. Use
the same command:

```bash
litetune convert litertlm --model tuned/model --output-dir artifacts --train-metrics tuned/metrics.json --recipe dynamic_wi8_afp32 --recipe weight_only_wi8_afp32
```

### Answers and JSON

```bash
litetune convert litertlm --model tuned/model --output-dir artifacts --train-metrics tuned/metrics.json --recipe dynamic_wi8_afp32
```

### The base model, for comparison

Convert the untuned base with the same recipe. Here `--model` is a Hugging Face
id, so LiteTune knows the family without `--train-metrics`.

Tool calls:

```bash
litetune convert litertlm --model google/functiongemma-270m-it --output-dir base-artifacts --recipe dynamic_wi8_afp32
```

Answers and JSON:

```bash
litetune convert litertlm --model $BASE --output-dir base-artifacts --recipe dynamic_wi8_afp32
```

## Verify, against the base
Duration: 15

`verify` runs a `.litertlm` through LiteRT-LM on the CPU, on every held-out
row, and scores each answer. It also runs the float model given as
`--reference` on the same rows, so it can tell you what the conversion cost.

How an answer is scored depends on the track:

* **Tool calls**: right only when the tool name and every argument match.
* **Answers**: `--scorer exact-text`, the answer must be the target word.
* **JSON**: rows that carry a schema are scored as JSON against that schema,
  with no flag needed.

`--dump-rows` writes every scored row to a file, so you can read the wrong
ones. It refuses to write over an existing file: delete the old one before you
run a command again.

### Tool calls

```bash
litetune verify --model artifacts/dynamic_wi8_afp32/model.litertlm --reference tuned/model --data data/heldout.jsonl --declarations tools.json --scorer tool-call --backend cpu --dump-rows rows-tuned.jsonl
```

```bash
litetune verify --model base-artifacts/dynamic_wi8_afp32/model.litertlm --reference google/functiongemma-270m-it --data data/heldout.jsonl --declarations tools.json --scorer tool-call --prompt-mode runtime_rendered --backend cpu --dump-rows rows-base.jsonl
```

### Answers

```bash
litetune verify --model artifacts/dynamic_wi8_afp32/model.litertlm --reference tuned/model --data data/heldout.jsonl --scorer exact-text --backend cpu --dump-rows rows-tuned.jsonl
```

```bash
litetune verify --model base-artifacts/dynamic_wi8_afp32/model.litertlm --reference $BASE --data data/heldout.jsonl --scorer exact-text --prompt-mode runtime_rendered --backend cpu --dump-rows rows-base.jsonl
```

### JSON

```bash
litetune verify --model artifacts/dynamic_wi8_afp32/model.litertlm --reference tuned/model --data data/heldout.jsonl --backend cpu --dump-rows rows-tuned.jsonl
```

```bash
litetune verify --model base-artifacts/dynamic_wi8_afp32/model.litertlm --reference $BASE --data data/heldout.jsonl --prompt-mode runtime_rendered --backend cpu --dump-rows rows-base.jsonl
```

On the M4 Pro one JSON `verify` took about 10 minutes.

### Why the two commands differ

For the tuned model, `--reference tuned/model` is its float twin: the same
weights before conversion. `tune` recorded the prompt mode beside that
checkpoint, and `verify` reads it from there. For the base, the reference is
the base model itself, and nothing records its prompt mode, so its command
passes `--prompt-mode runtime_rendered` to score it the way the app calls it.

### Read the result

With `--dump-rows`, each run prints a line like
`rows: N of M candidate answers wrong`. The
candidate is the `.litertlm`. Held-out rows minus wrong rows is its score:
compare the base with the tuned model, and both with the table in the
Overview. Expect your numbers to be close to those, not equal: they come from
one run on one machine.

To read the rows the converted model got wrong:

```bash
jq -c 'select(.candidate_wrong)' rows-tuned.jsonl
```

Read a few before you trust the score. A wrong row that is really a mislabelled
row tells you about the data, not about the model.

The exit code of `verify` is about the conversion cost: whether the `.litertlm`
scores worse than its float twin. It is 0 passed, 1 failed, 2 inconclusive, 3
nothing established, or 4 could not check. On 18 or 120 rows a difference can
be too small to call, so an inconclusive run is not a broken one.

## Run it in the app
Duration: 15

The app is in the `app/` folder of
[DenisovAV/fine-tuning-for-the-edge](https://github.com/DenisovAV/fine-tuning-for-the-edge),
which you cloned in "Get the data". If you did only the tool-call track, clone
it now, from your track folder:

```bash
git clone https://github.com/DenisovAV/fine-tuning-for-the-edge.git ../fine-tuning-for-the-edge
```

The app uses flutter_edge_ai 2.9.3 and flutter_edge_ai_litertlm 1.24.1. The
Forms screen also uses flutter_edge_ai_speech 0.7.4, so you can say the request
and hear the answer: Parakeet CTC 0.6B for speech to text, Inflect for text to
speech.

### Which file goes where

The app reads its models from `Documents/models/` in its own data container,
one file per screen:

| Track | Screen | File |
|---|---|---|
| Tool calls | Assistant | `Documents/models/tools.litertlm` |
| Answers | Journal | `Documents/models/text.litertlm` |
| JSON | Forms | `Documents/models/forms.litertlm` |

Copy the tuned model, `artifacts/dynamic_wi8_afp32/model.litertlm`. To see the
difference in the app as well, copy
`base-artifacts/dynamic_wi8_afp32/model.litertlm` under the same name and run
the app again.

### On an iPhone

Run the app on the iPhone once, so that its data container exists. A fresh
clone has no signing team: open `ios/Runner.xcworkspace` in Xcode, choose your
team under Signing & Capabilities, and change the bundle identifier if Xcode
asks for a unique one. From `edge-tuning`:

```bash
cd fine-tuning-for-the-edge/app
flutter run
```

Press `q` to stop `flutter run`, then copy the model over the cable.
`xcrun devicectl list devices` lists your iPhone's identifier. The bundle
identifier is the one Xcode shows under Signing & Capabilities. Set both, then
copy. This example is the JSON track; for the others
use your own track folder and `tools.litertlm` or `text.litertlm`:

```bash
export DEVICE=paste_the_device_identifier_here
export BUNDLE_ID=paste_the_bundle_id_here
xcrun devicectl device copy to --device $DEVICE --domain-type appDataContainer --domain-identifier $BUNDLE_ID --source ../../forms/artifacts/dynamic_wi8_afp32/model.litertlm --destination Documents/models/forms.litertlm
```

Start the app again and open the screen of your track.

### On a Mac

On macOS the `MODEL_DIR` environment variable tells the app where the models
are. Put the files in one folder under the names above and point `MODEL_DIR` at
that folder. From `edge-tuning`, for the JSON track:

```bash
mkdir -p models
cp forms/artifacts/dynamic_wi8_afp32/model.litertlm models/forms.litertlm
export MODEL_DIR=$PWD/models
cd fine-tuning-for-the-edge/app
flutter run -d macos
```

### Try it

* **Assistant**: ask it to make the background blue, or what device it is
  running on.
* **Journal**: write a sentence about your day. The model answers with one
  emotion.
* **Forms**: ask for a table for four tomorrow at seven, by typing or by
  voice. The form fills in from the JSON the model writes, and the fields you
  did not mention stay empty.

## What's next
Duration: 2

You trained a model on your own laptop, measured it against the model it came
from, and ran it on a phone. Next, bring your own task: write rows in the shape
of one of these tracks and run the same four commands.

* [Function Calling with On-Device Models in Flutter](/codelabs/function-calling-flutter-gemma):
  the app side of tool calls, and more on the tool-call track's training
  settings and what they changed
* [LiteTune](https://litetune.dev): the pipeline, its other commands such as
  `bundle`, and what it has and has not measured
* [LiteTune source](https://github.com/DenisovAV/litetune)
* [flutter_edge_ai docs](/docs/getting-started): engines, models and platforms
* [The model registry](/docs/registry): which `.litertlm` builds run where
* [DenisovAV/fine-tuning-for-the-edge](https://github.com/DenisovAV/fine-tuning-for-the-edge):
  the app and the data scripts

## Share what you built

Fine-tuned a model of your own? [Submit your project to the Flutter Edge AI showcase](https://flutteredge.ai/showcase/submit) so the community can discover it.
