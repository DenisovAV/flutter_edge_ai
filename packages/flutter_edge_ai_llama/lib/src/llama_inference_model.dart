// This implementation keeps the deprecated singleton chat API until 3.0.
// ignore_for_file: deprecated_member_use

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:llamadart/llamadart.dart' as llama;

import 'engine_queue.dart';
import 'llama_chat_turn_hooks.dart';
import 'llama_inference_session.dart';
import 'runtime_error.dart';
import 'structured_output_schema.dart';

/// Loaded GGUF weights shared by independently owned logical dialogues.
///
/// Unset sampling values use core's family/thinking defaults, then its fallback.
/// The pinned llamadart API does not expose model-file sampling defaults.
/// Explicit values take precedence; `topK: 1` or `temperature: 0` is greedy.
/// Invalid sampling values throw [ArgumentError] before replacing a session.
base class LlamaInferenceModel extends edge.InferenceModel {
  /// Takes ownership of [engine] and its optional projector.
  LlamaInferenceModel({
    required this.engine,
    required this.maxTokens,
    required this.activeBackend,
    this.modelType = edge.ModelType.general,
    this.supportImage = false,
    this.supportAudio = false,
    this.maxNumImages,
    this.maxConcurrentSessions,
    this.defaultLoraPath,
    this.structuredOutput = const edge.StructuredOutputSupport.none(
      'This GGUF model was not loaded through LlamaEngineProvider.',
    ),
    this.supportsThinkingTokenBudget = false,
  }) {
    _queue = EngineQueue(
      onInvalidated: (_, _) {
        // Starting the close marks this model unusable for core's cache.
        // Awaiting it here would deadlock the action that still owns the
        // queue.
        unawaited(
          close().then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              edgeAiLog('GGUF runtime disposal failed: $error\n$stack');
            },
          ),
        );
      },
    );
  }

  /// Engine owned by this model.
  final llama.LlamaEngine engine;
  @override
  final int maxTokens;
  @override
  final edge.PreferredBackend? activeBackend;

  /// Installed model family used when a chat does not override it.
  ///
  /// Determines unset sampling values and the chat's family identity. Direct
  /// construction defaults to [edge.ModelType.general].
  final edge.ModelType modelType;

  /// Whether the loaded projector was qualified for image input.
  final bool supportImage;

  /// Whether the loaded projector was qualified for audio input.
  final bool supportAudio;

  /// Maximum images in one input message.
  final int? maxNumImages;

  /// Cap for detached sessions; the legacy singleton has a separate lane.
  final int? maxConcurrentSessions;

  /// Installed model-level LoRA, used unless a session supplies another adapter.
  final String? defaultLoraPath;

  /// What a response format may ask of this model as loaded: llamadart's
  /// grammar constraint, enabled per host and backend after its run
  /// (`LlamaEngineProvider` decides).
  final edge.StructuredOutputSupport structuredOutput;

  /// Whether the loaded runtime reports llama.cpp's reasoning-budget sampler.
  @override
  final bool supportsThinkingTokenBudget;

  @override
  bool get supportsRepetitionPenalty => true;

  @override
  edge.ModelFileType get fileType => edge.ModelFileType.gguf;

  late final EngineQueue _queue;
  final Set<LlamaInferenceSession> _detached = {};
  LlamaInferenceSession? _session;
  Future<void> _lifecycle = Future<void>.value();
  @override
  LlamaInferenceSession? get session => _session;
  @override
  List<edge.InferenceModelSession> get engineSessions => [
    ?_session,
    ..._detached,
  ];

  /// Tools are off when [ChatRequest.supportsFunctionCalls] is false and on
  /// whenever there are any otherwise; [edge.ToolChoice.required] needs one.
  /// The GGUF template renders the declarations itself.
  @override
  ResolvedChatRequest resolveChatRequest(ChatRequest request) {
    if (request.tokenBuffer < 0 || request.tokenBuffer >= maxTokens) {
      throw ArgumentError(
        'tokenBuffer must be nonnegative and below context size.',
      );
    }
    final effectiveTools = request.supportsFunctionCalls == false
        ? const <edge.Tool>[]
        : request.tools;
    if (request.toolChoice == edge.ToolChoice.required &&
        effectiveTools.isEmpty) {
      throw ArgumentError('ToolChoice.required needs enabled tools.');
    }
    return ResolvedChatRequest(
      modelType: request.modelType ?? modelType,
      supportImage: request.supportImage ?? supportImage,
      supportAudio: request.supportAudio ?? supportAudio,
      supportsFunctionCalls: effectiveTools.isNotEmpty,
      tools: effectiveTools,
      maxFunctionBufferLength: request.maxFunctionBufferLength ?? 1024,
      runtimeInjectsToolDeclarations: true,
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
  }

  @override
  edge.StructuredOutputSupport get engineStructuredOutputSupport =>
      structuredOutput;

  /// The schemas within the dialect that llamadart's GBNF converter refuses.
  @override
  edge.ResponseFormatUnsupportedException? engineRefusalFor(
    edge.JsonSchemaResponseFormat format,
  ) => llamaSchemaRefusal(format);

  @override
  ChatTurnHooks createChatTurnHooks(ResolvedChatRequest request) =>
      LlamaChatTurnHooks(
        enableThinking: request.enableThinking,
        tokenBuffer: request.tokenBuffer,
      );

  @override
  Future<edge.InferenceChat> createChat({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    int tokenBuffer = 256,
    String? loraPath,
    bool? supportImage,
    bool? supportAudio,
    List<edge.Tool> tools = const [],
    bool? supportsFunctionCalls,
    bool enableThinking = false,
    edge.ModelType? modelType,
    edge.ToolChoice toolChoice = edge.ToolChoice.auto,
    int? maxFunctionBufferLength,
    String? systemInstruction,
    int? maxOutputTokens,
  }) async {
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
      ),
    );
    final result = edge.InferenceChat(
      sessionCreator: () => _makeSession(
        detached: false,
        temperature: resolved.temperature,
        randomSeed: resolved.randomSeed,
        topK: resolved.topK,
        topP: resolved.topP,
        loraPath: resolved.loraPath,
        enableVisionModality: resolved.supportImage,
        enableAudioModality: resolved.supportAudio,
        systemInstruction: resolved.systemInstruction,
        enableThinking: resolved.enableThinking,
        modelType: resolved.modelType,
        tools: resolved.tools,
        maxOutputTokens: resolved.maxOutputTokens,
        toolChoice: llamaToolChoice(resolved.toolChoice),
      ),
      maxTokens: maxTokens,
      tokenBuffer: resolved.tokenBuffer,
      supportImage: resolved.supportImage,
      supportAudio: resolved.supportAudio,
      tools: resolved.tools,
      supportsFunctionCalls: resolved.supportsFunctionCalls,
      enableThinking: resolved.enableThinking,
      modelType: resolved.modelType,
      fileType: fileType,
      toolChoice: resolved.toolChoice,
      maxFunctionBufferLength: resolved.maxFunctionBufferLength,
      runtimeInjectsToolDeclarations: resolved.runtimeInjectsToolDeclarations,
      turnHooks: createChatTurnHooks(resolved),
    );
    await result.initSession();
    chat = result;
    return result;
  }

  @override
  Future<LlamaInferenceSession> createSession({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    String? loraPath,
    bool? enableVisionModality,
    bool? enableAudioModality,
    String? systemInstruction,
    bool enableThinking = false,
    List<edge.Tool> tools = const [],
    int? maxOutputTokens,
  }) => _makeSession(
    detached: false,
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

  @override
  Future<LlamaInferenceSession> openEngineSession(SessionRequest request) =>
      _makeSession(
        detached: true,
        temperature: request.temperature,
        randomSeed: request.randomSeed,
        topK: request.topK,
        topP: request.topP,
        loraPath: request.loraPath,
        enableVisionModality: request.enableVisionModality,
        enableAudioModality: request.enableAudioModality,
        systemInstruction: request.systemInstruction,
        enableThinking: request.enableThinking,
        modelType: request.modelType,
        tools: request.tools,
        maxOutputTokens: request.maxOutputTokens,
        toolChoice: llamaToolChoice(request.toolChoice),
        thinkingTokenBudget: request.thinkingTokenBudget,
        repetitionPenalty: request.repetitionPenalty,
        responseFormat: request.responseFormat,
      );

  Future<LlamaInferenceSession> _makeSession({
    required bool detached,
    edge.ModelType? modelType,
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    String? loraPath,
    bool? enableVisionModality,
    bool? enableAudioModality,
    String? systemInstruction,
    bool enableThinking = false,
    List<edge.Tool> tools = const [],
    int? maxOutputTokens,
    llama.ToolChoice toolChoice = llama.ToolChoice.auto,
    edge.JsonSchemaResponseFormat? responseFormat,
    int? thinkingTokenBudget,
    double? repetitionPenalty,
  }) async {
    _queue.ensureValid();
    if (isClosing) throw StateError('The model is closed.');
    if (enableVisionModality == true && !supportImage ||
        enableAudioModality == true && !supportAudio) {
      throw UnsupportedError(
        'Load a compatible projector and enable supportImage/supportAudio on getActiveModel first.',
      );
    }
    if (kIsWeb && loraPath != null) {
      throw UnsupportedError('This connector does not wire Web LoRA adapters.');
    }
    if (activeBackend == edge.PreferredBackend.npu && loraPath != null) {
      throw UnsupportedError(
        'The Hexagon NPU path takes no LoRA adapter; load the model on the '
        'CPU or GPU for one.',
      );
    }
    final limit = maxOutputTokens;
    if (limit != null && limit <= 0) {
      throw ArgumentError('Use a positive output limit.');
    }
    if (repetitionPenalty != null &&
        (repetitionPenalty < 0.001 || repetitionPenalty > 100)) {
      throw ArgumentError.value(
        repetitionPenalty,
        'repetitionPenalty',
        'llama.cpp takes 0.001 to 100',
      );
    }
    final sampling = edge.SamplingParams.resolve(
      edge.SamplingParams(
        temperature: temperature,
        randomSeed: randomSeed,
        topK: topK,
        topP: topP,
      ),
      modelType: modelType ?? this.modelType,
      thinking: enableThinking,
    );
    return _register(
      LlamaInferenceSession(
        engine: engine,
        queue: _queue,
        contextSize: maxTokens,
        params: llama.GenerationParams(
          temp: sampling.temperature,
          seed: sampling.randomSeed,
          topK: sampling.topK,
          topP: sampling.topP,
          maxTokens: limit ?? maxTokens - 1,
          thinkingBudget: thinkingTokenBudget == null
              ? null
              : llama.ThinkingBudget(maxTokens: thinkingTokenBudget),
        ).copyWith(penalty: repetitionPenalty),
        outputLimit: limit,
        systemInstruction: systemInstruction,
        enableThinking: enableThinking,
        enableVision: enableVisionModality ?? supportImage,
        enableAudio: enableAudioModality ?? supportAudio,
        maxImages: maxNumImages,
        loraPath: loraPath,
        defaultLoraPath: defaultLoraPath,
        tools: tools,
        toolChoice: toolChoice,
        responseFormat: responseFormat,
        onClose: _forget,
        onClone: _clone,
      ),
      detached: detached,
      validate: true,
    );
  }

  /// A copy is always its own session, whichever kind it was made from, and
  /// its template passed when the original opened.
  Future<LlamaInferenceSession> _clone(LlamaInferenceSession source) =>
      _register(
        LlamaInferenceSession.copyOf(source),
        detached: true,
        validate: false,
      );

  void _forget(LlamaInferenceSession session) {
    _detached.remove(session);
    if (identical(_session, session)) _session = null;
  }

  Future<LlamaInferenceSession> _register(
    LlamaInferenceSession next, {
    required bool detached,
    required bool validate,
  }) {
    final operation = _lifecycle.then((_) async {
      if (isClosing) throw StateError('The model is closed.');
      if (detached &&
          maxConcurrentSessions != null &&
          _detached.length >= maxConcurrentSessions!) {
        throw StateError(
          'maxConcurrentSessions ($maxConcurrentSessions) reached; close a detached session first.',
        );
      }
      // Rendering without token counting reads cached metadata, not runtime
      // context. Do not wait behind the turn this replacement must cancel.
      try {
        if (validate) await next.validateTools();
        _queue.ensureValid();
      } catch (error, stack) {
        if (error is llama.LlamaStateException) _queue.invalidate(error, stack);
        Error.throwWithStackTrace(runtimeError(error), stack);
      }
      // Validate the replacement before closing a usable legacy session.
      if (!detached) await _session?.close();
      if (isClosing) {
        await next.close();
        throw StateError('The model is closed.');
      }
      if (detached) {
        _detached.add(next);
      } else {
        _session = next;
      }
      return next;
    });
    _lifecycle = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  /// Disposes the engine through its queue, after any session change still
  /// running; core has closed the sessions first.
  @override
  Future<void> closeModel() async {
    await _lifecycle;
    await _queue.run(engine.dispose, allowInvalid: true);
  }
}
