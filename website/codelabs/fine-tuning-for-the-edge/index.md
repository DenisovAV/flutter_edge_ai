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

The pipeline has four commands, all from [LiteTune](https://litetune.dev):

1. **prepare** splits your rows into a training set and a held-out set, and
   checks that every row fits the context window.
2. **tune** trains a LoRA adapter and merges it into the model.
3. **convert** writes a `.litertlm` file, the format LiteRT-LM runs on the
   device.
4. **verify** runs the `.litertlm` on the held-out rows, which training never
   saw, and scores every answer.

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
| Answers | `Qwen/Qwen3.5-0.8B` | name the emotion of a text in one word, one of six | Journal |
| JSON | `LiquidAI/LFM2.5-350M` | fill in one of four forms from a request, as JSON, with `null` for what was not said | Forms |

### What it takes

These are the results of running this codelab with LiteTune 0.13.2 from
2026-12-26 to 2026-12-27, on the CPU of a Mac mini with an Apple M5 Pro; the
run with 0.13.1 on 2026-12-25 scored the same. Before and after are the base model and
the fine-tuned one, both converted to int8 the same way and scored on the same
held-out rows: exactly the right call, word or JSON. The time is the whole
track, the base model included, from an earlier run with LiteTune 0.12.0 on
the CPU of a MacBook Pro with an Apple M4 Pro: the 0.13.2 run shared its CPU
with other work and took far longer (the answers track six hours).

| Track | Held-out rows | Before | After | Time |
|---|---|---|---|---|
| Tool calls | 18 | 9 | 16 | about 4 minutes |
| Answers | 120 | 56 | 91 | about 40 minutes |
| JSON | 120 | 0 | 100 | about 20 minutes |

For tool calls, the score is the model alone. `verify` also measures it with
the runtime's tool-call grammar, which the native app turns on; Step 4 of the
[function-calling codelab](/codelabs/function-calling-flutter-gemma) reports
both. Its base score differs from the 9 here because it measures the published
FunctionGemma file, not the base converted in this codelab.

In the app on an iPhone 17 Pro, with the files of the 0.12.0 run, a reply took
0.4 to 1.4 seconds. The 0.13.2 files were opened through `litertlm_dart`
0.20.2+1, the LiteRT-LM 0.20.2 that the app's `flutter_edge_ai_litertlm` 1.24.1
runs, in a plain Dart program on macOS CPU: the tool-call model wrote the right
call on all 18 held-out rows, and on the first ten held-out rows of the other
two tracks the answers and the JSON were word for word those `verify`
recorded. The app itself was not run with them.

### What you'll need

* A Mac with Apple Silicon for the app. Training also runs on Linux x86_64:
  `convert` runs only on these two. On Linux, install `libvulkan1` first
  (`sudo apt-get install -y libvulkan1`), or every `litetune` command fails.
* Python 3.12 to 3.14.
* Disk space: LiteTune builds an environment for each stage the first time it
  runs, about 0.9 GB for training and 1.6 GB for `convert`, plus the base model,
  the tuned checkpoint and the `.litertlm` files. `litetune env` shows what its
  environments take, and `litetune env --clean` removes them. The app downloads
  about 600 MB of speech models for the Forms screen the first time.
* Flutter 3.47 or later and Xcode, and an iPhone with a cable or the Mac
  itself.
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

Create a virtual environment with Python 3.12 to 3.14 and install LiteTune and
the two packages the data scripts use. If your `python3` is one of those
versions:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install litetune==0.13.2 pyarrow huggingface_hub
litetune --version
```

The last line must print `litetune 0.13.2`. If your `python3` is older, as the
one that ships with macOS is, create the environment with
[uv](https://docs.astral.sh/uv/getting-started/installation/) instead
(`brew install uv` on a Mac with Homebrew), then run the same `pip install`:

```bash
uv venv --python 3.12 --seed .venv
source .venv/bin/activate
```

Install LiteTune into this environment, not with pipx or `uv tool`, so that no
other copy on your `PATH` shadows it. A new terminal loses the activated
environment: go back to the repository root and run
`source .venv/bin/activate` again.

### Run on the CPU

By default `tune` and the float side of `verify` pick CUDA, then Apple's Metal,
then the CPU. The commands in this codelab set `LITETUNE_DEVICE=cpu`
themselves, as the run above did: `train/run.sh` sets it unless you set it to
something else, and the tool-call block exports it.

### Hugging Face access

Only the tool-call track needs it. `google/functiongemma-270m-it` is gated:
accept its terms on [the model page](https://huggingface.co/google/functiongemma-270m-it).
Access is granted by a person, so it can take hours. Once it is granted, log in
with the `hf` command that `huggingface_hub` installed:

```bash
hf auth login
```

`Qwen/Qwen3.5-0.8B` and `LiquidAI/LFM2.5-350M` are not gated, so the answers
and JSON tracks need no login.

## Pick a track and get the data
Duration: 5

Each track has a folder under `train/`, and each ends up with one file in it,
`raw.jsonl`: one row per line, a prompt and the answer the model should give.

| Track | Folder | Data |
|---|---|---|
| Tool calls | `train/tools` | in the repository |
| Answers | `train/text` | built by `train/make_text.py`, which downloads the dataset |
| JSON | `train/forms` | built by `train/make_forms.py` from a dataset you clone |

You can do all three tracks. Each one writes only into its own folder.

### Tool calls

The data is already in the repository: `train/tools/tools.json` holds the four
tool declarations the app sends to the model, and `train/tools/raw.jsonl` 90
rows of a request and the tool call it should produce. They come from Step 4 of
the [function-calling codelab](/codelabs/function-calling-flutter-gemma). A row
looks like this:

```json
{"prompt": "what platform are you running on?", "target": {"name": "get_device_info", "args": {}}}
```

The four tools are `multiply`, `get_current_time`, `get_device_info` and
`change_background_color`, the same ones the app's Assistant screen declares.

### Answers

The data comes from [dair-ai/emotion](https://huggingface.co/datasets/dair-ai/emotion):
English texts, each labelled with one of six emotions. It is for educational
and research use only, so the repository does not store it: the script
downloads it from Hugging Face and takes 100 texts per emotion. The example
sentences in the app's Journal screen are written for the app, not taken from
the dataset.

```bash
python -I train/make_text.py train/text
wc -l train/text/raw.jsonl
```

`wc` prints 600. Each row asks which emotion the text expresses, and its target
is the emotion as one word:

```json
{"prompt": "Which emotion does this text express? Answer with one word: sadness, joy, love, anger, fear or surprise.\nText: ...", "target": "fear"}
```

### JSON

The data comes from Google's
[Schema-Guided Dialogue dataset](https://github.com/google-research-datasets/dstc8-schema-guided-dialogue)
(CC BY-SA 4.0). Clone only the parts the script reads:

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

`wc` prints 600. The script stops with an error if the clone is incomplete or
the rows do not come to 600; then run the `sparse-checkout` line again. Each
row is `{"prompt", "schema", "target"}`, and every row has the same schema: a
`form` field, one of the four form names, plus every field of all four forms,
each a string or `null`. The model has to pick the form and leave `null` in
every field the request does not say.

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

Everything goes into the track folder: `data/` (the split), `tuned/`,
`artifacts/`, `base-artifacts/`, `manifest-tuned.json` and
`manifest-base.json` (what `verify` measured), and `rows-tuned.jsonl` and
`rows-base.jsonl` (every answer). At the end the script prints the path of the
model for the app, `artifacts/dynamic_wi8_afp32/model.litertlm` in the track
folder.

A `verify` exit code of 1, 2 or 3 is its verdict on the conversion, not a
broken run, so the script goes on to the base model; 4 or higher stops it.

To run a track again, delete what the last run wrote first. `run.sh` refuses
to start while `data/` is there, and `verify` refuses to write over a rows
file. For the answers track:

```bash
cd train/text && rm -r data tuned artifacts base-artifacts manifest-tuned.json manifest-base.json rows-tuned.jsonl rows-base.jsonl; cd ../..
```

### Tool calls: the function-calling codelab's commands

The tool-call track does not use `run.sh`. It runs the commands of Step 4 of
the function-calling codelab, one epoch at a learning rate of 1e-5, which that
codelab explains, with the declarations passed to every stage, and then
converts and scores the base model the same way. This is the block from the
repository's README; it runs in a subshell, so you stay in the repository root:

```bash
(
  cd train/tools
  export LITETUNE_DEVICE=cpu
  litetune prepare --data raw.jsonl --output-dir data --context-length 1024 \
    --tokenizer google/functiongemma-270m-it --base-model google/functiongemma-270m-it \
    --declarations tools.json
  litetune tune --model google/functiongemma-270m-it --data data/train.jsonl \
    --output-dir tuned --method lora --epochs 1 --learning-rate 1e-5 \
    --dtype float32 --prompt-mode runtime_rendered --declarations tools.json
  litetune convert litertlm --model tuned/model --output-dir artifacts \
    --train-metrics tuned/metrics.json --recipe weight_only_wi8_afp32
  litetune verify --model artifacts/weight_only_wi8_afp32/model.litertlm \
    --reference tuned/model --data data/heldout.jsonl --declarations tools.json \
    --scorer tool-call --backend cpu
  litetune convert litertlm --model google/functiongemma-270m-it \
    --output-dir base-artifacts --recipe weight_only_wi8_afp32
  litetune verify --model base-artifacts/weight_only_wi8_afp32/model.litertlm \
    --reference google/functiongemma-270m-it --data data/heldout.jsonl \
    --declarations tools.json --scorer tool-call --backend cpu
)
```

The first `verify` scores the fine-tuned model, the second the base. The model
for the app is `train/tools/artifacts/weight_only_wi8_afp32/model.litertlm`.

### Read the result

Each `verify` scores the converted model and its float twin, the same weights
before conversion, on every held-out row, and prints what it measured. For the
answers and JSON tracks, the full results are in `manifest-tuned.json` and
`manifest-base.json`, and every answer is in the rows files. To count the
converted model's wrong answers, before and after:

```bash
grep -c '"candidate_wrong": true' train/text/rows-base.jsonl train/text/rows-tuned.jsonl
```

Held-out rows minus wrong rows is the score. Compare it with the table in the
Overview: expect your numbers to be close, not equal, since they come from one
run on one machine. To read the wrong answers themselves:

```bash
jq -c 'select(.candidate_wrong)' train/text/rows-tuned.jsonl
```

Read a few before you trust the score. A wrong row that is really a mislabelled
row tells you about the data, not about the model. For the JSON track, use
`train/forms` in both commands.

`verify`'s own exit code is about the conversion cost: whether the `.litertlm`
scores worse than its float twin. It is 0 passed, 1 failed, 2 inconclusive, 3
nothing established, or 4 could not check. On 18 or 120 rows a difference can
be too small to call, so an inconclusive run is not a broken one.

## Under the hood
Duration: 5

`run.sh` is a short shell script, and you can read it in `train/run.sh`. For a
track folder such as `train/text`, with `BASE` the base model, it runs these
commands in that folder:

```text
litetune prepare --data raw.jsonl --output-dir data --context-length 512 \
  --tokenizer $BASE --base-model $BASE

litetune tune --model $BASE --data data/train.jsonl --output-dir tuned \
  --method lora --epochs 2 --dtype float32 --prompt-mode runtime_rendered

litetune convert litertlm --model tuned/model --output-dir artifacts \
  --train-metrics tuned/metrics.json --recipe dynamic_wi8_afp32

litetune verify --model artifacts/dynamic_wi8_afp32/model.litertlm \
  --reference tuned/model --data data/heldout.jsonl [verify flags] --backend cpu \
  --dump-rows rows-tuned.jsonl --json > manifest-tuned.json

litetune convert litertlm --model $BASE --output-dir base-artifacts \
  --recipe dynamic_wi8_afp32

litetune verify --model base-artifacts/dynamic_wi8_afp32/model.litertlm \
  --reference $BASE --data data/heldout.jsonl [verify flags] --backend cpu \
  --dump-rows rows-base.jsonl --json > manifest-base.json
```

What each one does:

* **prepare** holds out a fifth of the rows, 120 of 600, and measures every row
  with the base model's tokenizer. A row longer than the 512-token context is
  named, not cut. It writes `data/train.jsonl` and `data/heldout.jsonl`.
* **tune** trains a LoRA adapter for two epochs at LiteTune's default LoRA
  learning rate, 2e-4, and writes the merged model to `tuned/model`.
  `--prompt-mode runtime_rendered` means the prompts are plain text and the
  runtime applies the model's own chat template, which is how the app calls the
  model. `--dtype float32` is for a CPU run. A training run that finishes is
  not yet a good model, and a lower loss is not evidence either: the number
  that counts comes from `verify`.
* **convert** writes one `.litertlm` per recipe. `dynamic_wi8_afp32` is 8-bit
  weights with float activations. `--train-metrics` tells it which model family
  the checkpoint came from.
* **verify** runs the `.litertlm` through LiteRT-LM on the CPU, on every
  held-out row, beside its float twin, and writes every answer to a rows file.
* **The base model** goes through the same `convert` and `verify`, with the
  base itself as the reference.

## Run it in the app
Duration: 15

The app is in `app/`. It uses flutter_edge_ai 2.9.3 and
flutter_edge_ai_litertlm 1.24.1, and runs on iOS and macOS.

### Which file goes where

The app reads one model per screen from a `models` folder:

| Track | Screen | Copy this file | As |
|---|---|---|---|
| Tool calls | Assistant | `train/tools/artifacts/weight_only_wi8_afp32/model.litertlm` | `tools.litertlm` |
| Answers | Journal | `train/text/artifacts/dynamic_wi8_afp32/model.litertlm` | `text.litertlm` |
| JSON | Forms | `train/forms/artifacts/dynamic_wi8_afp32/model.litertlm` | `forms.litertlm` |

To see the difference in the app too, copy the file from `base-artifacts`
instead, under the same name, and run the app again.

### Speech in Forms

The Forms screen speaks each request with a synthetic voice, Inflect-Nano-v2,
and turns the same audio back into text with Parakeet CTC 0.6B, both on the
device through flutter_edge_ai_speech; tap the microphone to say your own.
The first time, the app downloads both models from the flutter_edge_ai_speech
catalog, about 600 MB, and shows the progress. To skip the download, copy the
files into `Documents/speech` (on the Mac, a folder named by `SPEECH_DIR`).
Every file has to be there; the list is in the
[repository's README](https://github.com/DenisovAV/fine-tuning-for-the-edge#2-run-the-app):

* `parakeet/`: `parakeet_ctc_0.6b_5s_i8.tflite`, `tokenizer.json`
* `inflect/`: `inflect_text_encoder_fp16.tflite`, `inflect_decoder_fp16.tflite`,
  `config.json`, `g2p_dict.txt.gz`, `dp_g2p_matcha_fp16.tflite`,
  `g2p_meta.json`

### On an iPhone

The repository sets no signing team. Fetch the app's packages first:

```bash
cd app && flutter pub get; cd ..
```

Then open `app/ios/Runner.xcworkspace` in Xcode, choose your team under
Signing & Capabilities, and give the app your own bundle identifier: the
repository's is `dev.sashadenisov.litetuneDeviceDemo`.

Run the app on the iPhone once in release mode, so that its data container
exists and it can later start from the home screen. Press `q` to stop
`flutter run`; the line then returns to the repository root:

```bash
cd app && flutter run --release; cd ..
```

Then copy the model over the cable, from the repository root.
`xcrun devicectl list devices` lists your iPhone's identifier. Put your own
bundle identifier in `BUNDLE_ID`. This example copies the JSON track's model:

```bash
export DEVICE=paste_the_device_identifier_here
export BUNDLE_ID=paste_your_bundle_identifier_here
xcrun devicectl device copy to --device $DEVICE --domain-type appDataContainer --domain-identifier $BUNDLE_ID --source train/forms/artifacts/dynamic_wi8_afp32/model.litertlm --destination Documents/models/forms.litertlm
```

`devicectl` creates `Documents/models/` if it does not exist. For the other
tracks, change `--source` and the file name as in the table above. Start the
app from the iPhone's home screen and open the screen of your track.

The app runs on an iPhone 17 Pro as it is. On an iPhone with less memory, add
the Increased Memory Limit capability in Xcode if iOS stops the app.

### On a Mac

On macOS the app reads its models from the folder the `MODEL_DIR` environment
variable names, or from `~/Documents/models` without it. `DEMO=tools`,
`DEMO=mood` or `DEMO=forms` opens that screen straight away; `mood` is the
Journal. The macOS app is not sandboxed, so it can read a folder in the
repository.

Put the model in `models/` at the repository root and build the app:

```bash
mkdir -p models
cp train/forms/artifacts/dynamic_wi8_afp32/model.litertlm models/forms.litertlm
cd app && flutter build macos; cd ..
```

Then start the built app from the Terminal, with both variables set:

```bash
MODEL_DIR="$PWD/models" DEMO=forms app/build/macos/Build/Products/Release/litetune_device_demo.app/Contents/MacOS/litetune_device_demo
```

The repository's README also starts it with
`MODEL_DIR=/path/to/models flutter run -d macos` from `app/`.

### Try it

* **Assistant**: ask it to make the background blue, or what device it is
  running on.
* **Journal**: write a sentence about your day. The model answers with one
  emotion.
* **Forms**: ask for a table for four tomorrow at seven, by typing or with the
  microphone. The form fills in from the JSON the model writes, and the fields
  you did not mention stay empty.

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
