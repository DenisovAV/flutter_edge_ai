import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/engine.dart'
    show EngineTurn, TurnOptions, edgeAiLog, toolCallsOf;
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:llamadart/llamadart.dart' as llama;

import 'engine_queue.dart';
import 'llama_tool.dart';
import 'lora_path.dart' if (dart.library.io) 'lora_path_native.dart';
import 'structured_output_schema.dart';

/// How a turn ended, and what the engine reported about it.
typedef _TurnReport = ({
  edge.TurnEnd end,
  edge.TurnEnd? exactEnd,
  edge.TurnMetrics? metrics,
});

/// Core's tool choice as llamadart's.
llama.ToolChoice llamaToolChoice(edge.ToolChoice choice) => switch (choice) {
  edge.ToolChoice.auto => llama.ToolChoice.auto,
  edge.ToolChoice.required => llama.ToolChoice.required,
  edge.ToolChoice.none => llama.ToolChoice.none,
};

/// An independent dialogue replayed through a model-owned runtime context.
///
/// Successful turns commit atomically. Interrupted turns are rolled back in
/// both the low-level session and the high-level chat transcript.
///
/// A session with a [responseFormat] differs in three ways. Its turns are
/// generated under llamadart's grammar for the format, with thinking off.
/// Every turn that streamed a reply is recorded, whatever its end — the
/// input and the reply streamed so far, as core's chat records a structured
/// reply before its check throws — because the chat's history is this
/// session's [messages]. And a turn cut by the output cap, the context, a
/// stop or a close ends its text cleanly: [startTurn]'s end says which, and
/// core turns it into the format's error. A turn with no reply (stopped
/// while queued or before its first token) is rolled back as a plain one
/// is. An input the context cannot hold is refused the same way on plain and
/// structured sessions: rolled back, an error on the text and the end
/// [edge.TurnEnd.contextLimit], which tells core's chat to take the turn's
/// messages back.
base class LlamaInferenceSession extends edge.InferenceModelSession {
  /// Creates a session; the model retains ownership of [engine].
  LlamaInferenceSession({
    required this.engine,
    required this.contextSize,
    required this.params,
    required this.onClose,
    required this.onClone,
    EngineQueue? queue,
    String? systemInstruction,
    this.enableThinking = false,
    this.enableVision = false,
    this.enableAudio = false,
    this.maxImages,
    this.loraPath,
    this.defaultLoraPath,
    this.outputLimit,
    this.toolChoice = llama.ToolChoice.auto,
    this.responseFormat,
    List<edge.Tool> tools = const [],
  }) : _queue = queue ?? EngineQueue(),
       _tools = SchemaToolDefinition.fromTools(tools) {
    if (systemInstruction != null && systemInstruction.isNotEmpty) {
      _history.add(
        llama.LlamaChatMessage.fromText(
          role: llama.LlamaChatRole.system,
          text: systemInstruction,
        ),
      );
    }
    if (_tools.map((t) => t.name).toSet().length != _tools.length) {
      throw ArgumentError('Tool names must be unique.');
    }
    if (toolChoice == llama.ToolChoice.required && _tools.isEmpty) {
      throw ArgumentError('ToolChoice.required needs at least one tool.');
    }
  }

  /// A copy of [source] as it is now: its options, history and staged input.
  /// The context is replayed from the history each turn, so there is no
  /// runtime state to copy.
  LlamaInferenceSession.copyOf(LlamaInferenceSession source)
    : engine = source.engine,
      contextSize = source.contextSize,
      params = source.params,
      onClose = source.onClose,
      onClone = source.onClone,
      enableThinking = source.enableThinking,
      enableVision = source.enableVision,
      enableAudio = source.enableAudio,
      maxImages = source.maxImages,
      loraPath = source.loraPath,
      defaultLoraPath = source.defaultLoraPath,
      outputLimit = source.outputLimit,
      toolChoice = source.toolChoice,
      responseFormat = source.responseFormat,
      chatTokenBuffer = source.chatTokenBuffer,
      _queue = source._queue,
      _tools = source._tools,
      _retainedTokens = source._retainedTokens,
      _contextTokens = source._contextTokens,
      _metrics = source._metrics {
    _replayAliases.addAll(source._replayAliases);
    _history.addAll(source._history);
    _pending.addAll(source._pending);
    _transcript.addAll(source._transcript);
    _pendingTranscript.addAll(source._pendingTranscript);
    _committedCallIds.addAll(source._committedCallIds);
  }

  /// Shared engine, disposed only when its owning model closes.
  final llama.LlamaEngine engine;

  /// Input and output token budget.
  final int contextSize;

  /// Per-turn sampling and output settings.
  final llama.GenerationParams params;

  /// Removes this session from the model's live session collection.
  final void Function(LlamaInferenceSession) onClose;

  /// Opens a copy of this session on the model, for [cloneSession].
  final Future<LlamaInferenceSession> Function(LlamaInferenceSession) onClone;

  /// Whether to expose typed reasoning deltas.
  final bool enableThinking;

  /// Whether image messages are enabled for this session.
  final bool enableVision;

  /// Whether audio messages are enabled for this session.
  final bool enableAudio;

  /// Per-message image limit, when configured by the model.
  final int? maxImages;

  /// Native per-session adapter, applied only during this session's turn.
  final String? loraPath;

  /// Model-level adapter already loaded with the weights.
  final String? defaultLoraPath;

  /// Explicit generation cap; null uses the remaining rendered context.
  final int? outputLimit;

  /// Tool policy forwarded to the GGUF template and request planner.
  final llama.ToolChoice toolChoice;

  /// What every reply must be, enforced by llamadart's grammar; core checks
  /// each reply too. Null for a plain session.
  final edge.JsonSchemaResponseFormat? responseFormat;

  final EngineQueue _queue;
  final List<SchemaToolDefinition> _tools;
  final Map<String, String> _replayAliases = {};

  /// The token buffer of the chat this session serves, or null outside a
  /// chat. Core passes a chat's session to that chat's turn hooks on every
  /// call (input, replay, history, token count), and the hooks set it there
  /// (`LlamaChatTurnHooks`): core's open request carries no chat values.
  ///
  /// A structured turn runs through [startTurn], not the chat's
  /// [getResponses], so it reads the buffer here: before the turn it drops
  /// the oldest turns to keep the buffer free for the reply, as a plain chat
  /// turn does, and after it, the oldest turns until the kept history is
  /// under the chat's rebuild threshold ([retainedTokens]).
  int? chatTokenBuffer;

  /// Tokens of the history a structured chat turn kept, counted after the
  /// turn: core's chat rebuilds the session when its count reaches
  /// `maxTokens - tokenBuffer`, and this stays below that whenever dropping
  /// older turns can make it. Null before such a turn, and outside a chat.
  int? get retainedTokens => _retainedTokens;
  int? _retainedTokens;

  /// Number of hidden reasoning characters in the current or last turn.
  int hiddenThinkingCharacters = 0;
  final List<llama.LlamaChatMessage> _history = [];
  final List<llama.LlamaChatMessage> _pending = [];
  final List<edge.Message> _transcript = [];
  final List<edge.Message> _pendingTranscript = [];
  // IDs remain reserved while their visible turns remain in fullHistory.
  final Set<String> _committedCallIds = {};
  Completer<void>? _done;
  Completer<void>? _abort;
  bool _ownsEngine = false;
  bool _stopped = false;
  bool _userStopped = false;
  int _callSequence = 0;
  edge.SessionMetrics _metrics = edge.SessionMetrics();
  _TurnReport? _lastTurn;
  int? _contextTokens;

  /// How the last turn ended, or null while one runs and when llamadart does
  /// not say.
  edge.TurnEnd? get lastTurnEnd => _lastTurn?.exactEnd;

  /// The last turn's numbers; null while one runs and for a turn that was
  /// stopped, closed or failed.
  edge.TurnMetrics? get lastTurnMetrics => _lastTurn?.metrics;

  /// Current visible transcript, including staged input.
  List<edge.Message> get messages =>
      List.unmodifiable([..._transcript, ..._pendingTranscript]);

  /// Preflight the active template before replacing a usable legacy session.
  ///
  /// A `none` session opens as that choice renders; [choice] and [declared] are
  /// those of a message that asks for another one.
  Future<void> validateTools({
    llama.ToolChoice? choice,
    List<SchemaToolDefinition>? declared,
  }) async {
    final messages = [
      ..._history,
      llama.LlamaChatMessage.fromText(
        role: llama.LlamaChatRole.user,
        text: 'Hello',
      ),
    ];
    // The declared tools, not the ones the first turn sends: under
    // `ToolChoice.none` they are withheld only until a tool turn appears, and
    // a refusal then would come mid-conversation.
    final tools = declared ?? _tools;
    if (tools.isEmpty && params.thinkingBudget == null) return;
    final rendered = await engine.chatTemplate(
      messages,
      tools: tools,
      toolChoice: choice ?? toolChoice,
      parallelToolCalls: true,
      enableThinking: enableThinking,
      includeTokenCount: false,
    );
    // llamadart gives these formats the default `<think>` tag, which their
    // models do not write, so the budget would never start counting.
    final uncountedThinkingFormats = {
      llama.ChatFormat.gptOss.index,
      llama.ChatFormat.harmonyXml.index,
      llama.ChatFormat.llmJpHarmony.index,
      llama.ChatFormat.museSpark.index,
      llama.ChatFormat.museGlimmer.index,
    };
    if (params.thinkingBudget != null &&
        uncountedThinkingFormats.contains(rendered.format)) {
      throw UnsupportedError(
        'thinkingTokenBudget is not supported by this model: llamadart does not recognise the reasoning tags of GPT-OSS, Harmony and Muse templates.',
      );
    }
    final parameterFormats = {
      llama.ChatFormat.glm45.index,
      llama.ChatFormat.laguna.index,
      llama.ChatFormat.hunyuanV3.index,
    };
    final stringConstraintFormats = {
      llama.ChatFormat.k2Horizon.index,
      llama.ChatFormat.museSpark.index,
    };
    if (parameterFormats.contains(rendered.format) &&
        tools.any((tool) => tool.requiresFullSchema)) {
      throw UnsupportedError(
        'This model grammar cannot preserve the supplied JSON Schema constraints with the pinned llamadart version. Use simple typed properties or another model format.',
      );
    }
    // From llamadart 0.30 the K2 Horizon and Muse Spark grammars limit string
    // `enum` and `const` arguments to their values, but leave `pattern` and
    // length limits free text, so a call could break them. Every string
    // constraint stays refused rather than weakened; lifting the refusal for
    // `enum` and `const` alone is a separate change.
    if (stringConstraintFormats.contains(rendered.format)) {
      for (final tool in tools) {
        final path = stringConstraintPath(tool.name, tool.schema);
        if (path != null) {
          throw UnsupportedError(
            'String constraints are refused for this model grammar, at $path: with the pinned llamadart version it does not enforce `pattern` or length limits on string arguments, so the connector refuses every string constraint, `enum` and `const` included. Use plain string properties or another model format.',
          );
        }
      }
    }
  }

  /// The tools a render or generation sends, out of [tools] (the session's
  /// unless a message allows fewer) under [choice]. Under [llama.ToolChoice.none]
  /// they are withheld while no message carries a tool call or result, so the
  /// model never sees them (as the LiteRT-LM adapter does); once the history
  /// holds tool turns they stay declared so the replay renders correctly.
  static List<SchemaToolDefinition> _toolsFor(
    List<llama.LlamaChatMessage> messages,
    llama.ToolChoice choice,
    List<SchemaToolDefinition> tools,
  ) => choice == llama.ToolChoice.none && !_hasToolTurns(messages)
      ? const []
      : tools;

  static bool _hasToolTurns(List<llama.LlamaChatMessage> messages) =>
      messages.any(
        (m) => m.parts.any(
          (p) =>
              p is llama.LlamaToolCallContent ||
              p is llama.LlamaToolResultContent,
        ),
      );

  String _nextCallId(Set<String> reserved) {
    String id;
    do {
      id = (_callSequence++).toRadixString(36).padLeft(9, '0');
      if (id.length > 9) {
        throw StateError('Tool-call identifier space exhausted.');
      }
    } while (reserved.contains(id));
    return id;
  }

  void _ensureOpen() {
    _queue.ensureValid();
    if (isClosing) throw StateError('The session is closed.');
  }

  Map<String, llama.LlamaToolCallContent> _unansweredCalls() {
    final calls = <String, llama.LlamaToolCallContent>{};
    for (final message in _history.followedBy(_pending)) {
      for (final part in message.parts) {
        if (part is llama.LlamaToolCallContent) calls[part.id!] = part;
        if (part is llama.LlamaToolResultContent) calls.remove(part.id);
      }
    }
    return calls;
  }

  Set<String> _usedCallIds() => {
    ..._committedCallIds,
    for (final message in _history.followedBy(_pending))
      for (final part in message.parts)
        if (part is llama.LlamaToolCallContent && part.id != null) part.id!,
  };

  /// Refuses media this session was not opened for ([UnsupportedError]).
  @override
  void validateMessage(edge.Message message) {
    if (message.videoFrames.isNotEmpty) {
      throw UnsupportedError('llamadart takes no video (videoFrames).');
    }
    if (params.thinkingBudget != null &&
        (message.hasImage || message.hasAudio)) {
      throw UnsupportedError(
        'llamadart applies a thinking budget to text input only: open the session without thinkingTokenBudget to send images or audio.',
      );
    }
    if (message.type == edge.MessageType.text &&
        (message.hasImage && !enableVision ||
            message.hasAudio && !enableAudio)) {
      throw UnsupportedError(
        'Enable the corresponding modality on the model and session first.',
      );
    }
  }

  @override
  Future<void> addQueryChunk(edge.Message message) async {
    _ensureOpen();
    if (_done != null) {
      throw StateError('Wait for generation before adding input.');
    }
    validateMessage(message);
    final parts = <llama.LlamaContentPart>[];
    var role = message.isUser
        ? llama.LlamaChatRole.user
        : llama.LlamaChatRole.assistant;
    if (message.type == edge.MessageType.toolResponse) {
      final calls = _unansweredCalls();
      final suppliedId = message.toolCallId;
      final explicitId = _replayAliases[suppliedId] ?? suppliedId;
      final matching = calls.values.where((c) => c.name == message.toolName);
      final call = explicitId != null
          ? calls[explicitId]
          : matching.firstOrNull;
      if (call == null || call.name != message.toolName) {
        throw ArgumentError('Tool result has no matching unanswered call.');
      }
      final Object? result;
      try {
        result = jsonDecode(message.text);
      } on FormatException {
        throw ArgumentError('Tool results must contain valid JSON.');
      }
      parts.add(
        llama.LlamaToolResultContent(
          id: call.id,
          name: call.name,
          result: result,
        ),
      );
      _replayAliases.removeWhere((_, id) => id == call.id);
      role = llama.LlamaChatRole.tool;
    } else if (message.type == edge.MessageType.toolCall) {
      final usedIds = _usedCallIds();
      try {
        final calls = toolCallsOf(message);
        if (calls.isEmpty) throw const FormatException();
        // The words the model wrote before its calls, in the same assistant
        // message (llamadart sends `content` beside `tool_calls`): the GGUF's
        // template places them.
        if (message.narration case final narration? when narration.isNotEmpty) {
          parts.add(llama.LlamaTextContent(narration));
        }
        // Reserve every caller-provided ID before generating any missing ID,
        // including IDs on later calls in the same parallel batch.
        final reservedIds = {...usedIds};
        final suppliedIds = <String>{};
        final outstanding = _unansweredCalls();
        final aliases = <String, String>{};
        for (final item in calls) {
          final id = item.id;
          if (id != null) {
            if (!suppliedIds.add(id) ||
                outstanding.containsKey(id) ||
                _replayAliases.containsKey(id)) {
              throw const FormatException();
            }
            reservedIds.add(id);
          }
        }
        for (final item in calls) {
          final name = item.name;
          // Core freezes recorded arguments recursively. Own a mutable copy.
          final args =
              jsonDecode(jsonEncode(item.args)) as Map<String, dynamic>;
          final supplied = item.id;
          var id = supplied;
          if (id == null || !_validCallId(id) || usedIds.contains(id)) {
            id = _nextCallId(reservedIds);
            reservedIds.add(id);
          }
          if (!_tools.any((tool) => tool.name == name) || !usedIds.add(id)) {
            throw const FormatException();
          }
          if (supplied != null) aliases[supplied] = id;
          parts.add(
            llama.LlamaToolCallContent(
              id: id,
              name: name,
              arguments: args,
              rawJson: jsonEncode(args),
            ),
          );
        }
        _replayAliases.addAll(aliases);
      } on FormatException {
        throw ArgumentError(
          'Replayed tool calls need declared names, unique IDs and JSON object arguments.',
        );
      } on JsonUnsupportedObjectError {
        throw ArgumentError(
          'Replayed tool arguments must contain JSON values.',
        );
      } on TypeError {
        throw ArgumentError(
          'Replayed tool calls need declared names, unique IDs and JSON object arguments.',
        );
      }
      role = llama.LlamaChatRole.assistant;
    } else if (message.type == edge.MessageType.thinking) {
      parts.add(llama.LlamaThinkingContent(message.text));
      role = llama.LlamaChatRole.assistant;
    } else if (message.type == edge.MessageType.text) {
      if (message.isUser && _unansweredCalls().isNotEmpty) {
        throw StateError(
          'Answer outstanding tool calls before starting a new user turn.',
        );
      }
      final images = message.images.isNotEmpty
          ? message.images
          : [if (message.imageBytes != null) message.imageBytes!];
      if (maxImages != null && images.length > maxImages!) {
        throw ArgumentError('This message exceeds maxNumImages ($maxImages).');
      }
      if (message.text.isNotEmpty) {
        parts.add(llama.LlamaTextContent(message.text));
      }
      parts.addAll(
        images.map((bytes) => llama.LlamaImageContent(bytes: bytes)),
      );
      if (message.audioBytes != null) {
        parts.add(llama.LlamaAudioContent(bytes: message.audioBytes));
      }
      if (parts.isEmpty ||
          images.any((bytes) => bytes.isEmpty) ||
          message.audioBytes?.isEmpty == true) {
        throw ArgumentError(
          'Input must contain nonempty text or encoded media.',
        );
      }
    } else {
      throw UnsupportedError(
        'Display-only systemInfo messages cannot be model input.',
      );
    }
    if (role == llama.LlamaChatRole.assistant &&
        _pending.lastOrNull?.role == role) {
      final previous = _pending.removeLast();
      _pending.add(
        llama.LlamaChatMessage.withContent(
          role: role,
          content: [...previous.parts, ...parts],
        ),
      );
    } else {
      _pending.add(
        llama.LlamaChatMessage.withContent(role: role, content: parts),
      );
    }
    // Preserve explicit pairing even when ordinary results arrive out of order.
    edge.Message recorded = message;
    if (message.type == edge.MessageType.toolResponse) {
      final result = parts.single as llama.LlamaToolResultContent;
      recorded = edge.Message(
        text: message.text,
        toolName: message.toolName,
        type: edge.MessageType.toolResponse,
        isUser: true,
        toolCallId: result.id,
      );
    } else if (message.type == edge.MessageType.toolCall) {
      recorded = _toolCallMessage(
        parts.whereType<llama.LlamaToolCallContent>(),
        narration: message.narration,
      );
    }
    _pendingTranscript.add(recorded);
  }

  @override
  Future<String> getResponse() async =>
      (await getResponseAsync().toList()).join();

  @override
  Stream<String> getResponseAsync() => startTurn().text;

  /// One turn, with how it ended: [edge.TurnEnd.stopped] for this session's
  /// stop or a cancelled subscription, [edge.TurnEnd.closed] for a close
  /// during the turn, [edge.TurnEnd.outputLimit] or
  /// [edge.TurnEnd.contextLimit] for llamadart's `length` finish (whichever
  /// budget the request ran out of), else [edge.TurnEnd.endOfSequence]. An
  /// error ends the text, and then the end is [edge.TurnEnd.closed], except
  /// for an input the context cannot hold: an [edge.ContextLimitException]
  /// on the text, end [edge.TurnEnd.contextLimit], and nothing of the turn
  /// kept.
  @override
  EngineTurn startTurn() {
    final turn = _startTurn(responseFormat == null ? null : chatTokenBuffer);
    return EngineTurn(
      text: turn.responses.map(_responseText),
      end: turn.report.then((report) => report.end),
      exactEnd: turn.report.then((report) => report.exactEnd),
      metrics: turn.report.then((report) => report.metrics),
    );
  }

  static String _responseText(edge.ModelResponse response) =>
      switch (response) {
        edge.TextResponse(:final token) => token,
        edge.ThinkingResponse() => '',
        edge.FunctionCallResponse(:final name, :final args) => jsonEncode({
          'name': name,
          'arguments': args,
        }),
        edge.ParallelFunctionCallResponse(:final calls) => jsonEncode({
          'tool_calls': [
            for (final call in calls)
              {'name': call.name, 'arguments': call.args},
          ],
        }),
      };

  /// Typed output used by the connector chat, without model-family text
  /// parsing. [options] replace the session's tool choice and tools for this
  /// turn.
  Stream<edge.ModelResponse> getResponses({
    int? tokenBuffer,
    TurnOptions? options,
  }) => _startTurn(tokenBuffer, options).responses;

  ({Stream<edge.ModelResponse> responses, Future<_TurnReport> report})
  _startTurn(int? tokenBuffer, [TurnOptions? options]) {
    _lastTurn = null;
    _ensureOpen();
    late final StreamController<edge.ModelResponse> controller;
    Completer<void>? ownedGeneration;
    final ended = Completer<_TurnReport>();
    // The report follows the text: it completes once the text's done event is
    // delivered, or once the consumer has cancelled.
    void finish(_TurnReport report) => unawaited(
      controller.close().whenComplete(() {
        if (!ended.isCompleted) ended.complete(report);
      }),
    );
    controller = StreamController<edge.ModelResponse>(
      onListen: () {
        if (isClosing ||
            _done != null ||
            (_pending.isEmpty &&
                _history.lastOrNull?.role != llama.LlamaChatRole.tool &&
                _history.lastOrNull?.role != llama.LlamaChatRole.user)) {
          controller.addError(
            StateError(
              'The session must be open, idle, and have staged input.',
            ),
          );
          finish((end: edge.TurnEnd.closed, exactEnd: null, metrics: null));
          return;
        }
        _done = ownedGeneration = Completer<void>();
        _abort = Completer<void>();
        _stopped = false;
        _userStopped = false;
        hiddenThinkingCharacters = 0;
        _metrics = edge.SessionMetrics();
        _lastTurn = null;
        _contextTokens = null;

        unawaited(_generate(controller, tokenBuffer, options, finish));
      },
      onCancel: () async {
        if (ownedGeneration != null && identical(_done, ownedGeneration)) {
          await stopGeneration();
        }
      },
    );
    return (responses: controller.stream, report: ended.future);
  }

  /// Commits completed replay turns; a trailing user input remains staged.
  void commitReplay() {
    _ensureOpen();
    if (_done != null) {
      throw StateError('Wait for generation before restoring history.');
    }
    // A trailing restored user input still needs a successful assistant turn.
    final trailingUsers = _pending.reversed
        .takeWhile((m) => m.role == llama.LlamaChatRole.user)
        .length;
    final count = _pending.length - trailingUsers;
    if (count > 0) _contextTokens = null;
    _history.addAll(_pending.take(count));
    _rememberCallIds(_pending.take(count));
    final trailingMessages = trailingUsers > 0
        ? _pendingTranscript.reversed
              .takeWhile((m) => m.isUser && m.type == edge.MessageType.text)
              .length
        : 0;
    _transcript.addAll(
      _pendingTranscript.take(_pendingTranscript.length - trailingMessages),
    );
    _pending.removeRange(0, count);
    _pendingTranscript.removeRange(
      0,
      _pendingTranscript.length - trailingMessages,
    );
    _orderTranscriptResults();
    _orderRuntimeResults(_history);
  }

  // Only drop complete turns before the latest user input. A tool round trip
  // remains in its originating turn, even when names repeat or calls are parallel.
  bool _dropOldestTurn(List<llama.LlamaChatMessage> history) {
    final combined = [...history, ..._pending];
    final first = combined.indexWhere(
      (m) => m.role == llama.LlamaChatRole.user,
    );
    if (first < 0 || first >= history.length) return false;
    final next = combined.indexWhere(
      (m) => m.role == llama.LlamaChatRole.user,
      first + 1,
    );
    if (next < 0) return false;
    history.removeRange(first, math.min(next, history.length));
    return true;
  }

  void _rememberCallIds(Iterable<llama.LlamaChatMessage> messages) {
    _committedCallIds.addAll([
      for (final message in messages)
        for (final call
            in message.parts.whereType<llama.LlamaToolCallContent>())
          call.id!,
    ]);
  }

  void _orderTranscriptResults() {
    var order = <String, int>{};
    for (var index = 0; index < _transcript.length; index++) {
      final message = _transcript[index];
      if (message.type == edge.MessageType.toolCall) {
        for (final call in toolCallsOf(message)) {
          order[call.id!] = order.length;
        }
      } else if (message.isUser && message.type == edge.MessageType.text) {
        order = {};
      } else if (message.type == edge.MessageType.toolResponse) {
        var end = index;
        while (end < _transcript.length &&
            _transcript[end].type == edge.MessageType.toolResponse) {
          end++;
        }
        final results = _transcript.sublist(index, end);
        results.sort(
          (a, b) =>
              (order[a.toolCallId] ?? 0).compareTo(order[b.toolCallId] ?? 0),
        );
        _transcript.setRange(index, end, results);
        index = end - 1;
      }
    }
  }

  void _orderRuntimeResults(List<llama.LlamaChatMessage> messages) {
    final order = <String?, int>{};
    for (final message in _history.followedBy(_pending)) {
      for (final call
          in message.parts.whereType<llama.LlamaToolCallContent>()) {
        order[call.id] = order.length;
      }
    }
    for (var index = 0; index < messages.length; index++) {
      if (messages[index].role != llama.LlamaChatRole.tool) continue;
      var end = index + 1;
      while (end < messages.length &&
          messages[end].role == llama.LlamaChatRole.tool) {
        end++;
      }
      final results = messages.sublist(index, end)
        ..sort(
          (
            a,
            b,
          ) => (order[(a.parts.single as llama.LlamaToolResultContent).id] ?? 0)
              .compareTo(
                order[(b.parts.single as llama.LlamaToolResultContent).id] ?? 0,
              ),
        );
      messages.setRange(index, end, results);
      index = end - 1;
    }
  }

  void _commitAnsweredResults() {
    _orderRuntimeResults(_pending);
    // Only results answering committed calls survive a generation rollback.
    // Replayed calls/results remain staged together until the replay commits.
    final committedIds = {
      for (final message in _history)
        for (final part
            in message.parts.whereType<llama.LlamaToolCallContent>())
          part.id,
    };
    var recorded = false;
    for (final message
        in _pending
            .where(
              (m) =>
                  m.role == llama.LlamaChatRole.tool &&
                  m.parts.whereType<llama.LlamaToolResultContent>().any(
                    (p) => committedIds.contains(p.id),
                  ),
            )
            .toList()) {
      final result = message.parts.single as llama.LlamaToolResultContent;
      final index = _pendingTranscript.indexWhere(
        (m) =>
            m.type == edge.MessageType.toolResponse &&
            m.toolName == result.name &&
            (m.toolCallId == null || m.toolCallId == result.id),
      );
      _history.add(message);
      _pending.remove(message);
      if (index >= 0) {
        _transcript.add(_pendingTranscript.removeAt(index));
        recorded = true;
      }
    }
    if (recorded) {
      _orderTranscriptResults();
      _orderRuntimeResults(_history);
    }
  }

  Future<void> _generate(
    StreamController<edge.ModelResponse> controller,
    int? tokenBuffer,
    TurnOptions? options,
    void Function(_TurnReport) finish,
  ) async {
    // From the send, so a wait for another session's turn counts.
    final sinceSend = Stopwatch()..start();
    final choice = switch (options?.toolChoice) {
      final own? => llamaToolChoice(own),
      null => toolChoice,
    };
    final allowed = options?.allowedTools;
    final turnTools = allowed == null
        ? _tools
        : [
            for (final tool in _tools)
              if (allowed.contains(tool.name)) tool,
          ];
    final done = _done!;
    final format = responseFormat;
    final structured = format != null;
    var reportedError = false;
    // How the turn ended, once the generation has decided it; a stop or a
    // close that cut it short leaves it null.
    edge.TurnEnd? reached;
    edge.TurnEnd? reachedExactly;
    edge.TurnMetrics? turnMetrics;
    var closedDuringTurn = false;
    // Set when the context cannot hold the input: the turn's error then ends
    // with contextLimit instead of closed.
    var inputRefused = false;
    // Set while this message's own tool choice is checked: refused there, its
    // input stays staged.
    var checkingChoice = false;
    try {
      await _queue.run<void>(() async {
        if (_stopped || isClosing) return;
        _ownsEngine = true;
        final override = loraPath != null && loraPath != defaultLoraPath;
        final adapter = override ? llama.ModelSource.path(loraPath!) : null;
        final baseline = defaultLoraPath == null
            ? null
            : llama.ModelSource.path(defaultLoraPath!);
        var adapterApplied = false;
        var baselineRemoved = false;
        // Before a commit: a restore that fails then fails the turn instead
        // of following a recorded reply.
        Future<void> restoreAdapters() async {
          if (adapterApplied) {
            await engine.removeLoraSource(adapter!);
            adapterApplied = false;
          }
          if (baselineRemoved) {
            await engine.setLoraSource(baseline!);
            baselineRemoved = false;
          }
        }

        Object? primaryError;
        try {
          if (_unansweredCalls().isNotEmpty) {
            throw StateError(
              'Every tool call must have a result before generation.',
            );
          }
          if (toolChoice == llama.ToolChoice.none && choice != toolChoice) {
            checkingChoice = true;
            await validateTools(choice: choice, declared: turnTools);
            checkingChoice = false;
            if (_stopped || isClosing) return;
          }
          _commitAnsweredResults();
          if (adapter != null) {
            await validateLoraPath(loraPath!);
            if (baseline != null) {
              baselineRemoved = true;
              await engine.removeLoraSource(baseline);
            }
            // Attempt removal on failure too: a rejected load may have
            // partially changed runtime state before it raised an error.
            adapterApplied = true;
            await engine.setLoraSource(adapter);
          }
          if (_stopped || isClosing) return;
          final retainedHistory = List<llama.LlamaChatMessage>.of(_history);
          // Sent explicitly with a format: core refuses thinking with one,
          // and llamadart's `create` defaults to thinking on.
          final thinking = structured ? false : enableThinking;
          final llamaFormat = structured ? llamaResponseFormat(format) : null;
          late List<llama.LlamaChatMessage> messages;
          late int promptTokens;
          late llama.LlamaChatTemplateResult rendered;
          while (true) {
            messages = [...retainedHistory, ..._pending];
            rendered = await engine.chatTemplate(
              messages,
              enableThinking: thinking,
              includeTokenCount: true,
              tools: _toolsFor(messages, choice, turnTools),
              toolChoice: choice,
              parallelToolCalls: true,
              responseFormat: llamaFormat,
            );
            promptTokens =
                rendered.tokenCount ??
                await engine.getTokenCount(rendered.prompt);
            if (_stopped || isClosing) return;
            if (tokenBuffer == null ||
                contextSize - promptTokens >= math.max(1, tokenBuffer) ||
                !_dropOldestTurn(retainedHistory)) {
              break;
            }
          }
          final remaining = contextSize - promptTokens;
          if (remaining <= 0) {
            // The input is refused: nothing was generated, the staged input
            // is rolled back below, and the error with end contextLimit is
            // how every engine says so (plain and structured alike).
            inputRefused = true;
            throw edge.ContextLimitException(
              'The rendered prompt ($promptTokens tokens) fills the $contextSize-token context. Shorten the latest input or increase the context.',
            );
          }
          final generationLimit = math.min(outputLimit ?? remaining, remaining);
          // A `length` finish ran out of the app's cap when that was the
          // smaller budget, else out of the context.
          final lengthEnd = outputLimit != null && outputLimit! <= remaining
              ? edge.TurnEnd.outputLimit
              : edge.TurnEnd.contextLimit;
          if (_stopped || isClosing) return;
          final stopwatch = Stopwatch()..start();
          double? firstTokenMs;
          Duration? firstText;
          var replyStarted = false;
          final contentFilter = _LeadingThoughtFilter(
            enabled: !thinking && _hasClosedThinkingPrompt(rendered),
          );
          final visibleTextBuffer = StringBuffer();
          void emitVisible(String text) {
            if (text.isEmpty) return;
            visibleTextBuffer.write(text);
            firstTokenMs ??= stopwatch.elapsedMicroseconds / 1000;
            controller.add(edge.TextResponse(text));
          }

          final Stream<llama.LlamaCompletionChunk> chunks = engine
              .create(
                messages,
                params: params.copyWith(maxTokens: generationLimit),
                enableThinking: thinking,
                tools: _toolsFor(messages, choice, turnTools),
                toolChoice: choice,
                parallelToolCalls: true,
                responseFormat: llamaFormat,
              )
              .takeWhile((_) => !_stopped && !isClosing)
              .map((chunk) {
                final delta = chunk.choices.firstOrNull?.delta;
                final content = delta?.content;
                final reasoning = delta?.thinking;
                final hasText =
                    (content?.isNotEmpty ?? false) ||
                    (reasoning?.isNotEmpty ?? false);
                if (!replyStarted &&
                    (hasText || (delta?.toolCalls?.isNotEmpty ?? false))) {
                  replyStarted = true;
                  // A tool call arrives parsed, after its first token.
                  if (hasText) firstText = sinceSend.elapsed;
                }
                if (content != null && content.isNotEmpty) {
                  final hiddenBefore = contentFilter.hiddenCharacters;
                  emitVisible(contentFilter.add(content));
                  hiddenThinkingCharacters +=
                      contentFilter.hiddenCharacters - hiddenBefore;
                }
                if (!enableThinking && reasoning != null) {
                  hiddenThinkingCharacters += reasoning.length;
                }
                if (enableThinking &&
                    reasoning != null &&
                    reasoning.isNotEmpty) {
                  firstTokenMs ??= stopwatch.elapsedMicroseconds / 1000;
                  controller.add(edge.ThinkingResponse(reasoning));
                }
                return chunk;
              });
          llama.LlamaCompletion? completion;
          try {
            completion = await chunks.collect();
          } catch (error) {
            // A cancel can end the stream with an error (llamadart documents
            // it on WebGPU). For a structured turn that a stop or a close
            // ended, that error is the cancel's: the turn is cut, as natively.
            // llama.cpp's own exception still poisons the runtime.
            if (!structured ||
                !(_stopped || isClosing) ||
                error is llama.LlamaException &&
                    error.message.startsWith('llama.cpp raised an exception')) {
              rethrow;
            }
            _warnOnce(
              'cut',
              'a structured GGUF generation ended with $error after a '
                  '${isClosing ? 'close' : 'stop'}; the turn was cut there.',
            );
          }
          if (_stopped || isClosing || completion == null) {
            // What streamed before the stop or close is the structured
            // reply core reports as incomplete, and records. Adapters are
            // restored first, so a restore that fails fails the turn before
            // anything is recorded.
            if (structured) {
              await restoreAdapters();
              await _recordStructuredTurn(
                retainedHistory,
                visibleTextBuffer.toString(),
                llamaFormat,
              );
            }
            return;
          }
          final hiddenBefore = contentFilter.hiddenCharacters;
          emitVisible(contentFilter.finish());
          hiddenThinkingCharacters +=
              contentFilter.hiddenCharacters - hiddenBefore;
          final visibleText = visibleTextBuffer.toString();
          final atLimit = completion.finishReason?.wireValue == 'length';
          final usage = completion.usage;
          final hasMedia = messages.any(
            (m) => m.parts.any(
              (p) =>
                  p is llama.LlamaImageContent || p is llama.LlamaAudioContent,
            ),
          );
          void complete({bool historyTrimmed = false}) {
            reachedExactly = _exactEndOf(
              usage,
              atLimit: atLimit,
              generationLimit: generationLimit,
              lengthEnd: lengthEnd,
              hasMedia: hasMedia,
            );
            reached =
                reachedExactly ??
                (atLimit ? lengthEnd : edge.TurnEnd.endOfSequence);
            _metrics = _metricsOf(completion!, promptTokens, firstTokenMs);
            turnMetrics = _turnMetricsOf(usage, firstText, hasMedia: hasMedia);
            // The bridge counts media as context positions, not tokens.
            if (usage != null && !historyTrimmed && !(kIsWeb && hasMedia)) {
              _contextTokens = usage.promptTokens + usage.completionTokens;
            }
          }

          if (structured) {
            // Core checks the reply against the format and reports a cut
            // one; there are no tools to run.
            await restoreAdapters();
            final trimmed = await _recordStructuredTurn(
              retainedHistory,
              visibleText,
              llamaFormat,
            );
            complete(historyTrimmed: trimmed);
            return;
          }
          if (atLimit &&
              (_toolsFor(messages, choice, turnTools).isNotEmpty ||
                  visibleText.trim().isEmpty)) {
            throw StateError(
              'Generation reached its token limit before completing a tool or visible answer. Increase maxOutputTokens/context size and retry.',
            );
          }
          if (visibleText.trim().isEmpty && completion.toolCalls.isEmpty) {
            throw StateError(
              'The model completed without a visible answer or tool call; retry with a larger output budget${enableThinking ? " or disable thinking" : ""}.',
            );
          }
          final calls = <llama.LlamaToolCallContent>[];
          final usedIds = _usedCallIds();
          final emittedIds = <String>{};
          for (final call in completion.toolCalls) {
            if (choice == llama.ToolChoice.none ||
                !turnTools.any((t) => t.name == call.name)) {
              throw StateError(
                'The model returned an undeclared or disabled tool call.',
              );
            }
            final Object? args;
            try {
              args = call.rawJson.trim().isEmpty
                  ? <String, dynamic>{}
                  : jsonDecode(call.rawJson);
            } on FormatException {
              throw StateError(
                'The model returned malformed JSON tool arguments.',
              );
            }
            if (args is! Map<String, dynamic>) {
              throw StateError(
                'Tool arguments must be a complete JSON object.',
              );
            }
            if (call.id != null && !emittedIds.add(call.id!)) {
              throw StateError(
                'The model returned duplicate tool-call identifiers.',
              );
            }
            var id = call.id;
            if (id == null || !_validCallId(id) || usedIds.contains(id)) {
              do {
                id = _nextCallId(usedIds);
              } while (usedIds.contains(id));
            }
            usedIds.add(id);
            calls.add(
              llama.LlamaToolCallContent(
                id: id,
                name: call.name,
                arguments: args,
                rawJson: jsonEncode(args),
              ),
            );
          }
          if (calls.map((c) => c.id).toSet().length != calls.length) {
            throw StateError(
              'The model returned duplicate tool-call identifiers.',
            );
          }
          if (choice == llama.ToolChoice.required && calls.isEmpty) {
            throw StateError(
              'ToolChoice.required completed without a tool call.',
            );
          }
          await restoreAdapters();
          if (_stopped || isClosing) return;
          final assistant = llama.LlamaChatMessage.withContent(
            role: llama.LlamaChatRole.assistant,
            content: [
              if (completion.thinking.isNotEmpty)
                llama.LlamaThinkingContent(completion.thinking),
              if (visibleText.isNotEmpty) llama.LlamaTextContent(visibleText),
              ...calls,
            ],
          );
          _history
            ..clear()
            ..addAll(retainedHistory)
            ..addAll([..._pending, assistant]);
          _rememberCallIds([..._pending, assistant]);
          _transcript.addAll(_pendingTranscript);
          if (_pendingTranscript.any(
            (m) => m.type == edge.MessageType.toolResponse,
          )) {
            _orderTranscriptResults();
          }
          _pending.clear();
          _pendingTranscript.clear();
          if (enableThinking && completion.thinking.isNotEmpty) {
            _transcript.add(edge.Message.thinking(text: completion.thinking));
          }
          if (visibleText.isNotEmpty) {
            _transcript.add(edge.Message.text(text: visibleText));
          }
          if (calls.isNotEmpty) {
            _transcript.add(_toolCallMessage(calls));
          }
          complete();
          final responses = <edge.FunctionCallResponse>[
            for (final call in calls)
              edge.FunctionCallResponse(
                id: call.id!,
                name: call.name,
                args: call.arguments,
              ),
          ];
          if (responses.length == 1) controller.add(responses.single);
          if (responses.length > 1) {
            controller.add(edge.ParallelFunctionCallResponse(calls: responses));
          }
        } catch (error, stack) {
          primaryError = error;
          // State exceptions are classified centrally by EngineQueue. The SDK
          // also reports native exception poisoning through other subclasses.
          if (error is llama.LlamaException &&
              error.message.startsWith('llama.cpp raised an exception')) {
            _queue.invalidate(error, stack);
          }
          rethrow;
        } finally {
          Object? cleanupError;
          StackTrace? cleanupStack;
          Future<void> recover(Future<void> Function() action) async {
            try {
              await action();
            } catch (error, stack) {
              _queue.invalidate(error, stack);
              cleanupError ??= error;
              cleanupStack ??= stack;
            }
          }

          try {
            if (adapterApplied) {
              await recover(() => engine.removeLoraSource(adapter!));
            }
            if (baselineRemoved) {
              await recover(() => engine.setLoraSource(baseline!));
            }
          } finally {
            _ownsEngine = false;
          }
          if (cleanupError != null) {
            if (primaryError != null) {
              edgeAiLog(
                'GGUF runtime cleanup failed after $primaryError: $cleanupError',
              );
            } else {
              Error.throwWithStackTrace(cleanupError!, cleanupStack!);
            }
          }
        }
      }, cancelled: _abort!.future);
      // Model teardown aborts queued work too; it must not look like user stop.
      _queue.ensureValid();
      // A structured turn cut by a close ends cleanly: core reports it as
      // incomplete, with what streamed.
      if (isClosing && !_userStopped && !structured) {
        closedDuringTurn = true;
        throw StateError('The model/session closed during generation.');
      }
    } catch (error, stack) {
      if (_queue.isInvalid || !_userStopped) {
        reportedError = true;
        controller.addError(error, stack);
      } else {
        // The consumer stopped the turn and is not listening for its error:
        // a failed adapter restore or history count after the stop.
        _warnOnce(
          'stopped',
          'a GGUF turn failed after its stop ($error); the error was not '
              'delivered, because the turn had been stopped.',
        );
      }
    } finally {
      final choiceRefused = reportedError && checkingChoice;
      // A waiter can be stopped before acquiring the runtime queue.
      try {
        if (!choiceRefused) _commitAnsweredResults();
      } catch (error, stack) {
        if (!reportedError) {
          reportedError = true;
          controller.addError(error, stack);
        } else {
          edgeAiLog('GGUF history cleanup failed: $error\n$stack');
        }
      } finally {
        if (!choiceRefused) {
          _pending.clear();
          _pendingTranscript.clear();
          _replayAliases.clear();
        }
        _done = null;
        _abort = null;
        // A turn that finished its commit keeps its own end, even if a stop
        // or a close arrived after it.
        final cut = !_userStopped && isClosing
            ? edge.TurnEnd.closed
            : edge.TurnEnd.stopped;
        final _TurnReport report = reportedError
            ? (
                end: inputRefused
                    ? edge.TurnEnd.contextLimit
                    : edge.TurnEnd.closed,
                exactEnd: inputRefused
                    ? edge.TurnEnd.contextLimit
                    : closedDuringTurn
                    ? edge.TurnEnd.closed
                    : null,
                metrics: null,
              )
            : reached == null
            ? (end: cut, exactEnd: cut, metrics: null)
            : (end: reached!, exactEnd: reachedExactly, metrics: turnMetrics);
        // Before the turn is over for a waiting stop.
        _lastTurn = report;
        done.complete();
        finish(report);
      }
    }
  }

  final Set<String> _warned = {};

  /// Prints [message] the first time [kind] happens in this session, and
  /// logs it after that. A release build is where these show, and
  /// edgeAiLog is silent there.
  void _warnOnce(String kind, String message) {
    if (_warned.add(kind)) {
      // ignore: avoid_print
      print('[flutter_edge_ai] WARNING: $message');
    } else {
      edgeAiLog(message);
    }
  }

  /// Records a structured turn that streamed a reply: the staged input and
  /// [visibleText]. Core records the same reply in its chat before it checks
  /// it, and the chat's history is [messages]. An empty reply is not
  /// recorded, as core records none: the input is rolled back, so the
  /// history never ends on an unanswered user turn (templates that require
  /// alternating roles refuse two in a row).
  ///
  /// In a chat ([chatTokenBuffer]), the oldest turns are then dropped from
  /// the kept history until it is under the chat's rebuild threshold, so
  /// core's chat does not rebuild the session after every turn once the
  /// context is full; [retainedTokens] is the count. A failure there fails
  /// the turn with nothing recorded. True when the history is not the turn's
  /// prompt and reply: older turns were dropped, or the reply was empty.
  Future<bool> _recordStructuredTurn(
    List<llama.LlamaChatMessage> retainedHistory,
    String visibleText,
    Map<String, dynamic>? llamaFormat,
  ) async {
    if (visibleText.isEmpty) return true;
    var dropped = false;
    final kept = [
      ...retainedHistory,
      ..._pending,
      llama.LlamaChatMessage.fromText(
        role: llama.LlamaChatRole.assistant,
        text: visibleText,
      ),
    ];
    int? keptTokens;
    final buffer = chatTokenBuffer;
    if (buffer != null) {
      while (true) {
        final rendered = await engine.chatTemplate(
          kept,
          enableThinking: false,
          includeTokenCount: true,
          tools: _toolsFor(kept, toolChoice, _tools),
          toolChoice: toolChoice,
          parallelToolCalls: true,
          responseFormat: llamaFormat,
        );
        keptTokens =
            rendered.tokenCount ?? await engine.getTokenCount(rendered.prompt);
        if (keptTokens < contextSize - buffer || !_dropFirstTurn(kept)) break;
        dropped = true;
      }
    }
    _history
      ..clear()
      ..addAll(kept);
    _transcript
      ..addAll(_pendingTranscript)
      ..add(edge.Message.text(text: visibleText));
    _pending.clear();
    _pendingTranscript.clear();
    _retainedTokens = keptTokens;
    return dropped;
  }

  /// Drops the first complete turn of [history] (from its first user input
  /// to the next one); false when only the last turn is left.
  static bool _dropFirstTurn(List<llama.LlamaChatMessage> history) {
    final first = history.indexWhere((m) => m.role == llama.LlamaChatRole.user);
    if (first < 0) return false;
    final next = history.indexWhere(
      (m) => m.role == llama.LlamaChatRole.user,
      first + 1,
    );
    if (next < 0) return false;
    history.removeRange(first, next);
    return true;
  }

  /// How a finished turn ended, or null when llamadart does not say.
  ///
  /// Natively `length` covers the request's limit and the context, told apart
  /// by the tokens generated. Its `stop` is also what llamadart reports when
  /// llama.cpp fails to decode a token mid-reply, with no error, so such a
  /// reply counts as an end of sequence. The bridge also reports `stop` when it
  /// gives no reason, and its `length` covers a limit of its own for media.
  static edge.TurnEnd? _exactEndOf(
    llama.LlamaGenerationUsage? usage, {
    required bool atLimit,
    required int generationLimit,
    required edge.TurnEnd lengthEnd,
    required bool hasMedia,
  }) {
    if (!kIsWeb && !atLimit) return edge.TurnEnd.endOfSequence;
    if (usage == null) return null;
    final limitReached = usage.completionTokens >= generationLimit;
    if (!kIsWeb) return limitReached ? lengthEnd : edge.TurnEnd.contextLimit;
    if (atLimit) return limitReached ? lengthEnd : null;
    return limitReached || hasMedia ? null : edge.TurnEnd.endOfSequence;
  }

  static edge.TurnMetrics _turnMetricsOf(
    llama.LlamaGenerationUsage? usage,
    Duration? firstText, {
    required bool hasMedia,
  }) {
    final cached = usage?.cachedPromptTokens;
    final outputTokens = usage?.completionTokens;
    final duration = usage?.duration;
    final firstToken = usage?.timeToFirstToken;
    final decode = duration == null || firstToken == null
        ? Duration.zero
        : duration - firstToken;
    // The tokens decoded in that time. Natively a token's text is sent before
    // the token is decoded, so it holds every one; the bridge decodes a token
    // before it returns the text, so the first is already done.
    final decoded = (outputTokens ?? 0) - (kIsWeb ? 1 : 0);
    return edge.TurnMetrics(
      // What this turn evaluated; the rest was cached.
      inputTokens: cached == null || (kIsWeb && hasMedia)
          ? null
          : usage!.promptTokens - cached,
      outputTokens: outputTokens,
      timeToFirstToken: firstText,
      tokensPerSecond: decoded < 1 || decode <= Duration.zero
          ? null
          : decoded * 1000000 / decode.inMicroseconds,
    );
  }

  static edge.SessionMetrics _metricsOf(
    llama.LlamaCompletion completion,
    int promptTokens,
    double? firstTokenMs,
  ) {
    final usage = completion.usage;
    final duration = usage?.duration;
    return edge.SessionMetrics(
      inputTokens: usage?.promptTokens ?? promptTokens,
      outputTokens: usage?.completionTokens ?? 0,
      totalTokens: usage?.totalTokens ?? promptTokens,
      timeToFirstTokenMs: usage?.timeToFirstToken == null
          ? firstTokenMs
          : usage!.timeToFirstToken!.inMicroseconds / 1000,
      tokensPerSecond: duration == null || duration.inMicroseconds == 0
          ? null
          : usage!.completionTokens * 1000000 / duration.inMicroseconds,
    );
  }

  /// The last completed turn's prompt and reply; null before one, while a turn
  /// runs, after a stopped or failed one, and when llamadart counted none.
  @override
  Future<int?> contextTokens() async {
    _ensureOpen();
    return _contextTokens;
  }

  @override
  Future<LlamaInferenceSession> cloneSession() async {
    _ensureOpen();
    // A cancelled turn may still be rolling back, and another may start as it
    // ends.
    while (_done != null) {
      await _done!.future;
    }
    _ensureOpen();
    return onClone(this);
  }

  @override
  Future<int> sizeInTokens(String text) async {
    _ensureOpen();
    if (_done != null) {
      throw StateError(
        'Wait for this session to finish generating before tokenizing.',
      );
    }
    return (await _queue.run(() async {
      _ensureOpen();
      return engine.getTokenCount(text);
    }))!;
  }

  @override
  Future<void> stopGeneration() async {
    final done = _done;
    if (done == null) return;
    if (!isClosing) _userStopped = true;
    _stopped = true;
    if (_abort != null && !_abort!.isCompleted) _abort!.complete();
    if (_ownsEngine) engine.cancelGeneration();
    await done.future;
  }

  @override
  edge.SessionMetrics getSessionMetrics() => _metrics;

  @override
  Future<void> closeSession() async {
    try {
      await stopGeneration();
      _commitAnsweredResults();
    } finally {
      _pending.clear();
      _history.clear();
      _pendingTranscript.clear();
      _replayAliases.clear();
      onClose(this);
    }
  }
}

// These formats can classify tags after a closed thought as text.
// Restrict compatibility handling to an empty thought at the rendered prompt end.
bool _hasClosedThinkingPrompt(llama.LlamaChatTemplateResult rendered) =>
    !rendered.thinkingForcedOpen &&
    {
      llama.ChatFormat.hermes.index,
      llama.ChatFormat.deepseekV3.index,
      llama.ChatFormat.qwen3CoderXml.index,
    }.contains(rendered.format) &&
    RegExp(r'<think>\s*</think>\s*$').hasMatch(rendered.prompt);

/// Hides only leading thought envelopes; after answer text starts, tags are text.
/// Holds partial delimiters across chunks without buffering the thought body.
class _LeadingThoughtFilter {
  _LeadingThoughtFilter({required bool enabled}) : _passthrough = !enabled;

  static const _start = '<think>';
  static const _end = '</think>';
  bool _passthrough;
  bool _insideThought = false;
  String _pending = '';
  int hiddenCharacters = 0;

  String add(String text) {
    if (_passthrough) return text;
    _pending += text;
    while (true) {
      if (_insideThought) {
        final end = _pending.indexOf(_end);
        if (end != -1) {
          hiddenCharacters += end;
          _pending = _pending.substring(end + _end.length);
          _insideThought = false;
          continue;
        }
        var kept = 0;
        for (var length = 1; length < _end.length; length++) {
          if (_pending.endsWith(_end.substring(0, length))) kept = length;
        }
        hiddenCharacters += _pending.length - kept;
        _pending = _pending.substring(_pending.length - kept);
        return '';
      }
      final opening = _pending.trimLeft();
      if (opening.startsWith(_start)) {
        _pending = opening.substring(_start.length);
        _insideThought = true;
        continue;
      }
      if (_start.startsWith(opening)) return '';
      _passthrough = true;
      final visible = _pending;
      _pending = '';
      return visible;
    }
  }

  String finish() {
    if (_insideThought) hiddenCharacters += _pending.length;
    final visible = !_insideThought && _pending.trim().isEmpty ? _pending : '';
    _pending = '';
    return visible;
  }
}

final _callIdPattern = RegExp(r'^[a-zA-Z0-9]{9}$');
bool _validCallId(String id) => _callIdPattern.hasMatch(id);

edge.Message _toolCallMessage(
  Iterable<llama.LlamaToolCallContent> calls, {
  String? narration,
}) => edge.Message.toolCall(
  narration: narration,
  calls: [
    for (final call in calls)
      edge.FunctionCallResponse(
        id: call.id,
        name: call.name,
        args: call.arguments,
      ),
  ],
);
