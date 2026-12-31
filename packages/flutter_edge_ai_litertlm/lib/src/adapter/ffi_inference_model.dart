// The decider SPI (InferenceModel.readDecisionSection, openOptionScorer) is
// @experimental; this model is its LiteRT-LM implementation.
// The model also keeps the deprecated singleton chat API until 3.0.
// ignore_for_file: experimental_member_use, deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;

import 'package:flutter_edge_ai/engine.dart';

import 'package:flutter/foundation.dart';

import 'package:litertlm_dart/internal_io.dart'
    show
        NativeBenchmarkTurn,
        ScoringStoppedError,
        conversationHandle,
        conversationNativeBenchmark,
        conversationTokenCount,
        createConversationWithDefault,
        createOwnConversation,
        engineBundleSampler,
        engineRenderUserMessage,
        engineFiltersChannelContent,
        engineNoRewindReason,
        engineRunsGpuArtisan,
        gpuArtisanLoraRefusal,
        NativeLastTurnEnd,
        isEndOfTurn,
        isReleaseBuild,
        messageRawJson,
        runtimeLog;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

import '../litertlm_decision_section.dart';
import '../option_scoring_self_check.dart';
import '../reported_engine_turn.dart';
import '../thinking_token_budget.dart';
import 'bundle_native_tools.dart' show liteRtLmNativeToolTemplates;
import 'chat_request.dart';
import 'history_replay.dart';
import 'runtime_log_binding.dart';
import 'session_media.dart';
import 'turn_errors.dart';

export 'turn_errors.dart' show LiteRtLmSessionClosedError;
import 'user_message.dart';

export 'user_message.dart' show liteRtLmUserMessage;
import 'runtime_mapping.dart';

/// Whether the scoring self-check is skipped as in a release build:
/// [isReleaseBuild] (`dart.vm.product`, a compile-time constant), set by tests,
/// which never run in release.
@visibleForTesting
bool liteRtLmScoringReleaseMode = isReleaseBuild;

/// The text a streamed LiteRT-LM reply chunk shows core's chat: a thought as
/// `<|channel>thought\n…<channel|>` (what core's parser reads as thinking),
/// else its text parts; a chunk that carries only tool calls shows as its
/// JSON, as the SDK's chunk did.
String liteRtLmChunkText(lm.Message chunk) {
  final thought = chunk.channels['thought'];
  if (thought != null && thought.isNotEmpty) {
    return '<|channel>thought\n$thought<channel|>';
  }
  if (chunk.contents.isEmpty && chunk.toolCalls.isNotEmpty) {
    return liteRtLmChunkJson(chunk);
  }
  return chunk.text;
}

/// [chunk] as the Conversation API JSON core's [SdkResponseParser] reads
/// (`tool_calls`, `content`, `channels`): what native wrote for it, which
/// keeps what [lm.Message] does not (a call's id, a flat call), else rebuilt.
String liteRtLmChunkJson(lm.Message chunk) =>
    messageRawJson(chunk) ?? _rebuiltChunkJson(chunk);

String _rebuiltChunkJson(lm.Message chunk) => jsonEncode({
  'role': 'assistant',
  if (chunk.contents.isNotEmpty)
    'content': [
      for (final part in chunk.contents)
        if (part case lm.TextContent(:final text))
          {'type': 'text', 'text': text},
    ],
  if (chunk.toolCalls.isNotEmpty)
    'tool_calls': [
      for (final call in chunk.toolCalls)
        {
          'type': 'function',
          'function': {'name': call.name, 'arguments': call.arguments},
        },
    ],
  if (chunk.channels.isNotEmpty) 'channels': chunk.channels,
});

/// FFI implementation of InferenceModel using dart:ffi → LiteRT-LM C API.
/// Shared between desktop and mobile (iOS) for .litertlm models.
///
/// Scores options for `createDecider` ([openOptionScorer]) on the CPU and
/// GPU backends (not the NPU), from the decision litetune wrote into the
/// model file ([decisionRead], read when the model was loaded).
base class FfiInferenceModel extends InferenceModel {
  FfiInferenceModel({
    required this.engine,
    required this.maxTokens,
    required this.modelType,
    required this.activeBackend,
    this.decisionRead,
    this.activeVisionBackend,
    this.activeAudioBackend,
    this.fileType = ModelFileType.litertlm,
    this.supportImage = false,
    this.supportAudio = false,
    this.supportVideo = false,
    MultimodalOrder? multimodalOrder,
    this.maxConcurrentSessions,
    this.thinkingTokenBudget,
    this.structuredOutput = const StructuredOutputSupport.none(
      'This LiteRT-LM model was not loaded through LiteRtLmEngine.',
    ),
    this.toolChoiceRefusal,
    this.bundleNativeTools = false,
    required this.onClose,
  }) : multimodalOrder =
           multimodalOrder ?? MultimodalOrder.forModelType(modelType) {
    // The runtime logs on this isolate through core from here on.
    bindRuntimeLogToCore();
  }

  /// The loaded LiteRT-LM engine.
  final lm.Engine engine;

  /// Why LiteRT-LM cannot apply a per-message tool choice on the host and
  /// backend this model loaded on (its constrained decoding is not qualified
  /// there: every NPU, Linux arm64, an Android GPU of unknown family), or
  /// null where it can. [ToolChoice.required] is refused at open with it.
  final String? toolChoiceRefusal;

  /// Whether LiteRT-LM renders and parses this bundle's tool calls itself
  /// although its [modelType] is not Gemma 4 or FunctionGemma: a build that
  /// was run here, matched by model type, template and container header
  /// ([liteRtLmNativeToolTemplates]). Its family builds no constraint, so
  /// under [ToolChoice.required] the tools are not handed to LiteRT-LM
  /// ([runsToolsNatively]): a chat then writes core's tools prompt, and a
  /// session of its own declares none, as before these bundles ran natively.
  final bool bundleNativeTools;

  /// Whether a chat or session opened with [toolChoice] hands its tools to
  /// LiteRT-LM, which renders them and parses the calls: always for Gemma 4
  /// and FunctionGemma ([FunctionCallParser.usesSdkPassthrough]), and for a
  /// [bundleNativeTools] bundle unless [toolChoice] is
  /// [ToolChoice.required], which only a constraint can apply. Otherwise core
  /// writes its tools prompt and parses the reply's text.
  bool runsToolsNatively(ToolChoice toolChoice) =>
      FunctionCallParser.usesSdkPassthrough(modelType, fileType: fileType) ||
      bundleRunsTools(
        bundleNativeTools: bundleNativeTools,
        toolChoice: toolChoice,
      );

  /// Why a conversation of this model is rebuilt from history instead of
  /// being rewound after a stopped turn or a full context; null when it
  /// rewinds.
  @visibleForTesting
  String? get noRewindReason => engineNoRewindReason(engine);

  /// Whether LiteRT-LM may strip a finished reply's thought from the KV
  /// cache of a conversation without tools ([engineFiltersChannelContent]);
  /// one with tools keeps its thoughts.
  bool get filterChannelContent => engineFiltersChannelContent(engine);
  final ModelType modelType;

  /// The thinking budget of every generation with thinking on
  /// (`LiteRtLmEngine.thinkingTokenBudget`); null sets none.
  final int? thinkingTokenBudget;

  /// The decision the loaded `.litertlm` carries, read with the model so
  /// that a decider reads the file the engine loaded; null only for a model
  /// built without one (tests), which then cannot read its decision.
  final LitetuneDecisionRead? decisionRead;

  /// Whether this engine's scoring self-check ran and passed before the first
  /// decision on this model; false until then, and in a release build, which
  /// skips it.
  bool get scoringChecked => _scoringChecked;
  bool _scoringChecked = false;

  /// The self-check of each way of scoring, keyed by whether each target is
  /// scored in a session of its own ([OptionScorer.useSessionPerTarget]).
  final Map<bool, Future<void>> _scoringChecks = {};
  @override
  final ModelFileType fileType;
  @override
  final int maxTokens;
  @override
  final PreferredBackend? activeBackend;
  @override
  final PreferredBackend? activeVisionBackend;
  @override
  final PreferredBackend? activeAudioBackend;

  /// Whether the model was loaded with images, audio (core's
  /// `supportImage`, `supportAudio`): the default of a chat or session. A
  /// bundle without that encoder loads none even so; a session takes only
  /// what its engine loaded.
  final bool supportImage;
  final bool supportAudio;

  /// Whether the bundle takes video frames, through its vision encoder.
  final bool supportVideo;

  /// Where a message's images and audio go around its text, in
  /// [createSession] sessions and all [openSession] sessions, including the
  /// full-message replay used by [OpenSessionBacking.virtual].
  final MultimodalOrder multimodalOrder;

  /// Cap on concurrent [openSession] sessions; null = unlimited.
  final int? maxConcurrentSessions;

  /// LLGuidance qualification for the exact host and backend that loaded the
  /// model. The engine computes it from the package's device-run allow-list.
  final StructuredOutputSupport structuredOutput;

  @override
  StructuredOutputSupport get engineStructuredOutputSupport => structuredOutput;

  @override
  ResponseFormatUnsupportedException? engineRefusalFor(
    JsonSchemaResponseFormat format,
  ) => thinkingTokenBudget == null
      ? null
      : const ResponseFormatUnsupportedException(
          'LiteRT-LM cannot combine a response format with a model loaded '
          'with thinkingTokenBudget. Register LiteRtLmEngine without a '
          'thinkingTokenBudget and load the model again.',
        );

  final VoidCallback onClose;

  FfiInferenceModelSession? _session;
  Completer<InferenceModelSession>? _createCompleter;

  /// Sessions opened via [openSession] — detached from the legacy [_session]
  /// singleton. Each owns its own conversation handle.
  final Set<FfiInferenceModelSession> _openSessions = {};

  /// [openSession] calls past the cap check whose native conversation is
  /// still being created, so that concurrent calls cannot pass the cap
  /// together.
  int _openSessionsPending = 0;

  @override
  InferenceModelSession? get session => _session;

  @override
  Future<String?> readDecisionSection() async {
    final read = decisionRead;
    if (read == null) {
      throw const DeciderUnsupportedException(
        'This model was built without reading its file, so it has no '
        'decision to read.',
      );
    }
    if (read.error case final error?) throw error;
    return read.payload;
  }

  /// The self-check, once per model and way of scoring in a debug or profile
  /// build (a release build scores without it); a check that
  /// failed runs again next time (it may have failed on a model that was
  /// closing). Its runs belong to [scorer]: closing that scorer stops them,
  /// and another scorer waiting on the same check then runs it again for
  /// itself.
  Future<void> _scoringCheckFor(
    _LiteRtLmOptionScorer scorer,
    List<String> targets,
  ) async {
    while (true) {
      final known = _scoringChecks[scorer._sessionPerTarget];
      if (known == null) return _runScoringCheck(scorer, targets);
      try {
        return await known;
      } on ScoringStoppedError {
        // Stopped by the scorer that ran it, or by this model's close: run
        // it again unless this scorer or the model is the one closed. A
        // native failure is not retried here: it reaches this caller.
        scorer._engine;
      }
    }
  }

  Future<void> _runScoringCheck(
    _LiteRtLmOptionScorer scorer,
    List<String> targets,
  ) {
    List<double> single(OptionScoringRun run, List<String> tokens) => [
      for (var i = 0; i < tokens.length; i++)
        if (run.tokenScores[i].length == 1)
          run.tokenScores[i].single
        else
          throw DeciderUnsupportedException(
            'The self-check\'s one-token target "${tokens[i]}" scored '
            '${run.tokenScores[i].length} tokens.',
          ),
    ];
    // isReleaseBuild is `dart.vm.product`, a compile-time constant: true in a
    // release build only (profile builds keep the check), and the check's
    // code is tree-shaken out of a release build.
    final sessionPerTarget = scorer._sessionPerTarget;
    final check = liteRtLmScoringChecked(
      releaseMode: liteRtLmScoringReleaseMode,
      selfCheck: () => liteRtLmScoringSelfCheck(
        backend: activeBackend,
        sessionPerTarget: sessionPerTarget,
        targets: targets,
        tokenize: scorer.tokenize,
        detokenize: scorer.detokenize,
        scoreOneToken: (prompt, token) async =>
            single(await scorer._score(prompt, [token]), [token]).single,
        scoreInRun: (prompt, tokens) async =>
            single(await scorer._score(prompt, tokens), tokens),
      ),
    );
    _scoringChecks[sessionPerTarget] = check;
    return check.then(
      (ran) => _scoringChecked = ran,
      onError: (Object e, StackTrace st) {
        if (identical(_scoringChecks[sessionPerTarget], check)) {
          _scoringChecks.remove(sessionPerTarget);
        }
        Error.throwWithStackTrace(e, st);
      },
    );
  }

  /// Scores on the CPU and on the GPU. The GPU's scores are not the CPU's,
  /// and the calibration in a bundle is fitted on CPU probabilities; in a
  /// debug or profile build the self-check runs on either before the first
  /// decision (a release build skips it). The NPU is refused: its executor
  /// rolls back one token only, so it cannot rewind between options, and a
  /// session per option has not been measured there.
  @override
  Future<OptionScorer> openOptionScorer() async {
    if (isClosing) throw StateError('The model is closed.');
    if (engineRunsGpuArtisan(engine)) {
      // Its scoring was never measured, and the LiteRT-LM #3561 self-check
      // that would catch a wrong one is skipped in release builds.
      throw const DeciderUnsupportedException(
        'Option scoring does not run on LiteRT-LM\'s GPU_ARTISAN backend '
        '(Google\'s prebuilt library): its scores have not been checked '
        'there. Load a bundle built for the CPU or GPU CompiledModel backends '
        'to create a decider from it.',
      );
    }
    switch (activeBackend) {
      case PreferredBackend.cpu || PreferredBackend.gpu:
        return _LiteRtLmOptionScorer(this);
      case PreferredBackend.npu:
        throw const DeciderUnsupportedException(
          'Option scoring does not run on the NPU: its executor rolls back one '
          'token only, so it cannot rewind between options, and a session per '
          'option has not been measured there. Load a bundle built for the CPU '
          'or GPU with preferredBackend: PreferredBackend.cpu or '
          'PreferredBackend.gpu to create a decider from it.',
        );
      case null:
        throw const DeciderUnsupportedException(
          'Option scoring runs on the CPU and GPU backends, and this model '
          'does not report its backend. Load it with preferredBackend: '
          'PreferredBackend.cpu or PreferredBackend.gpu to create a decider '
          'from it.',
        );
    }
  }

  @override
  List<InferenceModelSession> get engineSessions => [
    ?_session,
    ..._openSessions,
  ];

  /// [explicit], completed from the bundle's own sampler, then the family's
  /// defaults, then the fallback.
  ResolvedSampling _resolveSampling(
    SamplingParams explicit, {
    required bool thinking,
  }) => SamplingParams.resolve(
    explicit,
    modelType: modelType,
    thinking: thinking,
    modelDefaults: engineBundleSampler(engine).toCore,
  );

  static lm.SamplerConfig _samplerConfig(ResolvedSampling sampling) =>
      lm.SamplerConfig(
        topK: sampling.topK,
        topP: sampling.topP,
        temperature: sampling.temperature,
        seed: sampling.randomSeed,
      );

  /// Without [explicit] sampling, the resolved values: the model's own
  /// default, which never counts as the caller's choice.
  static lm.SamplerConfig? _defaultSampler(
    SamplingParams explicit,
    ResolvedSampling sampling,
  ) => explicit.isEmpty ? _samplerConfig(sampling) : null;

  /// The conversation config of a session: [explicit] sampling marks the
  /// caller's choice (see [_defaultSampler] for the rest).
  lm.ConversationConfig _conversationConfig({
    required SamplingParams explicit,
    required ResolvedSampling sampling,
    required String? systemInstruction,
    required List<lm.Tool> declaredTools,
    required int? maxOutputTokens,
    int? visualTokenBudget,
    String? jsonSchema,
    String? loraPath,
    List<lm.Message> initialMessages = const [],
  }) {
    return lm.ConversationConfig(
      systemInstruction: systemInstruction,
      initialMessages: initialMessages,
      tools: declaredTools,
      // Core runs the calls: every reply with calls reaches its parser.
      automaticToolCalling: false,
      samplerConfig: explicit.isEmpty ? null : _samplerConfig(sampling),
      maxOutputTokens: maxOutputTokens,
      visualTokenBudget: visualTokenBudget,
      responseFormat: jsonSchema == null
          ? null
          : lm.ResponseFormat.json(
              (jsonDecode(jsonSchema) as Map).cast<String, Object?>(),
            ),
      // Core's loraPath is the conversation's text LoRA adapter, as Kotlin's
      // LoraConfig. litertlm_dart refuses it by name where it cannot work: a
      // file that is not there, a model exported without LoRA inputs, an NPU
      // engine.
      loraConfig: loraPath == null ? null : lm.LoraConfig(loraPath: loraPath),
    );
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

  /// The legacy singleton lane ([createSession], [createChat]), with
  /// [createChat]'s [toolChoice] mapped as [openEngineSession] maps it.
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
    final (:declaredTools, :nativeTools, :userTurnToolChoice) = _toolChoiceFor(
      toolChoice,
      tools,
    );

    // Single-flight guard for genuinely *concurrent* callers only. The
    // completer is cleared in the `finally` below once creation settles,
    // so a *sequential* second call falls through and opens a fresh
    // conversation handle (closing the prior session first) instead of
    // returning the cached session. Without this, the cached completer
    // made every later createChat reuse the first session, so the
    // previous conversation's KV cache bled into the next chat. This is
    // the litert/FFI sibling of the MediaPipe fix in #309 (issue #308).
    if (_createCompleter case Completer<InferenceModelSession> completer) {
      return completer.future;
    }

    final completer = _createCompleter = Completer<InferenceModelSession>();
    final sessionSw = Stopwatch()..start();

    try {
      // Resolved first: values it rejects must not cost the live session.
      final explicit = SamplingParams(
        temperature: temperature,
        topK: topK,
        topP: topP,
        randomSeed: randomSeed,
      );
      final sampling = _resolveSampling(explicit, thinking: enableThinking);
      // Refused before the live session is closed, so a bad adapter does not
      // cost it.
      if (loraPath != null) _checkLoraPath(loraPath);

      // Legacy singleton lane: close the previous conversation BEFORE
      // opening a fresh one. createSession replaces the session it gave
      // before, and on LiteRT-LM 0.18 the engine held at most one live
      // conversation (upstream litert-lm #966); closing first also frees the
      // old conversation's KV cache before the new one is allocated. It also
      // means a
      // teardown error can't leak a handle that was created first and
      // then left unwrapped: each session owns its own conversation
      // pointer, so closing the old one can't touch the not-yet-created
      // new one. See PR #310 review.
      // Listed in [session] until its close has ended (its close hook clears
      // it, also when the close fails), so the model's close finds it. One
      // already closed is not closed again.
      final previous = _session;
      if (previous != null && !previous.isClosed) await previous.close();

      final beforeConv = sessionSw.elapsedMilliseconds;
      // The singleton lane's conversation is always its own native one,
      // also where open sessions share one by replay.
      Future<lm.Conversation> open([
        List<lm.Message> initialMessages = const [],
      ]) => createOwnConversation(
        engine,
        _conversationConfig(
          explicit: explicit,
          sampling: sampling,
          systemInstruction: systemInstruction,
          declaredTools: declaredTools,
          maxOutputTokens: maxOutputTokens,
          loraPath: loraPath,
          initialMessages: initialMessages,
        ),
        _defaultSampler(explicit, sampling),
      );
      final lm.Conversation conversation;
      try {
        conversation = await open();
      } on StateError {
        if (isClosing) {
          throw StateError('Model was closed while creating a session');
        }
        rethrow;
      } on lm.LiteRtLmNativeException catch (e, st) {
        // Core's apps have always caught a plain Exception here.
        Error.throwWithStackTrace(Exception(e.message), st);
      }
      runtimeLog(
        '[FfiInferenceModel/perf] createConversation (FFI): ${sessionSw.elapsedMilliseconds - beforeConv}ms',
      );

      // createConversationHandle now suspends across an isolate round trip, so
      // close() can have run while we were away. Without this the caller gets a
      // working-looking session whose conversation belongs to a dead engine.
      if (isClosing) {
        await conversation.close();
        throw StateError('Model was closed while creating a session');
      }

      late final FfiInferenceModelSession session;
      session = FfiInferenceModelSession(
        conversation: conversation,
        reopenWith: open,
        declaresTools: declaredTools.isNotEmpty,
        filtersThoughts: filterChannelContent && declaredTools.isEmpty,
        nativeTools: nativeTools,
        userTurnToolChoice: userTurnToolChoice,
        multimodalOrder: multimodalOrder,
        thinkingTokenBudget: thinkingTokenBudget,
        modelType: modelType,
        fileType: fileType,
        supportImage: _takesImage(enableVisionModality),
        supportAudio: _takesAudio(enableAudioModality),
        supportVideo: supportVideo && _takesImage(enableVisionModality),
        enableThinking: enableThinking,
        maxOutputTokens: maxOutputTokens,
        toolChoiceRefusal: toolChoiceRefusal,
        // Identity-guarded so a late close of a superseded session can't
        // null a newer `_session`. Does NOT touch `_createCompleter` —
        // that is owned by the `finally` below, not by session teardown.
        onClose: () {
          if (identical(_session, session)) _session = null;
        },
      );
      _session = session;

      completer.complete(session);
      runtimeLog(
        '[FfiInferenceModel/perf] createSession total: ${sessionSw.elapsedMilliseconds}ms',
      );
    } catch (e, st) {
      completer.completeError(e, st);
    } finally {
      // Pure in-flight guard: clear once creation settles (success OR
      // failure) so the next call isn't blocked by a cached completer
      // (the issue #308 KV-cache bleed on success; a permanently cached
      // rejected future on failure).
      _createCompleter = null;
    }
    // Return `completer.future` (rather than the session / a rethrow) so
    // the caller stays the error listener after the completer field is
    // cleared above, and concurrent callers share the same result.
    return completer.future;
  }

  @override
  bool get supportsVisualTokenBudget => modelType == ModelType.gemma4;

  @override
  bool get supportsThinkingTokenBudget => true;

  /// Not on GPU_ARTISAN: Google's library fails a turn sent with one.
  @override
  bool get supportsRepetitionPenalty => !engineRunsGpuArtisan(engine);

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
      :responseFormat,
      :toolChoice,
    ) = request;
    if (request.visualTokenBudget != null &&
        !_takesImage(enableVisionModality)) {
      throw ArgumentError.value(
        request.visualTokenBudget,
        'visualTokenBudget',
        'requires a session with image support',
      );
    }
    checkThinkingTokenBudget(request.thinkingTokenBudget);
    final repetitionPenalty = switch (request.repetitionPenalty) {
      final penalty? => lm.RepetitionPenaltyConfig(repetitionPenalty: penalty),
      null => null,
    };
    final jsonSchema = responseFormat?.schemaJson;
    if (isClosing) {
      throw StateError(
        'Model is closed. Create a new instance to use it again',
      );
    }
    final (:declaredTools, :nativeTools, :userTurnToolChoice) = _toolChoiceFor(
      toolChoice,
      tools,
    );
    _checkSessionCap();

    final explicit = SamplingParams(
      temperature: temperature,
      topK: topK,
      topP: topP,
      randomSeed: randomSeed,
    );
    final sampling = _resolveSampling(explicit, thinking: enableThinking);

    // Each session is a conversation of the engine: its own native one where
    // that backend runs several live conversations correctly, a turn of the
    // engine's shared one (its messages replayed) elsewhere. Every idle
    // native conversation keeps a snapshot of its KV cache, so a session
    // costs memory while open (litertlm README, "Open sessions").
    Future<lm.Conversation> open([
      List<lm.Message> initialMessages = const [],
    ]) => createConversationWithDefault(
      engine,
      _conversationConfig(
        explicit: explicit,
        sampling: sampling,
        systemInstruction: systemInstruction,
        declaredTools: declaredTools,
        visualTokenBudget: request.visualTokenBudget,
        maxOutputTokens: maxOutputTokens,
        jsonSchema: jsonSchema,
        loraPath: loraPath,
        initialMessages: initialMessages,
      ),
      _defaultSampler(explicit, sampling),
    );
    final conversation = await _openConversation(open);
    late final FfiInferenceModelSession session;
    session = FfiInferenceModelSession(
      conversation: conversation,
      reopenWith: open,
      cloneWith: _cloneSession,
      declaresTools: declaredTools.isNotEmpty,
      filtersThoughts: filterChannelContent && declaredTools.isEmpty,
      nativeTools: nativeTools,
      multimodalOrder: multimodalOrder,
      thinkingTokenBudget: request.thinkingTokenBudget ?? thinkingTokenBudget,
      repetitionPenalty: repetitionPenalty,
      modelType: modelType,
      fileType: fileType,
      supportImage: _takesImage(enableVisionModality),
      supportAudio: _takesAudio(enableAudioModality),
      supportVideo: supportVideo && _takesImage(enableVisionModality),
      enableThinking: enableThinking,
      maxOutputTokens: maxOutputTokens,
      userTurnToolChoice: userTurnToolChoice,
      toolChoiceRefusal: toolChoiceRefusal,
      onClose: () => _openSessions.remove(session),
    );
    _openSessions.add(session);
    return session;
  }

  /// A [StateError] when [maxConcurrentSessions] sessions are open or being
  /// opened.
  void _checkSessionCap() {
    final cap = maxConcurrentSessions;
    if (cap != null && _openSessions.length + _openSessionsPending >= cap) {
      throw StateError(
        'Max concurrent sessions ($cap) reached. Close an existing session '
        'before opening a new one.',
      );
    }
  }

  /// The conversation [open] makes for one more open session, counted against
  /// the cap meanwhile.
  Future<lm.Conversation> _openConversation(
    Future<lm.Conversation> Function() open,
  ) async {
    _openSessionsPending++;
    final lm.Conversation conversation;
    try {
      conversation = await open();
    } on StateError {
      if (isClosing) {
        throw StateError('Model was closed while opening a session');
      }
      rethrow;
    } on lm.LiteRtLmNativeException catch (e, st) {
      // Core's apps have always caught a plain Exception here.
      Error.throwWithStackTrace(Exception(e.message), st);
    } finally {
      _openSessionsPending--;
    }
    // The create suspends across an isolate round trip, so close() can have
    // run meanwhile.
    if (isClosing) {
      await conversation.close();
      throw StateError('Model was closed while opening a session');
    }
    return conversation;
  }

  /// A copy of [source] over a clone of its conversation: one more open
  /// session.
  Future<InferenceModelSession> _cloneSession(
    FfiInferenceModelSession source,
  ) async {
    _checkSessionCap();
    final conversation = await _openConversation(source.conversation.clone);
    late final FfiInferenceModelSession session;
    session = source.copyOver(
      conversation,
      onClose: () => _openSessions.remove(session),
    );
    _openSessions.add(session);
    return session;
  }

  /// Whether the engine loaded the vision, audio encoder, as the engine
  /// reports it.
  bool get _imageLoaded => engine.visionBackend != null;
  bool get _audioLoaded => engine.audioBackend != null;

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
        bundleNativeTools: bundleNativeTools,
      );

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
    if (isClosing) {
      throw StateError(
        'Model is closed. Create a new instance to use it again',
      );
    }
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
      modelType: modelType ?? this.modelType,
      enableThinking: enableThinking,
      fileType: fileType,
      toolChoice: toolChoice,
      systemInstruction: systemInstruction,
      runtimeInjectsToolDeclarations:
          bundleRunsChatTools(
            bundleNativeTools: bundleNativeTools,
            tools: tools,
            toolChoice: toolChoice,
          )
          ? true
          : null,
    );
    await chat!.initSession();
    return chat!;
  }

  /// Core's tool choice where LiteRT-LM renders the tools (Gemma 4 and
  /// FunctionGemma; core's own tools prompt follows the choice for every
  /// other model): none opens the conversation without them, so the model
  /// never sees them (declared, LiteRT-LM's none only keeps a call out of
  /// the reply, and the model may write it as text); required goes with
  /// each user message as litertlm_dart's per-message choice, never with a
  /// message carrying tool results, so the model can answer them.
  /// [ToolChoice.required] without tools is an [ArgumentError], and where
  /// LiteRT-LM cannot apply it ([toolChoiceRefusal]) an [UnsupportedError].
  ({
    List<lm.Tool> declaredTools,
    bool nativeTools,
    lm.ToolChoice? userTurnToolChoice,
  })
  _toolChoiceFor(ToolChoice toolChoice, List<Tool> tools) {
    if (toolChoice == ToolChoice.required && tools.isEmpty) {
      throw ArgumentError.value(
        toolChoice,
        'toolChoice',
        'ToolChoice.required needs at least one tool',
      );
    }
    final sessionTools = toolChoice == ToolChoice.none ? const <Tool>[] : tools;
    final nativeTools = runsToolsNatively(toolChoice);
    final declaredTools = nativeTools
        ? _declare(sessionTools)
        : const <lm.Tool>[];
    final native =
        toolChoice == ToolChoice.required && declaredTools.isNotEmpty;
    final refusal = toolChoiceRefusal;
    if (native && refusal != null) {
      throw UnsupportedError(
        'ToolChoice.required cannot be applied here: LiteRT-LM applies it by '
        'constrained decoding. $refusal',
      );
    }
    return (
      declaredTools: declaredTools,
      nativeTools: nativeTools,
      userTurnToolChoice: native ? lm.ToolChoice.required : null,
    );
  }

  /// The checks of a session's [loraPath] that need no engine call, as
  /// litertlm_dart makes them: no adapter on the NPU or GPU_ARTISAN, and a
  /// file that is there.
  void _checkLoraPath(String loraPath) {
    if (activeBackend == PreferredBackend.npu) {
      throw UnsupportedError(
        'LoRA adapters are not supported on the NPU: LiteRT-LM\'s NPU '
        'executor refuses them. Load the model on the CPU or the GPU.',
      );
    }
    if (engineRunsGpuArtisan(engine)) {
      throw UnsupportedError(gpuArtisanLoraRefusal);
    }
    if (loraPath.isEmpty || !File(loraPath).existsSync()) {
      throw ArgumentError.value(loraPath, 'loraPath', 'is not a file');
    }
  }

  /// [tools] as LiteRT-LM's declarations, for a chat or session whose tools
  /// it runs ([runsToolsNatively]): the runtime renders them through the
  /// bundle's template, parses calls into `tool_calls` and takes results as
  /// role `tool`. Core skips its own prompt for the same chats
  /// ([ResolvedChatRequest.runtimeInjectsToolDeclarations]), so the
  /// declarations are rendered exactly once.
  static List<lm.Tool> _declare(List<Tool> tools) => [
    for (final tool in tools)
      lm.Tool(
        name: tool.name,
        description: tool.description,
        parameters: tool.parameters,
      ),
  ];

  /// Frees the native engine. Core has closed every session of this model
  /// first (the singleton one and those [openSession] opened).
  ///
  /// A shutdown that times out (a native turn that has not ended yet) is
  /// tried again, said in release builds each time, until the engine is
  /// freed: the model stays closing meanwhile, so core's caches and leases
  /// keep its files, and no second engine is loaded beside this one. A
  /// native turn that never ends keeps the model closing; the app's close
  /// then fails with core's [TimeoutException] while this goes on.
  @override
  Future<void> closeModel() async {
    _openSessions.clear();
    try {
      for (var attempt = 1; ; attempt++) {
        try {
          // Awaited: shutdown() defers engine_delete until any conversation
          // create suspended on its spawned isolate has finished.
          await engine.close();
          return;
        } on TimeoutException catch (e) {
          // `print`: release builds are where an engine left resident is
          // debugged.
          // ignore: avoid_print
          print(
            '[flutter_edge_ai_litertlm] WARNING: closing the model: '
            '${e.message} Trying again (attempt ${attempt + 1}).',
          );
        }
      }
    } finally {
      onClose(); // legacy hook (engine passes a no-op)
    }
  }

  /// Whether this model's close has started, for its option scorer.
  bool get _closing => isClosing;
}

/// FFI implementation of InferenceModelSession over one [lm.Conversation].
/// Buffers query chunks until [getResponse] is called.
base class FfiInferenceModelSession extends InferenceModelSession
    with RawSdkResponseSession {
  FfiInferenceModelSession({
    required this._conversation,
    this.reopenWith,
    this.cloneWith,
    required this.declaresTools,
    required this.filtersThoughts,
    required this.nativeTools,
    required this.modelType,
    required this.fileType,
    required this.supportImage,
    required this.supportAudio,
    this.supportVideo = false,
    this.multimodalOrder = const MultimodalOrder(),
    this.enableThinking = false,
    this.thinkingTokenBudget,
    this.repetitionPenalty,
    this.maxOutputTokens,
    this.userTurnToolChoice,
    this.toolChoiceRefusal,
    required this.onClose,
  });

  /// This session over [conversation], a clone of its own, with the messages
  /// staged for the next turn; [onClose] is the copy's.
  @visibleForTesting
  FfiInferenceModelSession copyOver(
    lm.Conversation conversation, {
    required VoidCallback onClose,
  }) =>
      FfiInferenceModelSession(
          conversation: conversation,
          reopenWith: reopenWith,
          cloneWith: cloneWith,
          declaresTools: declaresTools,
          filtersThoughts: filtersThoughts,
          nativeTools: nativeTools,
          modelType: modelType,
          fileType: fileType,
          supportImage: supportImage,
          supportAudio: supportAudio,
          supportVideo: supportVideo,
          multimodalOrder: multimodalOrder,
          enableThinking: enableThinking,
          thinkingTokenBudget: thinkingTokenBudget,
          repetitionPenalty: repetitionPenalty,
          maxOutputTokens: maxOutputTokens,
          userTurnToolChoice: userTurnToolChoice,
          toolChoiceRefusal: toolChoiceRefusal,
          onClose: onClose,
        )
        .._queryBuffer.write(_queryBuffer)
        .._stagedMessages.addAll(_stagedMessages)
        .._tookTurn = _tookTurn
        .._pendingImages.addAll(_pendingImages)
        .._pendingVideos.addAll(_pendingVideos)
        .._pendingAudio = _pendingAudio
        .._pendingToolResponses.addAll(_pendingToolResponses)
        .._stagedNonToolContent = _stagedNonToolContent;

  /// The tool choice each user turn is sent with (core's
  /// [ToolChoice.required] on a model whose tools LiteRT-LM renders); null
  /// sends none. A turn answering tool results never carries it.
  final lm.ToolChoice? userTurnToolChoice;

  /// Why LiteRT-LM cannot apply a message's tool choice here; null where it
  /// can.
  final String? toolChoiceRefusal;

  /// Makes a copy of a session ([cloneSession]); null refuses one.
  final Future<InferenceModelSession> Function(FfiInferenceModelSession source)?
  cloneWith;

  /// The session's conversation: the one it was opened with, until a first
  /// turn that replays a history opens it again from that history.
  lm.Conversation get conversation => _conversation;
  lm.Conversation _conversation;

  /// Opens the session's conversation again, its configuration unchanged,
  /// starting from a history (`initialMessages`); null replays every history
  /// as one user message.
  final Future<lm.Conversation> Function(List<lm.Message> initialMessages)?
  reopenWith;

  /// Whether the session was opened with tools. Without, a tool response is
  /// sent as user text, as for a model whose tool calling runs in Dart:
  /// LiteRT-LM refuses a tool message on a conversation that declares no
  /// tools.
  final bool declaresTools;

  /// LiteRT-LM takes a finished reply's thought out of the context: it
  /// rewinds to the end of the message and prefills the answer alone.
  final bool filtersThoughts;

  final ModelType modelType;
  final ModelFileType fileType;

  /// This session sends images, audio: it was opened with them and its
  /// engine loaded that encoder.
  final bool supportImage;
  final bool supportAudio;

  /// This session sends video frames: it takes images and the bundle takes
  /// video.
  final bool supportVideo;

  @override
  bool get supportsVideoFrames => supportVideo;

  /// Where a message's images and audio go around its text.
  final MultimodalOrder multimodalOrder;
  final bool enableThinking;

  /// The thinking budget of each generation with thinking on.
  final int? thinkingTokenBudget;

  /// The penalty every message is sent with; null sends none.
  final lm.RepetitionPenaltyConfig? repetitionPenalty;

  /// The cap on each reply, which decides what a completed turn reports.
  final int? maxOutputTokens;
  final VoidCallback onClose;

  /// The turns not yet ended, each with its own stop: [stopGeneration] stops
  /// every one of them, the one streaming and those waiting for it.
  final _liveTurnStops = <_TurnStop>{};

  /// Completes at [close]: a turn waiting for the one before it stops
  /// waiting, since a paused turn might never end on its own.
  final _closedSignal = Completer<void>();

  Object _coreTurnError(Object error) => coreTurnError(error);

  void _closeAfterFormatRefusal() {
    if (isClosing || _rejectFurtherSends) return;
    _rejectFurtherSends = true;
    _queryBuffer.clear();
    _stagedMessages.clear();
    _pendingImages.clear();
    _pendingVideos.clear();
    _pendingAudio = null;
    _pendingToolResponses.clear();
    unawaited(Future<void>.delayed(Duration.zero, close));
  }

  final StringBuffer _queryBuffer = StringBuffer();

  /// The messages staged for the next turn, as they were given: a first turn
  /// that replays a history sends them by role ([liteRtLmReplay]).
  final List<Message> _stagedMessages = [];

  /// Whether a turn has been taken: only the first one may open the
  /// conversation again from a history, since a later one would drop what
  /// the conversation holds.
  bool _tookTurn = false;

  /// Why the conversation could not be opened again from a replayed history,
  /// as core's error: the session holds no live conversation then, and says
  /// so to every turn after it.
  ({Object error, StackTrace stack})? _reopenFailure;
  final List<Uint8List> _pendingImages = [];
  final List<lm.Content> _pendingVideos = [];
  Uint8List? _pendingAudio;
  bool _rejectFurtherSends = false;

  /// Whether LiteRT-LM runs this session's tool calling
  /// ([FfiInferenceModel.runsToolsNatively] for the tool choice it was opened
  /// with): calls come back as `tool_calls` in [lastRawResponse] and tool
  /// results go to the runtime as role `tool`.
  final bool nativeTools;

  /// Tool results staged since the last generation, for [nativeTools]
  /// sessions.
  final List<({String name, Object? response})> _pendingToolResponses = [];

  /// Whether anything other than a tool result was staged for this turn.
  bool _stagedNonToolContent = false;

  /// Last full raw JSON response. For native tool models this is the
  /// structured OpenAI Chat Completions object (with `tool_calls` if any).
  /// chat.dart reads it via [lastRawResponse] before fallback to text
  /// extraction.
  String? _lastRawResponse;

  /// Most recent raw SDK JSON. Returns the response of the last [getResponse]
  /// or [getResponseAsync]. For native tool models use
  /// [SdkResponseParser.extractToolCalls] on this string to surface tool calls.
  @override
  String? get lastRawResponse => _lastRawResponse;

  void _assertNotClosed() {
    if (isClosing || _rejectFurtherSends) {
      throw StateError('Session is closed');
    }
  }

  /// Whether [message] goes to the runtime as a tool result: a tool
  /// response on a conversation that declares its tools.
  bool _sendsToolResult(Message message) =>
      nativeTools && declaresTools && message.type == MessageType.toolResponse;

  /// Refuses an image without [supportImage], audio without [supportAudio]
  /// or video without [supportVideo] ([UnsupportedError]: dropping the bytes
  /// would let the model answer about media it never received), and a tool
  /// result without [Message.toolName] ([ArgumentError]).
  @override
  void validateMessage(Message message) {
    if (sessionMediaRefusal(
          message,
          supportImage: supportImage,
          supportAudio: supportAudio,
          supportVideo: supportVideo,
          web: false,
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
    final video = liteRtLmVideoOf(message);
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
    } else if (prompt.isNotEmpty ||
        message.hasImage ||
        video != null ||
        message.hasAudio) {
      _stagedNonToolContent = true;
    }

    if (message.hasImage && supportImage) {
      // A message's images are [Message.images] when it has any, else its
      // [Message.imageBytes] — the rule the MediaPipe, llama and built-in AI
      // sessions follow. The factories set both to the same photo, and a
      // message rebuilt from saved bytes holds two equal copies, so staging
      // both would show the model the photo twice.
      if (message.images.isNotEmpty) {
        _pendingImages.addAll(message.images);
      } else if (message.imageBytes case final image?) {
        _pendingImages.add(image);
      }
    }
    if (video != null) _pendingVideos.add(video);
    if (message.hasAudio && message.audioBytes != null && supportAudio) {
      _pendingAudio = message.audioBytes;
    }
  }

  /// This turn's message: the staged tool results as one role-`tool` message
  /// when they are the whole turn — LiteRT-LM's template continues the
  /// model's own turn only after a `tool` message; sent as user text, the
  /// model opens a new turn and calls the same function again — else the
  /// staged user message. A turn that also carries user text or media is a
  /// user message, so there the results stay in the text they were staged
  /// as; the history replay after a context trim stages exactly that mix.
  ///
  /// The session's first turn, when what was staged replays a history (a
  /// model message among it: core's rebuild, `clearHistory(replayHistory:)`,
  /// a Genkit request), is sent by role instead: [history] goes to a
  /// conversation opened again from it, and the message is the last user
  /// turn or tool results ([liteRtLmReplay]). A live chat stages no model
  /// message, so its turns keep the conversation and its KV cache.
  ({lm.Message message, bool carriesToolResponse, List<lm.Message>? history})
  _takeTurnMessage() {
    final replay = !_tookTurn && reopenWith != null
        ? liteRtLmReplay(
            _stagedMessages,
            modelType: modelType,
            fileType: fileType,
            sendsToolResults: nativeTools && declaresTools,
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
    final text = _queryBuffer.toString();
    _queryBuffer.clear();
    final images = List<Uint8List>.of(_pendingImages);
    final videos = List<lm.Content>.of(_pendingVideos);
    final audio = _pendingAudio;
    _pendingAudio = null;
    _pendingImages.clear();
    _pendingVideos.clear();
    final carriesToolResponse = _pendingToolResponses.isNotEmpty;
    final onlyTools = carriesToolResponse && !_stagedNonToolContent;
    final message = onlyTools
        ? lm.Message.tool([
            for (final r in _pendingToolResponses)
              lm.Content.toolResponse(r.name, r.response),
          ])
        : liteRtLmUserMessage(
            text,
            images: images,
            videos: videos,
            audio: audio,
            order: multimodalOrder,
          );
    _pendingToolResponses.clear();
    _stagedNonToolContent = false;
    if (replay != null) {
      return (
        message: replay.send,
        carriesToolResponse: replay.send.role == lm.Role.tool,
        history: replay.history,
      );
    }
    return (
      message: message,
      carriesToolResponse: carriesToolResponse,
      history: null,
    );
  }

  /// The conversation opened again from [history], in place of the one the
  /// session holds, which is closed first: the singleton lane's engine may
  /// hold one native conversation of it at a time.
  ///
  /// A reopen that fails leaves the session with the conversation it closed
  /// and the history it was to start from consumed, so the failure is the
  /// session's: this turn and every later one fail with it ([_reopenFailure]),
  /// instead of sending into a closed conversation.
  Future<void> _reopen(List<lm.Message> history) async {
    final lm.Conversation reopened;
    try {
      await conversation.close();
      reopened = await reopenWith!(history);
    } catch (error, stack) {
      final failure = error is lm.LiteRtLmNativeException
          ? _coreTurnError(error)
          : error;
      _reopenFailure = (error: failure, stack: stack);
      Error.throwWithStackTrace(failure, stack);
    }
    if (isClosing) {
      await reopened.close();
      throw LiteRtLmSessionClosedError(
        'The session was closed before this turn was sent.',
      );
    }
    _conversation = reopened;
  }

  /// The last turn asked for: a turn asked for while it still streams waits
  /// for it, as core's sessions always have, since a conversation takes one
  /// message at a time. A stopped turn is not waited for: the conversation
  /// let it go at the stop and winds it down itself, within a bound, so a
  /// consumer that paused the stopped stream blocks nothing.
  ({Future<void> done, _TurnStop stop})? _lastTurn;

  /// Whether the last turn failed because the context window was full.
  var _lastTurnContextFull = false;

  /// One turn's reply, with core's errors.
  Stream<lm.Message> _turn(lm.Message message, {lm.ToolChoice? toolChoice}) =>
      (() {
            _lastTurnContextFull = false;
            return conversation;
          })()
          .sendMessageStream(
            message,
            thinkingConfig: lm.ThinkingConfig(
              enableThinking: enableThinking,
              thinkingTokenBudget: thinkingTokenBudget,
            ),
            repetitionPenaltyConfig: repetitionPenalty,
            toolChoice: toolChoice,
          )
          .handleError((Object error, StackTrace stack) {
            // The window was full: the turn's end, whether or not native kept a
            // record of it (Google's GPU_ARTISAN library keeps none).
            if (error is lm.ContextFullException) _lastTurnContextFull = true;
            // A turn sent with a tool choice carries no response format (core
            // refuses one with tools), so its refusal is the tool choice's,
            // made before anything was sent: the session stays usable.
            if (error is lm.ConstraintUnsupportedException &&
                toolChoice == null) {
              // Settle the failed turn before close changes reportedEngineTurn's
              // end to `closed`. CreateConstraint has already pushed a ghost user
              // message, so refuse another send immediately and delete the
              // conversation on the next event-loop turn.
              _closeAfterFormatRefusal();
            }
            Error.throwWithStackTrace(_coreTurnError(error), stack);
          });

  @override
  Future<String> getResponse() async {
    final buffer = StringBuffer();
    await for (final chunk in getResponseAsync()) {
      buffer.write(chunk);
    }
    return buffer.toString();
  }

  void _logGenerationStats(Stopwatch sw, int? firstChunkMs, int chunks) {
    final total = sw.elapsedMilliseconds;
    if (firstChunkMs == null || chunks == 0) {
      runtimeLog(
        '[FfiInferenceModelSession/perf] generation total: ${total}ms (no chunks emitted)',
      );
      return;
    }
    final decodeMs = total - firstChunkMs;
    final decodeRate = chunks > 1 && decodeMs > 0
        ? ((chunks - 1) * 1000.0 / decodeMs).toStringAsFixed(1)
        : 'n/a';
    runtimeLog(
      '[FfiInferenceModelSession/perf] generation total: ${total}ms '
      '(prefill ${firstChunkMs}ms + decode ${decodeMs}ms over $chunks chunks, '
      '~$decodeRate chunks/sec)',
    );
  }

  /// The reply's text, chunk by chunk ([liteRtLmChunkText]). For a model
  /// whose tool calling LiteRT-LM runs natively, the reply's JSON is kept for
  /// [lastRawResponse], where chat.dart reads `tool_calls`.
  @override
  Stream<String> getResponseAsync() => _response(_TurnStop());

  /// The reply of the message staged now, sent once the turn before it
  /// lets it: that one has ended, or either is stopped, or the session
  /// closes, or this reply's consumer cancels. The wait is outside the
  /// `async*` body ([_reply]), which would not see a cancel until the turn
  /// before it ended; the forwarding is synchronous, so the body's events
  /// reach the listener as they always have.
  ///
  /// [options] are the app's own for this message; null sends the session's
  /// tool choice.
  Stream<String> _response(_TurnStop stop, {TurnOptions? options}) {
    StreamSubscription<String>? body;
    late final Completer<void> done;
    var listened = false;
    // This turn's consumer let it go while it waited.
    final abandoned = Completer<void>();
    // When the turn before this one lets go of the conversation.
    Future<void>? previousLetGo;
    void finish() {
      _liveTurnStops.remove(stop);
      if (!done.isCompleted) done.complete();
    }

    late final StreamController<String> out;
    out = StreamController<String>(
      sync: true,
      onListen: () async {
        listened = true;
        final previous = _lastTurn;
        done = Completer<void>();
        _lastTurn = (done: done.future, stop: stop);
        _liveTurnStops.add(stop);
        final ({
          lm.Message message,
          bool carriesToolResponse,
          List<lm.Message>? history,
        })
        message;
        try {
          _assertNotClosed();
          if (_reopenFailure case final failed?) {
            Error.throwWithStackTrace(failed.error, failed.stack);
          }
          message = _takeTurnMessage();
          if (previous != null && !previous.stop.asked) {
            previousLetGo = Future.any([
              previous.done,
              previous.stop.signal,
              _closedSignal.future,
            ]);
            await Future.any([previousLetGo!, stop.signal, abandoned.future]);
          }
          // Let go by its consumer while it waited: onCancel finished it.
          if (!out.hasListener) return;
          // The turn before it may have failed to open the conversation
          // again: there is none to send into.
          if (_reopenFailure case final failed?) {
            Error.throwWithStackTrace(failed.error, failed.stack);
          }
          if (isClosing) {
            throw LiteRtLmSessionClosedError(
              'The session was closed before this turn was sent.',
            );
          }
        } catch (error, stack) {
          finish();
          out
            ..addError(error, stack)
            ..close();
          return;
        }
        // Stopped while it waited: nothing reached the model.
        if (stop.asked) {
          finish();
          await out.close();
          return;
        }
        body =
            _reply(
              message.message,
              history: message.history,
              stop: stop,
              toolChoice: _messageToolChoice(
                options,
                answersCalls: message.carriesToolResponse,
              ),
            ).listen(
              out.add,
              // The body's error is its last event; its end follows once it has
              // let go of the conversation, which is when the queue moves on.
              onError: (Object error, StackTrace stack) {
                if (out.isClosed) return;
                out
                  ..addError(error, stack)
                  ..close();
              },
              onDone: () {
                finish();
                if (!out.isClosed) out.close();
              },
            );
        if (out.isPaused) body!.pause();
      },
      onPause: () => body?.pause(),
      onResume: () => body?.resume(),
      onCancel: () {
        if (!listened) return null;
        final sub = body;
        if (sub == null) {
          // Cancelled while it waited: it is never sent, and the turn after
          // it still waits for the one before it, which holds the
          // conversation, so the queue moves on only when that one lets go.
          abandoned.complete();
          final letGo = previousLetGo;
          if (letGo == null) {
            finish();
          } else {
            unawaited(letGo.then((_) => finish()));
          }
          return null;
        }
        return sub.cancel().whenComplete(finish);
      },
    );
    return out.stream;
  }

  /// The reply to [message], with the timings the perf log reports.
  Stream<String> _reply(
    lm.Message message, {
    lm.ToolChoice? toolChoice,
    List<lm.Message>? history,
    required _TurnStop stop,
  }) async* {
    if (history != null) {
      await _reopen(history);
      // Stopped while the conversation opened: nothing reached the model.
      if (stop.asked) return;
    }
    if (filtersThoughts) {
      stop.prefillsBefore =
          conversationNativeBenchmark(conversation)?.prefill ?? const [];
    }
    final genSw = Stopwatch()..start();
    int? firstChunkMs;
    var chunkCount = 0;
    final raw = nativeTools ? StringBuffer() : null;
    _lastRawResponse = null;
    await for (final chunk in _turn(message, toolChoice: toolChoice)) {
      if (isEndOfTurn(chunk)) {
        stop.finishReason = chunk.finishReason;
        continue;
      }
      if (chunk.channels.isNotEmpty) stop.carriedThought = true;
      if (firstChunkMs == null) {
        if (filtersThoughts) {
          stop.prefillsAtFirstChunk = conversationNativeBenchmark(
            conversation,
          )?.prefill;
        }
        // A tool call comes whole, long after the first token.
        if (chunk.toolCalls.isEmpty) stop.timeToFirstToken = genSw.elapsed;
        firstChunkMs = genSw.elapsedMilliseconds;
        runtimeLog(
          '[FfiInferenceModelSession/perf] time-to-first-chunk (prefill): ${firstChunkMs}ms',
        );
      }
      chunkCount++;
      raw?.write(liteRtLmChunkJson(chunk));
      yield liteRtLmChunkText(chunk);
    }
    if (raw != null) _lastRawResponse = raw.toString();
    _logGenerationStats(genSw, firstChunkMs, chunkCount);
  }

  /// LiteRT-LM's count. A count of 0 after a turn was taken is a conversation
  /// rebuilt from its messages, which LiteRT-LM reads with the next one: null.
  /// So is a count taken after a thought before LiteRT-LM, which takes the
  /// thought out with the answer, has put the answer back: it does that in
  /// the background, and its record shows when.
  @override
  Future<int?> contextTokens() async {
    _assertNotClosed();
    if (_reopenFailure case final failed?) {
      Error.throwWithStackTrace(failed.error, failed.stack);
    }
    try {
      final count = await conversation.getTokenCount();
      if (_lastTurn?.stop
          case _TurnStop(carriedThought: true, :final prefillsAtFirstChunk?)
          when listEquals(
            prefillsAtFirstChunk,
            conversationNativeBenchmark(conversation)?.prefill,
          )) {
        return null;
      }
      return count == 0 && _tookTurn ? null : count;
    } on UnsupportedError {
      // A conversation that shares the engine's by replay holds no context of
      // its own to count.
      return null;
    }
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

  @override
  SessionMetrics getSessionMetrics() => conversation.getBenchmarkInfo().toCore;

  @override
  Future<int> sizeInTokens(String text) async {
    // Ask the model's own tokenizer. This used to be `(text.length / 4).ceil()`
    // — a placeholder from the 0.14.0 FFI port that nothing ever measured,
    // while the MediaPipe path called the real tokenizer all along.
    //
    // Measured 2026-08-18 against gemma-4-E2B-it's own tokenizer, estimate over
    // actual (below 1.0 = UNDERCOUNT):
    //
    //   english   1.23x     russian  1.00x     repeated ru words  1.40x
    //   code      0.75x     chinese  0.44x
    //
    // InferenceChat budgets the context window with this, so an undercount
    // means it believes there is headroom while the native KV cache is
    // already full — the #318-class DYNAMIC_UPDATE_SLICE failure. Same
    // closed-session contract as every sibling method.
    _assertNotClosed();
    final exact = await conversationTokenCount(conversation, text);
    if (exact != null) return exact;

    // Engine down, or the native call failed. Fall back to an estimate that
    // errs HIGH — overcounting trims history early (cheap, visible);
    // undercounting overruns the KV cache. Two characters per token bounds
    // every case measured (densest ~1.8). Said once per session; runtimeLog
    // does not reach a release build, so the fallback has to be safe on its
    // own rather than merely announced.
    if (!_tokenFallbackWarned) {
      _tokenFallbackWarned = true;
      runtimeLog(
        '[LiteRtLmFfi] sizeInTokens: native tokenizer unavailable; estimating '
        'conservatively at 2 chars/token for the rest of this session. '
        'Context budgeting will over-count, trimming history earlier than '
        'necessary — the safe direction.',
      );
    }
    return (text.length / 2).ceil();
  }

  /// One-shot latch for the estimate warning.
  bool _tokenFallbackWarned = false;

  /// Stops the turn in flight: native stops at its next token and the text
  /// ends with what was generated; the conversation keeps the exchange
  /// (closed) before the next turn.
  @override
  Future<void> stopGeneration() async {
    for (final stop in _liveTurnStops) {
      stop.ask();
    }
    conversation.cancel();
  }

  /// How the turn ended, for core's chat: a close the consumer did not ask
  /// for ends [getResponseAsync] with a [LiteRtLmSessionClosedError];
  /// here the text ends cleanly and `end` is [TurnEnd.closed], so the chat
  /// keeps the partial reply before it raises (decision H).
  ///
  /// A turn's end is what native's turn-end record says
  /// ([liteRtLmExactTurnEnd]). A turn native ended `context_full` (the
  /// input did not fit what the window has left) fails its text with a
  /// [ContextLimitException], and its end is [TurnEnd.contextLimit]; core's
  /// chat then takes the refused message back out of its history. The
  /// conversation restores itself before the next turn (core 2.6.0 design
  /// §6.4b).
  @override
  EngineTurn startTurn() => _startTurn();

  /// [startTurn] with the app's tool choice for this message, which LiteRT-LM
  /// applies by constrained decoding. Refused before anything is taken from
  /// the queue where it cannot. [ToolChoice.auto] over all the tools of a
  /// session that chooses itself is [startTurn], as on the web.
  @override
  EngineTurn startTurnWith(TurnOptions options) {
    if (nativeTools &&
        declaresTools &&
        userTurnToolChoice == null &&
        options.toolChoice == ToolChoice.auto &&
        options.allowedTools == null) {
      return startTurn();
    }
    final refusal = !nativeTools
        ? 'this model reads its tools from a prompt, which the choice was '
              'written into'
        : !declaresTools
        ? 'the session was opened without tools (ToolChoice.none or none '
              'given), so the model does not know them'
        : toolChoiceRefusal;
    if (refusal != null) {
      throw UnsupportedError(
        'toolChoice and allowedTools cannot be set for one message here: '
        '$refusal',
      );
    }
    return _startTurn(options);
  }

  /// What one message is sent with: [options], else the session's own choice,
  /// which never goes with a message that answers tool calls, whole or mixed
  /// with user text (a history replay after a context trim).
  lm.ToolChoice? _messageToolChoice(
    TurnOptions? options, {
    required bool answersCalls,
  }) {
    final own = answersCalls ? null : userTurnToolChoice;
    if (options == null) return own;
    final required = switch (options.toolChoice) {
      null => own != null,
      final choice => choice == ToolChoice.required,
    };
    final allowed = options.allowedTools?.toList();
    return switch (options.toolChoice) {
      ToolChoice.none => lm.ToolChoice.none,
      _ when allowed == null =>
        required ? lm.ToolChoice.required : lm.ToolChoice.auto,
      _ when required && allowed.length == 1 => lm.ToolChoice.forcedFunction(
        allowed.single,
      ),
      _ => lm.ToolChoice.allowedTools(allowed, required: required),
    };
  }

  EngineTurn _startTurn([TurnOptions? options]) {
    final stop = _TurnStop();
    return reportedEngineTurn(
      _response(stop, options: options),
      stopped: () => stop.asked,
      closed: () => isClosing,
      isCloseError: (error) => error is LiteRtLmSessionClosedError,
      completed: () => liteRtLmTurnReport(
        _lastTurnContextFull
            ? NativeLastTurnEnd.contextFull
            : conversationHandle(conversation).lastTurnEnd,
        finishReason: stop.finishReason,
        maxOutputTokens: maxOutputTokens,
        // Only a reply that reached its end added its numbers to the record.
        metrics: stop.finishReason == null
            ? null
            : liteRtLmTurnMetrics(
                conversationNativeBenchmark(conversation),
                timeToFirstToken: stop.timeToFirstToken,
                carriedThought: stop.carriedThought,
                prefillsBefore: stop.prefillsBefore,
              ),
      ),
    );
  }

  /// Core calls it once, from [close].
  @override
  Future<void> closeSession() async {
    _closedSignal.complete();
    _queryBuffer.clear();
    _stagedMessages.clear();
    _pendingImages.clear();
    _pendingVideos.clear();
    _pendingAudio = null;
    _pendingToolResponses.clear();
    try {
      await conversation.close();
    } finally {
      onClose();
    }
  }
}

/// [call], with a failed native call thrown as the [StateError] core's
/// option scoring has always got.
@visibleForTesting
Future<T> liteRtLmAsStateError<T>(Future<T> Function() call) async {
  try {
    return await call();
  } on lm.LiteRtLmNativeException catch (e, st) {
    Error.throwWithStackTrace(StateError(e.message), st);
  }
}

/// [OptionScorer] over the engine an [FfiInferenceModel] loaded. Holds no
/// native resource between calls: each scoring pass opens and deletes its own
/// session, or one per target after [useSessionPerTarget].
final class _LiteRtLmOptionScorer extends OptionScorer {
  _LiteRtLmOptionScorer(this._model);

  final FfiInferenceModel _model;
  bool _closed = false;

  /// Whether each target is scored in a session of its own
  /// ([useSessionPerTarget]) rather than after a rewind.
  bool _sessionPerTarget = false;

  /// Fired by [close]: stops this scorer's native runs, its share of the
  /// self-check included.
  final _closeSignal = _ScorerCloseSignal();

  /// Every call goes through here, so a scorer or model closed between calls
  /// is a stop, not a failure: a scorer waiting on this one's self-check runs
  /// it again for itself (see `_scoringCheckFor`).
  lm.Engine get _engine {
    if (_closed) throw ScoringStoppedError('The option scorer is closed.');
    if (_model._closing) throw ScoringStoppedError('The model is closed.');
    return _model.engine;
  }

  /// One scoring run, stopped by [close] or [cancelToken]; a stop by [close]
  /// is a [ScoringStoppedError], as a closed scorer's call is.
  Future<OptionScoringRun> _score(
    String prompt,
    List<String> targets, {
    CancelToken? cancelToken,
  }) async {
    final engine = _engine;
    final signals = [
      _closeSignal,
      if (cancelToken != null) CancelTokenSignal(cancelToken),
    ];
    try {
      // A native failure as option scoring has always reported it.
      return (await liteRtLmAsStateError(
        () => engine.scoreTargets(
          prompt,
          targets,
          cancel: _AnyCancelSignal(signals),
          sessionPerTarget: _sessionPerTarget,
        ),
      )).toCore;
    } on lm.ScoringCancelledException {
      if (_closed) throw ScoringStoppedError('The option scorer is closed.');
      rethrow;
    } on UnsupportedError catch (e, st) {
      // A rewind on a model with linear attention state: litertlm_dart's
      // message names the parameter its caller can set, an app has none and
      // needs another file.
      final rewindRefused =
          !_sessionPerTarget && engineNoRewindReason(engine) != null;
      Error.throwWithStackTrace(
        DeciderUnsupportedException(
          rewindRefused
              ? 'The decision in this model file is scored with a rewind '
                    'between options, and the model keeps linear attention '
                    'state, which a rewind does not restore. Re-export the '
                    'decision with LiteTune, which writes method fresh_engine '
                    'for this model family (LFM2, Qwen 3.5).'
              : e.message ?? '$e',
        ),
        st,
      );
    }
  }

  @override
  Future<List<int>> tokenize(String text) =>
      liteRtLmAsStateError(() => _engine.tokenize(text));

  @override
  Future<String> detokenize(List<int> ids) =>
      liteRtLmAsStateError(() => _engine.detokenize(ids));

  @override
  Future<String> renderUserMessage(String content) =>
      liteRtLmAsStateError(() => engineRenderUserMessage(_engine, content));

  /// Each target in a fresh session on this model's engine, with the prompt
  /// prefilled in each: on LiteRT-LM 0.21.0 a new session starts from step 0,
  /// whose state LiteRT-LM resets, so it scores a target as an engine of its
  /// own does (measured on LFM2.5 350M and Qwen 3.5 0.8B, CPU).
  @override
  Future<void> useSessionPerTarget() async {
    _engine;
    _sessionPerTarget = true;
  }

  @override
  Future<void> prepare(List<String> targets) =>
      withCoreErrors(() => _model._scoringCheckFor(this, targets));

  @override
  Future<OptionScoringRun> score(
    String prompt,
    List<String> targets, {
    CancelToken? cancelToken,
  }) async {
    await withCoreErrors(() => _model._scoringCheckFor(this, targets));
    // The session adds BOS itself, so a prompt that starts with its text
    // would carry two.
    if (prompt.startsWith('<bos>')) {
      throw const DeciderUnsupportedException(
        'The rendered prompt starts with <bos>, which the scoring session '
        'adds itself.',
      );
    }
    return withCoreErrors(
      () => _score(prompt, targets, cancelToken: cancelToken),
    );
  }

  /// Also stops this scorer's native runs in flight — a decision's, or the
  /// self-check it started — at their next check, so a closed decider does
  /// not keep the engine busy scoring options nobody will read.
  @override
  Future<void> close() async {
    _closed = true;
    _closeSignal.fire();
  }
}

/// A scorer's close, as a cancel signal.
final class _ScorerCloseSignal implements lm.CancelSignal {
  final _fired = Completer<void>();

  void fire() {
    if (!_fired.isCompleted) _fired.complete();
  }

  @override
  bool get isCancelled => _fired.isCompleted;

  @override
  Future<void> get whenCancelled => _fired.future;
}

/// Cancelled when any of [signals] is.
final class _AnyCancelSignal implements lm.CancelSignal {
  _AnyCancelSignal(this.signals);

  final List<lm.CancelSignal> signals;

  @override
  bool get isCancelled => signals.any((s) => s.isCancelled);

  @override
  Future<void> get whenCancelled =>
      Future.any([for (final s in signals) s.whenCancelled]);
}

/// One turn's stop: asked by [FfiInferenceModelSession.stopGeneration] while
/// the turn streams or waits for the one before it.
final class _TurnStop {
  /// LiteRT-LM's reason at the end of the reply; null until then, and for a
  /// turn that was stopped or failed.
  String? finishReason;

  /// From the send to the reply's first chunk.
  Duration? timeToFirstToken;

  /// Whether the reply thought, or wrote to another channel.
  bool carriedThought = false;

  /// The prefills on record before the send, where LiteRT-LM filters thoughts
  /// ([FfiInferenceModelSession.filtersThoughts]); null elsewhere.
  List<NativeBenchmarkTurn>? prefillsBefore;

  /// The prefills on record at the reply's first chunk, the turn's own among
  /// them: until the record grows, LiteRT-LM has not put the answer back
  /// without its thought. Null where it filters none.
  List<NativeBenchmarkTurn>? prefillsAtFirstChunk;

  final _asked = Completer<void>();

  bool get asked => _asked.isCompleted;

  /// Completes when the stop is asked.
  Future<void> get signal => _asked.future;

  void ask() {
    if (!_asked.isCompleted) _asked.complete();
  }
}
