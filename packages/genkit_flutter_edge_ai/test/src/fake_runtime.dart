// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart'
    show
        ChatRequest,
        ChatTurnHooks,
        EngineTurn,
        ResolvedChatRequest,
        SessionRequest;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

/// The loaders a test hands the plugin: `flutterEdgeAi(model:
/// runtime.getActiveModel, embedder: runtime.getActiveEmbedder, ...)`, with
/// counters and a load error to script.
class FakeRuntime {
  FakeRuntime({
    FakeInferenceModel? model,
    FakeEmbeddingModel? embedder,
    this.imageGenerator,
    this.recognizer,
    this.synthesizer,
  }) : modelToReturn = model ?? FakeInferenceModel(),
       embedderToReturn = embedder ?? FakeEmbeddingModel();

  /// What [getActiveModel] returns; a test swaps it to stand for a newly
  /// built model.
  FakeInferenceModel modelToReturn;

  /// What [getActiveEmbedder] returns once [embedderQueue] is empty.
  FakeEmbeddingModel embedderToReturn;

  /// Handed out, in order, before [embedderToReturn] — so a test can serve a
  /// model that is already closed and then a fresh one.
  final embedderQueue = <FakeEmbeddingModel>[];

  /// What [getActiveImageGenerator], [getActiveStt] and [getActiveTts]
  /// return.
  FakeImageGenerator? imageGenerator;
  FakeSpeechRecognizer? recognizer;
  FakeSpeechSynthesizer? synthesizer;

  int getActiveModelCallCount = 0;
  int getActiveEmbedderCallCount = 0;
  int loadCallCount = 0;

  /// When set, every loader throws it.
  Object? loadError;

  Future<gemma.InferenceModel> getActiveModel() async {
    getActiveModelCallCount++;
    if (loadError case final error?) throw error;
    return modelToReturn;
  }

  Future<gemma.EmbeddingModel> getActiveEmbedder() async {
    getActiveEmbedderCallCount++;
    if (loadError case final error?) throw error;
    return embedderQueue.isEmpty ? embedderToReturn : embedderQueue.removeAt(0);
  }

  Future<gemma.ImageGenerator> getActiveImageGenerator() async {
    loadCallCount++;
    if (loadError case final error?) throw error;
    return imageGenerator ??= FakeImageGenerator();
  }

  Future<gemma.SpeechRecognizer> getActiveStt() async {
    loadCallCount++;
    if (loadError case final error?) throw error;
    return recognizer ??= FakeSpeechRecognizer();
  }

  Future<gemma.SpeechSynthesizer> getActiveTts() async {
    loadCallCount++;
    if (loadError case final error?) throw error;
    return synthesizer ??= FakeSpeechSynthesizer();
  }

  /// The plugin over these loaders.
  GenkitFlutterEdgeAiPlugin plugin({
    Map<String, ModelLoader<gemma.Decider>> deciders = const {},
  }) => flutterEdgeAi(
    model: getActiveModel,
    embedder: getActiveEmbedder,
    imageGenerator: getActiveImageGenerator,
    speechToText: getActiveStt,
    textToSpeech: getActiveTts,
    deciders: deciders,
  );
}

/// Fake inference model that backs each prompt-only [openChat] with a
/// [FakeInferenceChat].
final class FakeInferenceModel extends gemma.InferenceModel {
  FakeInferenceModel({this.maxTokensValue = 1024});

  /// The context window the model reports.
  int maxTokensValue;
  FakeInferenceChat? chatToReturn;
  int promptOpenChatCallCount = 0;

  /// Without [chatToReturn], each prompt-only [openChat] gets a fresh fake
  /// chat from this (a plain one when unset) and records it in [chats].
  FakeInferenceChat Function()? newChat;

  /// The fake chats backing prompt-only [openChat] calls, in order.
  final List<FakeInferenceChat> chats = [];
  final List<FakeInferenceChat> _pendingPlainChats = [];

  @override
  int get maxTokens => maxTokensValue;

  @override
  gemma.ModelFileType get fileType => gemma.ModelFileType.task;

  @override
  gemma.PreferredBackend? get activeBackend => null;

  @override
  gemma.InferenceModelSession? get session => null;

  @override
  set chat(gemma.InferenceChat? chat) {}

  @override
  gemma.InferenceChat? get chat => null;

  gemma.ToolChoice? lastToolChoice;
  List<gemma.Tool> lastTools = const [];
  String? lastSystemInstruction;
  int? lastMaxFunctionBufferLength;
  int? lastMaxOutputTokens;
  ({double? temperature, int? topK, double? topP, int? randomSeed})?
  lastSampling;

  /// Whether the model was loaded with its image / audio encoder: a chat
  /// takes images or audio only when it asked for them and these are true,
  /// as an engine's `resolveChatRequest` decides.
  bool loadedWithImage = true;
  bool loadedWithAudio = true;

  /// The model type the last `openChat` asked for (null = the model's own).
  gemma.ModelType? lastModelType;

  @override
  ResolvedChatRequest resolveChatRequest(ChatRequest request) {
    lastModelType = request.modelType;
    final resolved = super.resolveChatRequest(request);
    return ResolvedChatRequest(
      modelType: resolved.modelType,
      supportImage: resolved.supportImage && loadedWithImage,
      supportAudio: resolved.supportAudio && loadedWithAudio,
      supportsFunctionCalls: resolved.supportsFunctionCalls,
      tools: resolved.tools,
      maxFunctionBufferLength: resolved.maxFunctionBufferLength,
      temperature: resolved.temperature,
      randomSeed: resolved.randomSeed,
      topK: resolved.topK,
      topP: resolved.topP,
      tokenBuffer: resolved.tokenBuffer,
      loraPath: resolved.loraPath,
      enableThinking: resolved.enableThinking,
      toolChoice: resolved.toolChoice,
      systemInstruction: resolved.systemInstruction,
      maxOutputTokens: resolved.maxOutputTokens,
      responseFormat: resolved.responseFormat,
    );
  }

  /// When set, every `openChat` fails with it, as on a model closed under
  /// the request.
  Object? openError;

  @override
  ChatTurnHooks createChatTurnHooks(ResolvedChatRequest request) {
    if (openError case final error?) throw error;
    if (request.responseFormat != null) {
      return super.createChatTurnHooks(request);
    }
    promptOpenChatCallCount++;
    lastToolChoice = request.toolChoice;
    lastTools = request.tools;
    lastSystemInstruction = request.systemInstruction;
    lastMaxFunctionBufferLength = request.maxFunctionBufferLength;
    lastMaxOutputTokens = request.maxOutputTokens;
    lastSampling = (
      temperature: request.temperature,
      topK: request.topK,
      topP: request.topP,
      randomSeed: request.randomSeed,
    );
    final chat = chatToReturn ?? newChat?.call() ?? FakeInferenceChat();
    chats.add(chat);
    _pendingPlainChats.add(chat);
    return chat._turns;
  }

  /// What the model enforces; null = core's default, which refuses every
  /// format.
  gemma.StructuredOutputSupport? structuredSupport;

  @override
  gemma.StructuredOutputSupport get engineStructuredOutputSupport =>
      structuredSupport ?? super.engineStructuredOutputSupport;

  /// The engine's own refusal, by call (1 for the first): core asks once in
  /// `refusalFor` and again in `openChat`.
  gemma.ResponseFormatUnsupportedException? Function(int call)? refusal;
  int refusalCalls = 0;

  @override
  gemma.ResponseFormatUnsupportedException? engineRefusalFor(
    gemma.JsonSchemaResponseFormat format,
  ) => refusal?.call(++refusalCalls);

  /// What core's `openChat` asked the engine for, one per session it opened.
  final List<SessionRequest> sessionRequests = [];

  /// What the last session core opened was asked for, plain or structured.
  SessionRequest? lastSessionRequest;

  /// Whether the model takes each 2.9.4 session option; without one core
  /// refuses the option with `UnsupportedError`. True by default, unlike
  /// core's `supports…` getters, so a test opts out of an option.
  bool takesVisualTokenBudget = true;
  bool takesThinkingTokenBudget = true;
  bool takesRepetitionPenalty = true;

  @override
  bool get supportsVisualTokenBudget => takesVisualTokenBudget;

  @override
  bool get supportsThinkingTokenBudget => takesThinkingTokenBudget;

  @override
  bool get supportsRepetitionPenalty => takesRepetitionPenalty;

  /// The sessions core's `openChat` opened, in order.
  final List<FakeStructuredSession> openedSessions = [];

  /// Each session core's `openChat` opens comes from this (a session that
  /// answers `{}` when unset).
  FakeStructuredSession Function()? newSession;

  @override
  Future<gemma.InferenceModelSession> openEngineSession(
    SessionRequest request,
  ) async {
    lastSessionRequest = request;
    if (request.responseFormat == null && _pendingPlainChats.isNotEmpty) {
      return _FakeChatSession(_pendingPlainChats.removeAt(0));
    }
    sessionRequests.add(request);
    final session = newSession?.call() ?? FakeStructuredSession();
    openedSessions.add(session);
    return session;
  }

  @override
  List<gemma.InferenceModelSession> get engineSessions => [
    for (final session in openedSessions)
      if (!session.closed) session,
  ];

  @override
  Future<gemma.InferenceModelSession> createSession({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    String? loraPath,
    bool? enableVisionModality,
    bool? enableAudioModality,
    String? systemInstruction,
    bool enableThinking = false,
    List<gemma.Tool> tools = const [],
    int? maxOutputTokens,
  }) async {
    throw UnimplementedError('FakeInferenceModel.createSession');
  }

  /// Nothing to free: core closes the sessions and fires the close
  /// listeners, as when it closes a model to build another.
  @override
  Future<void> closeModel() async {}
}

/// Fake chat that returns preconfigured responses.
///
/// Core runs both generation paths through one [ChatTurnHooks.responses], so
/// whichever of [blockingResponse] and [streamingResponses] a test assigned
/// last is what every turn produces; [generateChatResponse] collects it.
class FakeInferenceChat extends gemma.InferenceChat {
  FakeInferenceChat() : this._(_FakeTurns());

  FakeInferenceChat._(this._turns)
    : super(sessionCreator: null, maxTokens: 1024, turnHooks: _turns) {
    _turns.chat = this;
  }

  final _FakeTurns _turns;

  /// The turn when a test scripted it as one response, as a blocking call
  /// returns it.
  gemma.ModelResponse get blockingResponse => _blockingResponse;
  set blockingResponse(gemma.ModelResponse response) {
    _blockingResponse = response;
    _streamed = false;
  }

  gemma.ModelResponse _blockingResponse = const gemma.TextResponse(
    'fake response',
  );

  /// The turn when a test scripted it as chunks, as a stream yields them.
  List<gemma.ModelResponse> get streamingResponses => _streamingResponses;
  set streamingResponses(List<gemma.ModelResponse> responses) {
    _streamingResponses = responses;
    _streamed = true;
  }

  List<gemma.ModelResponse> _streamingResponses = [
    const gemma.TextResponse('fake '),
    const gemma.TextResponse('response'),
  ];

  /// Which script was assigned last; the defaults read the same either way.
  bool _streamed = false;

  /// When set, a turn is core's own on the session, which streams these
  /// tokens as an engine's text, and core parses the calls in it, as on an
  /// engine without turn hooks (`.litertlm`, MediaPipe, ONNX).
  List<String>? coreTurnTokens;

  /// How the engine says each turn ended (`ChatTurnHooks.lastTurnEnd`, or
  /// the exact end of a core turn); null = it cannot say.
  gemma.TurnEnd? turnEnd = gemma.TurnEnd.endOfSequence;

  /// The numbers the engine reports for each turn; null = none.
  gemma.TurnMetrics? turnMetrics;

  /// When set, the transcript the engine keeps itself
  /// (`ChatTurnHooks.history`), so [fullHistory] reads it; a turn scripted
  /// with [blockingResponse] or [streamingResponses] appends [turnCommits]
  /// to it before its first response, as an engine commits its calls.
  List<gemma.Message>? transcript;
  List<gemma.Message> turnCommits = const [];

  /// Messages received via [addQueryChunk].
  final List<gemma.Message> receivedMessages = [];

  int addQueryChunkCallCount = 0;

  /// What the chat's session reports after a generation; without it the
  /// session is unset, as on an engine that reports nothing. A closed chat
  /// has no session either.
  gemma.SessionMetrics? sessionMetrics;

  @override
  gemma.InferenceModelSession get session =>
      _MetricsSession(sessionMetrics, closed: closeCallCount > 0);

  @override
  Future<void> initSession() async {
    // No-op: no real session needed.
  }

  @override
  Future<void> addQueryChunk(
    gemma.Message message, [
    bool noTool = false,
    bool prefix = false,
  ]) async {
    addQueryChunkCallCount++;
    if (addQueryChunkError case final error?) throw error;
    receivedMessages.add(message);
  }

  /// When set, [addQueryChunk] fails with it.
  Object? addQueryChunkError;

  /// When set, [generateChatResponse] waits on it, so a test can cancel in
  /// the middle of a generation; [stopGeneration] completes it.
  Completer<void>? generationGate;

  int stopGenerationCallCount = 0;

  /// When set, [stopGeneration] stays in flight until it completes.
  Completer<void>? stopLanding;

  /// When set, [stopGeneration] fails with it.
  Object? stopError;

  /// When set, the next [generateChatResponse] fails with it (once).
  Object? generationError;

  /// Called as a turn scripted with [blockingResponse] starts.
  void Function()? onGenerate;

  Stream<gemma.ModelResponse> _turn() async* {
    transcript?.addAll(turnCommits);
    if (_streamed) {
      for (final (index, response) in streamingResponses.indexed) {
        yield response;
        // With a gate, the stream pauses after its first chunk until the
        // gate opens, so a test can cancel mid-stream.
        if (index == 0) await generationGate?.future;
      }
      // A failure after the chunks, as a model closed mid-turn ends.
      if (generationError case final error?) {
        generationError = null;
        throw error;
      }
      return;
    }
    onGenerate?.call();
    await generationGate?.future;
    if (generationError case final error?) {
      generationError = null;
      throw error;
    }
    yield blockingResponse;
  }

  /// When true, [stopGeneration] throws before returning its future.
  bool stopThrowsSynchronously = false;

  @override
  Future<void> stopGeneration() {
    stopGenerationCallCount++;
    final gate = generationGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    if (stopThrowsSynchronously) {
      throw StateError('stop failed synchronously');
    }
    return _landStop();
  }

  Future<void> _landStop() async {
    await stopLanding?.future;
    if (stopError case final error?) throw error;
  }

  /// Closes that have completed, failed ones included. A close completes a
  /// turn of the event loop after it is called, so a caller that does not
  /// await it is caught counting zero.
  int closeCallCount = 0;

  /// When set, [close] fails with it.
  Object? closeError;

  @override
  Future<void> close() async {
    await Future<void>.delayed(Duration.zero);
    closeCallCount++;
    if (closeError case final error?) throw error;
  }
}

/// The engine session under a prompt-only core [gemma.InferenceModel.openChat].
/// Its turn hooks use [chat] for replies; the remaining operations delegate so
/// existing tests can script and inspect the same fake chat.
final class _FakeChatSession extends gemma.InferenceModelSession {
  _FakeChatSession(this.chat);

  final FakeInferenceChat chat;

  @override
  EngineTurn startTurn() {
    final tokens = chat.coreTurnTokens;
    if (tokens == null) {
      throw StateError('The fake chat supplies responses');
    }
    return EngineTurn(
      text: Stream.fromIterable(tokens),
      end: Future.value(chat.turnEnd ?? gemma.TurnEnd.endOfSequence),
      exactEnd: Future.value(chat.turnEnd),
      metrics: Future.value(chat.turnMetrics),
    );
  }

  @override
  Stream<String> getResponseAsync() =>
      throw StateError('The fake chat supplies responses');

  @override
  Future<String> getResponse() =>
      throw StateError('The fake chat supplies responses');

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> addQueryChunk(gemma.Message message) =>
      chat.addQueryChunk(message);

  @override
  Future<void> stopGeneration() => chat.stopGeneration();

  @override
  gemma.SessionMetrics getSessionMetrics() =>
      chat.sessionMetrics ?? gemma.SessionMetrics();

  @override
  Future<void> closeSession() => chat.close();
}

/// An engine session for core's `openChat`: each turn streams [tokens] and
/// ends with [end], as an engine that reports how its turns end does.
final class FakeStructuredSession extends gemma.InferenceModelSession {
  FakeStructuredSession({
    this.tokens = const ['{}'],
    this.end = gemma.TurnEnd.endOfSequence,
  });

  List<String> tokens;
  gemma.TurnEnd end;

  /// When set, a turn pauses after its first token until it completes;
  /// [stopGeneration] completes it and ends the turn as stopped.
  Completer<void>? gate;

  final List<gemma.Message> received = [];
  int turns = 0;
  int stops = 0;
  bool closed = false;

  /// When set, the next turn fails with it before any text.
  Object? startError;

  /// When set, a turn's text fails with it before any token, as an engine
  /// that refused the input does.
  Object? errorBeforeText;

  /// When set, a turn fails with it after its first token.
  Object? errorAfterFirst;

  /// When true, a stopped turn still ends with [end], as an engine whose
  /// stop raced another end reports it.
  bool endIgnoresStop = false;

  @override
  EngineTurn startTurn() {
    if (startError case final error?) {
      startError = null;
      throw error;
    }
    turns++;
    final ended = Completer<gemma.TurnEnd>();
    Stream<String> text() async* {
      try {
        if (errorBeforeText case final error?) throw error;
        for (final (index, token) in tokens.indexed) {
          yield token;
          if (index == 0) {
            await gate?.future;
            if (errorAfterFirst case final error?) throw error;
          }
          if (stops > 0) break;
        }
      } finally {
        // At the end of the text, also when the consumer cancels it.
        if (!ended.isCompleted) {
          ended.complete(
            stops > 0 && !endIgnoresStop ? gemma.TurnEnd.stopped : end,
          );
        }
      }
    }

    return EngineTurn(text: text(), end: ended.future, exactEnd: ended.future);
  }

  @override
  Stream<String> getResponseAsync() => startTurn().text;

  @override
  Future<String> getResponse() => getResponseAsync().join();

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> addQueryChunk(gemma.Message message) async =>
      received.add(message);

  @override
  Future<void> stopGeneration() async {
    stops++;
    final gate = this.gate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  gemma.SessionMetrics getSessionMetrics() =>
      gemma.SessionMetrics(outputTokens: tokens.length);

  @override
  Future<void> closeSession() async => closed = true;
}

/// The turns of a [FakeInferenceChat], as core's chat asks for them.
final class _FakeTurns extends ChatTurnHooks {
  late final FakeInferenceChat chat;

  @override
  Stream<gemma.ModelResponse>? responses(
    gemma.InferenceModelSession session, {
    required int tokenBuffer,
  }) => chat.coreTurnTokens == null ? chat._turn() : null;

  @override
  gemma.TurnEnd? lastTurnEnd(gemma.InferenceModelSession session) =>
      chat.turnEnd;

  @override
  gemma.TurnMetrics? lastTurnMetrics(gemma.InferenceModelSession session) =>
      chat.turnMetrics;

  @override
  List<gemma.Message>? history(gemma.InferenceModelSession session) =>
      chat.transcript;

  @override
  Future<void>? addQueryChunk(
    gemma.InferenceModelSession session,
    gemma.Message message,
  ) => chat.addQueryChunk(message);
}

/// Fake embedding model in the shape core requires of a fake: a `final
/// class` extending `EmbeddingModel` that implements `dimension`, `embed`
/// and `closeModel`. A closed one ([closed], set by its close or by a test)
/// fails every request with `EmbedderClosedException`, as core's model does.
final class FakeEmbeddingModel extends gemma.EmbeddingModel {
  FakeEmbeddingModel({this.vectorFor});

  /// When set, every input's vector is computed from its text and task, the
  /// way a real model's is; [embeddingsToReturn] is then ignored.
  final List<double> Function(String text, gemma.TaskType taskType)? vectorFor;

  /// What [embedAll] returns when [vectorFor] is null.
  List<List<double>> embeddingsToReturn = [];

  /// When set, every request fails with it.
  Object? failWith;

  int embedAllCallCount = 0;
  gemma.CancelToken? lastCancelToken;

  /// Called as [embedAll] starts, before anything else.
  void Function()? onEmbedAll;
  List<String> lastTexts = [];
  List<gemma.EmbeddingInput> lastInputs = [];
  gemma.TaskType? lastTaskType;
  bool closed = false;

  @override
  int get dimension => 256;

  /// CPU, as every real embedder answers.
  @override
  gemma.PreferredBackend? get activeBackend => gemma.PreferredBackend.cpu;

  @override
  Future<List<double>> embed(
    gemma.EmbeddingInput input, {
    required gemma.TaskType taskType,
  }) async {
    _refuseIfUnusable();
    final compute = vectorFor;
    if (compute != null) return compute(input.text ?? '', taskType);
    return embeddingsToReturn.isNotEmpty ? embeddingsToReturn.first : [];
  }

  @override
  Future<List<List<double>>> embedAll(
    List<gemma.EmbeddingInput> inputs, {
    required gemma.TaskType taskType,
    gemma.CancelToken? cancelToken,
  }) async {
    embedAllCallCount++;
    onEmbedAll?.call();
    lastCancelToken = cancelToken;
    lastInputs = inputs;
    lastTexts = [for (final input in inputs) input.text ?? ''];
    lastTaskType = taskType;
    _refuseIfUnusable();
    if (vectorFor != null) {
      return super.embedAll(
        inputs,
        taskType: taskType,
        cancelToken: cancelToken,
      );
    }
    return embeddingsToReturn;
  }

  void _refuseIfUnusable() {
    if (closed) throw const gemma.EmbedderClosedException();
    final error = failWith;
    if (error != null) throw error;
  }

  @override
  Future<void> closeModel() async => closed = true;
}

/// A session that only reports its metrics, and fails to when it has none,
/// as on an engine that reports nothing.
final class _MetricsSession extends gemma.InferenceModelSession {
  _MetricsSession(this.metrics, {required this.closed});

  final gemma.SessionMetrics? metrics;

  /// The chat was closed: a closed session reports nothing.
  final bool closed;

  @override
  gemma.SessionMetrics getSessionMetrics() {
    if (closed) throw StateError('FakeInferenceChat is closed');
    return metrics ??
        (throw StateError('FakeInferenceChat has no session metrics'));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('_MetricsSession: ${invocation.memberName}');
}

/// A fake image generator: each request's images are [width] x [height]
/// RGB pixels of one grey, made after [progressSteps] progress reports.
final class FakeImageGenerator extends gemma.ImageGenerator {
  FakeImageGenerator({this.width = 2, this.height = 2, this.progressSteps = 2});

  final int width;
  final int height;
  final int progressSteps;

  /// The requests [runGeneration] got, defaults applied.
  final List<gemma.TextToImageRequest> requests = [];

  /// When set, a generation fails with it.
  Object? failWith;

  /// When set, a generation waits for it (so a test can cancel).
  Completer<void>? gate;
  int cancels = 0;
  int warmUps = 0;

  /// Called right after a generation's result completes.
  void Function()? onResult;

  @override
  gemma.ImageGenModelSpec get spec => gemma.ImageGenModelSpec(
    name: 'fake-image',
    files: [gemma.ImageGenModelFile(source: gemma.FileSource('/m/fake.gguf'))],
  );

  @override
  gemma.PreferredBackend get activeBackend => gemma.PreferredBackend.cpu;

  @override
  Future<void> warmUpEngine() async => warmUps++;

  @override
  gemma.ImageGenerationTask runGeneration(gemma.ImageRequest request) {
    final textRequest = request as gemma.TextToImageRequest;
    requests.add(textRequest);
    final progress = StreamController<gemma.ImageGenerationProgress>();
    final result = Completer<List<gemma.GeneratedImage>>();
    var cancelled = false;
    Future<void> run() async {
      for (var step = 1; step <= progressSteps; step++) {
        progress.add(
          gemma.ImageGenerationProgress(
            gemma.ImageGenerationPhase.sampling,
            step: step,
            steps: progressSteps,
          ),
        );
        await Future<void>.delayed(Duration.zero);
      }
      await gate?.future;
      await progress.close();
      if (cancelled) {
        result.completeError(const gemma.ImageGenCancelledException());
        return;
      }
      if (failWith case final error?) {
        result.completeError(error);
        return;
      }
      final count = textRequest.count ?? 1;
      final seed = textRequest.seed ?? 42;
      result.complete([
        for (var i = 0; i < count; i++)
          gemma.GeneratedImage(
            width: width,
            height: height,
            format: gemma.ImagePixelFormat.rgb8,
            pixels: Uint8List(width * height * 3)
              ..fillRange(0, width * height * 3, 128),
            seed: seed + i,
            elapsed: const Duration(milliseconds: 5),
            backend: gemma.PreferredBackend.cpu,
          ),
      ]);
      onResult?.call();
    }

    unawaited(run());
    return gemma.ImageGenerationTask(
      progress: progress.stream,
      result: result.future,
      cancel: () async {
        cancels++;
        cancelled = true;
        final gate = this.gate;
        if (gate != null && !gate.isCompleted) gate.complete();
      },
    );
  }

  @override
  Future<void> closeModel() async {}
}

/// A fake recognizer that answers [transcript] and records what it got.
final class FakeSpeechRecognizer extends gemma.SpeechRecognizer {
  FakeSpeechRecognizer({this.transcript = 'hello world'});

  String transcript;
  Uint8List? lastPcm;
  String? lastLanguage;

  @override
  String? language;

  @override
  Future<String> transcribe(Uint8List pcm16kMono, {String? language}) async {
    lastPcm = pcm16kMono;
    lastLanguage = language;
    return transcript;
  }

  @override
  Future<void> closeModel() async {}
}

/// A fake synthesizer: [samples] samples of silence per request at
/// [sampleRate]; it streams in [chunks] chunks when [streams].
final class FakeSpeechSynthesizer extends gemma.SpeechSynthesizer {
  FakeSpeechSynthesizer({
    this.sampleRate = 24000,
    this.samples = 8,
    this.streams = false,
    this.chunks = 2,
  });

  @override
  final int sampleRate;
  final int samples;
  final bool streams;
  final int chunks;
  String? lastText;

  @override
  bool get supportsStreaming => streams;

  /// When set, a stream pauses after its first chunk until it completes.
  Completer<void>? afterFirstChunk;

  /// When set, a stream's cancel completes only when it does, as a native
  /// stream that takes time to stop.
  Completer<void>? cancelLanding;

  /// When set, a stream fails with it after its first chunk.
  Object? streamError;

  /// Streams running now; more than one means two overlapped.
  int activeStreams = 0;
  int maxActiveStreams = 0;

  /// When set, `synthesize` waits for it.
  Completer<void>? synthesizeGate;
  int activeSyntheses = 0;
  int maxActiveSyntheses = 0;

  @override
  Future<Uint8List> synthesize(String text) async {
    lastText = text;
    activeSyntheses++;
    if (activeSyntheses > maxActiveSyntheses) {
      maxActiveSyntheses = activeSyntheses;
    }
    try {
      await synthesizeGate?.future;
      return Uint8List(samples * 2);
    } finally {
      activeSyntheses--;
    }
  }

  @override
  Stream<gemma.SpeechChunk> synthesizeStream(String text) {
    lastText = text;
    late final StreamController<gemma.SpeechChunk> controller;
    var cancelled = false;
    Future<void> run() async {
      for (var i = 0; i < chunks && !cancelled; i++) {
        controller.add(
          gemma.SpeechChunk(
            pcm: Uint8List(samples * 2),
            sampleRate: sampleRate,
            index: i,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        if (i == 0) {
          await afterFirstChunk?.future;
          if (streamError case final error?) {
            controller.addError(error);
            break;
          }
        }
      }
      if (!cancelled) await controller.close();
    }

    controller = StreamController<gemma.SpeechChunk>(
      onListen: () {
        activeStreams++;
        if (activeStreams > maxActiveStreams) {
          maxActiveStreams = activeStreams;
        }
        unawaited(run());
      },
      onCancel: () async {
        cancelled = true;
        await cancelLanding?.future;
        activeStreams--;
      },
    );
    return controller.stream;
  }

  @override
  Future<void> closeModel() async {}
}
