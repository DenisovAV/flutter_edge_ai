import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/genkit.dart'
    show SimulateConstrainedGenerationMiddleware;
import 'package:genkit/plugin.dart';
import 'package:http/http.dart' as http;

import 'converters/request_converter.dart';
import 'converters/response_converter.dart';
import 'converters/tool_converter.dart';
import 'flutter_edge_ai_options.dart';
import 'model_options_parse.dart';
import 'role_queue.dart';
import 'runtime_errors.dart';
import 'schema_inline.dart';
import 'tool_choice_parse.dart';

/// What `flutter-edge-ai/model` advertises to Genkit, in `list()` and on the
/// resolved action alike, so the two never drift. Advisory: Genkit Dart does
/// not enforce it, and what the loaded model takes is decided at request
/// time (an image on a model loaded without its image encoder is
/// FAILED_PRECONDITION). Route on capabilities with genkit_hybrid's
/// `HybridTarget.onDevice(ref, supports:)`.
///
/// `constrained: false`: whether a schema is enforced depends on the model
/// loaded at the time, so it is not promised. A request that asks for
/// `constrained: true` output gets the schema written into the prompt, as
/// Genkit's `simulateConstrainedGeneration()` middleware does. When the
/// request has no tools and no thinking, and the loaded model accepts the
/// schema (`InferenceModel.refusalFor`), it is also sent as the chat's
/// `responseFormat`: the engine enforces it and flutter_edge_ai checks the
/// reply. Otherwise Genkit extracts the JSON from the reply, which nothing
/// validates against the schema.
const Map<String, dynamic> kFlutterEdgeAiModelSupports = {
  'multiturn': true,
  'media': true,
  'tools': true,
  'toolChoice': true,
  'systemRole': true,
  'constrained': false,
  'output': ['text', 'json'],
};

/// Creates the Genkit [Model] action over the inference model [loader]
/// returns (`flutter-edge-ai/model`).
///
/// A request is prepared first, while the ones ahead of it run: its options
/// validated, its messages, media and tools converted. Then it takes its turn
/// on [queue] and generates. The model's type (its chat template, its tool
/// format) is the loaded model's own.
Model<FlutterEdgeAiModelOptions> createFlutterEdgeAiModel({
  required String name,
  required ModelLoader<gemma.InferenceModel> loader,
  RoleQueue? queue,
  http.Client? httpClient,
}) {
  final modelQueue = queue ?? RoleQueue();

  Future<ModelResponse> run(
    ModelRequest request,
    ActionFnArg<ModelResponseChunk, ModelRequest, void> context, {
    gemma.JsonSchemaResponseFormat? responseFormat,
  }) async {
    // The place in the queue is taken on arrival, so requests reach the model
    // in the order they came.
    final turn = modelQueue.enqueue();
    try {
      final prepared = await _prepare(
        request,
        context.cancel,
        httpClient: httpClient,
        responseFormat: responseFormat,
      );
      await turn.start(context.cancel);
      return await _generate(prepared, loader, context);
    } finally {
      turn.end();
    }
  }

  return Model<FlutterEdgeAiModelOptions>(
    name: name,
    customOptions: FlutterEdgeAiModelOptions.$schema,
    metadata: {
      'model': {'supports': kFlutterEdgeAiModelSupports},
    },
    fn: (request, context) {
      final output = request.output;
      // A request that asks for constrained output gets the schema in the
      // prompt, the way Genkit's simulateConstrainedGeneration() middleware
      // writes it, since whether the model can enforce it is known only once
      // it is loaded. The schema also goes on as a responseFormat, which
      // _generate sends when the loaded model accepts it. When the caller
      // already added that middleware, it has set `constrained` to false and
      // this does nothing.
      if (output?.constrained == true && output?.schema != null) {
        final responseFormat = _responseFormatOf(output!);
        return SimulateConstrainedGenerationMiddleware().model(
          request,
          context,
          (request, context) =>
              run(request, context, responseFormat: responseFormat),
        );
      }
      return run(request, context);
    },
  );
}

/// [output]'s schema as a flutter_edge_ai format, or null when it cannot be
/// one: a format other than JSON, a schema whose references cannot be
/// inlined (see [inlineSchemaRefs]), or one outside
/// `gemma.ResponseFormat.dialect`'s rules (a type union, a boolean
/// subschema). Such a schema stays a prompt instruction only, as before.
gemma.JsonSchemaResponseFormat? _responseFormatOf(OutputConfig output) {
  final format = output.format;
  if (format != null && format != 'json') return null;
  final schema = inlineSchemaRefs(output.schema!);
  if (schema == null) return null;
  try {
    return gemma.ResponseFormat.jsonSchema(schema)
        as gemma.JsonSchemaResponseFormat;
  } on RangeError {
    // A bug, not a schema outside the dialect.
    rethrow;
  } on ArgumentError {
    return null;
  }
}

/// A request converted and checked, ready for the model.
class _PreparedRequest {
  _PreparedRequest({
    required this.config,
    required this.toolChoice,
    required this.systemInstruction,
    required this.tools,
    required this.messages,
    required this.inputImages,
    required this.inputAudioFiles,
    required this.responseFormat,
  });

  final FlutterEdgeAiModelOptions? config;
  final gemma.ToolChoice toolChoice;
  final String? systemInstruction;
  final List<gemma.Tool> tools;
  final List<gemma.Message> messages;
  final int inputImages;
  final int inputAudioFiles;

  /// The format to send when the loaded model accepts it; null when the
  /// request asks for none, or has tools or thinking, which flutter_edge_ai
  /// refuses beside a format.
  final gemma.JsonSchemaResponseFormat? responseFormat;

  /// The config's `visualTokenBudget` when the request carries an image, else
  /// null: an engine refuses a budget on a chat without images.
  int? get visualTokenBudget =>
      inputImages > 0 ? config?.visualTokenBudget : null;
}

/// Validates and converts [request] without touching the model: a request
/// the model cannot take fails before anything loads, and the work runs
/// while earlier requests generate.
Future<_PreparedRequest> _prepare(
  ModelRequest request,
  CancellationToken? cancel, {
  required http.Client? httpClient,
  required gemma.JsonSchemaResponseFormat? responseFormat,
}) async {
  cancel?.throwIfCancelled();

  // A bad value is the caller's error, not a transient one a hybrid router
  // would hand to its next branch.
  final config = await parseModelOptions(request.config);

  // Genkit's own toolChoice. Fails loud on an unrecognized value (see
  // parseToolChoice) rather than silently defaulting to auto: a 'none' typo
  // must not quietly re-enable tools.
  final toolChoice = parseToolChoice(request.toolChoice?.value);
  final systemInstruction = extractSystemInstruction(request.messages);
  final tools = convertTools(request.tools);

  final messages = await convertMessages(
    request.messages,
    httpClient: httpClient,
    cancel: cancel,
  );
  if (messages.isEmpty) {
    throw GenkitException(
      'No convertible messages in request. System messages alone are not '
      'sufficient — at least one user or model message is required.',
      status: StatusCode.invalidArgument,
    );
  }
  // The converter puts a user message's images in `images` only.
  var inputImages = 0;
  var inputAudioFiles = 0;
  for (final message in messages) {
    inputImages += message.images.length;
    if (message.audioBytes != null) inputAudioFiles++;
  }

  return _PreparedRequest(
    config: config,
    toolChoice: toolChoice,
    systemInstruction: systemInstruction,
    tools: tools,
    messages: messages,
    inputImages: inputImages,
    inputAudioFiles: inputAudioFiles,
    responseFormat: tools.isEmpty && !(config?.enableThinking ?? false)
        ? responseFormat
        : null,
  );
}

/// Runs [prepared] on the model [loader] returns. Call it only during the
/// request's turn: everything here reaches the shared native model.
Future<ModelResponse> _generate(
  _PreparedRequest prepared,
  ModelLoader<gemma.InferenceModel> loader,
  ActionFnArg<ModelResponseChunk, ModelRequest, void> context,
) async {
  final cancel = context.cancel;
  final config = prepared.config;
  const loadWhat = 'Could not load the on-device model';

  var model = await loadModel(loader, loadWhat, cancel: cancel);
  // A model closed or replaced while the request waited: the loader's next
  // answer is core's new one.
  if (model.isClosed) model = await loadModel(loader, loadWhat, cancel: cancel);
  checkMaxOutputTokens(config, model.maxTokens);

  /// Opens a chat with [open]. A closed-model error (the model was closed
  /// under the request before any chunk) asks the loader once more and opens
  /// on the model it returns, when that is another one.
  Future<gemma.InferenceChat> openOn(
    Future<gemma.InferenceChat> Function(gemma.InferenceModel model) open,
  ) => withRuntimeErrors(
    'Could not open a chat on the on-device model',
    () async {
      try {
        return await open(model);
      } catch (error) {
        if (!isClosedModelError(error)) rethrow;
        cancel?.throwIfCancelled();
        final again = await loadModel(loader, loadWhat, cancel: cancel);
        if (identical(again, model)) rethrow;
        model = again;
        checkMaxOutputTokens(config, model.maxTokens);
        return open(model);
      }
    },
    cancel: cancel,
  );

  /// Opens a chat with [open] and the request's image budget. A chat the
  /// budget could not open on, when the request carries an image, is opened
  /// once more without it: on a model that takes no images [_checkMedia]'s
  /// FAILED_PRECONDITION is the error, not the budget's refusal. Otherwise
  /// the refusal is.
  Future<gemma.InferenceChat> openWithBudget(
    Future<gemma.InferenceChat> Function(
      gemma.InferenceModel model,
      int? visualTokenBudget,
    )
    open,
  ) async {
    final budget = prepared.visualTokenBudget;
    try {
      return await openOn((model) => open(model, budget));
    } catch (error, stack) {
      if (budget == null || error is CancelledException) rethrow;
      final gemma.InferenceChat plain;
      try {
        plain = await openOn((model) => open(model, null));
      } catch (_) {
        Error.throwWithStackTrace(error, stack);
      }
      await _checkMedia(plain, prepared);
      try {
        await plain.close();
      } catch (closeError, closeStack) {
        _reportFailedClose(closeError, closeStack);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  // The format goes to the model only when it can enforce it. A refusal
  // (most engines enforce none yet) is not an error: the schema is already
  // in the prompt, as it was before any engine could enforce one.
  final format = prepared.responseFormat;
  if (format != null &&
      await withRuntimeErrors(
        'Could not check the output schema against the on-device model',
        () async => model.refusalFor(format) == null,
      )) {
    gemma.InferenceChat? structured;
    try {
      // A format is taken by openChat only. Tools and thinking are off:
      // _prepare dropped the format for a request with either.
      structured = await openWithBudget(
        (model, visualTokenBudget) => model.openChat(
          temperature: config?.temperature,
          randomSeed: config?.randomSeed,
          topK: config?.topK,
          topP: config?.topP,
          supportImage: prepared.inputImages > 0,
          supportAudio: prepared.inputAudioFiles > 0,
          supportsFunctionCalls: false,
          // No tools to choose among; a `required` would be refused.
          toolChoice: gemma.ToolChoice.auto,
          systemInstruction: prepared.systemInstruction,
          maxFunctionBufferLength: config?.maxFunctionBufferLength,
          maxOutputTokens: config?.maxOutputTokens,
          visualTokenBudget: visualTokenBudget,
          repetitionPenalty: config?.repetitionPenalty,
          responseFormat: format,
        ),
      );
    } on GenkitException catch (e) {
      // Refused after all: prompt-only, as a format refusalFor refuses.
      if (e.cause is! gemma.ResponseFormatUnsupportedException) rethrow;
      structured = null;
    } on gemma.ResponseFormatUnsupportedException {
      structured = null;
    }
    if (structured != null) {
      final tracker = _ChunkTracker();
      try {
        await _checkMedia(structured, prepared);
        return await _runChat(structured, prepared, context, tracker);
      } on GenkitException catch (e) {
        // The engine refused the schema at the first send (LiteRT-LM's
        // constraint compiler): the same capability gap as a refusal
        // known up front, so the request runs again prompt-only, once,
        // with the chat already closed. Not after a chunk reached the
        // caller, nor after a failed close (its cause is then the wrapped
        // error, not the refusal).
        if (e.cause is! gemma.ResponseFormatUnsupportedException ||
            tracker.sent) {
          rethrow;
        }
        cancel?.throwIfCancelled();
      }
    }
  }

  // Unset sampling stays unset: flutter_edge_ai fills it from the model's own
  // sampler or its family's defaults. The model type is the loaded model's.
  final chat = await openWithBudget(
    (model, visualTokenBudget) => model.openChat(
      temperature: config?.temperature,
      randomSeed: config?.randomSeed,
      topK: config?.topK,
      topP: config?.topP,
      supportImage: prepared.inputImages > 0,
      supportAudio: prepared.inputAudioFiles > 0,
      tools: prepared.tools,
      supportsFunctionCalls: prepared.tools.isNotEmpty,
      enableThinking: config?.enableThinking ?? false,
      toolChoice: prepared.toolChoice,
      systemInstruction: prepared.systemInstruction,
      maxFunctionBufferLength: config?.maxFunctionBufferLength,
      maxOutputTokens: config?.maxOutputTokens,
      visualTokenBudget: visualTokenBudget,
      thinkingTokenBudget: config?.thinkingTokenBudget,
      repetitionPenalty: config?.repetitionPenalty,
    ),
  );
  await _checkMedia(chat, prepared);
  return _runChat(chat, prepared, context, _ChunkTracker());
}

/// Throws FAILED_PRECONDITION, after closing [chat], when the request carries
/// an image or audio that [chat]'s session does not take: the app's loader
/// loaded the model without that encoder (or the model has none), and the
/// model would never see it.
Future<void> _checkMedia(
  gemma.InferenceChat chat,
  _PreparedRequest prepared,
) async {
  final String? missing;
  if (prepared.inputImages > 0 && !chat.supportImage) {
    missing =
        'an image, but the loaded model takes no images: load it with '
        'getActiveModel(supportImage: true) in flutterEdgeAi(model: ...)';
  } else if (prepared.inputAudioFiles > 0 && !chat.supportAudio) {
    missing =
        'audio, but the loaded model takes no audio: load it with '
        'getActiveModel(supportAudio: true) in flutterEdgeAi(model: ...)';
  } else {
    missing = null;
  }
  if (missing == null) return;
  try {
    await chat.close();
  } catch (closeError, closeStack) {
    _reportFailedClose(closeError, closeStack);
  }
  throw GenkitException(
    'The request carries $missing, or the model has no such encoder.',
    status: StatusCode.failedPrecondition,
  );
}

/// Whether a chunk of the request's answer reached the caller.
final class _ChunkTracker {
  bool sent = false;
}

/// Runs [prepared] on [chat] and closes it. The chat is this request's
/// alone: it is closed before the request's turn ends, whatever happened, so
/// its session never outlives the request.
Future<ModelResponse> _runChat(
  gemma.InferenceChat chat,
  _PreparedRequest prepared,
  ActionFnArg<ModelResponseChunk, ModelRequest, void> context,
  _ChunkTracker tracker,
) async {
  final ModelResponse response;
  try {
    response = await _respond(chat, prepared, context, tracker);
  } catch (failure, failureStack) {
    try {
      await chat.close();
    } catch (closeError, closeStack) {
      _reportFailedClose(closeError, closeStack);
      // A cancel stays a CancelledException, which callers catch by type.
      // (`rethrow` here would throw the close error.)
      if (failure is CancelledException) {
        Error.throwWithStackTrace(failure, failureStack);
      }
      // Otherwise the request's own error is the one reported, with the
      // failed close in it.
      throw GenkitException(
        '${failure is GenkitException ? failure.message : failure}; closing '
        'the chat also failed: $closeError',
        status: failure is GenkitException ? failure.status : null,
        cause: failure,
        stackTrace: failureStack,
      );
    }
    rethrow;
  }
  // The answer is complete: a failed close must not turn it into an error,
  // which a router could retry elsewhere with the same prompt.
  try {
    await chat.close();
  } catch (closeError, closeStack) {
    _reportFailedClose(closeError, closeStack);
  }
  return response;
}

/// Says that closing a request's chat threw. `print`, as core's
/// `ModelCloseGate` does: a release build drops debug logs, and release is
/// where a session left open gets debugged.
void _reportFailedClose(Object error, StackTrace stack) {
  // ignore: avoid_print
  print(
    '[genkit_flutter_edge_ai] WARNING: closing the chat of a request threw; '
    'its session may still be open: $error\n$stack',
  );
}

/// Sends [prepared] to [chat] and returns the model's answer, with how the
/// turn ended and its usage: the turn's numbers, else its session's. The
/// caller closes [chat].
Future<ModelResponse> _respond(
  gemma.InferenceChat chat,
  _PreparedRequest prepared,
  ActionFnArg<ModelResponseChunk, ModelRequest, void> context,
  _ChunkTracker tracker,
) async {
  final cancel = context.cancel;

  for (final message in prepared.messages) {
    await withRuntimeErrors(
      'Could not pass the request to the on-device model',
      () => chat.addQueryChunk(message),
    );
  }

  // Generate response. Cancelling the caller's token stops native decoding,
  // and the turn then ends as a CancelledException, which genkit reports as an
  // aborted response instead of a complete-looking truncated answer.
  cancel?.throwIfCancelled();
  // Completes once a requested stop has landed, with its error if it failed.
  // Future.sync and an immediate handler: a failing stop, synchronous or not,
  // is never an unhandled error.
  Future<(Object, StackTrace)?>? stopped;
  void stop() {
    stopped ??= Future.sync(chat.stopGeneration).then<(Object, StackTrace)?>(
      (_) => null,
      onError: (Object error, StackTrace stack) => (error, stack),
    );
  }

  final detach = cancel?.onCancel(stop);
  Object? deliveryError;
  ModelResponse? response;
  Object? failure;
  StackTrace? failureStack;
  // The messages the turn commits (its calls, with their narration) follow.
  final historyStart = chat.fullHistory.length;
  try {
    final stopwatch = Stopwatch()..start();
    response = context.streamingRequested
        ? await _generateStreaming(
            chat,
            (chunk) {
              tracker.sent = true;
              try {
                context.sendChunk(chunk);
              } catch (error) {
                // The caller's own failure, not the model's: reported as is.
                deliveryError = error;
                rethrow;
              }
            },
            stopwatch,
            historyStart: historyStart,
            cancel: cancel,
            onSendChunkFailure: stop,
          )
        : await _generateBlocking(chat, stopwatch, historyStart: historyStart);
  } catch (error, stack) {
    failure = error;
    failureStack = stack;
  }
  // Detach before the first await below: from here on no stop can start, so
  // the one awaited next is the last. It must land before the caller releases
  // the lock, or it reaches the shared native model during the next request.
  detach?.call();
  final stopFailure = await stopped;
  // A structured turn the caller cancelled ends as an incomplete value,
  // stopped or, when the stop raced another end, cut by that one; either way
  // it is reported as the cancel, as a plain turn's stop is.
  if (failure is gemma.IncompleteStructuredOutputException &&
      (cancel?.isCancelled ?? false)) {
    failure = null;
    failureStack = null;
  } else if (failure case final gemma.StructuredOutputException error) {
    failure = structuredOutputError(
      'The on-device model gave no value of the output schema',
      error,
      failureStack!,
    );
  } else if (failure case final gemma.ContextLimitException error) {
    // Plain and structured turns alike: the input did not fit what the
    // context window had left. The engine and the chat are as before the
    // turn, and the same input fails the same way again, so it stays local.
    failure = contextLimitError(error, failureStack!);
  } else if (failure != null &&
      failure is! CancelledException &&
      !identical(failure, deliveryError)) {
    // Every other failure of the turn through the one table, so a hybrid
    // router reads a status: a model closed mid-turn (StateError) and an
    // engine failure stay local, a missing capability falls back.
    failure = toGenkitError(
      failure,
      failureStack!,
      'The on-device model failed',
      cancel: cancel,
    );
  }
  if (failure != null) {
    // The generation's own error is the one reported. A stop that failed as
    // well goes into it: the engine may still be decoding, which the caller
    // needs to know, and a log line is invisible in a release build.
    if (stopFailure case (final stopError, _)) {
      throw GenkitException(
        '$failure; stopping the generation also failed: $stopError. The '
        'on-device engine may still be decoding.',
        status: failure is GenkitException ? failure.status : null,
        cause: failure,
        stackTrace: failureStack,
      );
    }
    Error.throwWithStackTrace(failure, failureStack!);
  }
  if (stopFailure case (final error, final stack)) {
    Error.throwWithStackTrace(error, stack);
  }
  cancel?.throwIfCancelled();
  final result = response!;
  final usage = convertUsage(
    _sessionMetrics(_sessionOf(chat)),
    turn: chat.lastTurnMetrics,
    inputImages: prepared.inputImages,
    inputAudioFiles: prepared.inputAudioFiles,
  );
  if (usage != null) result.usage = usage;
  return result;
}

/// The chat's current session, or null on an engine whose chat has none to
/// report from.
gemma.InferenceModelSession? _sessionOf(gemma.InferenceChat chat) {
  try {
    return chat.session;
  } on StateError {
    return null;
  }
}

/// [session]'s token counts and speed for the generation that just ended, or
/// null where the engine cannot report them: it does not implement them, or
/// the session has been closed since. A single-turn model's chat
/// (FunctionGemma) opens a fresh session once it has answered, so it reports
/// none. Any other failure is a bug and is thrown.
gemma.SessionMetrics? _sessionMetrics(gemma.InferenceModelSession? session) {
  if (session == null) return null;
  try {
    return session.getSessionMetrics();
  } on UnsupportedError {
    // UnimplementedError among them.
    return null;
  } on StateError {
    return null;
  } on Exception {
    return null;
  }
}

/// The narrations of the tool calls [chat] committed from [historyStart] on,
/// keyed by the index of the turn's call each precedes. A toolCall
/// message's narration is its `narration`, else the model text messages
/// committed right before it (an engine that keeps its own transcript, as
/// llama does, records the text apart from the call). Empty on an engine
/// whose chat does not record its own turns.
Map<int, List<String>> _narrationsSince(
  gemma.InferenceChat chat,
  int historyStart,
) {
  final narrations = <int, List<String>>{};
  var calls = 0;
  var texts = <String>[];
  for (final message in chat.fullHistory.skip(historyStart)) {
    switch (message.type) {
      case gemma.MessageType.toolCall:
        final said = switch (message.narration) {
          final narration? => [narration],
          null => texts,
        };
        if (said.isNotEmpty) (narrations[calls] ??= []).addAll(said);
        calls += message.toolCalls.length;
        texts = [];
      case gemma.MessageType.text when !message.isUser:
        if (message.text.trim().isNotEmpty) texts.add(message.text.trim());
      case gemma.MessageType.thinking || gemma.MessageType.systemInfo:
        break;
      case gemma.MessageType.text || gemma.MessageType.toolResponse:
        texts = [];
    }
  }
  return narrations;
}

/// Generates a blocking (non-streaming) response.
Future<ModelResponse> _generateBlocking(
  gemma.InferenceChat chat,
  Stopwatch stopwatch, {
  required int historyStart,
}) async {
  final response = await chat.generateChatResponse();
  final latencyMs = stopwatch.elapsedMilliseconds.toDouble();
  final finishReason = finishReasonOf(chat.lastTurnEnd);

  switch (response) {
    case gemma.TextResponse(:final token):
      return convertFinalResponse(
        token,
        latencyMs: latencyMs,
        finishReason: finishReason,
      );
    case final gemma.FunctionCallResponse call:
      return convertFinalResponse(
        '',
        functionCalls: [call],
        narrations: _narrationsSince(chat, historyStart),
        latencyMs: latencyMs,
        finishReason: finishReason,
      );
    case gemma.ParallelFunctionCallResponse(:final calls):
      return convertFinalResponse(
        '',
        functionCalls: calls,
        narrations: _narrationsSince(chat, historyStart),
        latencyMs: latencyMs,
        finishReason: finishReason,
      );
    case gemma.ThinkingResponse(:final content):
      return convertFinalResponse(
        '',
        reasoningText: content,
        latencyMs: latencyMs,
        finishReason: finishReason,
      );
  }
}

/// Generates a streaming response, sending chunks via [sendChunk].
///
/// A cancel stops forwarding at once: leaving the loop also cancels the stream,
/// which stops native decoding on the engines that observe it. If [sendChunk]
/// itself throws, [onSendChunkFailure] stops the generation first, since an
/// engine such as MediaPipe keeps decoding after its stream is cancelled.
Future<ModelResponse> _generateStreaming(
  gemma.InferenceChat chat,
  void Function(ModelResponseChunk) sendChunk,
  Stopwatch stopwatch, {
  required int historyStart,
  required CancellationToken? cancel,
  required void Function() onSendChunkFailure,
}) async {
  final fullText = StringBuffer();
  final reasoningText = StringBuffer();
  final functionCalls = <gemma.FunctionCallResponse>[];

  await for (final chunk in chat.generateChatResponseAsync()) {
    if (cancel?.isCancelled ?? false) break;
    try {
      sendChunk(convertStreamChunk(chunk, earlierCalls: functionCalls));
    } catch (_) {
      onSendChunkFailure();
      rethrow;
    }

    switch (chunk) {
      case gemma.TextResponse(:final token):
        fullText.write(token);
      case final gemma.FunctionCallResponse call:
        functionCalls.add(call);
      case gemma.ParallelFunctionCallResponse(:final calls):
        functionCalls.addAll(calls);
      case gemma.ThinkingResponse(:final content):
        reasoningText.write(content);
    }
  }

  return convertFinalResponse(
    fullText.toString(),
    functionCalls: functionCalls.isNotEmpty ? functionCalls : null,
    narrations: functionCalls.isNotEmpty
        ? _narrationsSince(chat, historyStart)
        : const {},
    reasoningText: reasoningText.isNotEmpty ? reasoningText.toString() : null,
    latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
    finishReason: finishReasonOf(chat.lastTurnEnd),
  );
}
