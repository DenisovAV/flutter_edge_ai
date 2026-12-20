// Core's InferenceModel and InferenceModelSession on the web, over
// litertlm_dart's web `Engine` and `Conversation` (`@litert-lm/core` in the
// page): what [FfiInferenceModel] is natively. The runtime — the JS interop,
// the stream pump, the page lock — is litertlm_dart's
// (`src/web/`); this file keeps what core sees: the session cap, the LoRA and
// media refusals, tool results staged as one role-`tool` message, the reply's
// raw JSON for core's tool-call parser, the model-wide generation lock and how
// a turn ended.
//
// The model also keeps the deprecated singleton chat API (createChat) until
// 3.0, so that its tool choice reaches the session.
// ignore_for_file: deprecated_member_use
//
// No dart:js_interop: the engine arrives as a [WebLlmEngine]
// (web/web_llm_engine.dart over litertlm_dart's web `Engine`, a fake in the VM
// tests).

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:litertlm_dart/internal.dart'
    show
        conversationHandle,
        isEndOfTurn,
        liteRtLmWebRuntime,
        messageJson,
        messageRawJson;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;
import 'package:mutex/mutex.dart';

import '../reported_engine_turn.dart';
import '../thinking_token_budget.dart';
import 'chat_request.dart';
import 'core_hints.dart';
import 'history_replay.dart';
import 'session_media.dart';
import 'turn_errors.dart';
import 'user_message.dart';

/// What the web model needs of a loaded engine: conversations with the
/// adapter's resolved sampler, and the engine's close.
abstract interface class WebLlmEngine {
  /// A conversation of [config], with [defaultSamplerConfig] as the model's
  /// own sampler when [config] sets none.
  Future<lm.Conversation> openConversation(
    lm.ConversationConfig config,
    lm.SamplerConfig? defaultSamplerConfig,
  );

  /// Closes every conversation and deletes the engine.
  Future<void> close();
}

/// Web `.litertlm` inference over litertlm_dart's web engine
/// ([liteRtLmWebRuntime] on WebGPU).
///
/// **Limitations:**
/// - Images and audio with `supportImage`/`supportAudio` (the vision encoder
///   on the GPU, the audio encoder on the CPU); without them an image or
///   audio message throws [UnsupportedError] from
///   [LiteRtLmWebSession.addQueryChunk]. `maxNumImages` counts a whole
///   conversation's images on the web.
/// - Thinking reaches the model as `extra_context` with an explicit
///   `enable_thinking` (litertlm_dart's `thinkingContext`), the key the chat
///   templates read — measured on Gemma 4 E2B in Chrome
///   (`web_thinking_test.dart`).
/// - LoRA throws [UnsupportedError]: the web runtime takes no adapter file
///   (native `.litertlm` takes `loraPath` on the CPU and the GPU, on a model
///   exported with LoRA inputs; not on the NPU or a GPU_ARTISAN bundle,
///   litert-community's native `*-gpu.litertlm`).
/// - `stopGeneration()` closes the local stream and stops the runtime's
///   generation (`conversation.cancel()`).
/// - For models over 2 GiB use `WebStorageMode.streaming`: a `cacheApi`
///   install reads the file whole into one `ArrayBuffer`, which browsers cap
///   near 2 GiB; the engine then reads the model as a stream from OPFS.
base class LiteRtLmWebInferenceModel extends InferenceModel {
  LiteRtLmWebInferenceModel({
    required this.createEngine,
    required this.maxTokens,
    required this.modelType,
    this.fileType = ModelFileType.litertlm,
    this.maxConcurrentSessions,
    this.supportImage = false,
    this.supportAudio = false,
    this.thinkingTokenBudget,
    MultimodalOrder? multimodalOrder,
    required this.onClose,
  }) : multimodalOrder =
           multimodalOrder ?? MultimodalOrder.forModelType(modelType);

  /// The engine loads a vision, an audio encoder (core's `supportImage`,
  /// `supportAudio`); a session sends images or audio only then.
  final bool supportImage;
  final bool supportAudio;

  /// The thinking budget of a session that sets none
  /// (`LiteRtLmEngine.thinkingTokenBudget`); null sets none.
  final int? thinkingTokenBudget;

  @override
  bool get supportsThinkingTokenBudget => true;

  /// Where a message's images and audio go around its text.
  final MultimodalOrder multimodalOrder;

  /// Loads the engine, at the first session: the active model's source
  /// resolved by core and handed to litertlm_dart (web/web_llm_engine.dart).
  final Future<WebLlmEngine> Function() createEngine;
  final ModelType modelType;
  @override
  final ModelFileType fileType;
  @override
  final int maxTokens;
  @override
  PreferredBackend? get activeBackend => null;

  /// Cap on concurrent [openSession] sessions; null = unlimited.
  final int? maxConcurrentSessions;
  final VoidCallback onClose;

  WebLlmEngine? _engine;
  LiteRtLmWebSession? _session;
  Completer<InferenceModelSession>? _createCompleter;

  @override
  StructuredOutputSupport get engineStructuredOutputSupport =>
      const StructuredOutputSupport.none(
        'LiteRT-LM web uses $liteRtLmWebRuntime, whose conversation API has '
        'no constrained-decoding option.',
      );

  /// Guards [_ensureEngine] against concurrent calls. Without it, two
  /// overlapping openSession/createSession calls both see `_engine == null`
  /// and both create an engine, leaking the first (JS/WASM + GPU resources)
  /// for the page lifetime.
  Completer<void>? _engineCompleter;

  /// Serializes generation across all sessions on this model — concurrent
  /// contexts, serialized inference, matching the FFI/MediaPipe paths. The
  /// engine is shared WebGPU/WASM state; parallel generations would contend
  /// for the accelerator. Passed to each session.
  final Mutex generationMutex = Mutex();

  /// Sessions opened via [openSession] — detached from the legacy [_session]
  /// singleton. Each owns its own conversation.
  final Set<LiteRtLmWebSession> _openSessions = {};

  @override
  InferenceModelSession? get session => _session;

  /// Open sessions still being built: they count against
  /// [maxConcurrentSessions] from the check on, so two calls that overlap
  /// cannot both pass it.
  int _openingSessions = 0;

  @override
  List<InferenceModelSession> get engineSessions => [
    ?_session,
    ..._openSessions,
  ];

  /// [body], its error with the line in core's terms ([withCoreHintError]).
  static Future<T> _withCoreHint<T>(Future<T> Function() body) async {
    try {
      return await body();
    } catch (e, st) {
      final hinted = withCoreHintError(e);
      if (identical(hinted, e)) rethrow;
      Error.throwWithStackTrace(hinted, st);
    }
  }

  Future<void> _ensureEngine() async {
    if (_engine != null) return;
    // Concurrent-call guard: a second caller awaits the first creation instead
    // of starting its own (which would leak an engine).
    if (_engineCompleter != null) {
      await _engineCompleter!.future;
      return;
    }
    final completer = _engineCompleter = Completer<void>();
    try {
      _engine = await _withCoreHint(createEngine);
      completer.complete();
    } catch (e, st) {
      _engineCompleter = null; // allow retry
      // Only a concurrent caller or a close listens to it; this one rethrows.
      completer.future.ignore();
      completer.completeError(e, st);
      rethrow;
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
  }) => _createSingletonSession(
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
  );

  /// Whether the engine loaded the vision, audio encoder: the model was
  /// loaded with it (the web engine refuses a load whose requested encoder
  /// the runtime does not report).
  bool get _imageLoaded => supportImage;
  bool get _audioLoaded => supportAudio;

  /// Whether a chat or session opened with [asked] takes images (audio):
  /// [sessionTakesMedium] over this model's default and the loaded encoder,
  /// the one rule every chat and session of this model goes by.
  bool _takesImage(bool? asked) => sessionTakesMedium(
    openedWith: asked,
    modelDefault: supportImage,
    loaded: _imageLoaded,
  );
  bool _takesAudio(bool? asked) => sessionTakesMedium(
    openedWith: asked,
    modelDefault: supportAudio,
    loaded: _audioLoaded,
  );

  /// [openChat]'s unset values are this model's own, as [createChat] fills
  /// them; images and audio only where the engine loaded that encoder
  /// ([sessionTakesMedium]), so the chat reports what its session takes.
  @override
  ResolvedChatRequest resolveChatRequest(ChatRequest request) =>
      resolveLiteRtLmChatRequest(
        request,
        modelType: modelType,
        supportImage: supportImage,
        supportAudio: supportAudio,
        imageLoaded: _imageLoaded,
        audioLoaded: _audioLoaded,
      );

  /// Core's legacy [createChat], with its [toolChoice] reaching the session
  /// as [openEngineSession] takes it.
  @override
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
    ModelType? modelType,
    ToolChoice toolChoice = ToolChoice.auto,
    int? maxFunctionBufferLength,
    String? systemInstruction,
    int? maxOutputTokens,
  }) async {
    chat = InferenceChat(
      sessionCreator: () => _createSingletonSession(
        temperature: temperature,
        randomSeed: randomSeed,
        topK: topK,
        topP: topP,
        loraPath: loraPath,
        enableVisionModality: supportImage ?? this.supportImage,
        enableAudioModality: supportAudio ?? this.supportAudio,
        systemInstruction: systemInstruction,
        enableThinking: enableThinking,
        tools: tools,
        maxOutputTokens: maxOutputTokens,
        toolChoice: toolChoice,
      ),
      maxTokens: maxTokens,
      tokenBuffer: tokenBuffer,
      // What the chat's session takes, as resolveChatRequest reports it.
      supportImage: _takesImage(supportImage),
      supportAudio: _takesAudio(supportAudio),
      supportsFunctionCalls: supportsFunctionCalls ?? false,
      maxFunctionBufferLength:
          maxFunctionBufferLength ?? defaultMaxFunctionBufferLength,
      tools: tools,
      enableThinking: enableThinking,
      modelType: modelType ?? this.modelType,
      fileType: fileType,
      toolChoice: toolChoice,
      systemInstruction: systemInstruction,
    );
    await chat!.initSession();
    return chat!;
  }

  Future<InferenceModelSession> _createSingletonSession({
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
    ToolChoice toolChoice = ToolChoice.auto,
  }) async {
    if (isClosing) {
      throw StateError(
        'Model is closed. Create a new instance to use it again',
      );
    }
    if (loraPath != null) {
      throw UnsupportedError(
        'LoRA weights are not supported on the .litertlm web path '
        '(loraPath=$loraPath): $liteRtLmWebRuntime takes no adapter file. '
        '.litertlm LoRA runs natively on the CPU and the GPU on a model '
        'exported with LoRA inputs (not on the NPU or GPU_ARTISAN bundles, '
        "litert-community's native *-gpu.litertlm); on the web, remove "
        'loraPath or use a MediaPipe .task model.',
      );
    }
    final sessionTools = _toolChoiceTools(toolChoice, tools);
    // Resolved before anything loads: values it rejects must not load the
    // engine.
    final explicit = SamplingParams(
      temperature: temperature,
      topK: topK,
      topP: topP,
      randomSeed: randomSeed,
    );
    final sampling = _resolveSampling(explicit, thinking: enableThinking);

    // Single-flight guard for concurrent callers only, as natively (#308): a
    // sequential call replaces the session it gave before, so a later
    // createChat's tools and tool choice reach the runtime.
    if (_createCompleter case Completer<InferenceModelSession> completer) {
      return completer.future;
    }
    final completer = _createCompleter = Completer<InferenceModelSession>();
    final sessionSw = Stopwatch()..start();

    try {
      // The previous singleton session is closed before the next one is
      // built: its conversation goes, and the new one starts empty.
      // Listed in [session] until its close has ended (its close hook clears
      // it, also when the close fails), so the model's close finds it. One
      // already closed is not closed again.
      final previous = _session;
      if (previous != null && !previous.isClosed) await previous.close();
      // The model may have closed meanwhile, and its teardown nulls the
      // engine: refuse as the other paths do, before touching it.
      if (isClosing) {
        throw StateError('Model was closed while creating a session');
      }
      await _ensureEngine();
      Future<lm.Conversation> open([
        List<lm.Message> initialMessages = const [],
      ]) => _buildConversation(
        explicit: explicit,
        sampling: sampling,
        systemInstruction: systemInstruction,
        enableThinking: enableThinking,
        thinkingTokenBudget: thinkingTokenBudget,
        tools: sessionTools,
        maxOutputTokens: maxOutputTokens,
        initialMessages: initialMessages,
      );
      final conversation = await open();
      // Closed while the engine or the conversation was being created: the
      // model has closed (or is closing) its engine.
      if (isClosing) {
        await conversation.close();
        throw StateError('Model was closed while creating a session');
      }

      late final LiteRtLmWebSession session;
      session = _session = LiteRtLmWebSession(
        conversation: conversation,
        reopenWith: open,
        declaresTools: sessionTools.isNotEmpty,
        modelType: modelType,
        fileType: fileType,
        generationMutex: generationMutex,
        maxOutputTokens: maxOutputTokens,
        supportImage: _takesImage(enableVisionModality),
        supportAudio: _takesAudio(enableAudioModality),
        multimodalOrder: multimodalOrder,
        // Identity-guarded: a late close of a replaced session must not
        // forget the newer one.
        onClose: () {
          if (identical(_session, session)) _session = null;
        },
      );

      completer.complete(session);
      _createCompleter = null;
      if (kDebugMode) {
        edgeAiLog(
          '[LiteRtLmWebInferenceModel/perf] createSession total: ${sessionSw.elapsedMilliseconds}ms',
        );
      }
      return session;
    } catch (e, st) {
      // Only a concurrent caller listens to it; this one rethrows.
      completer.future.ignore();
      completer.completeError(e, st);
      _createCompleter = null;
      rethrow;
    }
  }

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
      :toolChoice,
    ) = request;
    final sessionTools = _toolChoiceTools(toolChoice, tools);
    if (isClosing) {
      throw StateError(
        'Model is closed. Create a new instance to use it again',
      );
    }
    if (loraPath != null) {
      throw UnsupportedError(
        'LoRA weights are not supported on the .litertlm web path: '
        '$liteRtLmWebRuntime takes no adapter file. .litertlm LoRA runs '
        'natively on the CPU and the GPU on a model exported with LoRA '
        'inputs (not on the NPU or GPU_ARTISAN bundles, litert-community\'s '
        'native *-gpu.litertlm); on the web, remove loraPath or use a '
        'MediaPipe .task model.',
      );
    }
    checkThinkingTokenBudget(request.thinkingTokenBudget);
    _checkSessionCap();

    // Resolved before anything loads: values it rejects must not load the
    // engine.
    final explicit = SamplingParams(
      temperature: temperature,
      topK: topK,
      topP: topP,
      randomSeed: randomSeed,
    );
    final sampling = _resolveSampling(explicit, thinking: enableThinking);
    Future<lm.Conversation> open([
      List<lm.Message> initialMessages = const [],
    ]) => _buildConversation(
      explicit: explicit,
      sampling: sampling,
      systemInstruction: systemInstruction,
      enableThinking: enableThinking,
      thinkingTokenBudget: request.thinkingTokenBudget ?? thinkingTokenBudget,
      tools: sessionTools,
      maxOutputTokens: maxOutputTokens,
      initialMessages: initialMessages,
    );
    final conversation = await _openConversation(() async {
      await _ensureEngine();
      return open();
    });
    late final LiteRtLmWebSession session;
    session = LiteRtLmWebSession(
      conversation: conversation,
      reopenWith: open,
      cloneWith: _cloneSession,
      declaresTools: sessionTools.isNotEmpty,
      modelType: modelType,
      fileType: fileType,
      generationMutex: generationMutex,
      maxOutputTokens: maxOutputTokens,
      supportImage: _takesImage(enableVisionModality),
      supportAudio: _takesAudio(enableAudioModality),
      multimodalOrder: multimodalOrder,
      onClose: () => _openSessions.remove(session),
    );
    _openSessions.add(session);
    return session;
  }

  /// A [StateError] when [maxConcurrentSessions] sessions are open or being
  /// opened.
  void _checkSessionCap() {
    final cap = maxConcurrentSessions;
    if (cap != null && _openSessions.length + _openingSessions >= cap) {
      throw StateError(
        'Max concurrent sessions ($cap) reached. Close an existing session '
        'before opening a new one.',
      );
    }
  }

  /// The conversation [open] makes for one more open session, counted against
  /// the cap meanwhile: the awaits would otherwise let a second call pass the
  /// check.
  Future<lm.Conversation> _openConversation(
    Future<lm.Conversation> Function() open,
  ) async {
    _openingSessions++;
    final lm.Conversation conversation;
    try {
      conversation = await open();
    } finally {
      _openingSessions--;
    }
    // Closed while the engine or the conversation was being created: the
    // model has closed (or is closing) its engine.
    if (isClosing) {
      await conversation.close();
      throw StateError('Model was closed while opening a session');
    }
    return conversation;
  }

  /// A copy of [source] over a clone of its conversation: one more open
  /// session.
  Future<InferenceModelSession> _cloneSession(LiteRtLmWebSession source) async {
    _checkSessionCap();
    final conversation = await _openConversation(source.conversation.clone);
    late final LiteRtLmWebSession session;
    session = source._copyOver(
      conversation,
      onClose: () => _openSessions.remove(session),
    );
    _openSessions.add(session);
    return session;
  }

  /// The web runtime cannot read a bundle's sampler, so an unset field comes
  /// from the family defaults; the models published for web (Gemma 4, Gemma
  /// 3n) ship no sampler of their own. Throws an [ArgumentError] for a value
  /// no engine can sample with.
  ResolvedSampling _resolveSampling(
    SamplingParams explicit, {
    required bool thinking,
  }) => SamplingParams.resolve(
    explicit,
    modelType: modelType,
    thinking: thinking,
  );

  /// The tools a session's conversation gets for core's [toolChoice]:
  /// none for [ToolChoice.none], so the model never sees them, as natively.
  /// [ToolChoice.required] without tools is an [ArgumentError]. The page's
  /// `@litert-lm/core` 0.21.0 takes no per-message tool choice, so on a model
  /// whose tools the runtime renders (Gemma 4, FunctionGemma) required
  /// answers as auto; on the others core's tools prompt carries it.
  List<Tool> _toolChoiceTools(ToolChoice toolChoice, List<Tool> tools) {
    if (toolChoice == ToolChoice.required && tools.isEmpty) {
      throw ArgumentError.value(
        toolChoice,
        'toolChoice',
        'ToolChoice.required needs at least one tool',
      );
    }
    return toolChoice == ToolChoice.none ? const <Tool>[] : tools;
  }

  /// A conversation for a session. The resolved sampling is the caller's
  /// choice when [explicit] sets any of it, else the model's default; the
  /// split is kept as natively, and on the web the two reach the runtime
  /// alike. Tools go to the runtime only for the models whose tool calling
  /// LiteRT-LM runs natively (Gemma 4, FunctionGemma), the same predicate as
  /// the native path and as core's chat, so the declarations are rendered
  /// exactly once.
  Future<lm.Conversation> _buildConversation({
    required SamplingParams explicit,
    required ResolvedSampling sampling,
    String? systemInstruction,
    required bool enableThinking,
    required int? thinkingTokenBudget,
    required List<Tool> tools,
    int? maxOutputTokens,
    List<lm.Message> initialMessages = const [],
  }) {
    final sampler = lm.SamplerConfig(
      topK: sampling.topK,
      topP: sampling.topP,
      temperature: sampling.temperature,
      seed: sampling.randomSeed,
    );
    final nativeTools =
        tools.isNotEmpty &&
        FunctionCallParser.usesSdkPassthrough(modelType, fileType: fileType);
    return _engine!.openConversation(
      lm.ConversationConfig(
        systemInstruction: systemInstruction,
        initialMessages: initialMessages,
        // Core runs the calls: every reply with calls reaches its parser.
        automaticToolCalling: false,
        tools: [
          if (nativeTools)
            for (final tool in tools)
              lm.Tool(
                name: tool.name,
                description: tool.description,
                parameters: tool.parameters,
              ),
        ],
        samplerConfig: explicit.isEmpty ? null : sampler,
        maxOutputTokens: maxOutputTokens,
        thinkingConfig: lm.ThinkingConfig(
          enableThinking: enableThinking,
          thinkingTokenBudget: thinkingTokenBudget,
        ),
      ),
      explicit.isEmpty ? sampler : null,
    );
  }

  /// Deletes the web engine. Core has closed every session of this model
  /// first; an engine still loading is closed once it has loaded: nobody
  /// else would close it.
  @override
  Future<void> closeModel() async {
    if (_engineCompleter case final loading? when !loading.isCompleted) {
      try {
        await loading.future;
      } catch (_) {
        // A failed load left no engine to close.
      }
    }
    _openSessions.clear();
    try {
      await _engine?.close();
    } catch (e) {
      // Release builds see it: the engine's memory may stay in the page.
      // ignore: avoid_print
      print(
        '[flutter_edge_ai_litertlm] WARNING: closing the web engine failed: $e',
      );
    } finally {
      _engine = null;
      onClose();
    }
  }
}

/// A session over one [lm.Conversation]: core's staging of query chunks, the
/// raw reply JSON native tool models leave for core's parser, the model-wide
/// generation lock and the turn's end. Mirrors `FfiInferenceModelSession`.
base class LiteRtLmWebSession extends InferenceModelSession
    with RawSdkResponseSession {
  LiteRtLmWebSession({
    required this._conversation,
    this.reopenWith,
    this.cloneWith,
    required this.declaresTools,
    required this.modelType,
    required this.fileType,
    required this.generationMutex,
    required this.onClose,
    this.maxOutputTokens,
    this.supportImage = false,
    this.supportAudio = false,
    this.multimodalOrder = const MultimodalOrder(),
  });

  /// This session over [conversation], a clone of its own, with the messages
  /// staged for the next turn; [onClose] is the copy's.
  LiteRtLmWebSession _copyOver(
    lm.Conversation conversation, {
    required VoidCallback onClose,
  }) =>
      LiteRtLmWebSession(
          conversation: conversation,
          reopenWith: reopenWith,
          cloneWith: cloneWith,
          declaresTools: declaresTools,
          modelType: modelType,
          fileType: fileType,
          generationMutex: generationMutex,
          maxOutputTokens: maxOutputTokens,
          supportImage: supportImage,
          supportAudio: supportAudio,
          multimodalOrder: multimodalOrder,
          onClose: onClose,
        )
        .._queryBuffer.write(_queryBuffer)
        .._stagedMessages.addAll(_stagedMessages)
        .._tookTurn = _tookTurn
        .._lastReplyStopped = _lastReplyStopped
        .._pendingImages.addAll(_pendingImages)
        .._pendingAudio = _pendingAudio
        .._pendingToolResponses.addAll(_pendingToolResponses)
        .._stagedNonToolContent = _stagedNonToolContent;

  /// Makes a copy of a session ([cloneSession]); null refuses one.
  final Future<InferenceModelSession> Function(LiteRtLmWebSession source)?
  cloneWith;

  /// This session sends images, audio: it was opened with them and its
  /// engine loaded that encoder.
  final bool supportImage;
  final bool supportAudio;

  /// Where a message's images and audio go around its text.
  final MultimodalOrder multimodalOrder;

  final List<Uint8List> _pendingImages = [];
  Uint8List? _pendingAudio;

  /// The session's conversation: the one it was opened with, until a first
  /// turn that replays a history opens it again from that history.
  lm.Conversation get conversation => _conversation;
  lm.Conversation _conversation;

  /// Opens the session's conversation again, its configuration unchanged,
  /// starting from a history (`initialMessages`); null replays every history
  /// as one user message.
  final Future<lm.Conversation> Function(List<lm.Message> initialMessages)?
  reopenWith;

  /// The messages staged for the next turn, as they were given: a first turn
  /// that replays a history sends them by role ([liteRtLmReplay]).
  final List<Message> _stagedMessages = [];

  /// Whether a turn has been taken: only the first one may open the
  /// conversation again from a history.
  bool _tookTurn = false;

  /// Why the conversation could not be opened again from a replayed history:
  /// the session holds no live conversation then (the one it had is closed),
  /// and says why to every turn after it, as natively.
  ({Object error, StackTrace stack})? _reopenFailure;

  /// Whether the session was opened with tools. Without, a tool response is
  /// sent as user text, as for a model whose tool calling runs in Dart:
  /// LiteRT-LM refuses a tool message on a conversation that declares no
  /// tools.
  final bool declaresTools;
  final ModelType modelType;
  final ModelFileType fileType;

  /// Shared across all sessions of the owning model — serializes generation
  /// (concurrent contexts, serialized inference). Held for the whole of a
  /// getResponse(Async) call.
  final Mutex generationMutex;
  final VoidCallback onClose;

  /// The cap on each reply, which decides what a completed turn reports.
  final int? maxOutputTokens;

  /// [stopGeneration] was called during the current turn.
  bool _stopAsked = false;

  /// The last reply was stopped before its end.
  bool _lastReplyStopped = false;

  final StringBuffer _queryBuffer = StringBuffer();
  bool _isCancelled = false;

  /// Whether LiteRT-LM runs this model's tool calling natively (Gemma 4, and
  /// FunctionGemma); see [FunctionCallParser.usesSdkPassthrough].
  late final bool _nativeTools = FunctionCallParser.usesSdkPassthrough(
    modelType,
    fileType: fileType,
  );

  /// Tool results staged since the last generation, for [_nativeTools] models.
  final List<({String name, Object? response})> _pendingToolResponses = [];

  /// Whether anything other than a tool result was staged for this turn.
  bool _stagedNonToolContent = false;

  /// Last full raw JSON response from SDK — native tool models only.
  /// chat.dart reads it via [lastRawResponse] and runs
  /// [SdkResponseParser.extractToolCalls] on it before falling back to text
  /// extraction.
  String? _lastRawResponse;

  @override
  String? get lastRawResponse => _lastRawResponse;

  void _assertNotClosed() {
    if (isClosing) throw StateError('Session is closed');
  }

  /// Whether [message] goes to the runtime as a tool result: a tool
  /// response on a conversation that declares its tools.
  bool _sendsToolResult(Message message) =>
      _nativeTools && declaresTools && message.type == MessageType.toolResponse;

  /// Refuses video, an image without [supportImage] and audio without
  /// [supportAudio] ([UnsupportedError]: dropping the bytes would let the
  /// model answer about media it never received), and a tool result without
  /// [Message.toolName] ([ArgumentError]).
  @override
  void validateMessage(Message message) {
    if (sessionMediaRefusal(
          message,
          supportImage: supportImage,
          supportAudio: supportAudio,
          supportVideo: false,
          web: true,
        )
        case final refusal?) {
      throw refusal;
    }
    if (_sendsToolResult(message) && message.toolName == null) {
      throw ArgumentError.value(
        message,
        'message',
        'A tool response needs toolName: the runtime formats the result as '
            'response:NAME{...}, and without a name it answers no call',
      );
    }
  }

  /// Stages [message] for the next turn, after [validateMessage]: a refused
  /// message is refused before anything is staged, so the next turn is
  /// unchanged.
  @override
  Future<void> addQueryChunk(Message message) async {
    _assertNotClosed();
    validateMessage(message);
    final prompt = message.transformToReplayPrompt(
      type: modelType,
      fileType: fileType,
    );
    _queryBuffer.write(prompt);
    _stagedMessages.add(message);
    if (_sendsToolResult(message)) {
      _pendingToolResponses.add((
        name: message.toolName!,
        response: SdkResponseParser.toolResponsePayload(message.text),
      ));
    } else if (prompt.isNotEmpty || message.hasImage || message.hasAudio) {
      _stagedNonToolContent = true;
    }
    // As natively: a message's images are [Message.images] when it has any,
    // else its [Message.imageBytes] (the factories set both to one photo).
    if (message.hasImage) {
      if (message.images.isNotEmpty) {
        _pendingImages.addAll(message.images);
      } else if (message.imageBytes case final image?) {
        _pendingImages.add(image);
      }
    }
    if (message.audioBytes case final audio? when message.hasAudio) {
      _pendingAudio = audio;
    }
  }

  /// The turn's message: the staged tool results as one role-`tool` message
  /// when they are the whole turn (the only shape after which the template
  /// continues the model's own turn), else the staged text as a user message.
  /// A turn that also carries user text is a user message, and the results
  /// stay in its text. litertlm_dart then sends the tool message to the
  /// page's runtime as user text (`Tool <name> returned: <JSON>`), which it
  /// answers where the tool message mostly got no reply.
  ///
  /// The session's first turn, when what was staged replays a history (a
  /// model message among it), is sent by role instead, as natively:
  /// [history] goes to a conversation opened again from it
  /// ([liteRtLmReplay]).
  ({lm.Message message, List<lm.Message>? history}) _takeTurnMessage(
    String text,
  ) {
    final replay = !_tookTurn && reopenWith != null
        ? liteRtLmReplay(
            _stagedMessages,
            modelType: modelType,
            fileType: fileType,
            sendsToolResults: _nativeTools && declaresTools,
            order: multimodalOrder,
          )
        : null;
    if (replay == null && !_tookTurn && reopenWith != null) {
      if (liteRtLmFlatReplayNotice(_stagedMessages) case final notice?) {
        print(notice); // ignore: avoid_print
      }
    }
    _tookTurn = true;
    _stagedMessages.clear();
    final onlyTools =
        _pendingToolResponses.isNotEmpty && !_stagedNonToolContent;
    final message = onlyTools
        ? lm.Message.tool([
            for (final r in _pendingToolResponses)
              lm.Content.toolResponse(r.name, r.response),
          ])
        : liteRtLmUserMessage(
            text,
            images: List.of(_pendingImages),
            audio: _pendingAudio,
            order: multimodalOrder,
          );
    _pendingImages.clear();
    _pendingAudio = null;
    _pendingToolResponses.clear();
    _stagedNonToolContent = false;
    return replay == null
        ? (message: message, history: null)
        : (message: replay.send, history: replay.history);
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
  Stream<String> getResponseAsync() => _response(_TurnEndMarker());

  /// The reply of the message staged now; [marker] takes what the runtime
  /// says at its end.
  Stream<String> _response(_TurnEndMarker marker) {
    _assertNotClosed();
    if (_reopenFailure case final failed?) {
      return Stream<String>.error(failed.error, failed.stack);
    }
    final (:message, :history) = _takeTurnMessage(_queryBuffer.toString());
    _queryBuffer.clear();
    _isCancelled = false;

    final controller = StreamController<String>();
    // Runs through the wait for another session's reply, as natively.
    final genSw = Stopwatch();
    int? firstChunkMs;
    var chunkCount = 0;

    // Serialize generation across all sessions of this model. Acquired before
    // the turn starts (in onListen) and released exactly once in every
    // terminal path (done / error / stop / consumer cancel) so an abandoned
    // stream can't hold the lock forever. The runtime holds the page until
    // the turn has really ended; the next message waits for that there.
    var mutexHeld = false;
    var released = false;
    void releaseMutex() {
      if (released) return;
      released = true;
      if (mutexHeld) generationMutex.release();
    }

    // Native tool models mirror FfiInferenceModelSession.getResponseAsync —
    // every raw chunk is appended so chat.dart can run
    // SdkResponseParser.extractToolCalls on the assembled JSON. Other model
    // types skip accumulation and `_lastRawResponse` stays null.
    final accumulateRaw = _nativeTools;
    final rawBuffer = accumulateRaw ? StringBuffer() : null;
    if (accumulateRaw) {
      _lastRawResponse = null;
    }

    StreamSubscription<lm.Message>? turn;
    // Ends this reply now and lets the conversation wind the turn down: a
    // stop or a consumer that left.
    void letGo() {
      releaseMutex();
      if (!controller.isClosed) controller.close();
      final sub = turn;
      turn = null;
      if (sub != null) {
        _lastReplyStopped = true;
        // The conversation winds the turn down on its own.
        unawaited(sub.cancel());
      }
    }

    controller.onListen = () async {
      genSw.start();
      try {
        await generationMutex.acquire();
        mutexHeld = true;
        if (_isCancelled || controller.isClosed) {
          letGo();
          return;
        }
        // A turn before this one may have failed to open the conversation
        // again: there is none to send into.
        if (_reopenFailure case final failed?) {
          Error.throwWithStackTrace(failed.error, failed.stack);
        }
        if (history != null) {
          // The conversation the session opened with has sent nothing: it is
          // replaced by one opened from the history, under the lock, since
          // the page runs one runtime call at a time.
          final lm.Conversation reopened;
          try {
            await conversation.close();
            reopened = await reopenWith!(history);
          } catch (error, stack) {
            _reopenFailure = (error: error, stack: stack);
            rethrow;
          }
          if (isClosing) {
            await reopened.close();
            throw LiteRtLmSessionClosedError(
              'The session was closed before this turn was sent.',
            );
          }
          _conversation = reopened;
          genSw.reset();
          if (_isCancelled || controller.isClosed) {
            letGo();
            return;
          }
        }
        turn = conversation
            .sendMessageStream(message)
            .listen(
              (piece) {
                if (controller.isClosed) return;
                if (_isCancelled) {
                  letGo();
                  return;
                }
                if (isEndOfTurn(piece)) {
                  marker.last = piece;
                  return;
                }
                if (firstChunkMs == null) {
                  // A tool call comes whole, long after the first token.
                  if (piece.toolCalls.isEmpty) {
                    marker.timeToFirstToken = genSw.elapsed;
                  }
                  firstChunkMs = genSw.elapsedMilliseconds;
                  if (kDebugMode) {
                    edgeAiLog(
                      '[LiteRtLmWebSession/perf] time-to-first-chunk: ${firstChunkMs}ms',
                    );
                  }
                }
                chunkCount++;
                // The chunk's JSON as the runtime streamed it, the shape
                // liblitert_lm streams natively: both engines then read it
                // with the shared SdkTextExtractor.
                final json =
                    messageRawJson(piece) ?? jsonEncode(messageJson(piece));
                rawBuffer?.write(json);
                try {
                  final text = SdkTextExtractor.extractTextFromResponse(json);
                  if (text.isNotEmpty) controller.add(text);
                } catch (e, st) {
                  controller.addError(e, st);
                  letGo();
                }
              },
              onError: (Object error, StackTrace st) {
                turn = null;
                releaseMutex();
                if (controller.isClosed) return;
                // As natively: a close is LiteRtLmSessionClosedError, which
                // startTurn reads as TurnEnd.closed; a failure is what the
                // runtime threw, with its line in core's terms.
                controller.addError(coreTurnError(error), st);
                controller.close();
              },
              onDone: () {
                turn = null;
                _lastReplyStopped = _isCancelled;
                if (!_isCancelled) {
                  if (accumulateRaw) {
                    _lastRawResponse = rawBuffer!.toString();
                  }
                  if (kDebugMode) {
                    edgeAiLog(
                      '[LiteRtLmWebSession/perf] generation total: '
                      '${genSw.elapsedMilliseconds}ms (prefill '
                      '${firstChunkMs ?? 0}ms, $chunkCount chunks)',
                    );
                  }
                }
                releaseMutex();
                if (!controller.isClosed) controller.close();
              },
            );
      } catch (e, st) {
        releaseMutex();
        if (!controller.isClosed) {
          controller.addError(e, st);
          await controller.close();
        }
      }
    };
    controller.onCancel = () {
      _isCancelled = true;
      letGo();
    };
    return controller.stream;
  }

  /// Approximate token count. `@litert-lm/core` exposes no tokenizer, so
  /// unlike the FFI arm — which asks the model's own — this can only
  /// estimate.
  ///
  /// Two characters per token, not four, for the same reason the FFI arm's
  /// fallback uses it: undercounting overruns the native KV cache, while
  /// overcounting only trims history early. Four was measured at 0.44x on
  /// Chinese against gemma-4-E2B-it, i.e. wrong in the crash direction.
  @override
  Future<int> sizeInTokens(String text) async => (text.length / 2).ceil();

  /// How the turn ended, for core's chat: a stop is [TurnEnd.stopped], a
  /// close the consumer did not ask for [TurnEnd.closed] (the chat keeps the
  /// partial reply, then raises: decision H). A completed turn reports what
  /// the runtime's finish reason says ([liteRtLmExactTurnEnd]).
  @override
  EngineTurn startTurn() {
    _stopAsked = false;
    final marker = _TurnEndMarker();
    return reportedEngineTurn(
      _response(marker),
      stopped: () => _stopAsked,
      closed: () => isClosing,
      isCloseError: (error) => error is LiteRtLmSessionClosedError,
      // As natively: a turn the runtime refused for a full context window
      // ends at the context limit.
      completed: () => liteRtLmTurnReport(
        conversationHandle(conversation).lastTurnEnd,
        finishReason: marker.last?.finishReason,
        maxOutputTokens: maxOutputTokens,
        // As natively: only a reply that reached its end has numbers.
        metrics: marker.last == null
            ? null
            : liteRtLmTurnMetricsOfStats(
                marker.last!.executorStats,
                timeToFirstToken: marker.timeToFirstToken,
              ),
      ),
    );
  }

  /// [startTurn] for [ToolChoice.auto] over all the session's tools, which is
  /// what a message gets anyway; the web runtime applies no other choice.
  @override
  EngineTurn startTurnWith(TurnOptions options) {
    if (_nativeTools &&
        declaresTools &&
        options.toolChoice == ToolChoice.auto &&
        options.allowedTools == null) {
      return startTurn();
    }
    final refusal = !_nativeTools
        ? 'this model reads its tools from a prompt, which the choice was '
              'written into'
        : !declaresTools
        ? 'the session was opened without tools'
        : options.allowedTools != null
        ? '$liteRtLmWebRuntime has no allowedTools. Open a chat with those '
              'tools'
        : '$liteRtLmWebRuntime has no tool choice. Use ToolChoice.auto';
    throw UnsupportedError(
      'toolChoice and allowedTools cannot be set for one message on the web: '
      '$refusal',
    );
  }

  /// The runtime's count; null after a stop until a reply reaches its end, as
  /// natively: the runtime counts no stopped conversation.
  @override
  Future<int?> contextTokens() async {
    _assertNotClosed();
    if (_reopenFailure case final failed?) {
      Error.throwWithStackTrace(failed.error, failed.stack);
    }
    final count = await conversation.getTokenCount();
    return _lastReplyStopped ? null : count;
  }

  @override
  Future<InferenceModelSession> cloneSession() {
    final clone = cloneWith;
    if (clone == null) return super.cloneSession();
    if (_reopenFailure case final failed?) {
      return Future.error(failed.error, failed.stack);
    }
    return clone(this);
  }

  /// Stops the in-flight generation both locally (closes the Dart stream at
  /// its next chunk) and in the runtime (`conversation.cancel()`). A reply
  /// stopped before its end leaves the runtime conversation refusing every
  /// later send, so litertlm_dart sends the next message to one rebuilt from
  /// the history, the stopped reply's text kept.
  @override
  Future<void> stopGeneration() async {
    _stopAsked = true;
    _isCancelled = true;
    conversation.cancel();
  }

  /// LiteRT-LM web does not surface benchmark info; return empty metrics.
  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  /// Stops any generation in flight and waits for the runtime to have ended
  /// it (at most 30 s), so the owning model deletes its engine only after
  /// nothing is suspended inside the page's WebAssembly module any more.
  /// Core calls it once, from [close].
  @override
  Future<void> closeSession() async {
    _isCancelled = true;
    try {
      // Waits for the runtime to have ended the turn and freed the
      // conversation; fails when a stopped turn never ended (the page is then
      // unusable, and says so).
      await conversation.close();
    } finally {
      _queryBuffer.clear();
      _stagedMessages.clear();
      onClose();
    }
  }
}

/// What one reply leaves for its report.
final class _TurnEndMarker {
  /// The end-of-turn marker; null until the runtime sent it.
  lm.Message? last;

  /// From the send to the reply's first chunk.
  Duration? timeToFirstToken;
}
