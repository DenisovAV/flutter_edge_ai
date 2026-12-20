// Web text-generation arm of `OnnxEngine` — Transformers.js v4
// (`@huggingface/transformers`) over `dart:js_interop` (ONNX web PR,
// `feat/onnx-web`). `dart:js_interop` only resolves on web compile targets —
// this file can never be imported into a VM (`flutter test`) run; it is
// compile-checked by `flutter build web` and exercised for real only in a
// browser.
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:mutex/mutex.dart';

import 'package:flutter_edge_ai/engine.dart';

import '../chat_messages.dart';
import '../onnx_sampling.dart';
import '../reported_engine_turn.dart';
import 'transformers_js_interop.dart';
import 'transformers_web_resolver.dart';

/// Web text generation via Transformers.js v4 (`@huggingface/transformers`)
/// — the web arm of `OnnxEngine`. A COMPLETELY different provisioning +
/// execution model from the native ORT-GenAI arm (`../onnx_inference_model.dart`):
///
/// - **Model identity is a Hugging Face repo id**, not a downloaded
///   directory. Transformers.js resolves + caches the repo itself (browser
///   Cache Storage / IndexedDB) from the id alone — core's install pipeline
///   never touches the bytes (see `WebModelManager`'s `ModelFileType.onnx`
///   fileless-install branch and [TransformersWebResolver]).
/// - **The pipeline is STATELESS per call.** Unlike ORT-GenAI's persistent
///   generator (one KV cache reused turn-to-turn) or LiteRT-LM's
///   `Conversation`, `pipe(messages, options)` re-encodes the WHOLE
///   conversation from scratch every call — there is no cross-call KV cache
///   to reuse. [OnnxWebSession] accumulates the full
///   `List<{role, content}>` history and resends it every turn.
/// - **Structured messages, not a hand-built prompt string.** The pipeline
///   is handed `[{role, content}, ...]` and applies the model repo's OWN
///   `chat_template` (via the tokenizer's `apply_chat_template`) —
///   `Message.transformToChatPrompt` (the manual-template path every other
///   engine uses) is deliberately NOT used here.
///
/// Text-only v1 — LoRA and vision/audio are rejected loudly (the native
/// ORT-GenAI arm rejects vision/audio too, but loads `.onnx_adapter` LoRA
/// adapters). `enableThinking` and native tool calling are
/// warn-and-ignore: whether/how the repo's own
/// `chat_template` emits a thinking channel or tool-call JSON is entirely
/// up to that template, not something this engine drives.
///
/// Besides the legacy [createSession] session, `openSession` / `openChat`
/// open further [OnnxWebSession]s on the same pipeline: each keeps its own
/// history, and turns of all of them are served one at a time. An open
/// session costs only its history (there is no KV cache between calls), so
/// [maxConcurrentSessions] is unset unless the app sets it.
base class OnnxWebInferenceModel extends InferenceModel {
  OnnxWebInferenceModel({
    required this.resolver,
    required this.maxTokens,
    required this.modelType,
    this.fileType = ModelFileType.onnx,
    this.preferredBackend,
    this.backendFallback = true,
    this.maxConcurrentSessions,
    required this.onClose,
  });

  /// Resolves the active model's Hugging Face repo id. Engine-specific glue
  /// (the actual `pipeline()` call) lives in [_ensurePipeline] below.
  final TransformersWebResolver resolver;
  final ModelType modelType;
  @override
  final ModelFileType fileType;
  @override
  final int maxTokens;

  /// The caller's requested backend: `gpu` is WebGPU, `cpu` WebAssembly,
  /// and `npu` has nothing to run on in a browser. Null is gpu, as in
  /// LiteRT-LM.
  final PreferredBackend? preferredBackend;

  /// Whether a backend that fails or is missing
  /// moves on to the next (npu → gpu → cpu), each move printed, or is the
  /// load's one failed attempt, a [BackendInitException] thrown when the
  /// pipeline loads (the first session). The native arm's rule.
  final bool backendFallback;

  PreferredBackend? _activeBackend;
  @override
  PreferredBackend? get activeBackend => _activeBackend;

  /// Cap on concurrent `openSession` sessions; null = unlimited. The legacy
  /// [createSession] session does not count.
  final int? maxConcurrentSessions;

  /// Serializes generation across every session of this model — the legacy
  /// one and each open one share the pipeline (mirrors every other engine's
  /// "concurrent contexts, serialized inference" posture).
  final Mutex generationMutex = Mutex();

  final VoidCallback onClose;

  TransformersPipeline? _pipeline;
  TransformersTokenizer? _tokenizer;
  Completer<void>? _pipelineCompleter;
  OnnxWebSession? _session;
  final Set<OnnxWebSession> _openSessions = {};

  /// Open sessions still waiting for the pipeline: they count against
  /// [maxConcurrentSessions] from the check on, so two calls that overlap
  /// cannot both pass it.
  int _openingSessions = 0;
  Completer<InferenceModelSession>? _createCompleter;

  static bool _seedNoted = false;
  static bool _topPNoted = false;

  /// Says once per app run what web does not apply. Printed, because a
  /// release build is where it gets reported and edgeAiLog is silent there.
  /// The seed is not wired to Transformers.js' global `random.seed` yet, and
  /// Transformers.js 4.3.1 samples with top-k only.
  static void _noteIgnoredOnWeb({
    required int? randomSeed,
    required double? topP,
  }) {
    if (randomSeed != null && !_seedNoted) {
      _seedNoted = true;
      // ignore: avoid_print
      print(
        '[flutter_edge_ai_onnx] WARNING: randomSeed is not applied on web '
        'yet. Shown once.',
      );
    }
    if (topP != null && !_topPNoted) {
      _topPNoted = true;
      // ignore: avoid_print
      print(
        '[flutter_edge_ai_onnx] WARNING: topP is ignored on web: '
        'Transformers.js samples with top-k only. Shown once.',
      );
    }
  }

  @override
  InferenceModelSession? get session => _session;

  @override
  List<InferenceModelSession> get engineSessions => [
    ?_session,
    ..._openSessions,
  ];

  Future<void> _ensurePipeline() async {
    if (_pipeline != null) return;
    // Concurrent-call guard: a second caller awaits the first pipeline()
    // instead of starting its own (which would leak a second WebGPU/WASM
    // session and repo download).
    if (_pipelineCompleter != null) {
      await _pipelineCompleter!.future;
      return;
    }
    final completer = _pipelineCompleter = Completer<void>();
    try {
      await _createPipeline();
      completer.complete();
    } catch (e, st) {
      _pipelineCompleter = null; // allow retry
      // Only a concurrent caller listens; with none, the error is this
      // call's alone and must not also surface as an uncaught one.
      completer.future.ignore();
      completer.completeError(e, st);
      rethrow;
    }
  }

  Future<void> _createPipeline() async {
    final repoId = await resolver.resolveActiveRepoId();

    // The host page wires up `window.transformersReady` (a Promise resolving
    // once `window.transformers` is set) in its index.html `<script
    // type="module">` block — module scripts are deferred, so Dart can reach
    // here before the ESM finishes loading. See `example/web/index.html`.
    await transformersReady.toDart;

    final sw = Stopwatch()..start();
    final (pipe, backend) = await _loadRequested(
      repoId,
      preferredBackend ?? PreferredBackend.gpu,
    );
    if (kDebugMode) {
      edgeAiLog(
        '[OnnxWebInferenceModel/perf] pipeline($repoId, $backend): '
        '${sw.elapsedMilliseconds}ms',
      );
    }
    if (isClosing) {
      // Closed while it loaded: close() found no pipeline to release, so
      // release this one here instead of keeping it (#800). The caller sees
      // the model closed and fails.
      await _disposePipeline(pipe);
      return;
    }
    _pipeline = pipe;
    _tokenizer = pipe.tokenizer;
    _activeBackend = backend;
  }

  /// Loads the pipeline on [requested] through core's fallback loop, as the
  /// native arm does: the order npu → gpu → cpu from [requested] on (only
  /// [requested] without [backendFallback]); npu, which a browser does not
  /// have, is skipped with a notice while backends are left.
  Future<(TransformersPipeline, PreferredBackend)> _loadRequested(
    String repoId,
    PreferredBackend requested,
  ) async {
    const order = [
      PreferredBackend.npu,
      PreferredBackend.gpu,
      PreferredBackend.cpu,
    ];
    final from = order.sublist(order.indexOf(requested));
    final (
      :client,
      :activeBackend,
    ) = await initializeWithBackendFallback<_PipelineSlot>(
      backends: backendFallback ? from : [requested],
      logTag: '[OnnxEngine]',
      createClient: _PipelineSlot.new,
      initializeClient: (slot, backend) async {
        slot.pipeline = await _loadPipeline(
          repoId,
          device: switch (backend) {
            PreferredBackend.gpu => 'webgpu',
            PreferredBackend.cpu => 'wasm',
            PreferredBackend.npu => throw UnsupportedError(
              'a browser has no NPU backend for ONNX models',
            ),
          },
        );
      },
      // A failed load leaves no pipeline to release.
      shutdownClient: (slot) {},
      // A JS failure of `pipeline()` arrives in any shape.
      isAttemptFailure: (_) => true,
      skipAttempt: (backend, _) => backend == PreferredBackend.npu,
      skipNotice: (backend, error, rest) =>
          'npu was requested, but $error — trying '
          '${rest.map((b) => b.name).join(' -> ')} instead. '
          'InferenceModel.activeBackend names what actually ran.',
    );
    return (client.pipeline!, activeBackend);
  }

  Future<TransformersPipeline> _loadPipeline(
    String repoId, {
    required String device,
  }) {
    final options =
        <String, Object?>{'dtype': 'q4', 'device': device}.jsify() as JSObject;
    return transformers
        .pipeline('text-generation'.toJS, repoId.toJS, options)
        .toDart;
  }

  /// Opens a session with a history of its own on the shared pipeline,
  /// independent of [session] and of every other open session; turns of
  /// different sessions are served one at a time.
  ///
  /// Throws [StateError] when [maxConcurrentSessions] sessions are already
  /// open.
  @override
  Future<InferenceModelSession> openEngineSession(
    SessionRequest request,
  ) async {
    final SessionRequest(
      :temperature,
      :randomSeed,
      :topK,
      :topP,
      :loraPath,
      :enableVisionModality,
      :enableAudioModality,
      :systemInstruction,
      :enableThinking,
      :tools,
      :maxOutputTokens,
      :repetitionPenalty,
    ) = request;
    _checkRequest(
      loraPath: loraPath,
      enableVisionModality: enableVisionModality,
      enableAudioModality: enableAudioModality,
      enableThinking: enableThinking,
      tools: tools,
    );
    _checkCap();
    // Checked before the pipeline loads: values it rejects must not load it.
    final sampling = SamplingParams(
      temperature: temperature,
      topK: topK,
      topP: topP,
      randomSeed: randomSeed,
    )..validate();
    _noteIgnoredOnWeb(randomSeed: randomSeed, topP: topP);
    // Counted from the cap check until the session is in [_openSessions]:
    // the await below would otherwise let a second call pass the check.
    _openingSessions++;
    try {
      await _ensurePipeline();
    } finally {
      _openingSessions--;
    }
    // Closed while the pipeline was loading: the model has dropped it.
    if (isClosing) {
      throw StateError('Model was closed while opening a session');
    }
    return _addOpenSession(
      systemInstruction: systemInstruction,
      maxOutputTokens: maxOutputTokens,
      sampling: sampling,
      repetitionPenalty: repetitionPenalty,
    );
  }

  void _checkCap() {
    final cap = maxConcurrentSessions;
    if (cap != null && _openSessions.length + _openingSessions >= cap) {
      throw StateError(
        'Max concurrent sessions ($cap) reached. Close an existing session '
        'before opening a new one. The createSession session is not counted.',
      );
    }
  }

  OnnxWebSession _addOpenSession({
    required String? systemInstruction,
    required int? maxOutputTokens,
    required SamplingParams sampling,
    required double? repetitionPenalty,
  }) {
    late final OnnxWebSession opened;
    opened = OnnxWebSession(
      pipeline: _pipeline!,
      tokenizer: _tokenizer!,
      systemInstruction: systemInstruction,
      maxOutputTokens: maxOutputTokens,
      sampling: sampling,
      repetitionPenalty: repetitionPenalty,
      modelType: modelType,
      generationMutex: generationMutex,
      onClone: _cloneOf,
      onClose: () => _openSessions.remove(opened),
    );
    _openSessions.add(opened);
    return opened;
  }

  /// An open session with [source]'s options and a copy of its history
  /// ([OnnxWebSession.cloneSession]).
  OnnxWebSession _cloneOf(OnnxWebSession source) {
    if (isClosing) {
      throw StateError('Model was closed while cloning a session');
    }
    _checkCap();
    return _addOpenSession(
      systemInstruction: source.systemInstruction,
      maxOutputTokens: source.maxOutputTokens,
      sampling: source.sampling,
      repetitionPenalty: source.repetitionPenalty,
    ).._copyHistoryOf(source);
  }

  /// Transformers.js's `repetition_penalty`, sent with every generation.
  @override
  bool get supportsRepetitionPenalty => true;

  /// [openChat]'s unset model type is this model's own (D8), so a Qwen3
  /// repo chats with Qwen3's thinking rules rather than Gemma's; the rest
  /// are core's defaults: the web session is text-only.
  @override
  ResolvedChatRequest resolveChatRequest(ChatRequest request) =>
      ResolvedChatRequest(
        modelType: request.modelType ?? modelType,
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

  /// None: Transformers.js generation here has no constrained decoding.
  @override
  StructuredOutputSupport get engineStructuredOutputSupport =>
      const StructuredOutputSupport.none(
        'ONNX on the web (Transformers.js) does not enforce a format: it has '
        'no constrained decoding.',
      );

  /// What [createSession] and [openEngineSession] refuse, and what they
  /// accept but do not apply.
  void _checkRequest({
    required String? loraPath,
    required bool? enableVisionModality,
    required bool? enableAudioModality,
    required bool enableThinking,
    required List<Tool> tools,
  }) {
    if (isClosing) {
      throw StateError(
        'Model is closed. Create a new instance to use it again',
      );
    }
    if (loraPath != null) {
      throw UnsupportedError(
        'LoRA weights are not supported on the ONNX web (Transformers.js) '
        'path (loraPath=$loraPath): Transformers.js loads no adapter. Native '
        'ORT-GenAI takes an .onnx_adapter; on the web, use a MediaPipe '
        '.task model with LoRA weights.',
      );
    }
    if (enableVisionModality == true || enableAudioModality == true) {
      throw UnsupportedError(
        'Vision/audio modalities are not supported on the ONNX web '
        '(Transformers.js) session (v1, text-only). Use a MediaPipe .task '
        'or .litertlm model.',
      );
    }
    if (enableThinking && kDebugMode) {
      edgeAiLog(
        '[OnnxWebInferenceModel] enableThinking is not driven by this '
        "engine — the repo's own chat_template decides whether/how a "
        'thinking channel is emitted; ignoring.',
      );
    }
    if (tools.isNotEmpty && kDebugMode) {
      edgeAiLog(
        '[OnnxWebInferenceModel] Native tool calling is not yet wired on '
        'the Transformers.js path — ignoring ${tools.length} tool(s).',
      );
    }
  }

  @override
  Future<InferenceModelSession> createSession({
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
  }) async {
    _checkRequest(
      loraPath: loraPath,
      enableVisionModality: enableVisionModality,
      enableAudioModality: enableAudioModality,
      enableThinking: enableThinking,
      tools: tools,
    );

    // Single-flight guard for concurrent callers; sequential calls fall
    // through and close the previous session before opening a fresh one —
    // same rationale as `OnnxInferenceModel.createSession` (native arm).
    if (_createCompleter case Completer<InferenceModelSession> completer) {
      return completer.future;
    }
    final completer = _createCompleter = Completer<InferenceModelSession>();

    try {
      // Checked first: values it rejects must not cost the live session.
      final sampling = SamplingParams(
        temperature: temperature,
        topK: topK,
        topP: topP,
        randomSeed: randomSeed,
      )..validate();
      _noteIgnoredOnWeb(randomSeed: randomSeed, topP: topP);
      await _ensurePipeline();
      await _session?.close();

      if (isClosing) {
        throw StateError('Model was closed while creating a session');
      }

      late final OnnxWebSession newSession;
      newSession = OnnxWebSession(
        pipeline: _pipeline!,
        tokenizer: _tokenizer!,
        systemInstruction: systemInstruction,
        maxOutputTokens: maxOutputTokens,
        sampling: sampling,
        modelType: modelType,
        generationMutex: generationMutex,
        onClone: _cloneOf,
        onClose: () {
          if (identical(_session, newSession)) _session = null;
        },
      );
      _session = newSession;
      completer.complete(newSession);
    } catch (e, st) {
      completer.completeError(e, st);
    } finally {
      _createCompleter = null;
    }
    return completer.future;
  }

  /// Releases the pipeline's ONNX sessions. A failure is printed (release
  /// builds see it) and not rethrown: the model is closing either way.
  Future<void> _disposePipeline([TransformersPipeline? loaded]) async {
    final pipeline = loaded ?? _pipeline;
    if (pipeline == null) return;
    try {
      await pipeline.disposeIfAvailable();
    } catch (e, st) {
      // ignore: avoid_print
      print(
        '[flutter_edge_ai_onnx] WARNING: releasing the Transformers.js '
        'pipeline failed while the ONNX web model was closing: $e\n$st',
      );
    }
  }

  /// Releases the pipeline. Core has closed every session first (together,
  /// so a session queued on another one's generation sees its close at
  /// once), and so every generation Promise has settled: releasing the
  /// pipeline while Transformers.js may still use it is unsafe. Core's close
  /// bounds the caller's wait at 60 seconds and surfaces its
  /// TimeoutException.
  @override
  Future<void> closeModel() async {
    try {
      // A pipeline still loading is released by _createPipeline when the
      // load ends; wait for it, so close() returns only once it is gone and
      // core never builds the next model beside it (#800). A failed load
      // left nothing to release.
      final loading = _pipelineCompleter;
      if (loading != null) {
        try {
          await loading.future;
        } catch (_) {}
      }
      // Only after every session has closed (so every generation Promise has
      // settled): dropping the reference does not release the ONNX sessions,
      // and each reload then adds the old model's memory on top (#800).
      await _disposePipeline();
    } finally {
      _pipeline = null;
      _tokenizer = null;
      onClose();
    }
  }
}

/// `InferenceModelSession` over a Transformers.js text-generation pipeline.
///
/// Accumulates the FULL chat history as a `List<Map<String, String>>` (each
/// entry `{role, content}`) and re-sends the whole list on every
/// [getResponseAsync] call — the pipeline itself is stateless per call (see
/// [OnnxWebInferenceModel]'s module doc). [addQueryChunk] appends an entry
/// by role (`onnxChatMessage`: a model reply or tool call of a replayed
/// history is `assistant`, everything else `user`); the assistant's streamed
/// reply is appended once generation completes. Consecutive entries of one
/// role go to the pipeline as one message.
base class OnnxWebSession extends InferenceModelSession {
  OnnxWebSession({
    required this.pipeline,
    required this.tokenizer,
    this.systemInstruction,
    this.maxOutputTokens,
    this.sampling = const SamplingParams(),
    this.repetitionPenalty,
    this.modelType = ModelType.general,
    required this.generationMutex,
    this.onClone,
    required this.onClose,
  }) {
    final instruction = systemInstruction;
    if (instruction != null && instruction.isNotEmpty) {
      _history.add({'role': 'system', 'content': instruction});
    }
  }

  final TransformersPipeline pipeline;
  final TransformersTokenizer tokenizer;
  final String? systemInstruction;
  final int? maxOutputTokens;

  /// What the caller set; unset fields keep the repo's generation_config.json.
  final SamplingParams sampling;

  /// Null keeps the repo's generation_config.json value.
  final double? repetitionPenalty;

  /// The model's family: it decides where a replayed call's narration goes
  /// ([onnxChatMessage]).
  final ModelType modelType;

  /// Shared across the owning model — serializes generation. Acquired for
  /// the whole duration of a getResponse(Async) call.
  final Mutex generationMutex;

  /// How the owning model opens a copy of this session; null without one.
  final OnnxWebSession Function(OnnxWebSession source)? onClone;
  final VoidCallback onClose;

  static const int _defaultMaxNewTokens = 512;

  int get _maxNewTokens => maxOutputTokens ?? _defaultMaxNewTokens;

  final List<Map<String, String>> _history = [];

  /// Whether a tool call was added to [_history], and whether the notice that
  /// a history with one did not start with the user has been said.
  bool _sawToolCall = false;
  bool _flatNoted = false;

  /// Set while a generation is in flight; `.interrupt()`ed by
  /// [stopGeneration] / a cancelled subscription / [close].
  InterruptableStoppingCriteria? _activeStoppingCriteria;

  /// How to stop each of this session's turns that is listened to and not
  /// over yet: the one generating, and any still waiting for the mutex.
  final Set<void Function(bool)> _turnStops = {};

  /// Listened turns whose onListen coroutine still owns, or is queued for,
  /// the shared generation mutex. Session close waits for all of them.
  final Set<Completer<void>> _turnSettlements = {};

  /// The turn of this session that is listened to, not over and not
  /// stopped, if any. A session serves one live turn at a time. A stopped
  /// turn frees the session at once: the next turn waits on the mutex for the
  /// stopped generation to settle, then reads the history it left.
  Object? _turnInFlight;

  /// User messages in [_history] that an unfinished turn has taken as its
  /// input, by identity. A turn takes the user messages after the last reply
  /// that no other turn has taken, so a message added for the next turn while
  /// a stopped turn settles stays the next turn's.
  final Set<Map<String, String>> _claimedInput = Set.identity();

  StateError _turnUnderWay() => StateError(
    'A turn of this OnnxWebSession is already under way. Read it to its '
    'end, or stop it, before starting the next one; open another session for '
    'a parallel conversation.',
  );

  void _assertNotClosed() {
    if (isClosing) throw StateError('Session is closed');
  }

  /// Refuses an image, audio or video message ([UnsupportedError]): the
  /// session takes text only.
  @override
  void validateMessage(Message message) {
    if (message.hasImage ||
        message.hasAudio ||
        message.videoFrames.isNotEmpty) {
      throw UnsupportedError(
        'Image/audio/video input is not supported on the ONNX web '
        '(Transformers.js) session (v1, text-only). Use a MediaPipe .task '
        'or .litertlm model.',
      );
    }
  }

  @override
  Future<void> addQueryChunk(Message message) async {
    _assertNotClosed();
    validateMessage(message);
    // By role, as the template's own conversation: a replayed model turn is
    // the assistant's, not a user message (onnxChatMessage).
    if (onnxChatMessage(
          message,
          modelType: modelType,
          fileType: ModelFileType.onnx,
        )
        case final staged?) {
      _history.add(staged);
    }
    if (message.type == MessageType.toolCall) _sawToolCall = true;
  }

  @override
  Future<String> getResponse() async {
    _assertNotClosed();
    final buf = StringBuffer();
    await for (final chunk in getResponseAsync()) {
      buf.write(chunk);
    }
    return buf.toString();
  }

  @override
  Stream<String> getResponseAsync() => _turn().text;

  /// One turn: its text, whether it was stopped — by its own stop
  /// ([stopGeneration] while it was listened to, or a cancelled
  /// subscription), never by another turn's — and what it reports, known once
  /// its generation has run to the end.
  ({
    Stream<String> text,
    bool Function() stopped,
    TurnReport Function() completed,
  })
  _turn() {
    _assertNotClosed();
    if (_turnInFlight != null) throw _turnUnderWay();
    final token = Object();

    final controller = StreamController<String>();
    final replyBuffer = StringBuffer();
    var pendingDeliveries = 0;
    Completer<void>? deliveriesDrained;
    final genSw = Stopwatch()..start();
    int? firstChunkMs;
    var chunkCount = 0;

    // Every token Transformers.js generates, the end-of-sequence one too.
    var tokenCount = 0;
    int? lastToken;
    Duration? firstTokenAt;
    Duration? lastTokenAt;
    TurnReport report = (
      end: TurnEnd.endOfSequence,
      exactEnd: null,
      metrics: null,
    );

    // `mutexHeld` is the SINGLE source of truth for lock ownership — the lock
    // is released exactly once, and only ever while we actually hold it. (An
    // earlier `released` flag that a pre-acquire cancel could set would wedge
    // the lock forever: the flag went true before ownership, so the real
    // post-acquire release then no-op'd — see review.)
    var mutexHeld = false;
    var terminated = false;
    var stoppedByConsumer = false;

    // This turn's user messages, by identity: taken when it is listened to,
    // and again (for messages added while it waited) when it is stopped while
    // waiting or when it snapshots the history.
    final input = <Map<String, String>>[];
    void claimInput() {
      final more = <Map<String, String>>[];
      for (var i = _history.length - 1; i >= 0; i--) {
        final entry = _history[i];
        if (entry['role'] != 'user' || _claimedInput.contains(entry)) break;
        more.add(entry);
      }
      for (final entry in more.reversed) {
        input.add(entry);
        _claimedInput.add(entry);
      }
    }

    // A turn stopped before its first chunk, or one that failed, leaves no
    // trace: its user messages leave the history. A natural empty completion
    // is different: core keeps its input and records no assistant message.
    // Messages another turn took are kept.
    void dropInput() {
      final mine = Set<Map<String, String>>.identity()..addAll(input);
      _history.removeWhere(mine.contains);
      _claimedInput.removeAll(input);
    }

    // The reply goes right after this turn's input, not at the end: a message
    // for the next turn may have been added while this one settled.
    void recordReply(String reply) {
      final entry = {'role': 'assistant', 'content': reply};
      final last = input.isEmpty
          ? -1
          : _history.lastIndexWhere((e) => identical(e, input.last));
      if (last < 0) {
        _history.add(entry);
      } else {
        _history.insert(last + 1, entry);
      }
      _claimedInput.removeAll(input);
    }

    void keepInputWithoutReply() {
      _claimedInput.removeAll(input);
    }

    void releaseMutexIfHeld() {
      if (mutexHeld) {
        mutexHeld = false;
        generationMutex.release();
      }
    }

    void dropPendingDeliveries() {
      pendingDeliveries = 0;
      deliveriesDrained?.complete();
      deliveriesDrained = null;
    }

    // Signal only — never releases the mutex. The onListen coroutine owns
    // release in every terminal path; for an in-flight generation the lock
    // must stay held until the Transformers.js Promise SETTLES (via
    // runGeneration), and for a still-queued turn onListen releases right
    // after it acquires and sees `terminated`. Releasing here would either
    // race a pre-acquire cancel into a deadlock or let a next turn overlap.
    void stop(bool byClose) {
      terminated = true;
      // A paused consumer may hold already-enqueued tokens indefinitely.
      // They are filtered from the returned stream after this flag is set,
      // so neither delivery nor history waits for the consumer to resume.
      dropPendingDeliveries();
      if (!byClose) stoppedByConsumer = true;
      // A stopped turn frees the session: the next turn of it may start now
      // and waits on the mutex for this one to settle. The mutex package
      // (3.1.0) serves waiters first in, first out, so this turn records its
      // reply or drops its input before that next turn reads the history.
      if (identical(_turnInFlight, token)) _turnInFlight = null;
      // Interrupt ONLY when THIS stream owns the running generation: the
      // mutex is model-wide, and this session's criteria may belong to an
      // earlier, stopped turn of it that is still settling.
      if (mutexHeld) {
        _activeStoppingCriteria?.interrupt();
        return;
      }
      // Still waiting for the mutex: end it now rather than when the turn
      // ahead finishes. Messages added up to now are its input; its onListen
      // drops them right after it acquires.
      claimInput();
      if (!controller.isClosed) unawaited(controller.close());
    }

    void onToken(String text) {
      // Transformers.js may invoke the streamer once more after interrupt()
      // and before its Promise settles. That token was not delivered to the
      // stopped consumer, so it must not enter this session's history.
      if (terminated) return;
      firstChunkMs ??= genSw.elapsedMilliseconds;
      chunkCount++;
      if (!controller.isClosed) {
        pendingDeliveries++;
        deliveriesDrained ??= Completer<void>();
        controller.add(text);
      }
    }

    void onTokenIds(JSArray<JSBigInt> ids) {
      tokenCount += ids.length;
      lastToken = jsNumber(ids.toDart.last).toDartInt;
      lastTokenAt = genSw.elapsed;
      firstTokenAt ??= lastTokenAt;
    }

    // Transformers.js stops at an end-of-sequence token or at
    // max_new_tokens (an interrupt is the stop reported apart). A cap reached
    // with the model's end tokens unknown is either: null.
    TurnEnd? exactEnd() {
      if (tokenCount < _maxNewTokens) return TurnEnd.endOfSequence;
      final ends = pipeline.endOfSequenceIds;
      if (ends == null) return null;
      return ends.contains(lastToken)
          ? TurnEnd.endOfSequence
          : TurnEnd.outputLimit;
    }

    TurnMetrics turnMetrics() {
      final first = firstTokenAt;
      final decode = first == null ? Duration.zero : lastTokenAt! - first;
      return TurnMetrics(
        outputTokens: tokenCount,
        timeToFirstToken: first,
        tokensPerSecond: tokenCount > 1 && decode > Duration.zero
            ? (tokenCount - 1) * 1e6 / decode.inMicroseconds
            : null,
      );
    }

    void finishPendingDelivery() {
      if (pendingDeliveries > 0) pendingDeliveries--;
      if (pendingDeliveries == 0) {
        deliveriesDrained?.complete();
        deliveriesDrained = null;
      }
    }

    final deliveredText = StreamTransformer<String, String>.fromHandlers(
      handleData: (text, sink) {
        if (!terminated) {
          replyBuffer.write(text);
          sink.add(text);
        }
        finishPendingDelivery();
      },
    );

    void closeController() {
      if (!controller.isClosed) unawaited(controller.close());
    }

    Future<void> runGeneration(List<Map<String, String>> messages) async {
      final streamerOptions = JSObject()
        ..setProperty('skip_prompt'.toJS, true.toJS)
        ..setProperty('skip_special_tokens'.toJS, true.toJS)
        ..setProperty(
          'callback_function'.toJS,
          ((JSString chunk) => onToken(chunk.toDart)).toJS,
        )
        ..setProperty('token_callback_function'.toJS, onTokenIds.toJS);
      final streamer = TextStreamer(tokenizer, streamerOptions);

      final stoppingCriteria = InterruptableStoppingCriteria();
      _activeStoppingCriteria = stoppingCriteria;

      final messagesJs = messages.jsify();
      final generateOptions = JSObject()
        ..setProperty('max_new_tokens'.toJS, _maxNewTokens.toJS)
        ..setProperty('streamer'.toJS, streamer)
        ..setProperty('stopping_criteria'.toJS, stoppingCriteria);
      // Only what the caller set; the rest comes from the repo's
      // generation_config.json. The seed is not applied on web yet (see
      // _noteIgnoredOnWeb).
      for (final MapEntry(:key, :value) in onnxSearchOptions(
        sampling,
        repetitionPenalty: repetitionPenalty,
      ).entries) {
        if (key == 'random_seed') continue;
        generateOptions.setProperty(key.toJS, value.jsify());
      }

      try {
        final result = pipeline.generate(messagesJs, generateOptions);
        // Await the WHOLE pipeline Promise — a cancel/interrupt stops decoding
        // at the next token boundary, but the Promise only settles a moment
        // later, and the generation mutex MUST stay held until then so a next
        // turn can't overlap this one and clobber `_activeStoppingCriteria`.
        await result.toDart;
      } finally {
        _activeStoppingCriteria = null;
      }
    }

    controller.onListen = () async {
      // Two streams of this session made before either was listened to.
      if (_turnInFlight != null) {
        controller.addError(_turnUnderWay());
        closeController();
        return;
      }
      _turnInFlight = token;
      final settlement = Completer<void>();
      _turnSettlements.add(settlement);
      _turnStops.add(stop);
      // Before the stream closes, so a consumer may start the next turn of
      // this session from the done event.
      void endTurn() {
        _turnStops.remove(stop);
        if (identical(_turnInFlight, token)) _turnInFlight = null;
      }

      claimInput();
      try {
        await generationMutex.acquire();
        mutexHeld = true;
        // Stopped/closed while we were queued behind another turn's lock —
        // release and bail WITHOUT generating.
        if (terminated || controller.isClosed || isClosing) {
          if (terminated) dropInput();
          releaseMutexIfHeld();
          endTurn();
          closeController();
          return;
        }
        // Snapshot history AFTER acquiring the lock: messages added while
        // this turn waited are its input too. (The mutex package, 3.1.0,
        // serves waiters first in, first out, so a turn of this session
        // stopped ahead of this one has recorded its reply or dropped its
        // input by now.)
        claimInput();
        // One message per turn: Gemma 3's template refuses two consecutive
        // messages of one role, which core stages for a tools prompt and its
        // question, and for a replayed history.
        final starts = startOnnxChatOnUser(_history);
        if (_sawToolCall && !identical(starts, _history) && !_flatNoted) {
          _flatNoted = true;
          print(onnxFlatReplayNotice()); // ignore: avoid_print
        }
        final messages = mergeOnnxChatRoles(starts);
        await runGeneration(messages);
        // No token reported: nothing is known about the turn.
        if (tokenCount > 0) {
          final exact = exactEnd();
          report = (
            end: exact ?? TurnEnd.endOfSequence,
            exactEnd: exact,
            metrics: turnMetrics(),
          );
        }
        await (deliveriesDrained?.future ?? Future<void>.value());
        // Record exactly the assistant text streamed before a stop. An empty
        // stopped turn is taken back, while a natural empty completion keeps
        // its input and no assistant message, matching InferenceChat.
        if (replyBuffer.isNotEmpty) {
          recordReply(replyBuffer.toString());
        } else if (terminated) {
          dropInput();
        } else {
          keepInputWithoutReply();
        }
        if (kDebugMode) {
          edgeAiLog(
            '[OnnxWebSession/perf] generation total: '
            '${genSw.elapsedMilliseconds}ms (prefill ${firstChunkMs ?? 0}ms, '
            '$chunkCount chunks)',
          );
        }
        releaseMutexIfHeld();
        endTurn();
        closeController();
      } catch (e, st) {
        // No reply is recorded for a failed turn, so its input goes too: the
        // history keeps alternating. Text still queued behind a paused
        // consumer was never delivered before the failure, so filter it just
        // as stop/close do; otherwise it could arrive after the session has
        // already moved on without that text in its history.
        terminated = true;
        dropPendingDeliveries();
        dropInput();
        releaseMutexIfHeld();
        if (stoppedByConsumer) {
          // Reported as the stop it followed (EngineTurn ends `stopped`), so
          // say what really happened. `print`: edgeAiLog is silent in
          // release.
          // ignore: avoid_print
          print(
            '[flutter_edge_ai_onnx] WARNING: a stopped web generation then '
            'failed: $e',
          );
        }
        endTurn();
        if (!controller.isClosed) {
          controller.addError(e, st);
          closeController();
        }
      } finally {
        endTurn();
        _turnSettlements.remove(settlement);
        if (!settlement.isCompleted) settlement.complete();
      }
    };
    // Also runs once the turn has closed the stream itself; only a cancel
    // before that is the consumer's stop.
    controller.onCancel = () {
      if (!controller.isClosed) stop(false);
    };
    return (
      text: controller.stream.transform(deliveredText),
      stopped: () => stoppedByConsumer,
      completed: () => report,
    );
  }

  /// Exact token count via the pipeline's own tokenizer — NOT an estimate
  /// (unlike the LiteRT-LM web arm, which has no tokenizer access and falls
  /// back to a character-based heuristic). Uses `tokenizer.encode(text)`,
  /// which returns a plain `number[]` (real `.length`) — NOT the tokenizer's
  /// callable form, whose `input_ids` is a Tensor with no usable `.length`.
  @override
  Future<int> sizeInTokens(String text) async {
    return tokenizer.encode(text.toJS).toDart.length;
  }

  /// How the turn ended, for core's chat: a stop is [TurnEnd.stopped], a
  /// close the consumer did not ask for [TurnEnd.closed] (the chat keeps the
  /// partial reply, then raises: decision H).
  ///
  /// Transformers.js resolves the same way at the end of sequence and at
  /// `max_new_tokens` (512 when `maxOutputTokens` is unset); the tokens it
  /// reports to the streamer tell them apart. `exactEnd` is null when the
  /// turn failed, when no token was reported, and when the cap was reached and
  /// the repo names no end token. The metrics count the same tokens, and are
  /// null for a turn that failed or was stopped or closed; Transformers.js
  /// does not report the prompt's tokens, so `inputTokens` is null.
  @override
  EngineTurn startTurn() {
    final turn = _turn();
    return reportedEngineTurn(
      turn.text,
      stopped: turn.stopped,
      closed: () => isClosing,
      completed: turn.completed,
    );
  }

  /// A session with this one's options and a copy of its history, messages
  /// not sent yet included: the pipeline is stateless, so the history is the
  /// whole context. A stopped turn that still settles does so first.
  @override
  Future<InferenceModelSession> cloneSession() async {
    final clone = onClone;
    if (clone == null) return super.cloneSession();
    await Future.wait([
      for (final settlement in _turnSettlements.toList()) settlement.future,
    ]);
    _assertNotClosed();
    return clone(this);
  }

  void _copyHistoryOf(OnnxWebSession source) {
    _history
      ..clear()
      ..addAll(source._history);
    _sawToolCall = source._sawToolCall;
    _flatNoted = source._flatNoted;
  }

  /// Interrupts this session's generation at the next token boundary (not
  /// instantaneous — see [InterruptableStoppingCriteria]'s doc), and ends at
  /// once a turn of it still waiting behind another turn. A turn stopped
  /// before it produced anything takes its user messages out of the
  /// history. A no-op if this session has no turn listened to; another
  /// session's turn is never touched.
  @override
  Future<void> stopGeneration() async {
    for (final stop in _turnStops.toList()) {
      stop(false);
    }
  }

  /// Transformers.js does not surface a benchmark-info API; return empty
  /// metrics — same posture as the LiteRT-LM web arm.
  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> closeSession() async {
    // End queued turns immediately and interrupt the active one, but do not
    // report either as a consumer stop. The shared pipeline is not free until
    // every listened turn has left its mutex-owning coroutine.
    for (final stop in _turnStops.toList()) {
      stop(true);
    }
    // No timeout: returning would let the model release a pipeline that
    // Transformers.js may still use. Core's ModelCloseGate bounds a closing
    // model wait at 60 seconds and surfaces its TimeoutException to the next
    // build.
    await Future.wait([
      for (final settlement in _turnSettlements.toList()) settlement.future,
    ]);
    _history.clear();
    _claimedInput.clear();
    onClose();
  }
}

/// The pipeline one backend attempt loaded, if it did.
final class _PipelineSlot {
  TransformersPipeline? pipeline;
}
