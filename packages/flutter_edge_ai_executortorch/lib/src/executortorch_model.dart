// This implementation keeps the deprecated singleton chat API until 3.0.
// ignore_for_file: deprecated_member_use

import 'package:flutter_edge_ai/engine.dart'
    show ChatRequest, CloseNotifier, ResolvedChatRequest, SessionRequest;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;

import 'executortorch_channel.dart';
import 'executortorch_session.dart';

/// A loaded `.pte` program, shared by independently owned conversations.
///
/// The deprecated singleton lane ([session]) and the detached
/// [openEngineSession] lane follow the same split every engine keeps. The
/// program itself has no per-session state beyond the KV cache the LLM
/// extension keeps for the running turn; conversation history lives in each
/// [ExecuTorchSession].
final class ExecuTorchInferenceModel extends edge.InferenceModel
    with CloseNotifier {
  /// Takes ownership of [platform]; [report] is what the plugin answered at
  /// load.
  ExecuTorchInferenceModel({
    required this.platform,
    required this.report,
    required this.maxTokens,
    required this.activeBackend,
    this.modelType = edge.ModelType.llama,
    this.maxConcurrentSessions,
  });

  /// The platform seam the model and its sessions drive.
  final ExecuTorchPlatform platform;

  /// What the plugin reported at load (runtime + backend).
  final ExecuTorchLoadReport report;

  @override
  final int maxTokens;
  @override
  final edge.PreferredBackend? activeBackend;

  /// The loaded family; defaults to Llama (Meta's published `.pte` exports).
  final edge.ModelType modelType;

  /// Cap for detached sessions; the legacy singleton has a separate lane.
  final int? maxConcurrentSessions;

  @override
  edge.ModelFileType get fileType => edge.ModelFileType.pte;

  final Set<ExecuTorchSession> _detached = {};
  ExecuTorchSession? _session;
  Future<void> _lifecycle = Future<void>.value();
  Future<void>? _closing;
  bool _closed = false;
  int _nextSessionId = 1;

  @override
  bool get isClosed => _closed;
  @override
  ExecuTorchSession? get session => _session;
  @override
  List<edge.InferenceModelSession> get engineSessions => [
    ?_session,
    ..._detached,
  ];

  /// The backend name the plugin reports to core's diagnostics.
  String get backendName => report.backend;

  /// Tool calling needs the runtime to render declarations and parse calls;
  /// the ExecuTorch LLM extension exposes neither, so tool-bearing requests
  /// are refused with a named error instead of silently dropping the tools.
  @override
  ResolvedChatRequest resolveChatRequest(ChatRequest request) {
    final effectiveTools = request.supportsFunctionCalls == false
        ? const <edge.Tool>[]
        : request.tools;
    if (effectiveTools.isNotEmpty) {
      throw UnsupportedError(
        'flutter_edge_ai_executortorch does not support tool calling: the '
        'ExecuTorch LLM runtime renders no tool declarations and parses no '
        'calls. Use a .litertlm Gemma 4 or .gguf engine for tools.',
      );
    }
    if (request.tokenBuffer < 0 || request.tokenBuffer >= maxTokens) {
      throw ArgumentError(
        'tokenBuffer must be nonnegative and below context size.',
      );
    }
    return super.resolveChatRequest(request);
  }

  /// No grammar-constrained decoding is exposed by the ExecuTorch Java API,
  /// so core refuses every response format with this reason.
  @override
  edge.StructuredOutputSupport get engineStructuredOutputSupport =>
      const edge.StructuredOutputSupport.none(
        'The ExecuTorch Android runtime exposes no grammar-constrained '
        'decoding.',
      );

  @override
  Future<ExecuTorchSession> createSession({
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
  }) {
    if (tools.isNotEmpty) {
      throw UnsupportedError(
        'flutter_edge_ai_executortorch does not support tool calling.',
      );
    }
    return _makeSession(
      detached: false,
      temperature: temperature,
      randomSeed: randomSeed,
      topK: topK,
      systemInstruction: systemInstruction,
      maxOutputTokens: maxOutputTokens,
    );
  }

  @override
  Future<ExecuTorchSession> openEngineSession(SessionRequest request) {
    if (request.tools.isNotEmpty) {
      throw UnsupportedError(
        'flutter_edge_ai_executortorch does not support tool calling.',
      );
    }
    return _makeSession(
      detached: true,
      temperature: request.temperature,
      randomSeed: request.randomSeed,
      topK: request.topK,
      systemInstruction: request.systemInstruction,
      maxOutputTokens: request.maxOutputTokens,
    );
  }

  Future<ExecuTorchSession> _makeSession({
    required bool detached,
    double? temperature,
    int? randomSeed,
    int? topK,
    String? systemInstruction,
    int? maxOutputTokens,
  }) async {
    if (_closed) throw StateError('The model is closed.');
    final limit = maxOutputTokens;
    if (limit != null && limit <= 0) {
      throw ArgumentError('Use a positive output limit.');
    }
    final sampling = edge.SamplingParams.resolve(
      edge.SamplingParams(
        temperature: temperature,
        randomSeed: randomSeed,
        topK: topK,
      ),
      modelType: modelType,
      thinking: false,
    );
    final operation = _lifecycle.then((_) async {
      if (_closed) throw StateError('The model is closed.');
      if (detached &&
          maxConcurrentSessions != null &&
          _detached.length >= maxConcurrentSessions!) {
        throw StateError(
          'maxConcurrentSessions ($maxConcurrentSessions) reached; close a '
          'detached session first.',
        );
      }
      final sessionId = _nextSessionId++;
      late final ExecuTorchSession next;
      next = ExecuTorchSession(
        platform: platform,
        sessionId: sessionId,
        modelType: modelType,
        maxOutputTokens: limit ?? maxTokens - 1,
        temperature: sampling.temperature,
        topK: sampling.topK,
        randomSeed: sampling.randomSeed,
        systemInstruction: systemInstruction,
        onClose: (session) {
          _detached.remove(session);
          if (identical(_session, session)) _session = null;
        },
      );
      // Validate the replacement before closing a usable legacy session.
      if (!detached) await _session?.close();
      if (_closed) {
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

  @override
  Future<void> close() {
    if (_closing != null) return _closing!;
    _closed = true;
    return _closing = _close();
  }

  Future<void> _close() async {
    await _lifecycle;
    try {
      await Future.wait(sessions.map((session) => session.close()));
    } finally {
      try {
        await platform.unload();
      } finally {
        fireCloseListeners();
      }
    }
  }
}
