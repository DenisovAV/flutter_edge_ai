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
then run it in a Flutter app on an iPhone or a Mac. Your fine-tuned model never
leaves your machines.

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

Everything you need is in one repository,
[DenisovAV/fine-tuning-for-the-edge](https://github.com/DenisovAV/fine-tuning-for-the-edge):
the data and scripts in `train/`, and the Flutter app in `app/`. The app is
built on [flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai) and
[flutter_edge_ai_litertlm](https://pub.dev/packages/flutter_edge_ai_litertlm),
runs on iOS and macOS, has one screen per track, and opens the `.litertlm`
files you produce.

### Three tracks

Pick one. Each track trains a different model for a different kind of output.

| Track | Base model | The model learns to | App screen |
|---|---|---|---|
| Tool calls | `google/functiongemma-270m-it` | call one of four app functions with the right arguments | Assistant |
| Answers | `Qwen/Qwen3.5-0.8B` | name the emotion of a sentence in one word, one of six | Journal |
| JSON | `LiquidAI/LFM2.5-350M` | fill a form from a request: JSON by one schema, `null` for anything not said | Forms |

### What it takes

These are the results and times of one run of this codelab with LiteTune
0.12.0 on a MacBook Pro with an Apple M4 Pro, on the CPU. The scores are right
answers on the held-out rows, for the base model and for the fine-tuned one,
both converted to `.litertlm`:

| Track | Held-out rows | Base | Fine-tuned | Time |
|---|---|---|---|---|
| Tool calls | 18 | 9 | 16 | about 4 minutes |
| Answers | 120 | 49 | 91 | about 40 minutes |
| JSON | 120 | 0 | 102 | about 20 minutes |

For tool calls, the score is the model alone. `verify` also measures it with
the runtime's tool-call grammar, which the native app turns on; Step 4 of the
[function-calling codelab](/codelabs/function-calling-flutter-gemma) reports
both. Its base score differs from the 9 here because it measures the published
FunctionGemma file, not the base converted in this codelab.

In the app on an iPhone 17 Pro, measured on the same day, a reply took 0.4 to
1.4 seconds.

### What you'll need

* A Mac with Apple Silicon for the app. Training also runs on Linux x86_64:
  `convert` runs only on these two. On Linux, install `libvulkan1` first
  (`sudo apt-get install -y libvulkan1`), or every `litetune` command fails.
* Disk space: LiteTune builds an environment for each stage the first time it
  runs, about 0.7 GB for training and 1.7 GB for `convert`, plus the base model,
  the tuned checkpoint and the `.litertlm` files. `litetune env` shows what its
  environments take, and `litetune env --clean` removes them. The app
  downloads about 600 MB of speech models for the Forms screen when it first
  starts.
* Flutter and Xcode, and an iPhone with a cable or the Mac itself.
* For the tool-call track only, access to `google/functiongemma-270m-it` on
  Hugging Face. The next step explains it.

## Set up
Duration: 10

### Clone the repository

```bash
git clone https://github.com/DenisovAV/fine-tuning-for-the-edge.git
cd fine-tuning-for-the-edge
```

Every command in this codelab runs from this folder, the repository root,
unless a step says otherwise.

### Python and LiteTune

LiteTune runs on Python 3.10 to 3.12; this codelab uses 3.11. Create the
environment with [uv](https://docs.astral.sh/uv/getting-started/installation/);
on a Mac with Homebrew, `brew install uv` installs it.

```bash
uv venv --python 3.11 --seed .venv
source .venv/bin/activate
pip install litetune==0.12.0 pyarrow
litetune --version
```

The last line must print `litetune 0.12.0`. `pyarrow` is for the answers
track's data script. If you already have Python 3.11,
`python3.11 -m venv .venv` creates the environment too. Install LiteTune into
this environment, not with pipx or `uv tool`, so that no other copy on your
`PATH` shadows it.

### Run on the CPU

By default `tune` and the float side of `verify` pick CUDA, then Apple's Metal,
then the CPU. This codelab runs on the CPU, as the run above did:

```bash
export LITETUNE_DEVICE=cpu
```

Run every later command in this terminal. A new terminal loses the activated
environment and this variable: if you open one, go back to the repository root,
run `source .venv/bin/activate` and the `export` line again.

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

## Pick a track and get the data
Duration: 5

Each track has a folder under `train/`, and each ends up with one file in it,
`raw.jsonl`: one row per line, a prompt and the answer the model should give.

| Track | Folder | Data |
|---|---|---|
| Tool calls | `train/tools` | in the repository |
| Answers | `train/text` | downloaded by `train/make_text.py` |
| JSON | `train/forms` | built by `train/make_forms.py` from a dataset you clone |

You can do all three tracks. Each one writes only into its own folder.

### Tool calls

The data is already in the repository: `train/tools/tools.json` holds the four
tool declarations the app sends to the model, and `train/tools/raw.jsonl` 90
rows of a request and the tool call it should produce. They are the same files
as in Step 4 of the
[function-calling codelab](/codelabs/function-calling-flutter-gemma). A row
looks like this:

```json
{"prompt": "what platform are you running on?", "target": {"name": "get_device_info", "args": {}}}
```

The four tools are `multiply`, `get_current_time`, `get_device_info` and
`change_background_color`, the same ones the app's Assistant screen declares.

### Answers

The data comes from [dair-ai/emotion](https://huggingface.co/datasets/dair-ai/emotion):
English sentences, each labelled with one of six emotions. Its licence is
unclear (the dataset card says "other"), which is why the repository does not
host it: a script downloads it and takes 100 sentences per emotion.

```bash
python -I train/make_text.py train/text
wc -l train/text/raw.jsonl
```

`wc` prints 600. Each row's target is the emotion as one word:

```json
{"prompt": "...", "target": "fear"}
```

### JSON

The data comes from Google's
[Schema-Guided Dialogue dataset](https://github.com/google-research-datasets/dstc8-schema-guided-dialogue)
(DSTC8, CC BY-SA 4.0). Clone only the parts the script reads:

```bash
git clone --depth 1 --filter=blob:none --sparse https://github.com/google-research-datasets/dstc8-schema-guided-dialogue train/sgd
git -C train/sgd sparse-checkout set train dev test
```

Then build the rows: 150 requests for each of four forms, `ReserveRestaurant`,
`BookAppointment`, `TransferMoney` and `ReserveCar`.

```bash
python -I train/make_forms.py train/sgd train/forms
wc -l train/forms/raw.jsonl
```

`wc` prints 600. Each row is `{"prompt", "schema", "target"}`, and every row
has the same schema: a `form` field, one of the four form names, plus every
field of all four forms, each a string or `null`. The model has to pick the
form and leave `null` in every field the request does not mention.

## Train and verify
Duration: 40

### Answers and JSON: one command

`train/run.sh` runs the whole pipeline for one track folder: `prepare`, `tune`,
`convert` with the `dynamic_wi8_afp32` recipe and `verify`, then `convert` and
`verify` for the base model, so you get both scores.

Answers, about 40 minutes on the M4 Pro:

```bash
train/run.sh train/text Qwen/Qwen3.5-0.8B --scorer exact-text
```

JSON, about 20 minutes:

```bash
train/run.sh train/forms LiquidAI/LFM2.5-350M
```

The arguments are the track folder, the base model, and any extra flags for
`verify`. `--scorer exact-text` makes the answer count only when it is the
target word. JSON rows carry a schema, so `verify` scores them against it
without a flag.

The first run also builds LiteTune's environments and downloads the base
model, so it takes longer than later ones.

The model for the app is
`train/text/artifacts/dynamic_wi8_afp32/model.litertlm` for answers and
`train/forms/artifacts/dynamic_wi8_afp32/model.litertlm` for JSON.

### Tool calls: the function-calling codelab's commands

The tool-call track runs the commands of Step 4 of the function-calling
codelab, not `run.sh`: one epoch at a learning rate of 1e-5, which that
codelab explains, and declarations passed to every stage. Run them inside
`train/tools`:

```bash
cd train/tools
litetune prepare --data raw.jsonl --output-dir data --context-length 1024 --tokenizer google/functiongemma-270m-it --base-model google/functiongemma-270m-it --declarations tools.json
litetune tune --model google/functiongemma-270m-it --data data/train.jsonl --output-dir tuned --method lora --epochs 1 --learning-rate 1e-5 --dtype float32 --prompt-mode runtime_rendered --declarations tools.json
litetune convert litertlm --model tuned/model --output-dir artifacts --train-metrics tuned/metrics.json --recipe weight_only_wi8_afp32
litetune verify --model artifacts/weight_only_wi8_afp32/model.litertlm --reference tuned/model --data data/heldout.jsonl --declarations tools.json --scorer tool-call --backend cpu --dump-rows rows-tuned.jsonl
```

And the base model, converted and verified the same way:

```bash
litetune convert litertlm --model google/functiongemma-270m-it --output-dir base-artifacts --recipe weight_only_wi8_afp32
litetune verify --model base-artifacts/weight_only_wi8_afp32/model.litertlm --reference google/functiongemma-270m-it --data data/heldout.jsonl --declarations tools.json --scorer tool-call --prompt-mode runtime_rendered --backend cpu --dump-rows rows-base.jsonl
cd ../..
```

The model for the app is
`train/tools/artifacts/weight_only_wi8_afp32/model.litertlm`.

### Read the result

`verify` with `--dump-rows` writes every scored row to a file and prints a
line like `rows: N of M candidate answers wrong`. `--dump-rows` refuses to
write over an existing file: delete the old `rows-*.jsonl` before running the
same command again. The candidate is the `.litertlm`.
Held-out rows minus wrong rows is its score: compare the base with the tuned
model, and both with the table in the Overview. Expect your numbers to be close
to those, not equal: they come from one run on one machine.

To read the rows a converted model got wrong, for example in the tool-call
track:

```bash
jq -c 'select(.candidate_wrong)' train/tools/rows-tuned.jsonl
```

Read a few before you trust the score. A wrong row that is really a mislabelled
row tells you about the data, not about the model.

The exit code of `verify` is about the conversion cost: whether the `.litertlm`
scores worse than its float twin, the same weights before conversion. It is 0
passed, 1 failed, 2 inconclusive, 3 nothing established, or 4 could not check.
On 18 or 120 rows a difference can be too small to call, so an inconclusive
run is not a broken one.

## Under the hood
Duration: 5

`run.sh` runs these LiteTune commands. You can run them yourself, one at a
time, instead of `run.sh`, from inside a track folder such as `train/text`,
with `BASE` set to its base model. Use a track folder `run.sh` has not filled
yet, or delete its `data`, `tuned`, `artifacts` and `base-artifacts` folders
first.

```bash
cd train/text
export BASE=Qwen/Qwen3.5-0.8B
```

**prepare** holds out a fifth of the rows, 120 of 600, and measures every row
with the base model's tokenizer. A row longer than the context length is
named, not cut.

```bash
litetune prepare --data raw.jsonl --output-dir data --context-length 512 --tokenizer $BASE --base-model $BASE
```

**Exit code 4 here is expected.** In LiteTune 0.12.0, `prepare` on these text
and JSON rows ends with exit code 4, `could_not_check`. It is a known quirk of
this release: the split is still written in full, 480 rows in
`data/train.jsonl` and 120 in `data/heldout.jsonl`.

**tune** trains a LoRA adapter for two epochs at LiteTune's default LoRA
learning rate, 2e-4, and writes the merged model to `tuned/model`.
`--prompt-mode runtime_rendered` means the prompts are plain text and the
runtime applies the model's own chat template, which is how the app calls the
model. `--dtype float32` is for a CPU run.

```bash
litetune tune --model $BASE --data data/train.jsonl --output-dir tuned --method lora --epochs 2 --dtype float32 --prompt-mode runtime_rendered
```

A training run that finishes is not yet a good model, and a lower loss is not
evidence either. The number that counts comes from `verify`.

**convert** writes one `.litertlm` per recipe. `dynamic_wi8_afp32` is 8-bit
weights with float activations. `--train-metrics` tells it which model family
the checkpoint came from.

```bash
litetune convert litertlm --model tuned/model --output-dir artifacts --train-metrics tuned/metrics.json --recipe dynamic_wi8_afp32
```

**verify** runs the `.litertlm` through LiteRT-LM on the CPU, on every held-out
row, beside its float twin. The commands below are for answers. For JSON,
drop `--scorer exact-text` from both `verify` commands: rows with a schema are
scored against it only without that flag.

```bash
litetune verify --model artifacts/dynamic_wi8_afp32/model.litertlm --reference tuned/model --data data/heldout.jsonl --scorer exact-text --backend cpu --dump-rows rows-tuned.jsonl
```

**The base model** goes through the same `convert` and `verify`. Its reference
is the base itself, and nothing records its prompt mode, so the command passes
it:

```bash
litetune convert litertlm --model $BASE --output-dir base-artifacts --recipe dynamic_wi8_afp32
litetune verify --model base-artifacts/dynamic_wi8_afp32/model.litertlm --reference $BASE --data data/heldout.jsonl --scorer exact-text --prompt-mode runtime_rendered --backend cpu --dump-rows rows-base.jsonl
cd ../..
```

## Run it in the app
Duration: 15

The app is in `app/`. It uses flutter_edge_ai 2.9.3 and
flutter_edge_ai_litertlm 1.24.1, and runs on iOS and macOS. The Forms screen
also uses flutter_edge_ai_speech 0.7.4, so you can say the request and hear the
answer: Parakeet CTC 0.6B for speech to text and Inflect for text to speech.
If they are not in `Documents/speech/` yet, the app downloads both on its first
launch, about 600 MB.

### Which file goes where

The app reads one model per screen from a `models` folder:

| Track | Screen | Copy this file | As |
|---|---|---|---|
| Tool calls | Assistant | `train/tools/artifacts/weight_only_wi8_afp32/model.litertlm` | `tools.litertlm` |
| Answers | Journal | `train/text/artifacts/dynamic_wi8_afp32/model.litertlm` | `text.litertlm` |
| JSON | Forms | `train/forms/artifacts/dynamic_wi8_afp32/model.litertlm` | `forms.litertlm` |

To see the difference in the app too, copy the file from `base-artifacts`
instead, under the same name, and run the app again.

### On an iPhone

The repository sets no signing team. Fetch the app's packages first:

```bash
cd app && flutter pub get; cd ..
```

Then open `app/ios/Runner.xcworkspace` in
Xcode and choose your team under Signing & Capabilities. The bundle identifier
is `dev.sashadenisov.litetuneDeviceDemo`; if Xcode asks for a unique one,
change it there.

Run the app on the iPhone once in release mode, so that its data container
exists and it can later start from the home screen. Press `q` to stop
`flutter run`; the line then returns to the repository root:

```bash
cd app && flutter run --release; cd ..
```

Then copy the model over the cable, from the repository root.
`xcrun devicectl list devices` lists your iPhone's identifier. This example
copies the JSON track's model; if you changed the bundle identifier, use yours
in `BUNDLE_ID`.

```bash
export DEVICE=paste_the_device_identifier_here
export BUNDLE_ID=dev.sashadenisov.litetuneDeviceDemo
xcrun devicectl device copy to --device $DEVICE --domain-type appDataContainer --domain-identifier $BUNDLE_ID --source train/forms/artifacts/dynamic_wi8_afp32/model.litertlm --destination Documents/models/forms.litertlm
```

`devicectl` creates `Documents/models/` if it does not exist. For the other
tracks, change `--source` and the file name as in the table above. Start the
app from the iPhone's home screen and open the screen of your track.

### On a Mac

On macOS the app reads its models from `~/Documents/models`, or from the
folder the `MODEL_DIR` environment variable names. `DEMO=tools`, `DEMO=mood` or
`DEMO=forms` opens that screen directly; `mood` is the Journal. The macOS app
is not sandboxed, so it can read a folder in the repository.

Put the model in `models/` at the repository root and build the app:

```bash
mkdir -p models
cp train/forms/artifacts/dynamic_wi8_afp32/model.litertlm models/forms.litertlm
cd app
flutter build macos
cd ..
```

Then start the built app from the Terminal, with both variables set:

```bash
APP=$(ls -d app/build/macos/Build/Products/Release/*.app)
MODEL_DIR="$PWD/models" DEMO=forms "$APP/Contents/MacOS/$(basename "$APP" .app)"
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
of one of these tracks and run the same commands.

* [Function Calling with On-Device Models in Flutter](/codelabs/function-calling-flutter-gemma):
  the app side of tool calls, and more on the tool-call track's training
  settings and what they changed
* [LiteTune](https://litetune.dev): the pipeline, its other commands such as
  `bundle`, and what it has and has not measured
* [LiteTune source](https://github.com/DenisovAV/litetune)
* [flutter_edge_ai docs](/docs/getting-started): engines, models and platforms
* [The model registry](/docs/registry): which `.litertlm` builds run where
* [DenisovAV/fine-tuning-for-the-edge](https://github.com/DenisovAV/fine-tuning-for-the-edge):
  the app and the training scripts

## Share what you built

Fine-tuned a model of your own? [Submit your project to the Flutter Edge AI showcase](https://flutteredge.ai/showcase/submit) so the community can discover it.
