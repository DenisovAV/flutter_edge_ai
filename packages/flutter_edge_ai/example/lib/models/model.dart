// ignore_for_file: unused_element_parameter

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtLmModels, LiteRtLmVariant;

import 'base_model.dart';

// Platform detection that's safe for web
bool get _isDesktop {
  if (kIsWeb) return false;
  return defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;
}

// The model registry's builds the entries below install (model_registry/ in
// the repository, generated into LiteRtLmModels). Functions rather than the
// variants themselves: a variant is read through a getter, which is not a
// constant, and an enum's arguments must be.
typedef _Variant = LiteRtLmVariant Function();

LiteRtLmVariant _fastvlm0_5bGeneric() => LiteRtLmModels.fastvlm0_5b.generic;
LiteRtLmVariant _functiongemma270mItGeneric() =>
    LiteRtLmModels.functiongemma270mIt.generic;
LiteRtLmVariant _gemma3_1bItQ4Ekv4096() => LiteRtLmModels.gemma3_1bIt.q4Ekv4096;
LiteRtLmVariant _gemma3_270mItQ8() => LiteRtLmModels.gemma3_270mIt.q8;
LiteRtLmVariant _gemma3nE2bItGeneric() => LiteRtLmModels.gemma3nE2bIt.generic;
LiteRtLmVariant _gemma3nE2bItWeb() => LiteRtLmModels.gemma3nE2bIt.web;
LiteRtLmVariant _gemma3nE4bItGeneric() => LiteRtLmModels.gemma3nE4bIt.generic;
LiteRtLmVariant _gemma3nE4bItWeb() => LiteRtLmModels.gemma3nE4bIt.web;
LiteRtLmVariant _gemma4E2bItGeneric() => LiteRtLmModels.gemma4E2bIt.generic;
LiteRtLmVariant _gemma4E2bItNpuLnl() => LiteRtLmModels.gemma4E2bIt.npuLnl;
LiteRtLmVariant _gemma4E2bItNpuPtl() => LiteRtLmModels.gemma4E2bIt.npuPtl;
LiteRtLmVariant _gemma4E2bItNpuTensorG6() =>
    LiteRtLmModels.gemma4E2bIt.npuTensorG6;
LiteRtLmVariant _gemma4E2bItWeb() => LiteRtLmModels.gemma4E2bIt.webGpu;
LiteRtLmVariant _gemma4E4bItGeneric() => LiteRtLmModels.gemma4E4bIt.generic;
LiteRtLmVariant _lfm2_5_230mInt4() => LiteRtLmModels.lfm2_5_230m.int4;
LiteRtLmVariant _llavaOnevision0_5bGeneric() =>
    LiteRtLmModels.llavaOnevision0_5b.generic;
LiteRtLmVariant _phi4MiniInstructQ8Ekv4096() =>
    LiteRtLmModels.phi4MiniInstruct.q8Ekv4096;
LiteRtLmVariant _phi4MiniReasoningGeneric() =>
    LiteRtLmModels.phi4MiniReasoning.generic;
LiteRtLmVariant _qwen2Vl2bGeneric() => LiteRtLmModels.qwen2Vl2b.generic;
LiteRtLmVariant _qwen2_5_1_5bInstructQ8Ekv4096() =>
    LiteRtLmModels.qwen2_5_1_5bInstruct.q8Ekv4096;
LiteRtLmVariant _qwen3_0_6bDynamicInt4() =>
    LiteRtLmModels.qwen3_0_6b.dynamicInt4;
LiteRtLmVariant _smollm3_3bQ4Block32Ekv4096() =>
    LiteRtLmModels.smollm3_3b.q4Block32Ekv4096;
LiteRtLmVariant _smolvlm2_500mGeneric() => LiteRtLmModels.smolvlm2_500m.generic;

enum Model implements InferenceModelInterface {
  // === GEMMA MODELS (Top Priority) ===

  // Gemma 4 (Next-gen multimodal: text + image + audio) — LiteRT-LM builds
  // (on the web E2B's GPU export, -gpu.litertlm).

  // Gemma 4 E2B LiteRT-LM. On web, the GPU export (`-gpu.litertlm` of
  // 2026-11-11) via @litert-lm/core 0.20.0, with images and audio; 2.34 GB,
  // which the app's WebStorageMode.streaming installs.
  gemma4_E2B_litertlm(
    catalog: _gemma4E2bItGeneric,
    catalogWeb: _gemma4E2bItWeb,
    displayName: 'Gemma 4 E2B IT',
    size: '2.6GB',
    licenseUrl: '',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.gemma4,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    supportImage: true,
    supportAudio: true,
    maxTokens: 4096,
    maxNumImages: 4,
    isThinking: true,
    supportsFunctionCalls: true,
    agentic: true,
  ),

  // Gemma 4 E4B LiteRT-LM. Not on web: its web export is withheld (not
  // measured on @litert-lm/core 0.19.0).
  gemma4_E4B_litertlm(
    catalog: _gemma4E4bItGeneric,
    displayName: 'Gemma 4 E4B IT',
    size: '3.7GB',
    licenseUrl: '',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.gemma4,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    supportImage: true,
    supportAudio: true,
    maxTokens: 4096,
    maxNumImages: 4,
    isThinking: true,
    supportsFunctionCalls: true,
    agentic: true,
  ),

  // Gemma 4 E2B compiled for Intel NPU (Windows only, PreferredBackend.npu).
  // Chip-specific builds — pick the one matching the silicon:
  //   _LNL = Lunar Lake, _PTL = Panther Lake.
  // The plugin auto-configures the NPU dispatch dir on Windows; the bundled
  // LiteRtDispatch.dll + OpenVino + TBB ship in the same native tarball.
  // Source: https://ai.google.dev/edge/litert/next/litert_lm_npu#intel
  gemma4_E2B_intel_LNL(
    catalog: _gemma4E2bItNpuLnl,
    displayName: 'Gemma 4 E2B IT (Intel NPU - Lunar Lake)',
    size: '2.96GB',
    licenseUrl: '',
    preferredBackend: PreferredBackend.npu,
    modelType: ModelType.gemma4,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    maxTokens: 4096,
    isThinking: true,
  ),

  gemma4_E2B_intel_PTL(
    catalog: _gemma4E2bItNpuPtl,
    displayName: 'Gemma 4 E2B IT (Intel NPU - Panther Lake)',
    size: '2.95GB',
    licenseUrl: '',
    preferredBackend: PreferredBackend.npu,
    modelType: ModelType.gemma4,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    maxTokens: 4096,
    isThinking: true,
  ),

  // Gemma 4 E2B compiled for the Google Tensor G6 NPU (PreferredBackend.npu):
  // a Pixel with Tensor G6 and Android 16 or later, in an app built with
  // `google_tensor_npu: true` (this one is). Listed on Android only. Run on a
  // Pixel 11 with a debug build: text, images and audio on the NPU, context
  // 1024. Source: litert-community/gemma-4-E2B-it-litert-lm.
  gemma4_E2B_google_tensor_G6(
    catalog: _gemma4E2bItNpuTensorG6,
    displayName: 'Gemma 4 E2B IT (Google Tensor G6 NPU)',
    size: '3.31GB',
    licenseUrl: '',
    preferredBackend: PreferredBackend.npu,
    modelType: ModelType.gemma4,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    supportImage: true,
    supportAudio: true,
    maxTokens: 1024,
  ),

  // Gemma 3 1B model
  gemma3_1B(
    catalog: _gemma3_1bItQ4Ekv4096,
    displayName: 'Gemma 3 1B IT',
    size: '0.5GB',
    licenseUrl: 'https://huggingface.co/litert-community/Gemma3-1B-IT',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.gemmaIt,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    maxTokens: 1024,
  ),

  // Gemma 3 270M (Ultra-compact text-only model)
  gemma3_270M(
    catalog: _gemma3_270mItQ8,
    displayName: 'Gemma 3 270M IT',
    size: '0.3GB',
    licenseUrl: 'https://huggingface.co/litert-community/gemma-3-270m-it',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.gemmaIt,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    maxTokens: 1024,
    supportsFunctionCalls: false,
  ),

  // LFM2.5 230M (int4, 177 MB), from a repo that is not gated, so it installs
  // with no HuggingFace token. LiquidAI's lfm2 architecture, a ShortConv /
  // attention hybrid (14 layers: 8 conv + 6 GQA) rather than a plain
  // transformer, which is what makes it viable on low-end hardware.
  //
  // Installed through `fromHuggingFace(repo)`: the repo ships a
  // litertlm_manifest.json, so the resolver supplies the variant, the backend
  // and maxTokens. The url/filename/backend fields below are what the manifest
  // resolves to today — they are here so the entry still renders in the picker,
  // not because the install path reads them.
  //
  // Verified end to end on macOS 26.5.1 (Apple Silicon), Android 12 (RayNeo
  // ARGF20, arm64), Windows 10 Pro 26200 and Ubuntu + Tesla T4 — gpu on all
  // four, no manual override. See
  // example/integration_test/hf_fileless_install_device_test.dart.
  //
  // Instruction-following is weak at this size: "say hello in one word"
  // produced a one-word reply on one of the four runs and a polite paragraph on
  // the other three. Fine for checking the pipeline works; not a quality bar.
  lfm25_230m(
    catalog: _lfm2_5_230mInt4,
    displayName: 'LFM2.5 230M (int4)',
    size: '177MB',
    licenseUrl: 'https://huggingface.co/litert-community/LFM2.5-230M',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.general,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    maxTokens: 4096,
    supportsFunctionCalls: false,
  ),

  // Gemma 3 Nano E2B LiteRT-LM. Web uses the `-Web.litertlm` build, via
  // @litert-lm/core.
  gemma3n_2B_litertlm(
    catalog: _gemma3nE2bItGeneric,
    catalogWeb: _gemma3nE2bItWeb,
    displayName: 'Gemma 3 Nano E2B IT',
    size: '3.7GB',
    licenseUrl: 'https://huggingface.co/google/gemma-3n-E2B-it-litert-lm',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.gemmaIt,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    // The .litertlm carries tf_lite_vision_encoder and tf_lite_audio_encoder_hw
    // sections, as the E4B one does.
    supportImage: true,
    supportAudio: true,
    maxTokens: 4096,
  ),

  // Gemma 3 Nano E4B LiteRT-LM. Web variant via @litert-lm/core.
  gemma3n_4B_litertlm(
    catalog: _gemma3nE4bItGeneric,
    catalogWeb: _gemma3nE4bItWeb,
    displayName: 'Gemma 3 Nano E4B IT',
    size: '4.9GB',
    licenseUrl: 'https://huggingface.co/google/gemma-3n-E4B-it-litert-lm',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.gemmaIt,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    supportImage: true,
    supportAudio: true, // .litertlm files have TF_LITE_AUDIO_ENCODER
    maxTokens: 4096,
    maxNumImages: 4,
    supportsFunctionCalls: true,
  ),

  gemma3nWebLocalAsset(
    // model file should be pre-downloaded and placed in the assets folder
    baseUrl: 'assets/gemma-3n-E4B-it-int4-Web.litertlm',
    filename: 'gemma-3n-E4B-it-int4-Web.litertlm',
    displayName: 'Gemma 3 Nano E4B IT Web (Local)',
    size: '4.27GB',
    licenseUrl: '',
    needsAuth: false,
    localModel: true,
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.gemmaIt,
    fileType: ModelFileType.litertlm,
    temperature: 0.1,
    topK: 5,
    topP: 0.95,
    supportsFunctionCalls: false,
    supportImage: true,
    supportAudio: true,
  ),

  // === OTHER MODELS ===

  // Qwen3 0.6B (LiteRT-LM, native only: the repo has no web export). The
  // dynamic INT4 bundle (345 MB), measured loading on native-v0.18.0-e (#659).
  // The repo's Qwen3-0.6B.litertlm (614 MB) loads again since its tokenizer
  // was replaced on 2026-10-13.
  qwen3_0_6B(
    catalog: _qwen3_0_6bDynamicInt4,
    displayName: 'Qwen3 0.6B',
    size: '345MB',
    licenseUrl: 'https://huggingface.co/litert-community/Qwen3-0.6B',
    preferredBackend: PreferredBackend.cpu,
    modelType: ModelType.qwen3,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 4096,
    supportsFunctionCalls: true,
    isThinking: true,
  ),

  // Qwen2.5 1.5B Instruct
  qwen25_1_5B_Instruct(
    catalog: _qwen2_5_1_5bInstructQ8Ekv4096,
    displayName: 'Qwen 2.5 1.5B Instruct',
    size: '1.6GB',
    licenseUrl: 'https://huggingface.co/litert-community/Qwen2.5-1.5B-Instruct',
    preferredBackend: PreferredBackend.cpu,
    modelType: ModelType.qwen,
    temperature: 1.0,
    topK: 40,
    topP: 0.95,
    maxTokens: 1024,
    supportsFunctionCalls: true,
  ),

  // Qwen2.5 0.5B Instruct — ONNX web text generation via Transformers.js
  // (`@huggingface/transformers`), flutter_edge_ai_onnx's web arm. Model
  // identity IS the Hugging Face repo id itself — `baseUrl` is the repo
  // root, not a file — Transformers.js resolves + caches the repo bytes
  // itself, so there is nothing for core's install pipeline to download
  // (fileType onnx routes the web install through the fileless identity
  // path in WebModelManager). Native platforms route `.onnx` through
  // ORT-GenAI instead, which needs a model DIRECTORY, not a repo root URL —
  // this entry only works on web.
  qwen25_0_5B_onnxWeb(
    baseUrl: 'https://huggingface.co/onnx-community/Qwen2.5-0.5B-Instruct',
    // Web-only entry: `webUrl` is what keeps it visible under the web model
    // filter (`localModel || webUrl != null`). Same HF repo URL as baseUrl —
    // Transformers.js resolves the repo id from it (fileless install).
    webUrl: 'https://huggingface.co/onnx-community/Qwen2.5-0.5B-Instruct',
    filename: 'Qwen2.5-0.5B-Instruct',
    displayName: 'Qwen 2.5 0.5B Instruct (ONNX Web/Transformers.js)',
    size: '0.5GB',
    licenseUrl: 'https://huggingface.co/onnx-community/Qwen2.5-0.5B-Instruct',
    needsAuth: false,
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.qwen,
    fileType: ModelFileType.onnx,
    temperature: 1.0,
    topK: 40,
    topP: 0.95,
    maxTokens: 1024,
    supportsFunctionCalls: false,
  ),

  // FastVLM 0.5B (vision-language, .litertlm): offered on every native
  // platform; documented on desktop GPU only (see the model registry).
  fastVLM_0_5B(
    catalog: _fastvlm0_5bGeneric,
    displayName: 'FastVLM 0.5B (Vision)',
    size: '1.2GB',
    licenseUrl: 'https://huggingface.co/litert-community/FastVLM-0.5B',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.general,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 2048,
    supportImage: true,
    maxNumImages: 4,
    supportsFunctionCalls: false,
  ),

  // ── litert-community additions (v0.14.0 model-coverage testing) ──

  // SmolLM3-3B — modern multilingual small LLM with a reasoning mode.
  smolLM3_3B(
    catalog: _smollm3_3bQ4Block32Ekv4096,
    displayName: 'SmolLM3 3B',
    size: '2.0GB',
    licenseUrl: 'https://huggingface.co/litert-community/SmolLM3-3B',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.general,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 4096,
    isThinking: true,
  ),

  // Qwen2-VL-2B — vision-language model (image + text).
  qwen2VL_2B(
    catalog: _qwen2Vl2bGeneric,
    displayName: 'Qwen2-VL 2B (Vision)',
    size: '1.8GB',
    licenseUrl: 'https://huggingface.co/litert-community/Qwen2-VL-2B',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.general,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 4096,
    supportImage: true,
    maxNumImages: 4,
  ),

  // Phi-4-mini-reasoning — Phi-4 Mini tuned for step-by-step reasoning.
  phi4MiniReasoning(
    catalog: _phi4MiniReasoningGeneric,
    displayName: 'Phi-4 Mini Reasoning',
    size: '2.8GB',
    licenseUrl: 'https://huggingface.co/litert-community/Phi-4-mini-reasoning',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.phi,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 4096,
    isThinking: true,
  ),

  // SmolVLM2-500M — compact vision-language model (image + text).
  smolVLM2_500M(
    catalog: _smolvlm2_500mGeneric,
    displayName: 'SmolVLM2 500M (Vision)',
    size: '0.36GB',
    licenseUrl: 'https://huggingface.co/litert-community/SmolVLM2-500M',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.general,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 4096,
    supportImage: true,
    maxNumImages: 1,
  ),

  // LLaVA-OneVision-0.5B — compact vision-language model (image + text).
  llavaOneVision_0_5B(
    catalog: _llavaOnevision0_5bGeneric,
    displayName: 'LLaVA-OneVision 0.5B (Vision)',
    size: '0.83GB',
    licenseUrl: 'https://huggingface.co/litert-community/LLaVA-OneVision-0.5B',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.general,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 4096,
    supportImage: true,
    maxNumImages: 1,
  ),

  // Phi-4 Mini Instruct
  phi4_mini(
    catalog: _phi4MiniInstructQ8Ekv4096,
    displayName: 'Phi-4 Mini Instruct',
    size: '3.9GB',
    licenseUrl: 'https://huggingface.co/litert-community/Phi-4-mini-instruct',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.phi,
    temperature: 0.7,
    topK: 40,
    topP: 0.95,
    maxTokens: 4096,
    supportsFunctionCalls: true,
  ),

  // === FUNCTIONGEMMA MODELS ===

  // FunctionGemma 270M IT (LiteRT-LM, native only: a native export does not
  // run on the web engine); small enough to validate tool calls end-to-end
  // quickly.
  functionGemma_270M_litertlm(
    catalog: _functiongemma270mItGeneric,
    displayName: 'FunctionGemma 270M IT',
    size: '284MB',
    licenseUrl: 'https://huggingface.co/google/functiongemma-270m-it',
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.functionGemma,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    maxTokens: 1024,
    supportsFunctionCalls: true,
  ),

  // FunctionGemma 270M IT (Local asset)
  functionGemma_270M_local(
    baseUrl: 'assets/models/functiongemma-270M-it.litertlm',
    filename: 'functiongemma-270M-it.litertlm',
    displayName: 'FunctionGemma 270M IT (Local)',
    size: '284MB',
    licenseUrl: '',
    needsAuth: false,
    localModel: true,
    preferredBackend: PreferredBackend.gpu,
    modelType: ModelType.functionGemma,
    fileType: ModelFileType.litertlm,
    temperature: 1.0,
    topK: 64,
    topP: 0.95,
    maxTokens: 1024,
    supportsFunctionCalls: true,
  ),

  // === BUILT-IN OS AI MODELS ===
  // OS-owned system models via flutter_edge_ai_builtin_ai. fileType builtIn makes
  // core's install pipeline skip the (nonexistent) file — the OS owns the
  // weights, so there is no download. `baseUrl` carries the docs URL only (never
  // fetched). `localModel: true` keeps them visible on all platforms and out of
  // the web/network filters; model_selection_screen.dart platform-filters them
  // so geminiNano shows only on Android and appleFoundationModels only on
  // iOS/macOS. `size: 'system'`.
  geminiNano(
    baseUrl: 'https://developers.google.com/ml-kit/genai/prompt/android',
    filename: 'gemini-nano',
    displayName: 'Gemini Nano (Built-in, Android)',
    size: 'system',
    licenseUrl: 'https://developers.google.com/ml-kit/genai',
    needsAuth: false,
    localModel: true,
    preferredBackend: PreferredBackend.cpu,
    modelType: ModelType.general,
    fileType: ModelFileType.builtIn,
    temperature: 0.2,
    topK: 16,
    topP: 0.95,
    supportImage: true,
    maxTokens: 4096,
    supportsFunctionCalls: true,
  ),
  appleFoundationModels(
    baseUrl: 'https://developer.apple.com/documentation/foundationmodels',
    filename: 'apple-foundation-models',
    displayName: 'Apple Foundation Models (Built-in, iOS/macOS)',
    size: 'system',
    licenseUrl: 'https://developer.apple.com/documentation/foundationmodels',
    needsAuth: false,
    localModel: true,
    preferredBackend: PreferredBackend.cpu,
    modelType: ModelType.general,
    fileType: ModelFileType.builtIn,
    temperature: 0.2,
    topK: 16,
    topP: 0.95,
    supportImage: true,
    maxTokens: 4096,
    supportsFunctionCalls: true,
  );

  // The registry builds an entry installs: [_catalog] natively, [_catalogWeb]
  // on the web. Where one is set, the URL, file name, file type and token
  // fields below come from it.
  final _Variant? _catalog;
  final _Variant? _catalogWeb;

  /// The registry build this entry installs on this platform, or null when
  /// it installs a file the registry does not list (ONNX, a built-in model,
  /// a bundled asset).
  LiteRtLmVariant? get catalogVariant =>
      (kIsWeb ? _catalogWeb : _catalog)?.call();

  final String? _baseUrl;
  final String? _webUrl;
  final String? _desktopUrl;

  String get baseUrl => _catalog?.call().file.url ?? _baseUrl!;
  String? get webUrl => _catalogWeb?.call().file.url ?? _webUrl;
  String? get desktopUrl => _catalog?.call().file.url ?? _desktopUrl;

  /// Hugging Face repo for the one-call `installModel(...).fromHuggingFace(repo)`
  /// path: the resolver fetches the repo's `litertlm_manifest.json`, picks the
  /// revision-pinned variant and returns the runtime defaults, so none of the
  /// url/filename/backend fields above are consulted.
  ///
  /// Two conditions, not one. The repo must ship a manifest — 5 of the 42 repos
  /// this catalogue references do — AND the entry must have been run on the
  /// manifest's own defaults, because those defaults WIN here: passing
  /// `maxTokens`/`preferredBackend` as null is what lets them through, so a
  /// manifest saying `default_backend: cpu` silently moves an entry off gpu.
  ///
  /// That is why only LFM2.5-230M carries it today. The other four
  /// manifest-backed repos (SmolLM3-3B, Qwen2-VL-2B, SmolVLM2-500M,
  /// LLaVA-OneVision-0.5B) all declare `default_backend: cpu` against a
  /// catalogue that runs them on gpu — plausibly correct, since each carries
  /// `known_issues`, but it is a behaviour change nobody has measured. They keep
  /// [baseUrl] and `fromNetwork` until someone does.
  ///
  /// A missing manifest is a resolve failure, not a fallback.
  final String? hfRepo;

  final String? _filename;

  @override
  String get filename => _catalog?.call().file.installFilename ?? _filename!;
  @override
  final String displayName;
  @override
  final String size;
  @override
  final String licenseUrl;
  final bool? _needsAuth;

  /// Whether the download needs a Hugging Face token: the registry build's
  /// repository is gated.
  @override
  bool get needsAuth => catalogVariant?.file.gated ?? _needsAuth ?? false;
  @override
  final bool localModel;
  @override
  final PreferredBackend preferredBackend;
  @override
  final ModelType modelType;
  @override
  final double temperature;
  @override
  final int topK;
  @override
  final double topP;
  // Raw capability flags from the enum literal. On the web a .litertlm model
  // takes images or audio only when its web build does (the registry's
  // capabilities: Gemma 4 E2B's GPU export does on @litert-lm/core 0.20.0;
  // a text-only web build does not), so the public [supportImage] /
  // [supportAudio] getters below follow the web variant there.
  final bool _supportImageRaw;
  final bool _supportAudioRaw;

  @override
  bool get supportImage => _onWebLitertlm
      ? _supportImageRaw && (catalogVariant?.supportsImage ?? false)
      : _supportImageRaw;

  bool get supportAudio => _onWebLitertlm
      ? _supportAudioRaw && (catalogVariant?.supportsAudio ?? false)
      : _supportAudioRaw;

  bool get _onWebLitertlm => kIsWeb && fileType == ModelFileType.litertlm;
  @override
  final int maxTokens;
  @override
  final int? maxNumImages;
  @override
  final bool supportsFunctionCalls;
  final bool isThinking;

  /// Whether this model is a good fit for the Agent Skills demo — it must do
  /// multi-step tool calling reliably, which is more demanding than plain
  /// function calling. Curated (not every `supportsFunctionCalls` model
  /// qualifies) and used to populate the agent screen's model picker.
  final bool agentic;

  final ModelFileType _fileType;

  /// `.litertlm` wherever a registry build is installed.
  ModelFileType get fileType =>
      catalogVariant != null ? ModelFileType.litertlm : _fileType;

  final bool? foregroundDownload;

  // Getter for url - returns platform-specific URL
  @override
  String get url {
    if (catalogVariant case final variant?) return variant.file.url;
    // Desktop platforms require .litertlm format
    if (_isDesktop && desktopUrl != null && desktopUrl!.isNotEmpty) {
      return desktopUrl!;
    }
    // Web platform may have different URL
    if (kIsWeb && webUrl != null && webUrl!.isNotEmpty) {
      return webUrl!;
    }
    return baseUrl;
  }

  // Check if model supports desktop (has .litertlm URL)
  bool get supportsDesktop =>
      (desktopUrl != null && desktopUrl!.isNotEmpty) ||
      baseUrl.endsWith('.litertlm');

  /// Whether this is an OS built-in model (Gemini Nano / Apple Foundation
  /// Models). The OS owns the weights — there is no file to download; the
  /// download screen short-circuits to an instant bundled install +
  /// `BuiltInAi.ensureReady`.
  bool get isBuiltIn => fileType == ModelFileType.builtIn;

  // Constructor for the enum
  const Model({
    _Variant? catalog,
    _Variant? catalogWeb,
    String? baseUrl,
    String? webUrl,
    String? desktopUrl,
    String? filename,
    required this.displayName,
    required this.size,
    required this.licenseUrl,
    bool? needsAuth,
    this.localModel = false,
    required this.preferredBackend,
    required this.modelType,
    required this.temperature,
    required this.topK,
    required this.topP,
    bool supportImage = false,
    bool supportAudio = false,
    this.maxTokens = 1024,
    this.maxNumImages,
    this.supportsFunctionCalls = false,
    this.isThinking = false,
    this.agentic = false,
    ModelFileType fileType = ModelFileType.litertlm,
    this.foregroundDownload,
    this.hfRepo,
  }) : assert(catalog != null || (baseUrl != null && filename != null)),
       _catalog = catalog,
       _catalogWeb = catalogWeb,
       _baseUrl = baseUrl,
       _webUrl = webUrl,
       _desktopUrl = desktopUrl,
       _filename = filename,
       _needsAuth = needsAuth,
       _fileType = fileType,
       _supportImageRaw = supportImage,
       _supportAudioRaw = supportAudio;

  // BaseModel interface implementation
  @override
  String get name => toString().split('.').last;

  @override
  ModelKind get kind => ModelKind.inference;

  // InferenceModelInterface implementation
  @override
  bool get supportsThinking => isThinking;

  /// Returns size in MB (parsed from size string like '3.1GB' or '500MB')
  int get sizeInMB {
    final sizeStr = size.toUpperCase();
    final numMatch = RegExp(r'(\d+\.?\d*)').firstMatch(sizeStr);
    if (numMatch == null) return 0;
    final num = double.parse(numMatch.group(1)!);
    if (sizeStr.contains('GB')) return (num * 1024).round();
    if (sizeStr.contains('MB')) return num.round();
    return 0;
  }

  /// Whether to use foreground service on Android (for large downloads >500MB)
  /// - Explicit foregroundDownload field takes priority
  /// - Otherwise auto-detect: >500MB = true, else null (auto)
  bool? get foreground => foregroundDownload ?? (sizeInMB > 500 ? true : null);
}
