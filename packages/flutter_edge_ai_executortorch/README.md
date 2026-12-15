# flutter_edge_ai_executortorch

Meta **ExecuTorch** (`.pte`) inference for [Flutter Edge AI](https://flutteredge.ai) —
Llama 3.2 and other ExecuTorch text programs on **Android**, through Meta's
official ExecuTorch Android runtime.

> **Naming note:** this package implements what has been requested as "Meta
> Adventurer SDK support". No Meta SDK by that name exists; Meta's on-device
> inference SDK is **ExecuTorch** (the successor of PyTorch Mobile), and that
> is what this package wires in.

## What it does

- Registers a `.pte` engine with core: declare the model with
  `fileType: ModelFileType.pte` and pass `ExecuTorchEngineProvider()` to
  `FlutterEdgeAi.initialize(inferenceEngines: [...])`.
- Applies the **Llama 3 chat template** itself (the `.pte` program carries no
  template, unlike a `.gguf` file), so messages reach it raw.
- Chooses the runtime at load time:
  - `extension-llm` — the ExecuTorch **LLM extension**
    (`org.pytorch.executorch.extension.llm.LlmModule`), when the app ships
    the extension AAR: token streaming, SentencePiece tokenization, stop
    tokens. This is the path Meta's published Llama 3.2 1B/3B exports run on.
  - `module` — the core `org.pytorch.executorch.Module` API for any other
    text program.
- Maps `PreferredBackend` onto ExecuTorch backends: cpu → XNNPACK,
  gpu → Vulkan, npu → the Qualcomm AI Engine Direct (QNN) backend.

## Setup

The ExecuTorch runtime is the consuming app's Gradle dependency (this package
never bundles Meta's binaries). The plugin declares it itself:

```gradle
// in the plugin's android/build.gradle — apps inherit it:
implementation("org.pytorch:executorch-android:1.2.0")
```

The LLM extension (`org.pytorch.executorch.extension.llm.*`) ships **inside
that AAR** since 1.2.0 — verified by inspecting the artifact; no second
dependency, no reflection. Consumer apps need `minSdk 26` (the plugin
declares it; the manifest merger enforces it).

Models: Meta publishes Llama 3.2 `.pte` exports with the accompanying
SentencePiece `tokenizer.bin` — install both through core's model manager
(the `.pte` as the model file, the tokenizer as an artifact companion; the
tokenizer unlocks the streaming `extension-llm` runtime, without it the
generic `module` runtime runs the program).

## Not supported

- Tool calling (the runtime renders no declarations, parses no calls).
- Response formats / structured output (no grammar-constrained decoding).
- Vision and audio (published text exports carry no encoder).
- Web, iOS and desktop (the runtime ships as an Android AAR).

## Verification status

- Dart side: analyzed (0 issues) + unit-tested (20 tests: provider gating,
  template rendering, session turn logic, channel contract).
- Kotlin side: **compiled, packaged, installed and launched** — a smoke app
  depending on this package built `assembleDebug` against the real
  `org.pytorch:executorch-android:1.2.0` (the API was verified by `javap`
  against that artifact's `classes.jar`: `LlmModule(path, tokenizer, temp)`,
  `generate(prompt, LlmGenerationConfig, LlmCallback)`, `stop()`,
  `Module.load/execute`, `Tensor.getDataAsByteArray`), then installed and
  launched on an Android emulator with no crash. Model inference itself needs
  an arm64 device — the runtime ships arm64 libraries only.
