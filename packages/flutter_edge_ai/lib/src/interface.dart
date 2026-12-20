import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_edge_ai/src/decision_model/decision_model.dart'
    show DecisionModel;
import 'package:flutter_edge_ai/src/image_gen/image_generator.dart'
    show ImageGenerator;
import 'package:flutter_edge_ai/src/image_gen/image_generation.dart'
    show ImageGenConfig;
import 'package:flutter_edge_ai/src/lifecycle/core_closer.dart'
    show CoreCloser, closeUntimedOf;
import 'package:flutter_edge_ai/src/tool.dart';
import 'package:flutter_edge_ai/src/chat.dart';
import 'package:flutter_edge_ai/src/message.dart';
import 'package:flutter_edge_ai/src/model.dart';
import 'package:flutter_edge_ai/src/sampling.dart';
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/domain/multimodal_order.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart';
import 'package:meta/meta.dart'
    show experimental, internal, nonVirtual, protected;
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

// Conditional default instance: the mobile/desktop default pulls dart:io;
// the web variant is a throwing stub (FlutterEdgeAiWeb registers itself at
// runtime). This keeps dart:io off the web/wasm import graph.
import 'default.dart' if (dart.library.js_interop) 'default_web.dart';
import 'decision/decider.dart' show Decider;
import 'decision/decider_exceptions.dart' show DeciderUnsupportedException;
import 'decision/decider_method.dart' show InferenceDeciderCalibration;
import 'decision/inference_decider.dart' show checkInferenceDeciderArguments;
import 'decision/option_scoring.dart' show OptionScorer;
import 'decision/option_scoring_decider.dart'
    show createOptionScoringDecider, onOptionScoringDeciderClosed;
import 'decision/decider_option.dart' show DeciderOption;
import 'model_management/cancel_token.dart' show CancelToken;
import 'model_management/model_specs.dart' show InferenceModelSpec;
import 'registry/runtime_config.dart' show ActiveModelParams;
import 'embedding/embedding_model.dart';
import 'structured/response_format.dart';
import 'structured/structured_output.dart';
import 'structured/structured_session.dart';
import 'streaming_speech.dart'
    show
        SpeechChunk,
        SpeechStreamOverrunException,
        SpeechTextStream,
        StreamingSttInfo,
        TranscribeStreamOptions,
        TranscriptUpdate;

// Embedding types that used to be declared here; re-exported so the rest of
// core keeps importing them from the platform interface.
export 'embedding/embedding_model.dart' show EmbeddingModel;
export 'embedding/task_type.dart' show TaskType;

const supportedLoraRanks = [4, 8, 16];

/// Low-level platform-interface tier (the federated-plugin SPI) for
/// flutter_edge_ai. It hosts the abstract runtime types (`InferenceModel`,
/// `InferenceModelSession`, `InferenceChat`, `EmbeddingModel`,
/// `SpeechRecognizer`, `SpeechSynthesizer`, …) and the platform-dispatch
/// singleton [instance].
///
/// **App code should use the `FlutterEdgeAi` static facade instead** — it is the
/// canonical, complete entry point (install / run / introspect / uninstall /
/// storage). `FlutterEdgeAiPlugin.instance` is
/// retained for engine authors, the federated-plugin mock seam, and backward
/// compatibility; every consumer-facing operation here is also exposed on the
/// facade.
abstract class FlutterEdgeAiPlugin extends PlatformInterface {
  FlutterEdgeAiPlugin() : super(token: _token);

  static final Object _token = Object();
  static FlutterEdgeAiPlugin _instance = defaultFlutterEdgeAiInstance();

  static FlutterEdgeAiPlugin get instance => _instance;

  static set instance(FlutterEdgeAiPlugin instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  ModelFileManager get modelManager;

  InferenceModel? get initializedModel;

  EmbeddingModel? get initializedEmbeddingModel;

  /// Creates and returns a new [InferenceModel] instance.
  ///
  /// Deprecated: apps call `FlutterEdgeAi.getActiveModel()`, which this
  /// forwards to on mobile and desktop, where [modelType] and [fileType] are
  /// ignored (the active model's spec decides). Removed in 3.0.0.
  ///
  /// [modelType] — model type to create.
  /// [maxTokens] — the model's CONTEXT WINDOW: the total number of tokens
  /// shared by input (system prompt + history + current message) AND the
  /// generated output, i.e. the KV-cache budget. It is NOT the maximum
  /// response length — to cap how much is generated, use `maxOutputTokens`
  /// on [InferenceModel.openSession]. `.litertlm` models require a context
  /// window of at least 1024 (their baked `kv_cache_max_len`); a smaller
  /// value is clamped up to 1024 to avoid a native tensor-allocation crash
  /// (#318). The default (1024) is safe for every supported model.
  /// [preferredBackend] — backend preference (e.g., CPU, GPU).
  /// [preferredVisionBackend] — vision-encoder backend override; null lets
  /// the engine choose (the native `.litertlm` engine follows the bundle: the
  /// encoder's declared `backend_constraint`, else the NPU it is compiled for,
  /// else CPU). Set it only where the encoder's section allows it (optional).
  /// [preferredAudioBackend] — audio-encoder backend override; null as for
  /// [preferredVisionBackend] (optional).
  /// [loraRanks] — optional supported LoRA ranks.
  /// [maxNumImages] — maximum number of images (for multimodal models).
  /// [supportImage] — whether the model supports images.
  /// [supportAudio] — whether to load the audio encoder (e.g. Gemma 4 or
  /// Gemma 3n `.litertlm`, E2B and E4B; native only).
  /// [multimodalOrder] — the order of a user message's images, audio and
  /// text; null = [MultimodalOrder.forModelType] of the active model's type.
  /// Honored by the native LiteRT-LM engine.
  /// [enableSpeculativeDecoding] — Multi-Token Prediction toggle for Gemma 4
  /// E2B/E4B (LiteRT-LM v0.11.0+). `null` honors the model's default;
  /// `true`/`false` forces on/off. Older `.litertlm` files without an MTP
  /// drafter ignore this flag at the SDK level.
  /// [activationDataType] — activation type for the text decoder of native
  /// `.litertlm` models (Android, iOS, desktop). `null` honors the model file
  /// (except a `ModelType.functionGemma` bundle that declares no
  /// `prefer_activation_type`, which gets float32 on its GPU attempt); when set, it overrides LiteRT-LM's activation type selection (float16 on
  /// GPU by default). [ActivationDataType.float32] fixes GPUs that write wrong
  /// digits (LiteRT-LM#2814, #3012) at more GPU memory, and a GPU engine that
  /// cannot be created falls back to CPU without an error. The vision and
  /// audio encoders keep the model's own type, and MediaPipe, ONNX, built-in
  /// AI and the web engines ignore the setting.
  /// [maxConcurrentSessions] — as on `FlutterEdgeAi.getActiveModel`.
  @Deprecated('Use FlutterEdgeAi.getActiveModel(). Removed in 3.0.0.')
  Future<InferenceModel> createModel({
    required ModelType modelType,
    ModelFileType fileType = ModelFileType.task,
    int maxTokens = 1024,
    PreferredBackend? preferredBackend,
    PreferredBackend? preferredVisionBackend,
    PreferredBackend? preferredAudioBackend,
    List<int>? loraRanks,
    int? maxNumImages, // Add image support
    bool supportImage = false, // Add image support flag
    bool supportAudio = false, // e.g. Gemma 4 / Gemma 3n .litertlm, native
    MultimodalOrder? multimodalOrder,
    bool? enableSpeculativeDecoding,
    ActivationDataType? activationDataType,
    int? maxConcurrentSessions,
  });

  /// The cached active model, as `FlutterEdgeAi.getActiveModel` gets it:
  /// what [createModel] does, under a name that is not deprecated. The
  /// built-in shells override it; a plugin that does not keeps its
  /// [createModel].
  @internal
  Future<InferenceModel> obtainActiveModel({
    required ModelType modelType,
    ModelFileType fileType = ModelFileType.task,
    int maxTokens = 1024,
    PreferredBackend? preferredBackend,
    PreferredBackend? preferredVisionBackend,
    PreferredBackend? preferredAudioBackend,
    List<int>? loraRanks,
    int? maxNumImages,
    bool supportImage = false,
    bool supportAudio = false,
    MultimodalOrder? multimodalOrder,
    bool? enableSpeculativeDecoding,
    ActivationDataType? activationDataType,
    int? maxConcurrentSessions,
  }) =>
      // ignore: deprecated_member_use_from_same_package
      createModel(
        modelType: modelType,
        fileType: fileType,
        maxTokens: maxTokens,
        preferredBackend: preferredBackend,
        preferredVisionBackend: preferredVisionBackend,
        preferredAudioBackend: preferredAudioBackend,
        loraRanks: loraRanks,
        maxNumImages: maxNumImages,
        supportImage: supportImage,
        supportAudio: supportAudio,
        multimodalOrder: multimodalOrder,
        enableSpeculativeDecoding: enableSpeculativeDecoding,
        activationDataType: activationDataType,
        maxConcurrentSessions: maxConcurrentSessions,
      );

  /// A new model for [spec] that the caller owns, as `FlutterEdgeAi.openModel`
  /// gets it: never cached, and independent of the active model. Throws
  /// [UnsupportedError] unless the platform overrides it (mobile and desktop
  /// do; web does not).
  @internal
  Future<InferenceModel> openModel(
    InferenceModelSpec spec,
    ActiveModelParams params,
  ) => Future.error(
    UnsupportedError(
      'FlutterEdgeAi.openModel is not supported on this platform.',
    ),
  );

  /// Returns the embedder for the active embedding model (set by
  /// `FlutterEdgeAi.installEmbedder()` or
  /// `modelManager.ensureModelReadyFromSpec()`) — the one already loaded when
  /// it serves the request, else a new one. The active model is the only
  /// source: explicit paths were removed in 2.3.0.
  ///
  /// [supportImage] / [supportAudio] declare the media the caller will send;
  /// text is implied whenever the model has a text tower. A loaded embedder
  /// that lacks a declared medium is rebuilt with the union of what it had and
  /// what is asked, so declarations only widen.
  ///
  /// [preferredBackend] — backend preference; see
  /// `FlutterEdgeAi.getActiveEmbedder` for what it does and does not change.
  ///
  /// Fails with `StateError` (no active embedding model), with
  /// `EmbeddingLoadException` (the model failed to load, or the engine cannot
  /// serve a declared medium), or with `EmbedderCloseTimeoutException` when the
  /// previous embedder is still closing after 60 s — its close keeps running,
  /// and a later call succeeds once it finishes.
  Future<EmbeddingModel> createEmbeddingModel({
    PreferredBackend? preferredBackend,
    bool supportImage = false,
    bool supportAudio = false,
  });

  /// Creates and returns a new [SpeechRecognizer] instance.
  ///
  /// Modern API: If paths are not provided, uses the active STT model set via
  /// `FlutterEdgeAi.installStt()` or
  /// `modelManager.ensureModelReadyFromSpec()`.
  ///
  /// [modelPath] — path to the STT model file (optional if active model set).
  /// [tokenizerPath] — path to the tokenizer file (optional if active model set).
  /// [preferredBackend] — backend preference (e.g., CPU, GPU).
  /// [language] — the OUTPUT language for transcripts, Whisper only: a bare
  /// lowercase code (`'en'`, `'de'`, …). It sets [SpeechRecognizer.language],
  /// the default for calls to [SpeechRecognizer.transcribe] that pass none, and
  /// it RETARGETS the recognizer when one already exists — this returns a
  /// process-wide singleton, so a language fixed at construction would take
  /// effect only on the first call in a process. Throws [ArgumentError] for a
  /// malformed code, or for any language on a model with no language token
  /// (moonshine, parakeet). `null` leaves the model's own default in place.
  Future<SpeechRecognizer> createSttModel({
    String? modelPath,
    String? tokenizerPath,
    PreferredBackend? preferredBackend,
    String? language,
  });

  /// Creates and returns a new [SpeechSynthesizer] for the active TTS model.
  ///
  /// Uses the active TTS model set via `FlutterEdgeAi.installTts()` /
  /// `modelManager.ensureModelReadyFromSpec()`. Native-only — throws on web.
  ///
  /// [language] is TTS-only (Qwen3; ignored by Matcha) — see
  /// `RuntimeConfig.language`'s doc. Forwarded into the `RuntimeConfig` the
  /// active model's backend builds from. A singleton for the same active
  /// model is reused across calls, so switching languages requires
  /// explicitly closing the previous [SpeechSynthesizer] first — a new
  /// [language] alone does not force a rebuild.
  Future<SpeechSynthesizer> createTtsModel({
    PreferredBackend? preferredBackend,
    String? language,
  });

  /// The active decision model (`FlutterEdgeAi.getActiveDecisionModel`),
  /// built by its provider and cached until another model of the slot, a
  /// close or an uninstall replaces it. Core's shells
  /// implement it; this default throws [UnsupportedError]. Internal: the
  /// decision role has nothing on `FlutterEdgeAiPlugin` for apps or other
  /// plugins.
  @internal
  Future<DecisionModel> createDecisionModel({
    PreferredBackend? preferredBackend,
  }) async => throw UnsupportedError(
    '$runtimeType has no decision role: it needs core\'s shells.',
  );

  /// The active image generator (`FlutterEdgeAi.getActiveImageGenerator`),
  /// built by its provider and cached until another model of the slot, a
  /// close or an uninstall replaces it. Core's shells implement it; this
  /// default throws [UnsupportedError]. Internal: the imageGen role has
  /// nothing on `FlutterEdgeAiPlugin` for apps or other plugins.
  @internal
  Future<ImageGenerator> createImageGenerator({
    PreferredBackend? preferredBackend,
    ImageGenConfig defaults = const ImageGenConfig(),
  }) async => throw UnsupportedError(
    '$runtimeType has no imageGen role: it needs core\'s shells.',
  );
}

/// Represents an LLM model instance.
///
/// An engine extends it (it is `base`) and implements [closeModel]; core
/// owns [close], [isClosed] and [addCloseListener].
abstract base class InferenceModel {
  InferenceModel() {
    CoreCloser.attach(this, _closer);
  }

  /// This model's close (core's, shared by every role).
  late final CoreCloser _closer = CoreCloser(
    label: () => 'The model ($runtimeType)',
    beforeEngine: () => _closer.closeChildren(
      // Through [sessions], so a structured session closes with its engine
      // session.
      () => [...sessions, ?session],
      (s) => closeUntimedOf(s),
    ),
    // The engine's own sessions too: a structured session's engine session
    // is not in [sessions].
    parts: () => [...sessions, ...engineSessions, ?session],
    engineClose: closeModel,
  );

  /// The single session created via [createSession]. Singleton lane —
  /// each [createSession] call overwrites this field with a new session
  /// and closes the previous one.
  ///
  /// For concurrent dialogues on a single loaded model use [openSession]
  /// instead — it returns detached sessions that don't touch this field.
  /// Read [sessions] to enumerate all live sessions (legacy + open).
  @Deprecated('Keep the session openSession() returns. Removed in 3.0.0.')
  InferenceModelSession? get session;

  /// The single chat created via [createChat].
  ///
  /// Keep the value returned by [openChat] instead and close it when done.
  @Deprecated('Keep the chat openChat() returns. Removed in 3.0.0.')
  InferenceChat? chat;

  int get maxTokens;

  ModelFileType get fileType;

  /// Backend that the runtime initialized for this model, when known.
  ///
  /// This value is set after runtime creation and must reflect any fallback the
  /// plugin performed internally. FFI runtimes may fall back silently from a
  /// requested accelerator to another backend, so callers should check this
  /// value when the exact backend matters. It is null when the platform runtime
  /// does not expose a final backend.
  PreferredBackend? get activeBackend;

  /// Backend the vision encoder runs on, or null when the model was created
  /// without vision, has no vision encoder, or the engine does not say. The
  /// native LiteRT-LM engine reports it, including what it chose for an unset
  /// `preferredVisionBackend` (from the model file: a declared
  /// `backend_constraint`, the NPU for an encoder compiled for one, else the
  /// CPU).
  PreferredBackend? get activeVisionBackend => null;

  /// Backend the audio encoder runs on, or null when the model was created
  /// without audio or the engine does not say; see [activeVisionBackend].
  PreferredBackend? get activeAudioBackend => null;

  /// Creates a new [InferenceModelSession] for generation.
  ///
  /// [temperature], [randomSeed], [topK], [topP] — sampling. A value you set
  /// is used as is; one no engine can sample with throws an [ArgumentError].
  /// An unset one comes from the model itself when the engine can read it (a
  /// native `.litertlm` bundle's sampler, an ONNX model's
  /// `genai_config.json`), otherwise from the family's published defaults
  /// ([SamplingParams.forModelType]), otherwise from [SamplingParams.fallback].
  /// Engines that cannot take a value say so once, and three depart from
  /// this: ONNX leaves unset fields to its config, built-in AI sends
  /// `temperature: 0.8, topK: 1`, and `.litertlm` on the NPU decodes greedily.
  /// Pass `topK: 1` or `temperature: 0` for greedy decoding. `.litertlm`
  /// takes each session's own values on the CPU and the GPU, natively and on
  /// the web's WebGPU; MediaPipe on the web keeps the first session's, so a
  /// later session with different values needs the model reloaded there.
  /// [loraPath] — optional path to LoRA model.
  /// [enableVisionModality] — enable vision modality for multimodal models.
  /// [enableAudioModality] — enable audio modality (e.g. Gemma 4 or Gemma 3n
  /// `.litertlm`).
  ///
  /// [maxOutputTokens] — optional cap on how many tokens this session
  /// *generates* per response. This is the GENERATION length, distinct from
  /// the model's `maxTokens` (the whole CONTEXT WINDOW — input + output —
  /// passed to `createModel`/`getActiveModel`). To make the model produce a
  /// short reply, set `maxOutputTokens` (e.g. 100) and leave `maxTokens` at
  /// the default; do NOT lower `maxTokens` to 100 — `.litertlm` models require
  /// a context window of at least 1024 and will fail to allocate tensors
  /// below it (#318). Currently honored on the `.litertlm` (FFI) path; the
  /// MediaPipe `.task` path has no session-level output cap and ignores it
  /// (a log line is emitted).
  @Deprecated(
    'Use openSession(). It does not close the previous session: '
    'close each session yourself. Removed in 3.0.0.',
  )
  Future<InferenceModelSession> createSession({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    String? loraPath,
    bool? enableVisionModality, // Add vision modality support
    bool? enableAudioModality, // e.g. Gemma 4 / Gemma 3n .litertlm
    String? systemInstruction,
    bool enableThinking =
        false, // Enable thinking mode (Gemma 4 via extraContext)
    List<Tool> tools =
        const [], // Native tool calling (Gemma 4 → SDK tools_json)
    int? maxOutputTokens, // Cap GENERATED tokens (not the context window)
  });

  /// Opens a new session detached from [session]. Each call returns a
  /// fresh independent session sharing the loaded model weights but with
  /// isolated context (history / KV cache). Use this for concurrent
  /// dialogues on a single loaded model.
  ///
  /// **Why:** the (expensive) model weights are loaded once and shared across
  /// every session; each session adds its own context. This
  /// lets one loaded model back several independent conversations — e.g. a
  /// tabbed chat UI, two different system instructions / roles side by side,
  /// or background summarization alongside an active chat — without reloading
  /// the weights or clearing+rebuilding a single session's history on every
  /// switch. Keep every returned handle and close it when done, including
  /// when only one conversation is open.
  ///
  /// Unlike [createSession], this does NOT modify the legacy [session]
  /// field. Concurrent sessions are tracked separately and surface via
  /// [sessions].
  ///
  /// **Concurrent contexts, serialized inference.** The sessions are
  /// logically independent — each keeps its own conversation — but
  /// generation is *serialized*: only one session runs inference at a time.
  /// Calling `getResponse()` / `getResponseAsync()` on a second session
  /// while another is still generating blocks until the first finishes; the
  /// calls do NOT run in parallel. This is intentional (parallel on-device
  /// inference would contend for the accelerator and risk OOM) and is the
  /// same on every backend:
  /// - `.litertlm` (FFI): each session has a native conversation and KV cache
  ///   on macOS CPU/Metal, Linux and Windows CPU, Android Adreno/Mali, and
  ///   Qualcomm or Google Tensor NPUs on Android and Intel NPUs on Windows.
  ///   Linux Vulkan, Windows D3D12, iOS, Android CPU/PowerVR/MediaTek,
  ///   and unverified Linux arm64 accelerators use virtual sessions: full
  ///   messages are replayed into one shared conversation on a switch.
  /// - `.litertlm` (web, `@litert-lm/core`): virtual sessions replay full
  ///   messages into the shared conversation; generation is serialized.
  /// - `.task` (MediaPipe, Android/iOS): N real `LlmInferenceSession` live
  ///   at once (each with its own KV cache), generation serialized by a
  ///   mutex.
  ///
  /// **Memory caveat** — what an open session costs depends on the engine:
  /// - `.task` (MediaPipe, Android/iOS): its own KV cache (~100-500 MB
  ///   depending on model + maxTokens). On mobile with large models
  ///   (Gemma 4 E2B+), several concurrent sessions can OOM the process; for
  ///   them the safer pattern is still close+recreate with
  ///   [InferenceChat]'s built-in history replay.
  /// - `.litertlm` (FFI): a native-backed session keeps its own KV cache.
  ///   Gemma 4 E2B on an M5 Pro added 36.8 MiB of RSS per idle session at
  ///   `maxTokens: 4096`, from the third session onward (the first two reused
  ///   freed memory). A virtual session keeps full message history
  ///   instead and pays replay time when it becomes active. Hybrid models
  ///   such as LFM2 rebuild from full messages when recovery is needed and
  ///   never rewind.
  /// - GGUF (`flutter_edge_ai_llama`): the sessions share one runtime and
  ///   allocate no separate native KV caches.
  /// - ONNX (native, `flutter_edge_ai_onnx` 0.8.0): its own ORT-GenAI
  ///   generator, whose KV cache (`maxTokens` x the per-token cache size) is
  ///   allocated at its first turn; capped at 2 on Android and iOS when
  ///   `maxConcurrentSessions` is unset.
  /// - `.task` (MediaPipe web): only its history, kept in Dart. The sessions
  ///   share the model's one `LlmInference`, its sampling and its LoRA, so
  ///   their calls run one at a time: a turn waits for the other sessions'
  ///   turns, as long as they run, unless they are stopped. Each turn
  ///   resends the session's whole conversation.
  /// - ONNX (web): only its history, resent in full on every turn.
  /// - `.litertlm` web and built-in AI: not measured.
  ///
  /// Cap native KV-cache memory and the total session count with
  /// `maxConcurrentSessions` on
  /// `FlutterEdgeAi.getActiveModel` or `FlutterEdgeAi.openModel`. Null sets
  /// no cap unless the engine applies a platform default: ONNX caps open
  /// sessions at 2 on Android and iOS.
  ///
  /// Throws [UnsupportedError] on an engine that does not implement it.
  ///
  /// Throws [StateError] when the model's `maxConcurrentSessions` (set on
  /// `FlutterEdgeAi.getActiveModel` or `FlutterEdgeAi.openModel`) would be
  /// exceeded — close an existing session before opening a new one.
  ///
  /// [visualTokenBudget] caps vision tokens per image for this session.
  /// A smaller budget can speed up image processing at the cost of detail.
  /// Omit it for the model default. Native LiteRT-LM with Gemma 4, from
  /// `flutter_edge_ai_litertlm` 1.25.0, takes the budgets of the model file's
  /// vision encoder (70, 140 and 280 for Gemma 4 E2B). Another value, or a
  /// budget on a session without images, throws [ArgumentError]; a model or
  /// engine without budgets throws [UnsupportedError].
  ///
  /// [thinkingTokenBudget] caps the tokens the model may spend thinking in a
  /// turn: 1 or more, with `enableThinking: true`. [repetitionPenalty] lowers
  /// the odds of tokens already in the context: finite, above 0; 1.0 is no
  /// penalty, an engine may refuse less, and which tokens count is the
  /// engine's. Null leaves the engine's default; another value throws
  /// [ArgumentError], an engine without the option [UnsupportedError].
  ///
  /// [responseFormat] — what every reply of the session must be. Core checks
  /// each reply: a turn that ends before the value is complete (the output
  /// cap, a full context, a stop, a close) fails the response with
  /// [IncompleteStructuredOutputException], and a complete reply that is not
  /// a value of the format with [NonConformingStructuredOutputException],
  /// after the text has been delivered. The format is refused with
  /// [ResponseFormatUnsupportedException] before the engine is called when
  /// this model cannot enforce it (see [refusalFor]), and with
  /// [ArgumentError] together with [tools] or `enableThinking: true`. The
  /// returned session is then core's, around the engine's, and that is the
  /// one [sessions] lists.
  ///
  /// Core implements this once for every engine (`@nonVirtual`); an engine
  /// opens its sessions in [openEngineSession].
  @nonVirtual
  Future<InferenceModelSession> openSession({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    String? loraPath,
    bool? enableVisionModality,
    bool? enableAudioModality,
    String? systemInstruction,
    bool enableThinking = false,
    List<Tool> tools = const [],
    int? maxOutputTokens,
    int? visualTokenBudget,
    int? thinkingTokenBudget,
    double? repetitionPenalty,
    ResponseFormat? responseFormat,
  }) => _openSession(
    SessionRequest(
      temperature: temperature,
      randomSeed: randomSeed,
      topK: topK,
      topP: topP,
      loraPath: loraPath,
      enableVisionModality: enableVisionModality,
      enableAudioModality: enableAudioModality,
      systemInstruction: systemInstruction,
      enableThinking: enableThinking,
      tools: tools,
      maxOutputTokens: maxOutputTokens,
      visualTokenBudget: visualTokenBudget,
      thinkingTokenBudget: thinkingTokenBudget,
      repetitionPenalty: repetitionPenalty,
      responseFormat: _jsonSchemaFormat(responseFormat),
    ),
  );

  /// Core's [openSession], also the session creator of every [openChat]
  /// chat, so a chat's rebuilt sessions pass the same checks as its first.
  Future<InferenceModelSession> _openSession(SessionRequest request) =>
      _opening(() => _openSessionOf(request));

  /// A session [open] makes through the engine, tracked by this model.
  Future<InferenceModelSession> _opening(
    Future<InferenceModelSession> Function() open,
  ) => _closer.opening(() async {
    final session = await _closer.runInEngine(open);
    // A close that started while the engine opened it: closed here, and
    // that close is part of the open the model's close waits for.
    if (_closer.isRetired) {
      await _closer.refuseOpened(() => closeUntimedOf(session));
    }
    // Core closes it with the model, whether or not the engine lists it.
    final untrack = _closer.track(session, () => closeUntimedOf(session));
    session.addCloseListener(untrack);
    return session;
  });

  /// [InferenceModelSession.cloneSession] of [session], tracked and closed by
  /// this model like a session it opened. A close of [session] waits for it.
  Future<InferenceModelSession> _cloneSession(InferenceModelSession session) {
    session._closer.checkOpen();
    return _opening(() async {
      final source = engineSessionOf(session);
      final copy = await source._closer.opening(
        () => source._closer.runInEngine(source.cloneSession),
      );
      return session is StructuredSession
          ? _structured(copy, session.format)
          : copy;
    });
  }

  /// Override only when [openEngineSession] applies the requested per-image
  /// budget. Older engines must never silently discard an explicit budget.
  @protected
  bool get supportsVisualTokenBudget => false;

  /// Override only when [openEngineSession] applies
  /// [SessionRequest.thinkingTokenBudget].
  @protected
  bool get supportsThinkingTokenBudget => false;

  /// Override only when [openEngineSession] applies
  /// [SessionRequest.repetitionPenalty].
  @protected
  bool get supportsRepetitionPenalty => false;

  UnsupportedError _unsupportedOption(String name) => UnsupportedError(
    '$name is not supported by this model on this engine ($runtimeType)',
  );

  Future<InferenceModelSession> _openSessionOf(SessionRequest request) async {
    if (request.visualTokenBudget case final budget?) {
      if (budget < 1) {
        throw ArgumentError.value(
          budget,
          'visualTokenBudget',
          'must be positive',
        );
      }
      if (!supportsVisualTokenBudget) {
        throw _unsupportedOption('visualTokenBudget');
      }
    }
    if (request.thinkingTokenBudget case final budget?) {
      if (budget < 1) {
        throw ArgumentError.value(
          budget,
          'thinkingTokenBudget',
          'must be positive',
        );
      }
      if (!request.enableThinking) {
        throw ArgumentError.value(
          budget,
          'thinkingTokenBudget',
          'needs enableThinking: true',
        );
      }
      if (!supportsThinkingTokenBudget) {
        throw _unsupportedOption('thinkingTokenBudget');
      }
    }
    if (request.repetitionPenalty case final penalty?) {
      if (!penalty.isFinite || penalty <= 0) {
        throw ArgumentError.value(
          penalty,
          'repetitionPenalty',
          'must be finite and above 0',
        );
      }
      if (!supportsRepetitionPenalty) {
        throw _unsupportedOption('repetitionPenalty');
      }
    }
    final format = request.responseFormat;
    if (format == null) return openEngineSession(request);
    _checkFormatArguments(
      tools: request.tools,
      enableThinking: request.enableThinking,
    );
    final refusal = refusalFor(format);
    if (refusal != null) throw refusal;
    return _structured(await openEngineSession(request), format);
  }

  /// Core's session around [engineSession], whose replies must be [format].
  StructuredSession _structured(
    InferenceModelSession engineSession,
    JsonSchemaResponseFormat format,
  ) {
    final structured = StructuredSession(
      engineSession,
      format,
      engine: runtimeType,
    );
    _structuredSessions[engineSession] = structured;
    return structured;
  }

  /// [openSession] and [openChat] refuse a format together with tools or
  /// thinking: a tool call or a thought is not a value of the format.
  static void _checkFormatArguments({
    required List<Tool> tools,
    required bool enableThinking,
  }) {
    if (tools.isNotEmpty) {
      throw ArgumentError.value(
        tools.length,
        'tools',
        'A responseFormat cannot be combined with tools',
      );
    }
    if (enableThinking) {
      throw ArgumentError.value(
        enableThinking,
        'enableThinking',
        'A responseFormat cannot be combined with thinking',
      );
    }
  }

  /// What formats this model can enforce as loaded: its engine, platform,
  /// backend, and model. [StructuredOutputSupport.none] carries the reason when
  /// it enforces none; support must not be inferred from the engine package
  /// alone.
  ///
  /// Core implements this once (`@nonVirtual`); an engine reports its own in
  /// [engineStructuredOutputSupport], and core throws [StateError] naming the
  /// engine when that names a keyword outside [ResponseFormat.dialect].
  @nonVirtual
  StructuredOutputSupport get structuredOutputSupport =>
      checkedSupport(engineStructuredOutputSupport, runtimeType);

  /// Why [format] would be refused here, or null if [openSession] would
  /// accept it. Composes, in order: the engine's support (none → refused
  /// with its reason), each schema keyword against the engine's keywords
  /// (the first one missing, with its path; annotations always pass), then
  /// [engineRefusalFor].
  @nonVirtual
  ResponseFormatUnsupportedException? refusalFor(ResponseFormat format) =>
      composeRefusal(this, format);

  /// What this engine enforces on this model as loaded. Default: nothing.
  @protected
  StructuredOutputSupport get engineStructuredOutputSupport =>
      const StructuredOutputSupport.none(
        'This engine does not enforce a format.',
      );

  /// A refusal a keyword set cannot express (for example, built-in AI on
  /// Apple: a property-less object can only produce `{}`). Called by
  /// [refusalFor] only after the support and keyword checks passed. Default:
  /// none.
  @protected
  ResponseFormatUnsupportedException? engineRefusalFor(
    JsonSchemaResponseFormat format,
  ) => null;

  /// An independent session for [request]. Called by core for [openSession]
  /// and for every initial or rebuilt [openChat] session, after format checks
  /// when [SessionRequest.responseFormat] is non-null. Default:
  /// [UnsupportedError], as the base [openSession] gave before 2.6.0.
  @protected
  Future<InferenceModelSession> openEngineSession(SessionRequest request) =>
      Future.error(
        UnsupportedError('openSession() is not supported for $runtimeType.'),
      );

  /// Every live session: the deprecated [session] (if any) and each open
  /// session, as the caller holds it. Returns an unmodifiable list; mutate
  /// via [openSession], `session.close()`, or [close]. Engines report theirs
  /// through [engineSessions].
  @nonVirtual
  List<InferenceModelSession> get sessions =>
      List.unmodifiable(engineSessions.map((s) => _structuredSessions[s] ?? s));

  /// The sessions this engine holds open: the legacy [session] and each
  /// session [openEngineSession] returned that is not closed yet.
  @protected
  List<InferenceModelSession> get engineSessions => [?session];

  /// Creates a chat in the legacy singleton lane, closing its prior session.
  ///
  /// Use [openChat] and close the returned chat when done.
  @Deprecated('Use openChat() and close the chat when done. Removed in 3.0.0.')
  Future<InferenceChat> createChat({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    int tokenBuffer = 256,
    String? loraPath,
    bool? supportImage,
    bool? supportAudio,
    List<Tool> tools = const [],
    bool? supportsFunctionCalls,
    bool enableThinking = false,
    ModelType? modelType, // Add modelType parameter
    ToolChoice toolChoice = ToolChoice.auto, // Tool calling mode
    int? maxFunctionBufferLength,
    String? systemInstruction,
    int? maxOutputTokens, // Cap GENERATED tokens (see createSession)
  }) async {
    // The chat and its session take the media the engine resolves, as on
    // openChat; the rest of the legacy lane keeps its own defaults, so only
    // the two media fields are read from the resolved request.
    final media = resolveChatRequest(
      ChatRequest(
        temperature: temperature,
        randomSeed: randomSeed,
        topK: topK,
        topP: topP,
        tokenBuffer: tokenBuffer,
        loraPath: loraPath,
        supportImage: supportImage,
        supportAudio: supportAudio,
        tools: tools,
        supportsFunctionCalls: supportsFunctionCalls,
        enableThinking: enableThinking,
        modelType: modelType,
        toolChoice: toolChoice,
        maxFunctionBufferLength: maxFunctionBufferLength,
        systemInstruction: systemInstruction,
        maxOutputTokens: maxOutputTokens,
      ),
    );
    chat = InferenceChat(
      sessionCreator: () => createSession(
        temperature: temperature,
        randomSeed: randomSeed,
        topK: topK,
        topP: topP,
        loraPath: loraPath,
        enableVisionModality: media.supportImage,
        enableAudioModality: media.supportAudio,
        systemInstruction: systemInstruction,
        enableThinking: enableThinking,
        // Load-bearing, and it was missing: for a format whose
        // `runtimeInjectsToolDeclarations` is true (Gemma 4 on .litertlm ->
        // SdkPassthroughFunctionCallFormat), `InferenceChat` deliberately does
        // NOT weave a text tools prompt — it expects the runtime to have the
        // declarations. Without this line they reached neither path, so tools
        // were silently absent from the model's context. `openSession` below
        // always passed them; only this creator dropped them, which is why the
        // FFI engine (which overrides createChat) worked and every engine using
        // this base did not.
        tools: tools,
        maxOutputTokens: maxOutputTokens,
      ),
      maxTokens: maxTokens,
      tokenBuffer: tokenBuffer,
      supportImage: media.supportImage,
      supportAudio: media.supportAudio,
      supportsFunctionCalls: supportsFunctionCalls ?? false,
      maxFunctionBufferLength:
          maxFunctionBufferLength ?? defaultMaxFunctionBufferLength,
      tools: tools,
      enableThinking: enableThinking,
      modelType: modelType ?? ModelType.gemmaIt,
      fileType: fileType,
      toolChoice: toolChoice,
      systemInstruction: systemInstruction,
    );
    await chat!.initSession();
    return chat!;
  }

  /// Opens a chat that owns an independent [openSession] and does not touch
  /// other open chats. Keep the returned chat and close it when done.
  ///
  /// Each chat's own context-overflow rotation
  /// (`_recreateSessionWithReducedChunks`) creates a fresh sibling
  /// session via [openSession], so peer chats are unaffected.
  ///
  /// See [openSession] for the memory caveat. The returned chat is NOT
  /// stored in [chat] — that field tracks only the legacy [createChat]
  /// singleton. Hold the returned chat reference yourself and close it
  /// when done.
  ///
  /// An unset value is filled from the model by [resolveChatRequest], so a
  /// model whose type is not Gemma gets its own parsers here too.
  ///
  /// [supportImage] / [supportAudio] ask for images, audio; the chat's own
  /// [InferenceChat.supportImage] / [InferenceChat.supportAudio] report what
  /// its session takes, which the engine decides in [resolveChatRequest]
  /// (on a `.litertlm` model, for one, false where the model loaded no such
  /// encoder, whatever was asked).
  ///
  /// [visualTokenBudget] sets the per-image budget described by [openSession]
  /// for every session of this chat, including rebuilt sessions; so do
  /// [thinkingTokenBudget] and [repetitionPenalty].
  ///
  /// [responseFormat] — what every reply must be, as on [openSession]: every
  /// session of the chat, its rebuilt ones too, is opened with it. A reply
  /// that fails the check is kept in the chat's history, then thrown
  /// ([InferenceChat.generateChatResponse]); a turn stopped before any text
  /// is taken back instead, its user message included. Checked before the engine is
  /// asked anything: [ArgumentError] together with [tools] or
  /// `enableThinking: true` (as the caller passed them), then
  /// [ResponseFormatUnsupportedException] when [refusalFor] refuses it; only
  /// then does the engine resolve the request.
  ///
  /// Core implements this once for every engine (`@nonVirtual`); an engine
  /// supplies its defaults in [resolveChatRequest] and its per-turn
  /// behaviour in [createChatTurnHooks].
  @nonVirtual
  Future<InferenceChat> openChat({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    int tokenBuffer = 256,
    String? loraPath,
    bool? supportImage,
    bool? supportAudio,
    List<Tool> tools = const [],
    bool? supportsFunctionCalls,
    bool enableThinking = false,
    ModelType? modelType,
    ToolChoice toolChoice = ToolChoice.auto,
    int? maxFunctionBufferLength,
    String? systemInstruction,
    int? maxOutputTokens, // Cap GENERATED tokens (see createSession)
    int? visualTokenBudget,
    int? thinkingTokenBudget,
    double? repetitionPenalty,
    ResponseFormat? responseFormat,
  }) async {
    final format = _jsonSchemaFormat(responseFormat);
    if (format != null) {
      _checkFormatArguments(tools: tools, enableThinking: enableThinking);
      final refusal = refusalFor(format);
      if (refusal != null) throw refusal;
    }
    final resolved = resolveChatRequest(
      ChatRequest(
        temperature: temperature,
        randomSeed: randomSeed,
        topK: topK,
        topP: topP,
        tokenBuffer: tokenBuffer,
        loraPath: loraPath,
        supportImage: supportImage,
        supportAudio: supportAudio,
        tools: tools,
        supportsFunctionCalls: supportsFunctionCalls,
        enableThinking: enableThinking,
        modelType: modelType,
        toolChoice: toolChoice,
        maxFunctionBufferLength: maxFunctionBufferLength,
        systemInstruction: systemInstruction,
        maxOutputTokens: maxOutputTokens,
        visualTokenBudget: visualTokenBudget,
        thinkingTokenBudget: thinkingTokenBudget,
        repetitionPenalty: repetitionPenalty,
        responseFormat: format,
      ),
    );
    // Core owns the format: an engine that dropped or changed it would turn
    // the chat into one whose replies nobody checks.
    if (resolved.responseFormat != format) {
      throw StateError(
        '$runtimeType.resolveChatRequest changed the responseFormat '
        '(${resolved.responseFormat} instead of $format): it must carry '
        'ChatRequest.responseFormat over unchanged.',
      );
    }
    final independentChat =
        InferenceChat(
            sessionCreator: () => _openSession(
              SessionRequest(
                temperature: resolved.temperature,
                randomSeed: resolved.randomSeed,
                topK: resolved.topK,
                topP: resolved.topP,
                loraPath: resolved.loraPath,
                enableVisionModality: resolved.supportImage,
                enableAudioModality: resolved.supportAudio,
                systemInstruction: resolved.systemInstruction,
                enableThinking: resolved.enableThinking,
                tools: resolved.tools,
                maxOutputTokens: resolved.maxOutputTokens,
                modelType: resolved.modelType,
                toolChoice: resolved.toolChoice,
                visualTokenBudget: visualTokenBudget,
                thinkingTokenBudget: thinkingTokenBudget,
                repetitionPenalty: repetitionPenalty,
                responseFormat: format,
              ),
            ),
            maxTokens: maxTokens,
            tokenBuffer: resolved.tokenBuffer,
            supportImage: resolved.supportImage,
            supportAudio: resolved.supportAudio,
            supportsFunctionCalls: resolved.supportsFunctionCalls,
            maxFunctionBufferLength: resolved.maxFunctionBufferLength,
            tools: resolved.tools,
            enableThinking: resolved.enableThinking,
            modelType: resolved.modelType,
            fileType: fileType,
            toolChoice: resolved.toolChoice,
            // false means "not forced": the chat then derives it from the model's
            // function-call format, which is true for Gemma 4 and FunctionGemma on
            // .litertlm.
            runtimeInjectsToolDeclarations:
                resolved.runtimeInjectsToolDeclarations ? true : null,
            systemInstruction: resolved.systemInstruction,
            turnHooks: createChatTurnHooks(resolved),
          )
          ..cloning = (
            cloneSession: _cloneSession,
            newHooks: () => createChatTurnHooks(resolved),
          );
    await independentChat.initSession();
    return independentChat;
  }

  /// Fill [openChat]'s unset values with this model's own and apply its
  /// rules; throw [ArgumentError] for a request it cannot serve. Default:
  /// core's rules (modelType [ModelType.gemmaIt], no image or audio,
  /// supportsFunctionCalls false, [defaultMaxFunctionBufferLength]).
  ///
  /// The resolved image and audio support are what the chat and its session
  /// take: [InferenceChat.supportImage] / [InferenceChat.supportAudio]
  /// report them. Core's legacy [createChat] calls this too, with its own
  /// arguments, and reads only those two.
  @protected
  ResolvedChatRequest resolveChatRequest(ChatRequest request) =>
      resolveChatRequestDefaults(request);

  /// Per-turn behaviour of one chat (see [ChatTurnHooks]), created once per
  /// chat by [openChat] and once per [InferenceChat.clone]. Default: core's.
  @protected
  ChatTurnHooks createChatTurnHooks(ResolvedChatRequest request) =>
      ChatTurnHooks();

  /// [listener] runs once, when this model's close has ended (at once when
  /// it has), even when the engine's close failed. Core's caches and leases
  /// let go of the model through it.
  @nonVirtual
  void addCloseListener(void Function() listener) =>
      _closer.addCloseListener(listener);

  /// Whether this object's close has started (or ended): for the engine,
  /// which refuses new work from then on.
  @protected
  @nonVirtual
  bool get isClosing => _closer.isRetired;

  /// Whether [close] has ended.
  @nonVirtual
  bool get isClosed => _closer.isClosed;

  /// A decider that answers [question] by scoring each of [options] as this
  /// model's reply (`DeciderMethod.optionScoring`). It is meant for a model
  /// TRAINED on exactly this question and these options; [calibration]
  /// carries the values fitted with that training (a softmax temperature, an
  /// abstain threshold, the "none of these" option). Its answers have the
  /// shape of an embedding decider's, so an app reads them the same way:
  /// `ScoreKind.logprob` scores, `AbstainSignalKind.topProbability` as the
  /// abstain signal.
  ///
  /// The model file says what it was trained on: a `.litertlm` tuned by
  /// LiteTune carries a `litetune.decision` section with the question, the
  /// options, the temperature and the threshold. Pass the question and the
  /// options it was trained with, and
  /// `const InferenceDeciderCalibration.fromModel()` to take the file's
  /// temperature, threshold and none option (the none option may then be
  /// left out of [options]). Another question, an option it was not trained
  /// on, a subset of its options, or another description (one equal to the
  /// id is accepted) fails with [ArgumentError] naming the trained value, as
  /// do explicit calibration values other than the file's. The options may
  /// come in any order; the prompt lists them as trained. A Noul or Score
  /// question answers with [DeciderAnswer.questionType] set (also
  /// `capabilities.questionType`), and never abstains.
  ///
  /// Fails with [ArgumentError] (a failed future), before anything else, for
  /// a blank [question], no [options], two options with one id, an option
  /// with examples (it is listed by id and description; examples are refused
  /// rather than ignored), a temperature that is not positive and finite, an
  /// `abstainBelow` outside (0, 1) or without a temperature, and a
  /// `noneOption` that is not an option. These checks need no engine, so a
  /// wrong argument fails the same way on every model.
  ///
  /// [cancelToken] stops the creation and fails the call with
  /// `DeciderCancelledException`, as it does for
  /// `EmbeddingModel.createDecider`; no decider is returned.
  ///
  /// Fails with `DeciderUnsupportedException` for a model whose engine does
  /// not score options (every model on the web), a model file without a
  /// decision (an ordinary chat model), a decision this release does not
  /// read, a backend the engine does not score on (LiteRT-LM: the NPU), a
  /// decision whose prompt cannot fit [maxTokens], and an
  /// engine that cannot tell how it scores. Each `choose` refuses an input
  /// whose prompt does not fit [maxTokens] with
  /// `DeciderInputTooLongException` (its `maxInputTokens` and
  /// `actualTokens`): it is never truncated.
  ///
  /// A close of the model that starts while this runs waits for it, up to
  /// the engine's next scoring call, which a closing model refuses.
  ///
  /// The decider borrows this model: when it is closed — core closes the
  /// active model when another one is requested — the decider is closed too
  /// (`isClosed`), and `choose` fails with [StateError].
  ///
  /// Core implements this once for every engine that extends this class
  /// (`@nonVirtual`); an engine supplies the scoring by overriding
  /// [readDecisionSection] and [openOptionScorer], not this.
  /// `flutter_edge_ai_litertlm` scores natively, on the CPU from 1.16.0 and
  /// on every GPU from 1.19.1; the NPU is refused. The
  /// temperature and threshold in the file are fitted on CPU probabilities,
  /// which the GPU does not reproduce exactly; its self-check checks that
  /// scores repeat, not that they are right, and runs in debug and profile
  /// builds only (a release build scores in a fixed mode without it), so
  /// run the decider once in debug on the hardware you ship to, an
  /// unmeasured GPU above all. A model loaded without
  /// `preferredBackend` tries the GPU first. Load it with
  /// `PreferredBackend.cpu` for the calibration as fitted. Use
  /// `EmbeddingModel.createDecider` for a model that was not trained on the
  /// decision.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @experimental
  @nonVirtual
  Future<Decider> createDecider({
    required String question,
    required List<DeciderOption> options,
    required InferenceDeciderCalibration calibration,
    CancelToken? cancelToken,
  }) async {
    checkInferenceDeciderArguments(
      question: question,
      options: options,
      calibration: calibration,
      cancelToken: cancelToken,
    );
    return _closer.opening(() async {
      final decider = await _closer.runInEngine(
        () => createOptionScoringDecider(
          this,
          question: question,
          options: options,
          calibration: calibration,
          cancelToken: cancelToken,
        ),
      );
      // Closed with the model, first; let go of when it closes itself.
      if (_closer.isRetired) await _closer.refuseOpened(decider.close);
      final untrack = _closer.track(decider, decider.close);
      onOptionScoringDeciderClosed(decider, untrack);
      return decider;
    });
  }

  /// The decision the model file was trained for: the UTF-8 JSON payload
  /// litetune writes into it (decision contract version 1), however the
  /// engine's container carries it — a `litetune.decision` section in a
  /// `.litertlm`. Null when the file carries none: it is an ordinary chat
  /// model, and [createDecider] refuses it.
  ///
  /// Throws [FormatException] when the file's decision cannot be read: a
  /// container the engine does not understand, a decision stored twice or
  /// in another form; core turns it into `DeciderUnsupportedException`. An
  /// engine that cannot read its file at all may throw that directly.
  ///
  /// For engines: core calls it from [createDecider]; an app never does.
  /// Default: the engine does not score, and fails with
  /// `DeciderUnsupportedException`.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @protected
  @experimental
  Future<String?> readDecisionSection() => Future.error(_noOptionScoring);

  /// The engine's scoring calls, for one decider. Fails with
  /// `DeciderUnsupportedException` when this model cannot score here — a
  /// backend the engine does not score on, for one — and with
  /// [StateError] when the model is closed.
  ///
  /// For engines: core calls it from [createDecider]; an app never does.
  /// Default: the engine does not score, and fails with
  /// `DeciderUnsupportedException`.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @protected
  @experimental
  Future<OptionScorer> openOptionScorer() => Future.error(_noOptionScoring);

  /// Closes the model: its deciders first, then every session it has open
  /// (each session's close awaited), then the engine's [closeModel] once,
  /// then the close listeners, even when [closeModel] throws (its error
  /// reaches the caller). Idempotent: a second call returns the first one's
  /// future. An engine that has to stop on its own calls this too; from the
  /// engine's own code it starts the close and returns at once.
  ///
  /// A close that has not ended after 60 seconds fails the call with
  /// [TimeoutException] and says so in release builds; the close keeps
  /// running.
  @nonVirtual
  Future<void> close() => _closer.close();

  /// Frees the engine's model. Core calls it once, from [close], after the
  /// model's deciders and sessions have closed; a close the engine's own
  /// code asks for meanwhile joins it.
  @protected
  Future<void> closeModel();
}

/// What [InferenceModel.readDecisionSection] and
/// [InferenceModel.openOptionScorer] fail with on an engine that does not
/// score options.
const _noOptionScoring = DeciderUnsupportedException(
  'This model does not score options: only a model trained on the '
  'decision, on an engine that scores options (flutter_edge_ai_litertlm, '
  'natively, on the CPU or GPU), does. Create the decider from an '
  'EmbeddingModel instead: EmbeddingModel.createDecider().',
);

/// [InferenceModel.readDecisionSection], for core's decider, which lives in
/// another library and so cannot call a `@protected` member.
@internal
Future<String?> readDecisionSectionOf(InferenceModel model) =>
    model.readDecisionSection();

/// [InferenceModel.openOptionScorer], for core's decider.
@internal
Future<OptionScorer> openOptionScorerOf(InferenceModel model) =>
    model.openOptionScorer();

/// [InferenceModelSession.validateMessage], for core's chat and structured
/// session, which live in other libraries, after core's own check of a video
/// ([checkVideo]).
@internal
void validateMessageOf(InferenceModelSession session, Message message) {
  checkVideo(engineSessionOf(session), message);
  session._closer.runInEngine(() => session.validateMessage(message));
}

/// Throws [ArgumentError] for a [Message.videoFps] that is none, and
/// [UnsupportedError] for a [message] with a video when [engineSession] takes
/// none.
@internal
void checkVideo(InferenceModelSession engineSession, Message message) {
  final problem = videoFpsProblem(message.videoFps, message.videoFrames);
  if (problem != null) {
    throw ArgumentError.value(message.videoFps, 'videoFps', problem);
  }
  if (message.videoFrames.isNotEmpty && !engineSession.supportsVideoFrames) {
    throw UnsupportedError(
      'Message.videoFrames is not supported by this session on this engine '
      '(${engineSession.runtimeType})',
    );
  }
}

/// Session metrics containing token usage and performance statistics.
class SessionMetrics {
  SessionMetrics({
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.totalTokens = 0,
    this.timeToFirstTokenMs,
    this.tokensPerSecond,
    this.initTimeMs,
  });

  /// Number of input tokens (prompt tokens).
  final int inputTokens;

  /// Number of output tokens (generated tokens).
  final int outputTokens;

  /// Total tokens (input + output).
  final int totalTokens;

  /// Time to first token in milliseconds (if available).
  final double? timeToFirstTokenMs;

  /// Average tokens per second generation speed (if available).
  final double? tokensPerSecond;

  /// Session initialization time in milliseconds (if available).
  final double? initTimeMs;

  @override
  String toString() {
    return 'SessionMetrics(inputTokens: $inputTokens, outputTokens: $outputTokens, '
        'totalTokens: $totalTokens, ttft: ${timeToFirstTokenMs?.toStringAsFixed(2)}ms, '
        'tps: ${tokensPerSecond?.toStringAsFixed(2)})';
  }
}

/// What an engine measured for one turn ([InferenceChat.lastTurnMetrics]). A
/// value the engine does not have is null, never 0.
final class TurnMetrics {
  const TurnMetrics({
    this.inputTokens,
    this.outputTokens,
    this.timeToFirstToken,
    this.tokensPerSecond,
  });

  /// Input tokens of this turn, not of the conversation.
  final int? inputTokens;

  /// Tokens generated in this turn.
  final int? outputTokens;

  final Duration? timeToFirstToken;

  /// Decode speed.
  final double? tokensPerSecond;

  @override
  String toString() =>
      'TurnMetrics(inputTokens: $inputTokens, outputTokens: $outputTokens, '
      'timeToFirstToken: $timeToFirstToken, tokensPerSecond: $tokensPerSecond)';
}

/// The session another session's close closes (a structured session's
/// engine session), for [CoreCloser]'s join rule.
final _sessionParts = Expando<InferenceModelSession>('session part');

/// Records that [wrapper]'s close closes [part]: a close asked from [part]'s
/// engine code of [wrapper], or of its model, then returns at once.
@internal
void setSessionPart(
  InferenceModelSession wrapper,
  InferenceModelSession part,
) => _sessionParts[wrapper] = part;

/// Session managing response generation from the model.
///
/// An engine extends it (it is `base`) and implements [closeSession]; core
/// owns [close], [isClosed] and [addCloseListener].
abstract base class InferenceModelSession {
  InferenceModelSession() {
    CoreCloser.attach(this, _closer);
  }

  /// This session's close (core's, shared by every role).
  late final CoreCloser _closer = CoreCloser(
    label: () => 'The session ($runtimeType)',
    engineClose: closeSession,
    parts: () => [?_sessionParts[this]],
  );

  Future<String> getResponse();

  /// Streams generated tokens.
  ///
  /// To stop generating early, prefer [stopGeneration] — it reaches the native
  /// engine and stops it decoding on every engine. `cancel()`ing the
  /// [StreamSubscription] also stops decoding on the `.litertlm` FFI engine
  /// and on MediaPipe web, but on other engines it only detaches the Dart
  /// side while native keeps decoding, so [stopGeneration] is the portable
  /// choice.
  ///
  /// Silently *abandoning* the stream (dropping the subscription without
  /// cancelling, so it is only GC'd) cannot be intercepted on any engine — the
  /// accelerator keeps decoding the whole turn for output no one consumes,
  /// wasting compute and delaying the next turn's teardown.
  ///
  /// Closing the session or its model during a turn ends the stream: with a
  /// [StateError] on the `.litertlm` FFI engine (the reply is incomplete),
  /// with what was generated so far elsewhere. An [InferenceChat] over a
  /// LiteRT-LM or MediaPipe session keeps that partial reply and then throws
  /// [StateError] either way.
  Stream<String> getResponseAsync();

  Future<int> sizeInTokens(String text);

  /// Throws when this session cannot take [message], and returns when it
  /// can. The default takes every message.
  ///
  /// [InferenceChat] calls it first, before it changes anything for the
  /// message (a trim of the oldest history, the tools prompt sent ahead of
  /// it), so a message the session refuses leaves the chat as it was. A
  /// session that refuses messages (an image for a model loaded without its
  /// vision encoder) overrides it with that check and calls it from its own
  /// [addQueryChunk] too, before anything is staged, so a caller of the
  /// session gets the same error there. Check the message against what the
  /// session was opened with, never stage it and never depend on per-turn
  /// state: a failure while staging (an image the runtime cannot decode) is
  /// the engine's error, not a refusal, and whether the session is still
  /// open is [addQueryChunk]'s to check.
  @protected
  void validateMessage(Message message) {}

  /// Override only when the session passes [Message.videoFrames] and
  /// [Message.videoFps] to the model. False: [InferenceChat] and a structured
  /// session refuse a message with a video. Core does not see a message sent
  /// to the engine's own session, so an engine without support refuses it with
  /// [UnsupportedError] in its [addQueryChunk].
  @protected
  bool get supportsVideoFrames => false;

  Future<void> addQueryChunk(Message message);

  /// Stops the current generation, cancelling native decoding on the
  /// `.litertlm` FFI path. Call this (or `cancel()` the response subscription)
  /// whenever a streamed response is superseded or no longer needed.
  Future<void> stopGeneration();

  /// Get session metrics including token usage and performance stats.
  ///
  /// **FFI (LiteRT-LM)**: Returns accurate token counts from benchmark info.
  /// **MediaPipe (Mobile)**: Returns estimated counts (uses internal metrics if available).
  ///
  /// Call this after [getResponse] or [getResponseAsync] completes for accurate results.
  SessionMetrics getSessionMetrics();

  /// Closes the session: the engine's [closeSession] once (it stops a
  /// generation still running), then the close listeners, even when
  /// [closeSession] throws (its error reaches the caller). Idempotent. A
  /// close that has not ended after 60 seconds fails the call with
  /// [TimeoutException], said in release builds; the close keeps running.
  @nonVirtual
  Future<void> close() => _closer.close();

  /// Whether this object's close has started (or ended): for the engine,
  /// which refuses new work from then on.
  @protected
  @nonVirtual
  bool get isClosing => _closer.isRetired;

  /// Whether [close] has ended.
  @nonVirtual
  bool get isClosed => _closer.isClosed;

  /// [listener] runs once, when this session's close has ended; at once
  /// when it has.
  @nonVirtual
  void addCloseListener(void Function() listener) =>
      _closer.addCloseListener(listener);

  /// Frees the engine's session, stopping a generation still running. Core
  /// calls it once, from [close].
  @protected
  Future<void> closeSession();

  /// One turn over the queued input. An engine that reports how turns end
  /// overrides this, and then implements [getResponseAsync] as
  /// `startTurn().text`. (Overriding only [getResponseAsync] that way, and
  /// not this, recurses: the default calls [getResponseAsync].)
  @protected
  EngineTurn startTurn() => EngineTurn(text: getResponseAsync(), end: null);

  /// [startTurn] with [options] for this turn only. [InferenceChat] calls it
  /// when the app set one. Throw [UnsupportedError] for an option the engine
  /// cannot apply, before anything is sent. Default: [UnsupportedError].
  @protected
  EngineTurn startTurnWith(TurnOptions options) => throw UnsupportedError(
    'toolChoice and allowedTools for one message are not supported by this '
    'session on this engine ($runtimeType)',
  );

  /// A new session with this one's context and options, messages queued for
  /// the next turn included; afterwards the two are independent. Core calls it
  /// for [InferenceChat.clone] with no turn running (a cancelled one may still
  /// be ending natively), and tracks and closes the copy like a session from
  /// [InferenceModel.openEngineSession]: it counts toward
  /// `maxConcurrentSessions`, with the same [StateError], and is in
  /// [InferenceModel.engineSessions]. A session that keeps its context by
  /// replaying its history copies that history; any other engine without a
  /// native copy keeps the default, [UnsupportedError].
  @protected
  Future<InferenceModelSession> cloneSession() => Future.error(
    UnsupportedError(
      'Cloning is not supported by this session on this engine ($runtimeType)',
    ),
  );

  /// Tokens the session's context holds now, without messages not sent yet;
  /// null, not an error, when the engine cannot say. May throw [StateError]
  /// during a turn.
  Future<int?> contextTokens() async => null;
}

/// [InferenceModelSession.startTurn] for core's chat, which lives in another
/// library and so may not call the protected member itself.
///
/// Run in the session's engine zone, so a close the engine asks for from
/// its own turn joins instead of waiting on that turn.
@internal
EngineTurn startEngineTurn(
  InferenceModelSession session, [
  TurnOptions? options,
]) {
  final turn = session._closer.runInEngine(
    () =>
        options == null ? session.startTurn() : session.startTurnWith(options),
  );
  return EngineTurn(
    text: session._closer.streamInEngine(() => turn.text),
    end: turn.end,
    exactEnd: turn.exactEnd,
    metrics: turn.metrics,
  );
}

/// Runs [call], core calling [session]'s engine, in the session's engine
/// zone (see [startEngineTurn]).
@internal
T inSessionEngine<T>(InferenceModelSession session, T Function() call) =>
    session._closer.runInEngine(call);

/// How one generation turn ended.
enum TurnEnd {
  /// The model ended the reply.
  endOfSequence,

  /// The turn reached `maxOutputTokens`.
  outputLimit,

  /// The context window (`maxTokens`) was full. If decoding filled it,
  /// [EngineTurn.text] completes and the partial turn stays committed. If the
  /// input did not fit, [EngineTurn.text] fails with [ContextLimitException],
  /// the engine restores its context to before the turn, and core takes the
  /// turn back.
  contextLimit,

  /// The consumer asked: `stopGeneration()`, or cancelled the text
  /// subscription. A partial reply stays committed; a turn that emitted no
  /// non-empty text is taken back.
  stopped,

  /// The session or model was closed mid-turn without the consumer asking to
  /// stop. When [EngineTurn.text] completes with this end, core keeps any
  /// partial reply and then fails the chat turn. An error on the text instead
  /// follows the failed-turn take-back rule.
  closed,
}

/// The error an engine puts on a turn's text when it refused an input too
/// long for what the context window had left, together with `end`
/// [TurnEnd.contextLimit]. The engine's context is as it was before the
/// turn, and [InferenceChat] takes the turn's messages back out of its
/// history; when the turn was the first after the chat replayed its history
/// into a new session, the replay went out with it, and the chat replays the
/// history again at its next call. A history the engine cannot hold
/// although the chat's count says it fits (a long
/// `clearHistory(replayHistory:)`, for one) is refused again on every turn,
/// until [InferenceChat.clearHistory] replays a shorter one.
final class ContextLimitException implements Exception {
  const ContextLimitException(this.message);

  final String message;

  @override
  String toString() => 'ContextLimitException: $message';
}

/// One turn, as the engine produces it.
///
/// Contract: [end] never completes with an error (a failed turn puts its
/// error on [text]); it completes after [text] is done, and also when the
/// consumer cancels [text]. An engine that cannot say how its turns end
/// passes `end: null` and must keep `StructuredOutputSupport.none`; so must
/// an engine whose [end] is a guess for some turns (LiteRT-LM 0.18 cannot
/// tell `endOfSequence` from `outputLimit` or `contextLimit`).
///
/// The engine must keep its own context aligned with core's history. A turn
/// whose text fails commits nothing: restore the engine context to before that
/// turn, or make the session unusable and report [TurnEnd.closed] if it cannot
/// be restored. A stopped turn that emitted no non-empty text is also restored;
/// a stop after text keeps the partial exchange.
final class EngineTurn {
  EngineTurn({
    required this.text,
    required this.end,
    this.exactEnd,
    this.metrics,
  });

  final Stream<String> text;
  final Future<TurnEnd>? end;

  /// How the turn ended when the engine knows it exactly, null when [end] is a
  /// guess: [InferenceChat.lastTurnEnd]. Completes with [text], like [end], and
  /// never with an error.
  final Future<TurnEnd?>? exactEnd;

  /// This turn's numbers, or null when the engine has none. Completes with
  /// [text], like [end], and never with an error.
  final Future<TurnMetrics?>? metrics;
}

/// What the app asked for one turn only
/// ([InferenceModelSession.startTurnWith]); at least one is set. A later
/// option is a new field with a `supports…` getter of its own, which core
/// checks first.
final class TurnOptions {
  const TurnOptions({this.toolChoice, this.allowedTools});

  /// Null = the chat's.
  final ToolChoice? toolChoice;

  /// Names of the chat's tools the model may call; null = all of them. With
  /// [ToolChoice.required] and one name, the model must call that tool.
  final Set<String>? allowedTools;
}

/// Everything an engine needs to open a session
/// ([InferenceModel.openEngineSession]). A later option is a new field, not a
/// new parameter on every engine.
final class SessionRequest {
  SessionRequest({
    this.temperature,
    this.randomSeed,
    this.topK,
    this.topP,
    this.loraPath,
    this.enableVisionModality,
    this.enableAudioModality,
    this.systemInstruction,
    this.enableThinking = false,
    List<Tool> tools = const [],
    this.maxOutputTokens,
    this.visualTokenBudget,
    this.thinkingTokenBudget,
    this.repetitionPenalty,
    this.modelType,
    this.toolChoice = ToolChoice.auto,
    this.responseFormat,
  }) : tools = List.unmodifiable(tools);

  final double? temperature;
  final int? randomSeed;
  final int? topK;
  final double? topP;
  final String? loraPath;

  /// Null = the model's own default.
  final bool? enableVisionModality;

  /// Null = the model's own default.
  final bool? enableAudioModality;
  final String? systemInstruction;
  final bool enableThinking;

  /// Unmodifiable.
  final List<Tool> tools;
  final int? maxOutputTokens;

  /// Vision tokens per image, or null for the engine default.
  final int? visualTokenBudget;

  /// Thinking tokens per turn, or null for the engine default.
  final int? thinkingTokenBudget;

  /// 1.0 is no penalty; null is the engine default. An engine may refuse a
  /// value below 1, and which tokens count is the engine's.
  final double? repetitionPenalty;

  /// From [InferenceModel.openChat]; null = the model's own.
  final ModelType? modelType;

  /// From [InferenceModel.openChat]; [ToolChoice.auto] from
  /// [InferenceModel.openSession].
  final ToolChoice toolChoice;

  /// What every reply must be. Non-null only after core accepted the format
  /// ([InferenceModel.refusalFor] returned null). The engine must enforce the
  /// schema during generation for every reply from this session. Core validates
  /// the completed reply as a guard; that validation is not a substitute for
  /// constrained generation, and a non-conforming reply is an engine bug.
  final JsonSchemaResponseFormat? responseFormat;
}

/// [InferenceModel.openChat]'s arguments as the caller passed them (nulls
/// unset), for [InferenceModel.resolveChatRequest].
final class ChatRequest {
  ChatRequest({
    this.temperature,
    this.randomSeed,
    this.topK,
    this.topP,
    this.tokenBuffer = 256,
    this.loraPath,
    this.supportImage,
    this.supportAudio,
    List<Tool> tools = const [],
    this.supportsFunctionCalls,
    this.enableThinking = false,
    this.modelType,
    this.toolChoice = ToolChoice.auto,
    this.maxFunctionBufferLength,
    this.systemInstruction,
    this.maxOutputTokens,
    this.visualTokenBudget,
    this.thinkingTokenBudget,
    this.repetitionPenalty,
    this.responseFormat,
  }) : tools = List.unmodifiable(tools);

  final double? temperature;
  final int? randomSeed;
  final int? topK;
  final double? topP;
  final int tokenBuffer;
  final String? loraPath;
  final bool? supportImage;
  final bool? supportAudio;

  /// Unmodifiable.
  final List<Tool> tools;
  final bool? supportsFunctionCalls;
  final bool enableThinking;
  final ModelType? modelType;
  final ToolChoice toolChoice;
  final int? maxFunctionBufferLength;
  final String? systemInstruction;
  final int? maxOutputTokens;

  /// Core passes the caller's value to every session it opens.
  final int? visualTokenBudget;

  /// Core passes the caller's value to every session it opens.
  final int? thinkingTokenBudget;

  /// Core passes the caller's value to every session it opens.
  final double? repetitionPenalty;

  /// The caller's format; core checks it on every session it opens.
  final JsonSchemaResponseFormat? responseFormat;
}

/// A [ChatRequest] with every value set, as the engine resolved it in
/// [InferenceModel.resolveChatRequest]. Every field but
/// [runtimeInjectsToolDeclarations] is required, so a value an engine forgets
/// to carry over is a compile error, not a silent default.
final class ResolvedChatRequest {
  const ResolvedChatRequest({
    required this.modelType,
    required this.supportImage,
    required this.supportAudio,
    required this.supportsFunctionCalls,
    required this.tools,
    required this.maxFunctionBufferLength,
    this.runtimeInjectsToolDeclarations = false,
    required this.temperature,
    required this.randomSeed,
    required this.topK,
    required this.topP,
    required this.tokenBuffer,
    required this.loraPath,
    required this.enableThinking,
    required this.toolChoice,
    required this.systemInstruction,
    required this.maxOutputTokens,
    required this.responseFormat,
  });

  final ModelType modelType;
  final bool supportImage;
  final bool supportAudio;
  final bool supportsFunctionCalls;
  final List<Tool> tools;
  final int maxFunctionBufferLength;

  /// True when the runtime renders the tool declarations itself, so the chat
  /// must not add its own tools prompt. False leaves it to the model's
  /// function-call format (true for Gemma 4 and FunctionGemma on
  /// `.litertlm`).
  final bool runtimeInjectsToolDeclarations;
  final double? temperature;
  final int? randomSeed;
  final int? topK;
  final double? topP;
  final int tokenBuffer;
  final String? loraPath;
  final bool enableThinking;
  final ToolChoice toolChoice;
  final String? systemInstruction;
  final int? maxOutputTokens;

  /// [ChatRequest.responseFormat], carried over unchanged: core opens the
  /// chat's sessions with its own, and [InferenceModel.openChat] throws
  /// [StateError] naming the engine when this differs from it.
  final JsonSchemaResponseFormat? responseFormat;
}

/// Core's rules for [InferenceModel.resolveChatRequest]: modelType
/// [ModelType.gemmaIt], no image or audio, supportsFunctionCalls false,
/// [defaultMaxFunctionBufferLength].
@internal
ResolvedChatRequest resolveChatRequestDefaults(ChatRequest request) =>
    ResolvedChatRequest(
      modelType: request.modelType ?? ModelType.gemmaIt,
      supportImage: request.supportImage ?? false,
      supportAudio: request.supportAudio ?? false,
      supportsFunctionCalls: request.supportsFunctionCalls ?? false,
      tools: request.tools,
      maxFunctionBufferLength:
          request.maxFunctionBufferLength ?? defaultMaxFunctionBufferLength,
      temperature: request.temperature,
      randomSeed: request.randomSeed,
      topK: request.topK,
      topP: request.topP,
      tokenBuffer: request.tokenBuffer,
      loraPath: request.loraPath,
      enableThinking: request.enableThinking,
      toolChoice: request.toolChoice,
      systemInstruction: request.systemInstruction,
      maxOutputTokens: request.maxOutputTokens,
      responseFormat: request.responseFormat,
    );

/// Core's structured session for each engine session it wrapped, so that
/// [InferenceModel.sessions] lists what the caller holds.
final _structuredSessions = Expando<StructuredSession>('structured session');

/// The one [ResponseFormat] kind of this release.
JsonSchemaResponseFormat? _jsonSchemaFormat(ResponseFormat? format) =>
    switch (format) {
      null => null,
      JsonSchemaResponseFormat() => format,
      _ => throw StateError('Unknown ResponseFormat ${format.runtimeType}.'),
    };

/// [InferenceModel.structuredOutputSupport]: the engine's [support], checked
/// against the dialect.
@internal
StructuredOutputSupport checkedSupport(
  StructuredOutputSupport support,
  Type engine,
) {
  if (!support.isSupported) return support;
  final outside = support.keywords.difference(ResponseFormat.dialect);
  if (outside.isNotEmpty) {
    throw StateError(
      '$engine reports structured-output keywords outside '
      'ResponseFormat.dialect: ${outside.join(', ')}.',
    );
  }
  // A copy the caller cannot change, whatever set the engine handed over.
  return StructuredOutputSupport(
    keywords: Set.unmodifiable(support.keywords),
    delivery: support.delivery,
  );
}

/// [InferenceModel.refusalFor].
@internal
ResponseFormatUnsupportedException? composeRefusal(
  InferenceModel model,
  ResponseFormat format,
) {
  final support = model.structuredOutputSupport;
  if (!support.isSupported) {
    return ResponseFormatUnsupportedException(
      '${model.runtimeType} refuses every response format: ${support.reason}',
    );
  }
  final schema = _jsonSchemaFormat(format)!;
  final missing = _firstUnenforcedKeyword(schema.schema, support.keywords, '');
  if (missing != null) {
    return ResponseFormatUnsupportedException(
      '${model.runtimeType} does not enforce the schema keyword '
      '"${missing.keyword}".',
      schemaPath: missing.path,
    );
  }
  return model.engineRefusalFor(schema);
}

/// The first keyword of [schema], depth first in the caller's key order,
/// that is neither an annotation nor in [keywords].
({String keyword, String path})? _firstUnenforcedKeyword(
  Map<String, Object?> schema,
  Set<String> keywords,
  String path,
) {
  for (final MapEntry(:key, :value) in schema.entries) {
    if (responseFormatAnnotations.contains(key)) continue;
    final keyPath = '$path/${jsonPointerToken(key)}';
    if (!keywords.contains(key)) return (keyword: key, path: keyPath);
    if (key == 'properties' && value is Map<String, Object?>) {
      for (final property in value.entries) {
        final found = _firstUnenforcedKeyword(
          property.value as Map<String, Object?>,
          keywords,
          '$keyPath/${jsonPointerToken(property.key)}',
        );
        if (found != null) return found;
      }
    } else if (key == 'items' && value is Map<String, Object?>) {
      final found = _firstUnenforcedKeyword(value, keywords, keyPath);
      if (found != null) return found;
    }
  }
  return null;
}

/// Mixin for sessions that surface the SDK's structured raw JSON response
/// (LiteRT-LM Gemma 4 path with `tool_calls`). Allows [InferenceChat] to read
/// the structured tool calls without a hard dependency on a concrete session
/// type, and lets non-FFI sessions opt out by simply not implementing this
/// mixin.
base mixin RawSdkResponseSession on InferenceModelSession {
  /// Most recent raw SDK JSON. Null until first generation completes.
  String? get lastRawResponse;
}

/// Represents a speech-to-text model instance.
///
/// Core may add members in a minor release, each with a default body that
/// every implementation inherits: it is `base`, so an engine and a test fake
/// alike extend it (or mix in a `base mixin`), never implement it.
abstract base class SpeechRecognizer {
  SpeechRecognizer() {
    CoreCloser.attach(this, _closer);
  }

  /// This model's close (core's, shared by every role).
  late final CoreCloser _closer = CoreCloser(
    label: () => 'The speech-to-text model ($runtimeType)',
    engineClose: closeModel,
  );

  /// Transcribe 16 kHz mono 16-bit little-endian PCM in one fixed window.
  /// [transcribeStream] transcribes audio as it arrives, when [streaming]
  /// is not null.
  ///
  /// [language] selects the OUTPUT language for this call (Whisper only): a
  /// bare lowercase code such as `'en'`, `'de'`, `'uk'`, any of Whisper's 99.
  /// `null` uses the recognizer's current default.
  ///
  /// Whisper's shipped checkpoints are multilingual (no `.en` suffix), so this
  /// changes what the model WRITES, not what it understands. Measured on one
  /// German clip, same audio and build, one token apart:
  ///
  ///     'en' -> " This weather is very beautiful and the sun is shining."
  ///     'de' -> " Das Wetter ist heute sehr schön und die Sonne scheint."
  ///
  /// So asking for the wrong language does not garble the output — it
  /// TRANSLATES, fluently and without error, which is why a value that silently
  /// failed to take effect was worth treating as a bug (#500).
  ///
  /// Cheap by construction: the decoder's seed prompt is rebuilt per call, so
  /// switching language costs a map lookup and never reloads the model.
  /// Throws [ArgumentError] for a code this checkpoint's tokenizer does not
  /// have, and for any language on a model whose prompt has no language slot
  /// (moonshine, parakeet) — it is never silently ignored.
  Future<String> transcribe(Uint8List pcm16kMono, {String? language});

  /// The output language used by [transcribe] calls that pass none.
  ///
  /// Settable, and that is load-bearing: `FlutterEdgeAi.getActiveStt` returns a
  /// process-wide singleton, so if the language were fixed at construction the
  /// second `getActiveStt(language: …)` in a process would hand back the
  /// recognizer built for the FIRST language and transcribe into it with no
  /// error. Retargeting is free here, so there is nothing to invalidate.
  ///
  /// Setting an unusable value must throw [ArgumentError] — a malformed code,
  /// or any code on a model with no language token. `abstract` for exactly that
  /// reason: a plain field cannot validate, and a stored-but-never-read value
  /// is the shape of the bug this whole API exists to fix (#500).
  ///
  /// `null` means the model's own default (`'en'` for Whisper), and assigning
  /// `null` CLEARS a previously set language rather than leaving it in place.
  abstract String? language;

  /// How this model streams, or null when it cannot: [transcribeStream] then
  /// fails.
  StreamingSttInfo? get streaming => null;

  /// Transcribes [pcm16kMono], 16 kHz mono 16-bit little-endian PCM in chunks
  /// of any size, as it arrives. The returned stream is single-subscription.
  ///
  /// - The audio must already be 16 kHz mono: raw bytes carry no rate, so a
  ///   48 kHz microphone tap passed as is comes out as wrong text with every
  ///   time and buffer limit three times off. Resample before (record at
  ///   16 kHz, or convert).
  /// - The recognizer copies what it keeps of a chunk before the chunk's
  ///   event returns, so a producer may reuse its buffer afterwards. It only
  ///   listens to [pcm16kMono]: the recorder behind it stays the caller's to
  ///   stop, also when the stream ends or is refused (cancelling the
  ///   subscription of a recorder's stream does not always release the
  ///   microphone).
  /// - When [streaming] is null (the model cannot stream), the stream ends
  ///   with an [UnsupportedError] when it is listened to, before any other
  ///   check: no [ArgumentError] for [options], no [StateError], and
  ///   [pcm16kMono] is never listened to.
  /// - One stream runs at a time per recognizer. The stream claims the
  ///   recognizer when it is listened to, not when this is called, so a
  ///   stream nobody listens to holds nothing. If another stream holds it
  ///   then, or the recognizer is closed, the stream ends at once with a
  ///   [StateError]. The claim is released when the stream is done, ends
  ///   with an error, or when the future of its subscription's `cancel`
  ///   completes.
  /// - [language] (Whisper only, as in `transcribe`) is checked and read when
  ///   the stream is listened to; later changes to the recognizer's language
  ///   do not affect it. One the model cannot take ends the stream with an
  ///   [ArgumentError].
  /// - `transcribe` calls made while a stream runs are not refused: they
  ///   wait their turn on the same model, between two windows of the stream.
  ///   The stream's audio waits while they run, and counts towards
  ///   [TranscribeStreamOptions.maxBufferedAudio]: a batch call longer than
  ///   that limit, on a live input, ends the stream with a
  ///   [SpeechStreamOverrunException].
  /// - Audio received but not analysed yet is held up to
  ///   [TranscribeStreamOptions.maxBufferedAudio]; past it the stream ends
  ///   with a [SpeechStreamOverrunException]. Audio is never dropped
  ///   silently: a sample split across two chunks is joined, and only an odd
  ///   byte left when the input ends (half a sample) is dropped.
  /// - Pausing this stream pauses neither reading [pcm16kMono] nor the
  ///   model: windows keep running and their updates wait in the stream
  ///   until it resumes (all of them, without a cap: updates are small, but
  ///   a stream paused for long holds every one), so a pause never causes
  ///   an overrun.
  /// - The stream ends after the input ends and the last update is out, with
  ///   [TranscriptUpdate.endpoint] true. An input error ends it with that
  ///   error. Closing the recognizer, or its worker ending, stops reading the
  ///   input and ends the stream with a [StateError], never a silent done.
  /// - Cancelling the subscription cancels the input and stops emitting at
  ///   once; a model run already in native code finishes, its result is
  ///   dropped, and the cancel future completes after it.
  ///
  /// Throws [ArgumentError] for [options] that cannot work (see
  /// [TranscribeStreamOptions]).
  Stream<TranscriptUpdate> transcribeStream(
    Stream<Uint8List> pcm16kMono, {
    String? language,
    TranscribeStreamOptions options = const TranscribeStreamOptions(),
  }) => Stream.error(
    UnsupportedError('This speech-to-text model does not stream.'),
  );

  /// Finalises what the running stream has received so far, without ending
  /// its input; for a voice activity detector's end of utterance.
  ///
  /// The first endpoint update ([TranscriptUpdate.endpoint] true) that
  /// covers all audio received before this call confirms all of it; with no
  /// new audio since the last update, that is an update with empty texts.
  /// Completes after that update has been added to the stream, also while
  /// its listener is paused (the update then waits in the stream). Calls
  /// made before it completes share it.
  ///
  /// It acts on whichever stream holds the recognizer, so call it only from
  /// the code that runs that stream: on the recognizer
  /// `FlutterEdgeAi.getActiveStt` shares, another part of the app may own
  /// the stream. Errors arrive in the returned future, never thrown at the
  /// call: a [StateError] when no stream holds the recognizer (before the
  /// stream is listened to), when the running stream's input has ended (it
  /// keeps the recognizer until its last update is out, but has nothing
  /// left to flush), and when the stream ends or fails before the flush is
  /// done. Await it or handle its error: an error nobody handles is
  /// reported as uncaught.
  Future<void> flush() => Future.error(
    StateError('flush: no transcribeStream is running on this recognizer'),
  );

  /// [listener] runs once, when the close has ended; at once when it has.
  @nonVirtual
  void addCloseListener(void Function() listener) =>
      _closer.addCloseListener(listener);

  /// Whether this object's close has started (or ended): for the engine,
  /// which refuses new work from then on.
  @protected
  @nonVirtual
  bool get isClosing => _closer.isRetired;

  /// Whether [close] has ended.
  @nonVirtual
  bool get isClosed => _closer.isClosed;

  /// Closes the model: the engine's [closeModel] once (it stops a
  /// transcription still running), then the close listeners, even when
  /// [closeModel] throws. Idempotent. A close that has not ended after 60
  /// seconds fails the call with [TimeoutException], said in release
  /// builds; the close keeps running.
  @nonVirtual
  Future<void> close() => _closer.close();

  /// Frees the engine's model and stops what still runs on it. Core calls
  /// it once, from [close].
  @protected
  Future<void> closeModel();
}

/// Represents a text-to-speech model instance.
///
/// Sibling of [SpeechRecognizer]. Note [sampleRate] is an intentional
/// divergence: STT consumes caller-supplied audio, TTS produces it, so the
/// caller must be told the rate to play it or wrap it in WAV.
///
/// Core may add members in a minor release, each with a default body that
/// every implementation inherits: it is `base`, so an engine and a test fake
/// alike extend it (or mix in a `base mixin`), never implement it.
abstract base class SpeechSynthesizer {
  SpeechSynthesizer() {
    CoreCloser.attach(this, _closer);
  }

  /// This model's close (core's, shared by every role).
  late final CoreCloser _closer = CoreCloser(
    label: () => 'The text-to-speech model ($runtimeType)',
    engineClose: closeModel,
  );

  /// Synthesize [text] to 16-bit little-endian mono PCM at [sampleRate], all
  /// of it at once. [synthesizeStream] and [openTextStream] produce it chunk
  /// by chunk, when [supportsStreaming].
  Future<Uint8List> synthesize(String text);

  /// Output sample rate, Hz.
  int get sampleRate;

  /// Whether this model can stream: [synthesizeStream] and [openTextStream]
  /// fail when it cannot.
  bool get supportsStreaming => false;

  /// The audio for [text], one [SpeechChunk] at a time as each is
  /// synthesized.
  ///
  /// When ![supportsStreaming], the stream ends with an [UnsupportedError]
  /// when it is listened to, before any other check.
  ///
  /// One stream ([synthesizeStream] or [openTextStream]) holds the
  /// synthesizer at a time. This stream claims it when it is listened to; if
  /// another holds it then, or the synthesizer is closed, it ends at once
  /// with a [StateError]. The claim is released when the stream is done,
  /// ends with an error, or when its cancel future completes. `synthesize`
  /// calls made meanwhile wait their turn on the same model: for the step in
  /// flight, never for the stream to end.
  ///
  /// The stream is single-subscription and synthesis runs only a few chunks
  /// ahead of its listener. Cancelling the subscription stops synthesis at
  /// the next step boundary (what a step is depends on the model: a clause,
  /// or a whole phrase for a model that synthesizes one in a single run, so
  /// this is no latency promise); the cancel future completes when it has
  /// stopped. A synthesis failure ends the stream with its error; closing the
  /// synthesizer ends it with a [StateError].
  Stream<SpeechChunk> synthesizeStream(String text) => Stream.error(
    UnsupportedError('This text-to-speech model does not stream.'),
  );

  /// A stream that takes its text in pieces, such as a language model's
  /// tokens, and speaks each phrase as soon as it is complete.
  ///
  /// The returned stream claims the synthesizer at once: this throws
  /// [UnsupportedError] when ![supportsStreaming], and [StateError] if
  /// another stream holds it or the synthesizer is closed.
  /// The claim is released when [SpeechTextStream.audio] is done or ends
  /// with an error, or when [SpeechTextStream.cancel] (or the cancel of
  /// [SpeechTextStream.audio]'s subscription) completes. **A text stream
  /// dropped without [SpeechTextStream.close] or [SpeechTextStream.cancel]
  /// holds the synthesizer until it is closed.** `synthesize` calls wait
  /// only for the step in flight, as with [synthesizeStream].
  SpeechTextStream openTextStream() =>
      throw UnsupportedError('This text-to-speech model does not stream.');

  /// [listener] runs once, when the close has ended; at once when it has.
  @nonVirtual
  void addCloseListener(void Function() listener) =>
      _closer.addCloseListener(listener);

  /// Whether this object's close has started (or ended): for the engine,
  /// which refuses new work from then on.
  @protected
  @nonVirtual
  bool get isClosing => _closer.isRetired;

  /// Whether [close] has ended.
  @nonVirtual
  bool get isClosed => _closer.isClosed;

  /// Closes the model: the engine's [closeModel] once (it stops a synthesis
  /// or a text stream still running), then the close listeners, even when
  /// [closeModel] throws. Idempotent. A close that has not ended after 60
  /// seconds fails the call with [TimeoutException], said in release
  /// builds; the close keeps running.
  @nonVirtual
  Future<void> close() => _closer.close();

  /// Frees the engine's model and stops what still runs on it. Core calls
  /// it once, from [close].
  @protected
  Future<void> closeModel();
}
