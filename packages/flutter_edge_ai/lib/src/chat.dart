import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/src/extensions.dart';
import 'package:flutter_edge_ai/src/message.dart';
import 'package:flutter_edge_ai/src/model_response.dart';
import 'package:flutter_edge_ai/src/parsing/function_call_format.dart';
import 'package:flutter_edge_ai/src/parsing/function_call_format_factory.dart';
import 'package:flutter_edge_ai/src/parsing/function_gemma_format.dart';
import 'package:flutter_edge_ai/src/parsing/sdk_passthrough_function_call_format.dart';
import 'package:flutter_edge_ai/src/parsing/sdk_response_parser.dart';
import 'package:flutter_edge_ai/src/parsing/sdk_text_extractor.dart';
import 'package:flutter_edge_ai/src/tool.dart';
import 'package:flutter_edge_ai/src/interface.dart';
import 'package:flutter_edge_ai/src/structured/response_format.dart';
import 'package:flutter_edge_ai/src/structured/structured_output.dart';
import 'package:flutter_edge_ai/src/structured/structured_session.dart';
import 'package:meta/meta.dart' show experimental;
import 'package:mutex/mutex.dart';

import 'model.dart';

import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';

/// Default maximum length for function call buffer before flushing as text.
/// Must accommodate verbose formats (DeepSeek tags, parallel calls).
const int defaultMaxFunctionBufferLength = 1024;

/// How long a chat turn whose text failed waits for that text to close
/// before it delivers the error without it; see `_takingBackOnError`. An
/// engine that keeps the SPI contract ends its text right after an error.
@visibleForTesting
Duration chatTurnErrorEndTimeout = const Duration(seconds: 5);

class InferenceChat {
  final Future<InferenceModelSession> Function()? sessionCreator;
  final int maxTokens;
  final int tokenBuffer;

  /// Whether this chat's session takes images. A chat opened by a model
  /// (`openChat`, `createChat`) reports what the engine resolves for it
  /// ([InferenceModel.resolveChatRequest]), which can differ from what was
  /// asked: a `.litertlm` model loaded without its vision encoder takes none
  /// whatever was asked. A chat constructed directly reports what it was given.
  final bool supportImage;

  /// Whether this chat's session takes audio, as [supportImage] for images.
  final bool supportAudio;
  final bool supportsFunctionCalls;
  final int maxFunctionBufferLength;
  final ModelType modelType; // Add modelType parameter
  /// Whether the app asked to see the model's reasoning. Off, it is requested
  /// off where the model can switch it off, and hidden either way.
  final bool enableThinking;
  final ModelFileType fileType; // Add fileType parameter
  final ToolChoice toolChoice; // Tool calling mode

  /// The session this chat generates on: core's structured session for a
  /// chat with a [responseFormat], else the engine's. Set by [initSession],
  /// and again whenever the chat rebuilds its session. [ChatTurnHooks] always
  /// receive the engine's own.
  InferenceModelSession get session => _session ?? (throw _NoSessionError());
  set session(InferenceModelSession value) => _session = value;
  InferenceModelSession? _session;

  /// [session] — a subclass may override it — or null before there is one.
  InferenceModelSession? get _sessionIfAny {
    try {
      return session;
    } on _NoSessionError {
      return null;
    }
  }

  /// The format every reply must have, read from [session] (core's structured
  /// session carries it), so a chat over a session that enforces nothing
  /// cannot claim one. Null before the chat has a session.
  ResponseFormat? get responseFormat {
    final current = _sessionIfAny;
    return current == null ? null : responseFormatOf(current);
  }

  /// The engine's own session behind [current], which is what the hooks get.
  static InferenceModelSession _engine(InferenceModelSession current) =>
      engineSessionOf(current);

  /// Per-turn behaviour supplied by the engine (or a test); core's own when
  /// none was given.
  final ChatTurnHooks _hooks;

  /// What [clone] needs from the model; set by [InferenceModel.openChat].
  @internal
  ({
    Future<InferenceModelSession> Function(InferenceModelSession) cloneSession,
    ChatTurnHooks Function() newHooks,
  })?
  cloning;
  final List<Tool> _tools;

  /// Tools available to this chat, fixed for the chat's lifetime. A cached
  /// unmodifiable VIEW over `_tools` (allocated once, reflects the backing
  /// list) — `tools.isNotEmpty` is read once per generated token on the
  /// streaming path, so a per-read `List.unmodifiable(_tools)` copy would be
  /// an O(tools) allocation on the hottest generation loop.
  late final List<Tool> tools = UnmodifiableListView(_tools);

  /// Engine-supplied override for [runtimeInjectsToolDeclarations]; `null` means
  /// "derive from the model's function-call format".
  final bool? _runtimeInjectsToolDeclarationsOverride;

  /// Whether the runtime/SDK injects the tool declarations itself, so this chat
  /// must NOT weave its own JSON tools prompt (that would double-wrap them). The
  /// engine's explicit override wins; absent one it derives from the model's
  /// [FunctionCallFormat] (true for SDK-passthrough models: Gemma 4 and
  /// FunctionGemma on `.litertlm`, and Gemma 4 on `.bin`, which has no tool
  /// path). This replaces the former hardcoded `modelType == ModelType.gemma4`
  /// check, so an engine that injects tools natively could opt in for any
  /// model type.
  ///
  /// It also governs reading calls BACK: with it `true` on a session that
  /// reports its calls structurally ([RawSdkResponseSession]), calls come from
  /// [RawSdkResponseSession.lastRawResponse] and the reply's text is never
  /// parsed for one, whatever the model type (LiteRT-LM bundles whose
  /// template and parser it runs). On any other session calls are parsed from
  /// the text stream in the model type's format.
  late final bool runtimeInjectsToolDeclarations =
      _runtimeInjectsToolDeclarationsOverride ??
      _callFormat.runtimeInjectsToolDeclarations;

  /// This chat's function-call format: the model's, on this file's runtime
  /// (Gemma 4 is SDK passthrough on `.litertlm` and JSON on a `.task`). The
  /// one source of what the chat does with tools: whether it writes the tools
  /// prompt, whether calls come from the session's raw response, and how text
  /// is parsed.
  late final FunctionCallFormat _callFormat = FunctionCallFormatFactory.create(
    modelType,
    fileType: fileType,
  );

  /// The format leaves the tools to the runtime (Gemma 4 and FunctionGemma on
  /// `.litertlm`).
  bool get _sdkPassthrough => _callFormat is SdkPassthroughFunctionCallFormat;

  /// Calls come from the session's structured response, not from the text:
  /// the passthrough format, or an engine that renders and parses the tools
  /// itself ([runtimeInjectsToolDeclarations]), on a session that reports
  /// calls structurally.
  bool get _structuredCalls =>
      (_sdkPassthrough || runtimeInjectsToolDeclarations) &&
      session is RawSdkResponseSession;

  /// Calls are FunctionGemma's text wire format (`<start_function_call>`).
  bool get _functionGemmaText => _callFormat is FunctionGemmaCallFormat;

  /// Every call in [text], in [_callFormat]; none when it holds none or the
  /// model wrote something that does not parse as one.
  List<FunctionCallResponse> _parseCalls(String text) {
    if (text.trim().isEmpty) return const [];
    try {
      return _callFormat.parseAll(text);
    } on FormatException catch (e) {
      _noteUnparsedCall(e);
      return const [];
    } on TypeError catch (e) {
      // Model output of the wrong shape (a string where a map was expected).
      _noteUnparsedCall(e);
      return const [];
    }
  }

  /// Whether [_noteUnparsedCall] has printed for this chat.
  bool _unparsedCallNoted = false;

  /// Says, once per chat and in release builds too (edgeAiLog is silent
  /// there), that the model wrote a call its format could not read, so the
  /// reply went out as text. Names the format and the error's type only,
  /// never the model's text.
  void _noteUnparsedCall(Object error) {
    edgeAiLog('InferenceChat: Error parsing function calls: $error');
    if (_unparsedCallNoted) return;
    _unparsedCallNoted = true;
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: a reply looked like a tool call but '
      '${_callFormat.runtimeType} could not read it '
      '(${error.runtimeType}); it was treated as text. Shown once per chat.',
    );
  }

  /// Whether the no-tool-path warning has been printed for this chat.
  bool _noToolPathWarned = false;

  /// Prints once per chat when it has tools to offer but nothing carries
  /// them: the format leaves the tools to the runtime (passthrough) and the
  /// session is not one that reports calls structurally — a Gemma 4 `.bin`
  /// today. Not a fallback: the turn runs as it would, without tools.
  void _warnIfNoToolPath(bool noTool) {
    if (_noToolPathWarned ||
        noTool ||
        tools.isEmpty ||
        !supportsFunctionCalls ||
        toolChoice == ToolChoice.none ||
        !_sdkPassthrough ||
        session is RawSdkResponseSession) {
      return;
    }
    _noToolPathWarned = true;
    // Printed, because a release build is where it gets reported and
    // edgeAiLog is silent there.
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: this chat has ${tools.length} tool(s), but '
      'no tool path: ${modelType.name} on a ${fileType.name} file leaves the '
      'tools to the runtime, and this session '
      '(${session.runtimeType}) has no tool support, so the model never sees '
      'them and no call is parsed. Use a .litertlm model for function '
      'calling. Shown once per chat.',
    );
  }

  /// Serializes genai_primitives sendMessage/generateContent calls so
  /// concurrent turns can't interleave staging into the shared session buffer.
  ///
  /// Internal to the `package:flutter_edge_ai/genai.dart` extension — not part of
  /// the public API. External `acquire()`/`release()` would deadlock the chat.
  @internal
  final Mutex genaiLock = Mutex();

  /// Qwen3's soft switch that turns thinking off for one user turn.
  static const _noThinkSuffix = ' /no_think';

  /// The messages as the caller gave them ([fullHistory]).
  final List<Message> _fullHistory = [];

  /// The tools prompt core generated, as the model received it, replayed
  /// first into every rebuilt session. It is outside [_fullHistory] and
  /// [_modelHistory], so a trim never drops it.
  final List<Message> _prefixes = [];

  /// The messages the session is rebuilt from, as the model received them
  /// (a Qwen3 text turn with thinking off carries [_noThinkSuffix]).
  final List<Message> _modelHistory = [];
  int _currentTokens = 0;
  bool _toolsInstructionSent =
      false; // Flag to track if tools instruction was sent

  /// Where the histories stood before the messages staged for the next turn,
  /// so that a turn the engine fails can take them back. Null once a turn has
  /// started.
  ({int full, int model, int prefixes, int tokens, bool toolsInstructionSent})?
  _stagedFrom;

  /// The turn that just failed was taken back (see [_takingBackOnError]):
  /// the tool calls it had committed are gone with it, so the tool loop must
  /// not answer them.
  bool _lastTurnTakenBack = false;

  /// [stopGeneration] was called during the current core turn.
  bool _stopAskedThisTurn = false;

  /// How the last turn ended; null before the first turn and while one runs.
  ///
  /// Also null when the engine failed the turn and when it cannot say exactly
  /// ([EngineTurn.exactEnd]); [TurnEnd.stopped] and [TurnEnd.closed] need only
  /// its [EngineTurn.end]. A chat whose turns the engine runs itself reports
  /// what [ChatTurnHooks.lastTurnEnd] says. A turn refused with
  /// [ContextLimitException] is [TurnEnd.contextLimit] on every engine. After
  /// [generateChatResponseWithTools] it is the last round's.
  TurnEnd? get lastTurnEnd => _report.end;

  /// The engine's numbers for the last turn; null before the first turn, while
  /// one runs, and when the engine reports none.
  TurnMetrics? get lastTurnMetrics => _report.metrics;

  /// The last turn's report: each turn writes to its own.
  _TurnReport _report = _TurnReport();

  /// Turns running now, on every path: [clone] is refused meanwhile.
  int _runningTurns = 0;

  void _turnRuns() {
    _runningTurns++;
    _report = _TurnReport();
  }

  /// The session was given the history again (a trim, a rebuild, a
  /// [clearHistory] replay) and no turn has reached the model since.
  /// LiteRT-LM, ONNX and built-in AI stage what they are given
  /// until the next turn sends it, so a turn taken back takes the replay
  /// with it, and the session has to be given the history again
  /// ([_rebuildPending]).
  bool _replayUnsent = false;

  /// A turn taken back took an unsent replay with it ([_replayUnsent]): the
  /// next call rebuilds the session from the history first
  /// ([_rebuildAfterTakeBack]).
  bool _rebuildPending = false;

  /// The rebuild in progress, which overlapping calls and [clearHistory]
  /// wait for.
  Future<void>? _rebuilding;

  /// [close] was called: no rebuild opens a session after it.
  bool _closed = false;

  /// Determines if model history should be cleared after each turn
  /// FunctionGemma requires single-turn mode (no multi-turn context)
  bool get _isSingleTurnModel => modelType == ModelType.functionGemma;

  InferenceChat({
    required this.sessionCreator,
    required this.maxTokens,
    this.tokenBuffer = 2000,
    this.supportImage = false,
    this.supportAudio = false,
    this.supportsFunctionCalls = false,
    this.maxFunctionBufferLength = defaultMaxFunctionBufferLength,
    this._tools = const [],
    this.modelType =
        ModelType.gemmaIt, // Default to gemmaIt for backward compatibility
    this.enableThinking = false,
    this.fileType =
        ModelFileType.task, // Default to task for backward compatibility
    this.toolChoice =
        ToolChoice.auto, // Default to auto for backward compatibility
    bool? runtimeInjectsToolDeclarations, // engine override; null → derive from format
    String? systemInstruction, // kept for API compatibility, forwarded to session via sessionCreator
    ChatTurnHooks? turnHooks, // null = core's
  }) : _runtimeInjectsToolDeclarationsOverride = runtimeInjectsToolDeclarations,
       _hooks = turnHooks ?? ChatTurnHooks();

  /// Every message of this chat, in order: the user's, the model's answers,
  /// its tool calls and their results. A model that writes text before it calls
  /// a tool (Gemma 4 on `.litertlm` does) streams that text, but its history
  /// entry is the call alone. When the engine's session keeps the transcript
  /// itself ([ChatTurnHooks.history]), this is that transcript.
  List<Message> get fullHistory {
    final current = _sessionIfAny;
    return List.unmodifiable(
      (current == null ? null : _hooks.history(_engine(current))) ??
          _fullHistory,
    );
  }

  /// Tokens in use: the engine's count when its session keeps one
  /// ([ChatTurnHooks.tokenCount]), else this chat's estimate — each queued
  /// message's text as the session counts it, 257 per image and per video
  /// frame, and each reply;
  /// audio is not counted.
  ///
  /// When a message about to be queued takes the count to
  /// `maxTokens - tokenBuffer`, the chat drops the oldest exchanges the model
  /// holds and rebuilds its session from the rest before the message is sent;
  /// when even dropping all of them would not make room, nothing is dropped
  /// and the engine refuses the turn. A streamed or structured text reply
  /// that reaches it trims after the reply; a plain (non-structured)
  /// [generateChatResponse], and any reply that is a tool call, counts it and
  /// leaves the trim to the next message, so a call and its response stay in
  /// one session. A message queued while a streamed turn is still running
  /// puts its trim off to the next turn. [fullHistory] keeps every message.
  int get currentTokens {
    final current = _sessionIfAny;
    return (current == null ? null : _hooks.tokenCount(_engine(current))) ??
        _currentTokens;
  }

  /// Which of [fullHistory] the model still holds, read now:
  /// [ChatContextWindow.start] is the first index it holds, and the messages
  /// before it were dropped by a trim or a single-turn model's reset. It is
  /// null when the engine cannot say: llama keeps its own transcript, and on
  /// the web built-in AI's session evicts by itself once the browser's Prompt
  /// API (Chrome, Edge) reports a context overflow, or once that report fails
  /// (an error on its overflow stream); a trim or [clearHistory] opens a new
  /// session whose start is known again unless that happens to it too. A browser whose Prompt API session exposes neither
  /// `oncontextoverflow` nor `onquotaoverflow` never reports one, so there
  /// the start stays known even after the browser evicted.
  ///
  /// Core's start, `fullHistory.length` minus what the model was given, goes
  /// through [ChatTurnHooks.contextWindowStart]; a value outside
  /// `0..history.length` is read as unknown and printed once per chat.
  /// Throws what the engine's hooks throw. [ChatContextWindow.kind] is null
  /// here.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @experimental
  ChatContextWindow get contextWindow => _windowSnapshot(null);

  /// A snapshot after each change core makes to the window: a trim that
  /// dropped messages, a single-turn model's reset and a [clearHistory]
  /// (always, also when the start stays 0, and also when it throws after
  /// resetting the history). Nothing else sends one, and nothing is sent
  /// while the start is unknown: an engine whose start moves by itself is
  /// read by [contextWindow] only. For llama the stream never fires; for
  /// built-in AI on the web it fires on trims and clears, but not for a
  /// session after the browser's Prompt API reported a context overflow (or
  /// the report failed). An
  /// app that saves the window from these events should, on those engines,
  /// also save after its own [clearHistory].
  ///
  /// An asynchronous broadcast stream: the snapshot is taken when the change
  /// is made and delivered later, so the chat may have moved on by then. A
  /// rebuild that fails can move [contextWindow] without an event.
  /// [close] closes it after the session; closing the model alone does not.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @experimental
  Stream<ChatContextWindow> get contextWindowChanges =>
      _windowController.stream;

  final StreamController<ChatContextWindow> _windowController =
      StreamController<ChatContextWindow>.broadcast();

  bool _reportedWindowStart = false;

  ChatContextWindow _windowSnapshot(ChatContextWindowChangeKind? kind) {
    final current = _sessionIfAny;
    final transcript = current == null
        ? null
        : _hooks.history(_engine(current));
    final history = transcript ?? _fullHistory;
    // Core's value: the messages it dropped from the front. A transcript the
    // engine keeps itself is not the list core drops from.
    final core = transcript != null
        ? null
        : _fullHistory.length - _modelHistory.length;
    var start = current == null
        ? core
        : _hooks.contextWindowStart(_engine(current), coreStart: core);
    if (start != null && (start < 0 || start > history.length)) {
      if (!_reportedWindowStart) {
        _reportedWindowStart = true;
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: the engine reported a context window '
          'start of $start for a history of ${history.length} messages; it '
          'is read as unknown. Shown once per chat.',
        );
      }
      start = null;
    }
    return ChatContextWindow._(
      history: List.unmodifiable(history),
      start: start,
      kind: kind,
    );
  }

  /// Adds a snapshot of [kind] to [contextWindowChanges] when anyone
  /// listens and its start is known. A hook that throws is printed: the
  /// change itself succeeded.
  void _windowChanged(ChatContextWindowChangeKind kind) {
    if (_windowController.isClosed || !_windowController.hasListener) return;
    try {
      final window = _windowSnapshot(kind);
      if (window.isKnown) _windowController.add(window);
    } catch (error, stack) {
      // ignore: avoid_print
      print(
        '[flutter_edge_ai] WARNING: InferenceChat could not read the context '
        'window ($error); no change event was sent.\n$stack',
      );
    }
  }

  Future<void> initSession() async {
    session = await sessionCreator!();
  }

  bool _reportedHiddenThinking = false;

  /// Drops [ThinkingResponse]s when thinking is off, and says once per chat
  /// when a turn had any. `enableThinking: false` asks the model not to
  /// reason, and some cannot comply — DeepSeek R1 and Qwen3 Thinking 2507
  /// always reason, and a template may ignore the flag — so the reasoning
  /// still costs time and output tokens, and a turn that ran out of budget
  /// mid-thought arrives with no text at all.
  Stream<ModelResponse> _hideThinking(Stream<ModelResponse> source) async* {
    var hidden = 0;
    await for (final response in source) {
      if (response is ThinkingResponse) {
        hidden += response.content.length;
        continue;
      }
      yield response;
    }
    if (hidden > 0 && !_reportedHiddenThinking) {
      _reportedHiddenThinking = true;
      // A release build is where an empty or slow answer gets reported, and
      // edgeAiLog is silent there.
      // ignore: avoid_print
      print(
        '[flutter_edge_ai] NOTE: the model reasoned although thinking is off; '
        '$hidden characters of reasoning were hidden. Not every model can '
        'switch reasoning off, and hidden reasoning still costs time and '
        'output tokens. Shown once per chat.',
      );
    }
  }

  Future<void> addQuery(Message message) async {
    await addQueryChunk(message);
  }

  /// Queues [message] for the next turn.
  ///
  /// [prefix] no longer does anything: a message queued with it is an
  /// ordinary one, kept at its position, counted, trimmed and replayed in
  /// order. Context that must outlive a trim goes in `openChat`'s
  /// `systemInstruction`.
  ///
  /// A message the session refuses
  /// ([InferenceModelSession.validateMessage]: an image for a model loaded
  /// without its vision encoder, for one) throws the session's error before
  /// the chat changes anything for it, so the chat is as it was (in a
  /// [clearHistory] replay, the chat then starts over, as for any replay
  /// that throws).
  Future<void> addQueryChunk(
    Message message, [
    bool noTool = false,
    @Deprecated('No longer pins a message; use openChat(systemInstruction:)')
    bool prefix = false,
  ]) async {
    _throwIfRebuildFailed();
    // Before anything changes for the message: a refused one leaves the
    // chat as it was.
    validateMessageOf(session, message);
    final hooked = _hooks.addQueryChunk(_engine(session), message);
    if (hooked != null) return hooked;
    var messageToSend = message;

    if (message.isUser && message.type == MessageType.text) {
      _warnIfNoToolPath(noTool);
    }

    // Qwen3: append /no_think to suppress thinking at model level when not
    // requested. Only to a plain text turn: in a tool response it is noise,
    // and next to audio a bundle may print the user's text as the start of
    // its answer (Qwen3-ASR then returns an empty transcript).
    // The suffix is for the model only: [fullHistory] keeps the caller's
    // message, so replaying it through clearHistory(replayHistory:) appends
    // exactly one suffix again. A text that already ends with it (a history
    // saved before the suffix stayed out of it) is sent as is.
    if (!enableThinking &&
        modelType == ModelType.qwen3 &&
        message.isUser &&
        message.type == MessageType.text &&
        !message.hasAudio &&
        !message.text.endsWith(_noThinkSuffix)) {
      messageToSend = messageToSend.copyWith(
        text: '${messageToSend.text}$_noThinkSuffix',
      );
    }

    // Only add tools prompt for the first user text message (not a tool response)
    // and only if the model supports function calls.
    // Runtime-injected declarations are exempt: when the runtime/SDK renders the
    // tools itself (today the `tools_json` LiteRT-LM gets at conversation
    // creation for Gemma 4 and for FunctionGemma on .litertlm; in future, e.g. a
    // web Prompt API arm passing native `tools`), a Dart-side prompt injection
    // would double-wrap them. Gated on [runtimeInjectsToolDeclarations], not a
    // hardcoded model type.
    final sendsToolsPrompt =
        message.isUser &&
        message.type == MessageType.text &&
        !_toolsInstructionSent &&
        tools.isNotEmpty &&
        !noTool &&
        supportsFunctionCalls &&
        toolChoice != ToolChoice.none &&
        !runtimeInjectsToolDeclarations;
    final toolsPromptMessage = sendsToolsPrompt
        ? Message(text: createToolsPrompt(), isUser: true)
        : null;

    // Sized before anything reaches the session, so a failed count sends
    // nothing. A message (with the tools prompt going out before it) that
    // would take the count to the limit first drops the oldest history, as
    // a reply that reaches it does.
    final toolsSize = toolsPromptMessage == null
        ? 0
        : await _tokensOf(toolsPromptMessage);
    final size = await _tokensOf(messageToSend);
    // A message queued while a streamed turn is still running (an app that
    // answers a call inside its `await for`) must not rebuild the session
    // that stream reads: the trim waits for the next turn.
    if (_streaming) {
      _trimDeferred = true;
    } else {
      await _trimBeforeTurn(messageToSend, incoming: toolsSize + size);
    }
    // After the trim, which rebuilds the session itself when it drops.
    await _rebuildAfterTakeBack();

    _stagedFrom ??= (
      full: _fullHistory.length,
      model: _modelHistory.length,
      prefixes: _prefixes.length,
      tokens: _currentTokens,
      toolsInstructionSent: _toolsInstructionSent,
    );

    if (toolsPromptMessage != null) {
      await inSessionEngine(
        session,
        () => session.addQueryChunk(toolsPromptMessage),
      );
      // Stored in _prefixes for replay, and counted, once it was sent.
      _prefixes.add(toolsPromptMessage);
      _currentTokens += toolsSize;
      _toolsInstructionSent = true;
    } else if (!supportsFunctionCalls && tools.isNotEmpty && !noTool) {
      // Log warning if model doesn't support function calls but tools are provided
      edgeAiLog(
        'WARNING: Model does not support function calls, but tools were provided. Tools will be ignored.',
      );
    }

    // --- DETAILED LOGGING ---
    if (kDebugMode) {
      final historyForLogging = _modelHistory.map((m) => m.text).join('\n');
      edgeAiLog('--- Sending to Native ---');
      edgeAiLog('History:\n$historyForLogging', level: EdgeAiLogLevel.verbose);
      edgeAiLog(
        'Current Message:\n${messageToSend.text}',
        level: EdgeAiLogLevel.verbose,
      );
      edgeAiLog('-------------------------');
    }
    // --- END LOGGING ---

    await inSessionEngine(session, () => session.addQueryChunk(messageToSend));

    // The app's history keeps the caller's message; the replay lists keep
    // what the model received, so a rebuilt session gets the same input.
    _fullHistory.add(message);
    _modelHistory.add(messageToSend);

    _currentTokens += size;
  }

  /// Runs one generation and returns its answer: text or the tool call(s).
  /// When the model writes text before a call, only the call is returned;
  /// [generateChatResponseAsync] streams the text as well.
  ///
  /// In a plain chat, fails with [StateError] when the turn's text completes and
  /// the session's [InferenceModelSession.startTurn] reports [TurnEnd.closed].
  /// Any partial text is committed to [fullHistory] first. If the text itself
  /// fails, the failed-turn take-back rule below applies. An engine whose
  /// [EngineTurn.end] is null cannot expose the close distinction to core;
  /// structured chats report it as [IncompleteStructuredOutputException] as
  /// described below.
  ///
  /// A turn the engine fails commits nothing: the messages staged for it, and
  /// any tool call it had committed, are taken back out of [fullHistory]
  /// before the error reaches the caller (for an input too long for the
  /// context window the error is a [ContextLimitException]). A stop is not a
  /// failure and keeps what was generated; a turn stopped before any text is
  /// taken back as well. When the turn taken back was the first after the
  /// chat replayed its history into a new session (a trim,
  /// `clearHistory(replayHistory:)`), the replay went out with it on engines
  /// that stage what they are given until a turn sends it (LiteRT-LM, ONNX,
  /// built-in AI), so the next [addQueryChunk],
  /// [generateChatResponse] or [generateChatResponseAsync] first replays the
  /// history into a new session. A rebuild that fails is
  /// that call's error and every later call's, until [clearHistory]; a
  /// closed chat does not rebuild. A history the engine cannot hold
  /// although the chat's count says it fits is refused again on every
  /// turn, until [clearHistory] replays a shorter one. Turns an engine runs
  /// through [ChatTurnHooks.responses] keep their own history.
  ///
  /// In a chat with a [responseFormat] the reply is text, and a reply that
  /// fails the format's check is committed to [fullHistory], then thrown: a
  /// [StructuredOutputException] ([IncompleteStructuredOutputException] or
  /// [NonConformingStructuredOutputException]). Such a turn always runs
  /// core's path; [ChatTurnHooks.responses] is not called for it.
  ///
  /// [toolChoice] and [allowedTools] (names of this chat's tools) replace the
  /// chat's for this turn; null = the chat's choice, all its tools. To force
  /// one tool, pass [ToolChoice.required] and its name. [ArgumentError] for
  /// either on a chat without tools or with `supportsFunctionCalls: false`, for
  /// an empty or unknown [allowedTools], and for [allowedTools] with
  /// [ToolChoice.none]; [UnsupportedError] from an engine that cannot apply
  /// them, and for a choice among tools the model was not told of. The queued
  /// message stays queued.
  ///
  /// Core implements this once for every engine (`@nonVirtual`); an engine
  /// changes a chat's turns through [ChatTurnHooks].
  @nonVirtual
  Future<ModelResponse> generateChatResponse({
    ToolChoice? toolChoice,
    Set<String>? allowedTools,
  }) async {
    final options = _turnOptions(toolChoice, allowedTools);
    _throwIfRebuildFailed();
    _turnRuns();
    try {
      // Before the hooks choose the turn: a hooked turn runs on the session.
      await _runDeferredTrim();
      if (responseFormat != null) {
        return await _collectResponses(
          _streamingTurn(() => _streamStructuredResponse(options)),
        );
      }
      final hooked = _hookedTurn(session, options);
      if (hooked != null) return await _collectResponses(hooked);
      await _runDeferredTrim();
      return await _generateCoreResponse(options);
    } finally {
      _runningTurns--;
    }
  }

  /// The options of one turn, checked; null when the app set none.
  TurnOptions? _turnOptions(ToolChoice? choice, Set<String>? allowedTools) {
    if (choice == null && allowedTools == null) return null;
    if (tools.isEmpty || !supportsFunctionCalls) {
      throw ArgumentError(
        '${choice == null ? 'allowedTools' : 'toolChoice'} needs a chat with '
        'tools and supportsFunctionCalls: true',
      );
    }
    if (allowedTools == null) return TurnOptions(toolChoice: choice);
    if ((choice ?? toolChoice) == ToolChoice.none) {
      throw ArgumentError.value(
        allowedTools,
        'allowedTools',
        'cannot be combined with ToolChoice.none',
      );
    }
    final unknown = allowedTools.difference({for (final t in tools) t.name});
    if (allowedTools.isEmpty || unknown.isNotEmpty) {
      throw ArgumentError.value(
        allowedTools,
        'allowedTools',
        unknown.isEmpty
            ? 'must not be empty'
            : 'not tools of this chat: ${unknown.join(', ')}',
      );
    }
    return TurnOptions(
      toolChoice: choice,
      allowedTools: Set.unmodifiable(allowedTools),
    );
  }

  /// Core's own turn. [UnsupportedError] for a choice among tools the model
  /// was never told of: core writes their prompt with a message, by the chat's
  /// choice.
  EngineTurn _startCoreTurn(TurnOptions? options) {
    if (options != null &&
        (options.toolChoice ?? toolChoice) != ToolChoice.none &&
        !runtimeInjectsToolDeclarations &&
        !_toolsInstructionSent) {
      throw UnsupportedError(
        'The model was not told the tools of this chat (toolChoice: none, or '
        'no text message with them yet), so a message cannot choose among '
        'them',
      );
    }
    return startEngineTurn(session, options);
  }

  /// The turn the engine's hooks run on [current], or null for core's.
  Stream<ModelResponse>? _hookedTurn(
    InferenceModelSession current,
    TurnOptions? options,
  ) {
    final engine = _engine(current);
    final plain = _hooks.responses(engine, tokenBuffer: tokenBuffer);
    return plain == null ? null : _reportHookedTurn(plain, engine, options);
  }

  /// [plain], or the hooks' turn with [options], whose end and metrics the
  /// hooks are asked for once it has ended: done, failed or cancelled.
  Stream<ModelResponse> _reportHookedTurn(
    Stream<ModelResponse> plain,
    InferenceModelSession engine,
    TurnOptions? options,
  ) async* {
    _turnRuns();
    final report = _report;
    var started = false;
    Object? failure;
    try {
      final turn = options == null
          ? plain
          : _hooks.responsesWith(
              engine,
              tokenBuffer: tokenBuffer,
              options: options,
            );
      // Listened to only when the caller has not cancelled yet.
      yield* Stream.multi((out) {
        started = true;
        _replayUnsent = false;
        out
            .addStream(
              turn.handleError((Object error, StackTrace stack) {
                failure = error;
                Error.throwWithStackTrace(error, stack);
              }),
            )
            .whenComplete(out.close);
      });
    } finally {
      _runningTurns--;
      if (started) {
        final end = _hooks.lastTurnEnd(engine);
        report
          ..end = switch (failure) {
            null => end,
            ContextLimitException() => TurnEnd.contextLimit,
            _ => end == TurnEnd.stopped || end == TurnEnd.closed ? end : null,
          }
          ..metrics = _hooks.lastTurnMetrics(engine);
      }
    }
  }

  /// One whole turn from [ChatTurnHooks.responses], as
  /// [generateChatResponse] returns it: the call(s) when there are any,
  /// else the text.
  static Future<ModelResponse> _collectResponses(
    Stream<ModelResponse> responses,
  ) async {
    final text = StringBuffer();
    final calls = <FunctionCallResponse>[];
    await for (final response in responses) {
      switch (response) {
        case TextResponse(:final token):
          text.write(token);
        case FunctionCallResponse():
          calls.add(response);
        case ParallelFunctionCallResponse():
          calls.addAll(response.calls);
        case ThinkingResponse():
          break;
      }
    }
    if (calls.length == 1) return calls.single;
    if (calls.isNotEmpty) return ParallelFunctionCallResponse(calls: calls);
    return TextResponse(text.toString());
  }

  /// [turn]'s text. A turn whose text fails, for any reason, commits nothing:
  /// the messages staged for it, and whatever the turn committed before the
  /// error (a tool call), are taken back out of the history, with the token
  /// count and the tools-prompt flag, before the error reaches the caller.
  /// An engine that refused the input for the context window
  /// ([ContextLimitException], end [TurnEnd.contextLimit]) never added it to
  /// its context; for any other failure the chat's history is the one to
  /// replay. A stop or a cancelled subscription is not a failure: what was
  /// generated is kept, as before.
  ///
  /// [takesBack] narrows which errors take the turn back (a structured turn's
  /// own format failures do not); every error ends the turn the same way.
  Stream<String> _takingBackOnError(
    EngineTurn turn, {
    bool Function(Object error)? takesBack,
  }) {
    final staged = _stagedFrom;
    _stagedFrom = null;
    _lastTurnTakenBack = false;
    _stopAskedThisTurn = false;
    final report = _report;
    // Recorded here, not where the turn is awaited: a cancelled turn, which
    // awaits nothing, reports too. An end that fails is [_endOf]'s to throw.
    turn.end?.then((end) {
      if (!report.failed && (end == TurnEnd.stopped || end == TurnEnd.closed)) {
        report.end ??= end;
      }
    }, onError: (Object _) {});
    turn.exactEnd?.then((end) {
      if (!report.failed && end != null) report.end = end;
    }, onError: (Object _) {});
    turn.metrics?.then((metrics) {
      report.metrics = metrics;
    }, onError: (Object _) {});
    late final StreamController<String> out;
    StreamSubscription<String>? source;
    (Object, StackTrace)? failure;
    var sawText = false;
    var finished = false;
    Timer? bound;

    void takeBack() {
      if (_replayUnsent) _rebuildPending = true;
      if (staged == null) return;
      _fullHistory.length = staged.full;
      _modelHistory.length = staged.model;
      _prefixes.length = staged.prefixes;
      _currentTokens = staged.tokens;
      _toolsInstructionSent = staged.toolsInstructionSent;
      // A message queued during the turn (inside a streamed `await for`)
      // staged after this point, which the lists no longer reach.
      _stagedFrom = null;
      _lastTurnTakenBack = true;
    }

    /// Whether a turn that ended without an error was a stop: the chat's own
    /// [stopGeneration], or the engine saying so (bounded, as below).
    Future<bool> wasStopped() async {
      if (_stopAskedThisTurn) return true;
      final end = turn.end;
      if (end == null) return false;
      try {
        return await end.timeout(chatTurnErrorEndTimeout) == TurnEnd.stopped;
      } on TimeoutException {
        return false;
      }
    }

    /// Ends the turn once: when the text closes, or, after an error, at the
    /// latest [chatTurnErrorEndTimeout] later, so an engine whose failed text
    /// never closes cannot hold the turn. A failed turn is taken back either
    /// way, and so is a stopped one that produced no text: nothing of it is
    /// an exchange worth keeping (llama drops it as well).
    Future<void> finish() async {
      if (finished) return;
      finished = true;
      bound?.cancel();
      final failed = failure;
      var takenBack = false;
      if (failed != null) {
        takenBack = takesBack?.call(failed.$1) ?? true;
        if (takenBack) takeBack();
        out.addError(failed.$1, failed.$2);
      } else if (!sawText && await wasStopped()) {
        takenBack = true;
        takeBack();
      }
      // The turn reached the model, and the replay with it.
      if (!takenBack) _replayUnsent = false;
      // Its done ends the consumer's subscription, and onCancel lets the
      // source go: a failed text that never closes is not held.
      await out.close();
    }

    out = StreamController<String>(
      onListen: () {
        source = turn.text.listen(
          (chunk) {
            if (chunk.isNotEmpty) sawText = true;
            out.add(chunk);
          },
          onError: (Object error, StackTrace stack) {
            if (failure != null) return;
            failure = (error, stack);
            // A reply that fails its format still ended as the engine says.
            if (error is! IncompleteStructuredOutputException &&
                error is! NonConformingStructuredOutputException) {
              report
                ..failed = true
                ..end = error is ContextLimitException
                    ? TurnEnd.contextLimit
                    : null;
            }
            bound = Timer(chatTurnErrorEndTimeout, () => unawaited(finish()));
          },
          onDone: () => unawaited(finish()),
        );
      },
      onPause: () => source?.pause(),
      onResume: () => source?.resume(),
      // The consumer's cancel before the turn ended is a stop: a failure it
      // has not seen yet is not delivered, and nothing is taken back. (Through
      // the chat's stream a cancel arrives at its next chunk, so a turn
      // cancelled before any text ends as its engine ends it.)
      onCancel: () {
        bound?.cancel();
        // Text reached the consumer: the turn, and a replay with it, went
        // out.
        if (sawText) _replayUnsent = false;
        return source?.cancel();
      },
    );
    return out.stream;
  }

  /// How [turn] ended, once its text has: null when the engine does not say,
  /// or does not say within [chatTurnErrorEndTimeout] (an engine that keeps
  /// the SPI contract completes it with the text). Waits for [turn]'s exact end
  /// and metrics as well, within the same time, so [lastTurnEnd] and
  /// [lastTurnMetrics] are set when the turn is over.
  static Future<TurnEnd?> _endOf(EngineTurn turn) async {
    final report = Future.wait([
      for (final value in [?turn.exactEnd, ?turn.metrics])
        value.then<void>((_) {}, onError: (Object _) {}),
    ]).timeout(chatTurnErrorEndTimeout, onTimeout: () => const []);
    try {
      return await turn.end?.timeout(chatTurnErrorEndTimeout);
    } on TimeoutException {
      return null;
    } finally {
      await report;
    }
  }

  /// A FunctionGemma call as the history keeps (and counts) it on every
  /// path: from its `<start_function_call>` through `<end_function_call>`,
  /// which is added when the stream ended before it. The streamed and the
  /// blocking path see the same call split differently (the prefix may
  /// stream as text, the closing tag after the call is complete).
  static String _functionGemmaCallText(String text) {
    final start = text.indexOf(functionGemmaStartCall);
    final call = start < 0 ? text : text.substring(start);
    return call.trimRight().endsWith(functionGemmaEndCall)
        ? call
        : '$call$functionGemmaEndCall';
  }

  /// What the model wrote before a call, as [Message.narration] keeps it:
  /// its thinking taken out and trimmed, null when nothing is left.
  String? _narrationOf(String text) {
    final narration = ModelThinkingFilter.removeThinkingFromText(
      text,
      modelType: modelType,
    ).trim();
    return narration.isEmpty ? null : narration;
  }

  /// A call the stream committed: [streamed] is the text shown since the
  /// last call, [callBuffer] the call as buffered. FunctionGemma's call may
  /// have started in the streamed text, so it is split as the blocking path
  /// splits a reply.
  Message _streamedCall(
    String streamed,
    String callBuffer,
    List<FunctionCallResponse> calls,
  ) {
    if (_functionGemmaText) {
      final split = _splitNarration('$streamed$callBuffer');
      return Message.toolCall(
        text: split.callText,
        calls: calls,
        narration: split.narration,
      );
    }
    // A token that holds a call tag starts the buffer with whatever stood
    // before the tag in it; that text is narration, as the blocking path
    // splits it.
    int? first;
    for (final tag in _callFormat.callStartTags) {
      final i = callBuffer.indexOf(tag);
      if (i >= 0 && (first == null || i < first)) first = i;
    }
    final at = first ?? 0;
    final before = callBuffer.substring(0, at);
    final call = callBuffer.substring(at);
    final split = (
      narration: _narrationOf('$streamed$before'),
      callText: call.trimLeft(),
    );
    return Message.toolCall(
      text: split.callText,
      calls: calls,
      narration: split.narration,
    );
  }

  /// A text-format reply that holds calls, split as the streamed path splits
  /// it: what the model wrote before its first call ([Message.narration]) and
  /// the call text from there on ([Message.text]).
  ///
  /// The first call is where the stream would have started one: the first
  /// position [_callFormat] reads as a call start whose shortest complete
  /// call parses (a start whose call does not parse is text, as the stream
  /// shows it), else the first of the format's [FunctionCallFormat.
  /// callStartTags] from which the reply parses. The call text keeps what
  /// follows the call, as the blocking path always kept the reply: the
  /// stream, which records each call as it completes, leaves text after the
  /// last call out. With no split found (no start, or an unbalanced brace or
  /// fence before the call that never completes), the whole reply stays the
  /// call text with no narration, as before 2.9.2.
  ({String? narration, String callText}) _splitNarration(String text) {
    ({String? narration, String callText}) at(int start) => (
      narration: _narrationOf(text.substring(0, start)),
      callText: text.substring(start),
    );
    if (_functionGemmaText) {
      final start = text.indexOf(functionGemmaStartCall);
      if (start < 0) return (narration: null, callText: text);
      return (
        narration: _narrationOf(text.substring(0, start)),
        callText: _functionGemmaCallText(text.substring(start)),
      );
    }
    // A tag opens a call wherever it stands; a call that starts the buffer
    // (JSON, a fence, `<tool_call>`) is looked for before the first tag, where
    // the tag-aware [isFunctionCallStart] does not see the tag.
    int? tagAt;
    for (final tag in _callFormat.callStartTags) {
      final i = text.indexOf(tag);
      if (i >= 0 && (tagAt == null || i < tagAt)) tagAt = i;
    }
    final limit = tagAt ?? text.length;
    var i = 0;
    while (i < limit) {
      // Every call start opens with one of these; skipping other positions
      // keeps the scan from copying the reply at each character.
      // A start is read from the first characters (the longest opener is
      // `<tool_code>`); a window keeps the check from copying the reply.
      if (!_callOpeners.contains(text[i]) ||
          !_callFormat.isFunctionCallStart(
            text.substring(i, math.min(limit, i + _callStartWindow)),
          )) {
        i++;
        continue;
      }
      // As the stream does, one character at a time: a complete call is
      // taken first; a buffer that is not complete and longer than
      // [maxFunctionBufferLength] is text, unless the format holds it to the
      // end. (The stream grows a token at a time, so a token that carries its
      // buffer past the limit and completes it there is a call on that path
      // alone.)
      final holds = _callFormat.holdsUntilEnd(text.substring(i));
      int? end;
      int? flushed;
      for (var j = i + 1; j <= text.length; j++) {
        // A complete call ends with one of these.
        if (_callClosers.contains(text[j - 1]) &&
            _callFormat.isFunctionCallComplete(text.substring(i, j))) {
          end = j;
          break;
        }
        if (!holds && j - i > maxFunctionBufferLength) {
          flushed = j;
          break;
        }
      }
      final call = text.substring(i, end ?? flushed ?? text.length);
      final complete =
          end != null ||
          (flushed == null && _callFormat.isFunctionCallCompleteAtEnd(call));
      if (complete && _parseCalls(call).isNotEmpty) return at(i);
      i = end ?? flushed ?? text.length;
    }
    if (tagAt != null && _parseCalls(text.substring(tagAt)).isNotEmpty) {
      return at(tagAt);
    }
    return (narration: null, callText: text);
  }

  static const _callOpeners = {'{', '`', '<', '['};
  static const _callStartWindow = 32;
  static const _callClosers = {'}', '`', '>', ']'};

  /// Records the model's text reply in the history; an empty one is not a
  /// turn worth recording (#325).
  Message? _commitText(String text) {
    if (text.isEmpty) return null;
    final chatMessage = Message(text: text, isUser: false);
    _fullHistory.add(chatMessage);
    _modelHistory.add(chatMessage);
    return chatMessage;
  }

  /// Decision H (B90): a plain turn that the session's or model's close ended
  /// under the consumer is an error, not a reply.
  static void _throwIfClosed(TurnEnd? end) {
    if (end == TurnEnd.closed) {
      throw StateError(
        'The session was closed during this turn (close(), uninstallModel, '
        'or a replaced active model); the reply is incomplete.',
      );
    }
  }

  Future<ModelResponse> _generateCoreResponse(TurnOptions? options) async {
    edgeAiLog('InferenceChat: Getting response from native model...');
    final toolChoice = options?.toolChoice ?? this.toolChoice;
    final turn = _startCoreTurn(options);
    final response = await _takingBackOnError(turn).join();
    final end = await _endOf(turn);
    final cleanedResponse = ModelThinkingFilter.cleanResponse(
      response,
      enableThinking: enableThinking,
      modelType: modelType,
      fileType: fileType,
    );

    if (end == TurnEnd.closed) {
      // Committed before the error, as the streaming path does.
      _commitText(cleanedResponse);
      _throwIfClosed(end);
    }

    // Structured calls (_structuredCalls: Gemma 4 and FunctionGemma on
    // .litertlm, and bundles whose template and parser the runtime runs): the
    // runtime already parsed the model's call tokens into structured
    // `tool_calls` JSON. Read it from session.lastRawResponse; the text is not
    // parsed for a call on this path (mirrors the streaming path below).
    if (_structuredCalls &&
        tools.isNotEmpty &&
        supportsFunctionCalls &&
        toolChoice != ToolChoice.none) {
      final raw = (session as RawSdkResponseSession).lastRawResponse;
      if (raw != null) {
        final allCalls = SdkResponseParser.extractToolCalls(raw);
        if (allCalls.isNotEmpty) {
          edgeAiLog(
            'InferenceChat: Detected ${allCalls.length} SDK-parsed tool call(s)',
          );
          // Strip Gemma 4 escape tokens (`<|"|>`) before persisting to history.
          // Keeping raw lets the SDK echo those tokens back into the next
          // prompt and the model reproduces them in later tool_calls (#248).
          // Only the call objects: text written before the call is its
          // narration, as on the streamed path (see toolCallsRawForHistory).
          final cleanRaw = toolCallsRawForHistory(raw);
          final toolCallMessage = Message.toolCall(
            text: cleanRaw,
            calls: allCalls,
            narration: _narrationOf(toolCallNarrationOf(raw)),
          );
          // Counted before it is committed: a failed count leaves no call
          // in the history waiting for an answer.
          final callTokens = await _tokensOf(toolCallMessage);
          _fullHistory.add(toolCallMessage);
          _modelHistory.add(toolCallMessage);
          _currentTokens += callTokens;
          if (allCalls.length == 1) return allCalls.first;
          return ParallelFunctionCallResponse(calls: allCalls);
        }
      }
    }

    if (cleanedResponse.isEmpty) {
      edgeAiLog(
        'InferenceChat: Raw response from native model is EMPTY after cleaning.',
      );
      return const TextResponse(''); // Return TextResponse instead of String
    }

    edgeAiLog(
      'InferenceChat: Raw response from native model:\n--- START ---\n$cleanedResponse\n--- END ---',
      level: EdgeAiLogLevel.verbose,
    );

    // Try to parse as function call if tools are available and model supports
    // function calls; not where calls come structured (read above): there the
    // text is the model's answer, even when it looks like a call.
    if (!_structuredCalls &&
        tools.isNotEmpty &&
        supportsFunctionCalls &&
        toolChoice != ToolChoice.none) {
      final allCalls = _parseCalls(cleanedResponse);
      if (allCalls.isNotEmpty) {
        edgeAiLog(
          'InferenceChat: Detected ${allCalls.length} function call(s) in sync response',
        );
        // The text before the call is its narration, as on the streamed
        // path, which sees it streamed before the call starts.
        final split = _splitNarration(cleanedResponse);
        final toolCallMessage = Message.toolCall(
          text: split.callText,
          calls: allCalls,
          narration: split.narration,
        );
        final callTokens = await _tokensOf(toolCallMessage);
        _fullHistory.add(toolCallMessage);
        _modelHistory.add(toolCallMessage);
        _currentTokens += callTokens;
        edgeAiLog(
          'InferenceChat: Added tool call to history: ${toolCallMessage.text}',
          level: EdgeAiLogLevel.verbose,
        );
        if (allCalls.length == 1) {
          return allCalls.first;
        }
        return ParallelFunctionCallResponse(calls: allCalls);
      }
    }

    // Regular text response, counted as the streamed path counts it; the
    // trim it may call for runs before the next message is sent.
    _commitText(cleanedResponse);
    _currentTokens += await session.sizeInTokens(cleanedResponse);

    // Clear model history for single-turn models (e.g., FunctionGemma)
    if (_isSingleTurnModel) {
      edgeAiLog(
        'InferenceChat: Single-turn model detected, clearing model history...',
      );
      _modelHistory.clear();
      _prefixes.clear();
      _currentTokens = 0;
      _toolsInstructionSent = false;

      // Recreate session to clear native state
      await session.close();
      session = await sessionCreator!();
      _windowChanged(ChatContextWindowChangeKind.singleTurnReset);
      edgeAiLog('InferenceChat: Model history cleared and session recreated');
    }

    return TextResponse(
      cleanedResponse,
    ); // Return TextResponse instead of String
  }

  /// Streams this turn's response token-by-token.
  ///
  /// INVARIANT (critical for every consumer): each yielded [FunctionCallResponse]
  /// / [ParallelFunctionCallResponse] has ALREADY been committed to the
  /// persistent chat history (`_fullHistory` + `_modelHistory`) at the moment it
  /// is yielded — committed *before* the yield so a tool-response feeds in AFTER
  /// it in history order. Because the call is committed on yield, any consumer
  /// that collects these calls MUST answer every one (via [addQueryChunk] with a
  /// [Message.toolResponse]) on EVERY exit path — normal completion,
  /// cancellation, a tool throwing, AND a mid-stream stream error — or the
  /// committed call is left dangling with no response and poisons the next turn
  /// on this reused chat. [generateChatResponseWithTools] is the reference
  /// implementation that balances all four paths; new consumers should prefer it
  /// over re-driving this stream directly.
  ///
  /// In a plain chat, fails with [StateError] when the turn's text completes and
  /// the session's [InferenceModelSession.startTurn] reports [TurnEnd.closed].
  /// Any partial text is committed to [fullHistory] first. If the text itself
  /// fails, the failed-turn take-back rule below applies. An engine whose
  /// [EngineTurn.end] is null cannot expose the close distinction to core;
  /// structured chats report it as [IncompleteStructuredOutputException] as
  /// described below. A failure to count the reply's tokens or to rebuild the
  /// session after a full context is the stream's error too, after the reply has
  /// been committed to [fullHistory]. A tool call whose count fails is not
  /// committed; the staged message stays.
  ///
  /// A turn the engine fails commits nothing: the messages staged for it, and
  /// any tool call it had committed, are taken back out of [fullHistory]
  /// before the error reaches the caller (for an input too long for the
  /// context window the error is a [ContextLimitException]). A stop is not a
  /// failure and keeps what was generated; a turn stopped before any text is
  /// taken back as well. When the turn taken back was the first after the
  /// chat replayed its history into a new session (a trim,
  /// `clearHistory(replayHistory:)`), the replay went out with it on engines
  /// that stage what they are given until a turn sends it (LiteRT-LM, ONNX,
  /// built-in AI), so the next [addQueryChunk],
  /// [generateChatResponse] or [generateChatResponseAsync] first replays the
  /// history into a new session. A rebuild that fails is
  /// that call's error and every later call's, until [clearHistory]; a
  /// closed chat does not rebuild. A history the engine cannot hold
  /// although the chat's count says it fits is refused again on every
  /// turn, until [clearHistory] replays a shorter one. Turns an engine runs
  /// through [ChatTurnHooks.responses] keep their own history.
  ///
  /// In a chat with a [responseFormat] the stream yields the reply's text,
  /// and a reply that fails the format's check is committed to
  /// [fullHistory], then the stream's error: a [StructuredOutputException].
  /// Such a turn always runs core's path; [ChatTurnHooks.responses] is not
  /// called for it. Cancelling the subscription stops the generation.
  ///
  /// [toolChoice] and [allowedTools] (names of this chat's tools) replace the
  /// chat's for this turn; null = the chat's choice, all its tools. To force
  /// one tool, pass [ToolChoice.required] and its name. [ArgumentError] for
  /// either on a chat without tools or with `supportsFunctionCalls: false`, for
  /// an empty or unknown [allowedTools], and for [allowedTools] with
  /// [ToolChoice.none]; [UnsupportedError] from an engine that cannot apply
  /// them, and for a choice among tools the model was not told of. The queued
  /// message stays queued.
  ///
  /// Core implements this once for every engine (`@nonVirtual`); an engine
  /// changes a chat's turns through [ChatTurnHooks].
  @nonVirtual
  Stream<ModelResponse> generateChatResponseAsync({
    ToolChoice? toolChoice,
    Set<String>? allowedTools,
  }) {
    final TurnOptions? options;
    try {
      options = _turnOptions(toolChoice, allowedTools);
    } catch (error, stack) {
      return Stream.error(error, stack);
    }
    // A rebuild that failed earlier is this turn's error, not the closed
    // session's.
    if (_failedRebuild case (:final error, :final stack)) {
      return Stream.error(error, stack);
    }
    // Before the hooks choose the turn: a hooked turn runs on the session.
    if ((_rebuildPending || _trimDeferred) && !_closed) {
      return () async* {
        _turnRuns();
        try {
          await _runDeferredTrim();
          yield* generateChatResponseAsync(
            toolChoice: options?.toolChoice,
            allowedTools: options?.allowedTools,
          );
        } finally {
          _runningTurns--;
        }
      }();
    }
    _lastTurnTakenBack = false;
    // Without a session yet, core's stream fails when it is listened to, as
    // it always has.
    final current = _sessionIfAny;
    if (current != null && responseFormatOf(current) != null) {
      return _streamingTurn(() => _streamStructuredResponse(options));
    }
    final hooked = current == null ? null : _hookedTurn(current, options);
    return hooked ?? _streamingTurn(() => _streamCoreResponse(options));
  }

  /// One turn of a chat with a [responseFormat], over core's structured
  /// session: text only, no thinking filter and no tool parsing (both are
  /// refused with a format).
  ///
  /// A reply that failed the format's check (incomplete or non-conforming)
  /// is committed and counted before that failure is thrown, as a plain
  /// turn's reply is before a close's; a reply cut by a close is not counted
  /// (the session is gone). A failed count after such a reply is printed,
  /// never thrown over the format's failure; a failed session rebuild is kept
  /// and thrown by the next turn ([addQueryChunk], [generateChatResponse],
  /// [generateChatResponseAsync]) before the closed session is touched, until
  /// [clearHistory] gets the chat a new session. Any other error — the
  /// engine's own, a `ResponseFormatUnsupportedException` from an engine that
  /// refuses the schema at the first send among them — reaches the caller
  /// unchanged, and the turn is taken back as a plain turn the engine fails
  /// is: the messages staged for it leave the history. So is a turn stopped
  /// before any text (its failure is still the incomplete reply), as a plain
  /// turn stopped before any text is.
  Stream<ModelResponse> _streamStructuredResponse(TurnOptions? options) async* {
    _throwIfRebuildFailed();
    // The same take-back and the same bounded wait after an error as a
    // plain turn; the format's own failures are not the engine failing.
    final turn = startEngineTurn(session, options);
    final text = _takingBackOnError(
      turn,
      takesBack: (error) => switch (error) {
        IncompleteStructuredOutputException(
          end: TurnEnd.stopped,
          partialText: '',
        ) =>
          true,
        IncompleteStructuredOutputException() ||
        NonConformingStructuredOutputException() => false,
        _ => true,
      },
    );
    final buffer = StringBuffer();
    StructuredOutputException? failure;
    StackTrace? failureStack;
    try {
      await for (final chunk in text) {
        buffer.write(chunk);
        yield TextResponse(chunk);
      }
    } on IncompleteStructuredOutputException catch (error, stack) {
      failure = error;
      failureStack = stack;
    } on NonConformingStructuredOutputException catch (error, stack) {
      failure = error;
      failureStack = stack;
    }
    await _endOf(turn);
    final response = buffer.toString();
    // A turn stopped before any text was taken back: nothing to keep.
    if (failure != null && _lastTurnTakenBack) {
      Error.throwWithStackTrace(failure, failureStack!);
    }
    final committed = [?_commitText(response)];
    if (failure == null) {
      await _accountReply(committed, emittedFunctionCall: false);
      return;
    }
    if (failure case IncompleteStructuredOutputException(end: TurnEnd.closed)) {
      Error.throwWithStackTrace(failure, failureStack!);
    }
    try {
      await _accountReply(
        committed,
        emittedFunctionCall: false,
        throwRebuildFailure: false,
      );
    } catch (countError) {
      // The format's failure is what the caller acts on; a release build is
      // where this shows, and edgeAiLog is silent there.
      // ignore: avoid_print
      print(
        '[flutter_edge_ai] WARNING: after a structured reply that failed its '
        'check, counting its tokens failed too ($countError).',
      );
    }
    Error.throwWithStackTrace(failure, failureStack!);
  }

  /// A session rebuild that failed after a reply or in the trim before a
  /// message is sent.
  /// The chat still holds the session it closed, so every later turn throws
  /// this instead of a misleading "session is closed", until [clearHistory]
  /// gets the chat a new session.
  ({Object error, StackTrace stack})? _failedRebuild;

  /// Whether a streamed turn is running: messages queued meanwhile defer
  /// their trim ([_trimDeferred]) to the next turn.
  bool _streaming = false;

  /// A trim that a message queued during a streamed turn put off.
  bool _trimDeferred = false;

  /// One streamed turn, [body], run after any trim a message queued during
  /// the previous stream put off, and marked as running until it ends (by
  /// completing, failing or being cancelled).
  Stream<ModelResponse> _streamingTurn(
    Stream<ModelResponse> Function() body,
  ) async* {
    _turnRuns();
    try {
      await _runDeferredTrim();
      _streaming = true;
      yield* body();
    } finally {
      _streaming = false;
      _runningTurns--;
    }
  }

  /// The trim a message queued during a streamed turn put off (the stream
  /// has ended, so the messages queued since, a tool response with its call
  /// among them, are kept and replayed together), then the rebuild a
  /// taken-back turn left, unless the trim rebuilt the session.
  Future<void> _runDeferredTrim() async {
    if (_trimDeferred) {
      // Cleared only once the trim ran: a count that throws leaves it for
      // the retry, which must not send the queued messages over the limit.
      await _trimBeforeTurn(null, incoming: 0);
      _trimDeferred = false;
    }
    await _rebuildAfterTakeBack();
  }

  void _throwIfRebuildFailed() {
    if (_failedRebuild case (:final error, :final stack)) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  Stream<ModelResponse> _streamCoreResponse(TurnOptions? options) async* {
    final toolChoice = options?.toolChoice ?? this.toolChoice;
    edgeAiLog('InferenceChat: Starting async stream generation');
    final buffer = StringBuffer();

    // The text this turn commits to the model's history, counted at its end
    // (a tool call is counted when it is committed).
    final committed = <Message>[];

    // Smart function handling mode - continuous scanning for JSON patterns
    String funcBuffer = '';

    // Where in [buffer] the text of the next call's narration starts: after
    // the text streamed before the last call committed.
    var narrationFrom = 0;

    edgeAiLog('InferenceChat: Starting to iterate over native tokens...');

    // Track if we emitted a function call (to record correct history and skip session clearing)
    bool emittedFunctionCall = false;

    // SDK-passthrough tool-call suppression (Gemma 4 and FunctionGemma on
    // .litertlm; keyed off the format, not the model — see _callFormat). The
    // C++ runtime streams a tool-call turn as the raw
    // `{"role":"assistant","tool_calls":[...]}` JSON (one or more concatenated
    // objects) AND exposes it via lastRawResponse. The passthrough format reports
    // "no function call in text", so the funcBuffer below never suppresses those
    // tokens — without this they leak into the text channel (agent
    // TextChunkEvent / voice synthesis). We classify the turn on its first
    // non-whitespace char: a '{' means a tool-call JSON turn, which we swallow
    // (the structured call is surfaced from lastRawResponse at end-of-stream);
    // anything else is plain text and streams normally. This first-char probe
    // only ever runs for the passthrough format (see below) — it never
    // misfires on another format's JSON-ish output, nor on a JSON answer of a
    // bundle whose tools the runtime runs ([runtimeInjectsToolDeclarations]
    // on a [RawSdkResponseSession]), whose calls come as call chunks only.
    // A turn may also be prose and then a call: Gemma 4 often
    // writes a sentence before it calls a tool. The call then arrives as a
    // chunk of its own, a `tool_calls` object with no content
    // (isSdkToolCallChunk), which is taken out of the stream before the
    // thinking filter; the prose streams, and the call is surfaced at
    // end-of-stream like any other. Such a chunk is kept, and surfaced as text
    // if no call can be read from it. Without this guard (calls not handled)
    // such a chunk stays in the text as JSON. The prose written before a call
    // is recorded as the call's Message.narration, not in its text (see
    // toolCallsRawForHistory and toolCallNarrationOf).
    final bool sdkPassthrough =
        _structuredCalls &&
        tools.isNotEmpty &&
        supportsFunctionCalls &&
        toolChoice != ToolChoice.none;
    bool sdkClassified = false; // has this turn been classified yet?
    bool sdkSwallow = false; // swallowing a tool-call JSON stream?
    String sdkProbe = ''; // pre-classification token accumulator
    final sdkSwallowed =
        StringBuffer(); // swallowed JSON (fallback if unparsed)
    bool sdkCallChunkTaken = false; // a call chunk left out of the text?

    // A call chunk (isSdkToolCallChunk) is taken out of the text here, on the
    // session's own chunks: the thinking filter below may hold back the end of
    // a prose chunk and join it to the next one. It is kept in sdkSwallowed, so
    // a call that cannot be read at end-of-stream still reaches the caller.
    final turn = _startCoreTurn(options);
    final originalStream = _takingBackOnError(turn)
        .where((token) {
          if (!sdkPassthrough || !isSdkToolCallChunk(token)) return true;
          sdkSwallowed.write(token);
          sdkCallChunkTaken = true;
          return false;
        })
        .map((token) => TextResponse(token));

    // Split reasoning out of the stream for every model: a bundle that
    // declares a thought channel streams its reasoning there whatever the
    // family, and a model may think even when thinking is off (a
    // thinking-only model, or a template that ignores enable_thinking).
    final Stream<ModelResponse> filteredStream =
        ModelThinkingFilter.filterThinkingStream(
          originalStream,
          modelType: modelType,
        );

    // If user didn't request thinking, discard ThinkingResponse events
    final Stream<ModelResponse> thinkingHandledStream = enableThinking
        ? filteredStream
        : _hideThinking(filteredStream);

    await for (final response in thinkingHandledStream) {
      if (response is TextResponse) {
        final token = response.token;
        if (kDebugMode) {
          edgeAiLog(
            'InferenceChat: Received filtered token: "$token"',
            level: EdgeAiLogLevel.verbose,
          );
        }

        // Structured-call classification (see `sdkPassthrough` above).
        // Runs before the generic funcBuffer scanning, which is a no-op for the
        // passthrough format anyway (it never detects a call in the text stream).
        if (sdkPassthrough) {
          if (sdkSwallow) {
            // Inside a tool-call JSON stream — swallow every token.
            sdkSwallowed.write(token);
            continue;
          }
          // The first-char probe is the passthrough format's alone: Gemma 4
          // and FunctionGemma write a call as JSON text. On a bundle whose
          // template and parser the runtime runs (Qwen, LFM2), a call only
          // ever arrives as a call chunk, taken out above, and a reply that
          // starts with '{' is an answer.
          if (!sdkClassified && _sdkPassthrough) {
            sdkProbe += token;
            final trimmed = sdkProbe.trimLeft();
            if (trimmed.isEmpty) continue; // whitespace only — keep probing
            sdkClassified = true;
            if (trimmed.startsWith('{')) {
              // Tool-call JSON turn — swallow this and all following tokens.
              sdkSwallow = true;
              sdkSwallowed.write(sdkProbe);
              continue;
            }
            // Plain-text turn — emit the probed prefix, then stream the rest.
            yield TextResponse(sdkProbe);
            buffer.write(sdkProbe);
            continue;
          }
          // Already classified as plain text — stream token-by-token.
          yield response;
          buffer.write(token);
          continue;
        }

        // Track if this token should be added to buffer (default true)
        bool shouldAddToBuffer = true;

        // Continuous scanning for function calls in text - for models like DeepSeek
        if (tools.isNotEmpty &&
            supportsFunctionCalls &&
            toolChoice != ToolChoice.none) {
          // Check if we're currently buffering potential JSON
          if (funcBuffer.isNotEmpty) {
            // We're already buffering - add token and check for completion
            funcBuffer += token;
            if (kDebugMode) {
              edgeAiLog(
                'InferenceChat: Buffering token: "$token", total: ${funcBuffer.length} chars',
                level: EdgeAiLogLevel.verbose,
              );
            }

            // Check if we now have a complete JSON
            if (_callFormat.isFunctionCallComplete(funcBuffer)) {
              // First try to extract message from any JSON with message field
              final message = _jsonMessageField(funcBuffer);
              if (message != null) {
                if (kDebugMode) {
                  edgeAiLog(
                    'InferenceChat: Extracted message from JSON: "$message"',
                    level: EdgeAiLogLevel.verbose,
                  );
                }
                yield TextResponse(message);
                // The reply is the message, not its JSON: that is what the
                // history keeps.
                buffer.write(message);
                funcBuffer = '';
                shouldAddToBuffer = false; // Don't add JSON tokens to buffer
                continue;
              }

              // If no message field found, try parsing as function call(s)
              final allCalls = _parseCalls(funcBuffer);
              if (allCalls.isNotEmpty) {
                edgeAiLog(
                  'InferenceChat: Found ${allCalls.length} function call(s) in complete buffer!',
                );
                emittedFunctionCall = true;
                // Add function call to history IMMEDIATELY (before yielding)
                // so tool response from caller comes AFTER in history order.
                // The text streamed since the last call is its narration.
                final toolCallMessage = _streamedCall(
                  buffer.toString().substring(narrationFrom),
                  funcBuffer,
                  allCalls,
                );
                narrationFrom = buffer.length;
                // Counted at its commit, before the yield, as the blocking path
                // counts it: a consumer may stop at the call (`.first`, a
                // `break`), and the stream then ends here.
                final callTokens = await _tokensOf(toolCallMessage);
                _fullHistory.add(toolCallMessage);
                _modelHistory.add(toolCallMessage);
                _currentTokens += callTokens;
                edgeAiLog(
                  'InferenceChat: Added function call to history before yielding',
                );
                if (allCalls.length == 1) {
                  yield allCalls.first;
                } else {
                  yield ParallelFunctionCallResponse(calls: allCalls);
                }
                funcBuffer = '';
                shouldAddToBuffer = false;
                continue;
              } else {
                // Not a valid function call - emit as text and clear buffer
                edgeAiLog('InferenceChat: Invalid JSON, emitting as text');
                yield TextResponse(funcBuffer);
                // Shown as text, so the history keeps it as text.
                buffer.write(funcBuffer);
                funcBuffer = '';
                shouldAddToBuffer = false;
                continue;
              }
            }

            // If buffer gets too long without completing, flush as text,
            // unless the format decides this call only at its end.
            if (funcBuffer.length > maxFunctionBufferLength &&
                !_callFormat.holdsUntilEnd(funcBuffer)) {
              edgeAiLog(
                'InferenceChat: Buffer too long without completion, flushing as text',
              );
              yield TextResponse(funcBuffer);
              buffer.write(funcBuffer);
              funcBuffer = '';
              shouldAddToBuffer = false;
              continue;
            }

            // Still buffering, don't emit yet
            shouldAddToBuffer = false;
          } else {
            // Not currently buffering - check if this token starts a function call
            if (_callFormat.isFunctionCallStart(token)) {
              if (kDebugMode) {
                edgeAiLog(
                  'InferenceChat: Found potential function call start in token: "$token"',
                  level: EdgeAiLogLevel.verbose,
                );
              }
              funcBuffer = token;
              shouldAddToBuffer = false; // Don't add to main buffer while we determine if it's JSON
            } else if (_functionGemmaText &&
                token.trim() == functionGemmaEndCall) {
              // The call's closing brace already completed the buffer, so this
              // trailing tag belongs to no call. It is markup, not text —
              // emitting it would show `<end_function_call>` to the user and
              // write it into chat history.
              shouldAddToBuffer = false;
            } else {
              // Normal text token - emit immediately
              if (kDebugMode) {
                edgeAiLog(
                  'InferenceChat: Emitting text token: "$token"',
                  level: EdgeAiLogLevel.verbose,
                );
              }
              yield response;
              shouldAddToBuffer = true; // Add to main buffer for history
            }
          }
        } else {
          // No function processing happening - emit token directly
          if (kDebugMode) {
            edgeAiLog(
              'InferenceChat: No function processing, emitting token as text: "$token"',
              level: EdgeAiLogLevel.verbose,
            );
          }
          yield response;
          shouldAddToBuffer = true; // Add to main buffer for history
        }

        // Add token to buffer only if it should be included in final message
        if (shouldAddToBuffer) {
          buffer.write(token);
        }
      } else {
        // For non-TextResponse (like ThinkingResponse), pass through
        yield response;
      }
    }

    edgeAiLog('InferenceChat: Native token stream ended');
    final end = await _endOf(turn);

    // The stream ended before we classified this Gemma 4 turn (e.g. a
    // whitespace-only reply) — the probed tokens are plain text, flush them.
    if (sdkPassthrough && !sdkClassified && sdkProbe.isNotEmpty) {
      yield TextResponse(sdkProbe);
      buffer.write(sdkProbe);
    }

    // Grows by a call buffer shown as text at the end of the stream.
    var response = buffer.toString();
    edgeAiLog(
      'InferenceChat: Complete response accumulated: "$response"',
      level: EdgeAiLogLevel.verbose,
    );

    // SDK-passthrough path (same guard that swallowed the tool-call JSON above):
    // the structured tool calls live in `lastRawResponse`. Surface them here as
    // the final ModelResponse(s).
    if (sdkPassthrough) {
      final raw = (session as RawSdkResponseSession).lastRawResponse;
      if (raw != null) {
        final allCalls = SdkResponseParser.extractToolCalls(raw);
        if (allCalls.isNotEmpty) {
          edgeAiLog(
            'InferenceChat: ${allCalls.length} SDK-parsed tool call(s) at end of stream',
          );
          emittedFunctionCall = true;
          // Record the tool-call in history BEFORE yielding (mirrors the sync
          // SDK path at ~L193 and the JSON paths) — otherwise the caller's
          // tool-response has no matching call and is left orphaned, which
          // corrupts the replayed history when the Gemma 4 session rotates.
          // Strip the Gemma 4 escape tokens first, same as the sync path (#248),
          // and keep only the call objects: prose streamed before the call is
          // its narration (see toolCallsRawForHistory).
          final cleanRaw = toolCallsRawForHistory(raw);
          final toolCallMessage = Message.toolCall(
            text: cleanRaw,
            calls: allCalls,
            narration: _narrationOf(toolCallNarrationOf(raw)),
          );
          // Counted at its commit, before the yield, as the blocking path
          // counts it: a consumer may stop at the call (`.first`, a
          // `break`), and the stream then ends here.
          final callTokens = await _tokensOf(toolCallMessage);
          _fullHistory.add(toolCallMessage);
          _modelHistory.add(toolCallMessage);
          _currentTokens += callTokens;
          if (allCalls.length == 1) {
            yield allCalls.first;
          } else {
            yield ParallelFunctionCallResponse(calls: allCalls);
          }
        }
      }
    }

    // Safety net: we suppressed a `{`-leading SDK-passthrough stream, or took
    // a call chunk out of the text, as a tool call, but lastRawResponse yielded
    // no parseable call (or there is none). Don't silently drop
    // the model's output — surface the swallowed text (as it leaked pre-fix). It
    // is deliberately NOT re-recorded to history: this only fires on a degenerate
    // turn (a `{`-leading passthrough turn with no extractable tool_calls), where
    // re-appending the JSON-shaped blob as an assistant turn would pollute the
    // model's next-turn context more than omitting it.
    if ((sdkSwallow || sdkCallChunkTaken) &&
        !emittedFunctionCall &&
        sdkSwallowed.isNotEmpty) {
      edgeAiLog(
        'InferenceChat: SDK tool-call stream suppressed but no call parsed — '
        'surfacing raw text (fallback)',
      );
      yield TextResponse(sdkSwallowed.toString());
    }

    // Handle end of stream - process any remaining buffer
    if (funcBuffer.isNotEmpty) {
      edgeAiLog(
        'InferenceChat: Processing remaining buffer at end of stream: ${funcBuffer.length} chars',
      );

      // For FunctionGemma, the function call spans response + funcBuffer
      // (e.g., response="<start_function_call>call:fn", funcBuffer="{params}")
      // For JSON models, funcBuffer contains the complete JSON
      final contentToCheck = _functionGemmaText
          ? response + funcBuffer
          : funcBuffer;

      // First try to extract message from JSON if it has message field. The
      // stream has ended: the buffer is all the call there will be.
      if (_callFormat.isFunctionCallCompleteAtEnd(contentToCheck)) {
        // For JSON parsing, use funcBuffer (the actual JSON part)
        // For FunctionGemma parsing, use contentToCheck (full function call)
        final message = _functionGemmaText
            ? null
            : _jsonMessageField(funcBuffer);
        if (message != null) {
          edgeAiLog(
            'InferenceChat: Extracted message from end-of-stream JSON: "$message"',
            level: EdgeAiLogLevel.verbose,
          );
          yield TextResponse(message);
          committed.addAll([?_commitText(message)]);
          _throwIfClosed(end);
          await _accountReply(
            committed,
            emittedFunctionCall: emittedFunctionCall,
          );
          return;
        }
        // _parseCalls turns a call that does not parse into none, as on every
        // other path; the count and the commit are not guarded, so a failed
        // count fails the turn instead of passing the call off as text.
        final allCalls = _parseCalls(contentToCheck);
        if (allCalls.isNotEmpty) {
          edgeAiLog(
            'InferenceChat: ${allCalls.length} function call(s) found at end of stream',
          );
          // Add function call to history IMMEDIATELY (before yielding)
          final toolCallMessage = _streamedCall(
            response.substring(narrationFrom),
            funcBuffer,
            allCalls,
          );
          // Counted at its commit, before the yield, as the blocking path
          // counts it: a consumer may stop at the call (`.first`, a
          // `break`), and the stream then ends here.
          final callTokens = await _tokensOf(toolCallMessage);
          emittedFunctionCall = true;
          _fullHistory.add(toolCallMessage);
          _modelHistory.add(toolCallMessage);
          _currentTokens += callTokens;
          edgeAiLog(
            'InferenceChat: Added function call to history at end of stream',
          );
          if (allCalls.length == 1) {
            yield allCalls.first;
          } else {
            yield ParallelFunctionCallResponse(calls: allCalls);
          }
        } else {
          yield TextResponse(funcBuffer);
          response += funcBuffer;
        }
      } else {
        edgeAiLog(
          'InferenceChat: No complete JSON at end of stream, emitting remaining as text',
        );
        yield TextResponse(funcBuffer);
        response += funcBuffer;
      }
    }

    // The reply is committed before anything below can throw (B80, B90), so
    // the history keeps what the consumer was shown. For function calls it is
    // already there (added when yielded); an EMPTY text reply is skipped: a
    // stream stopped before any text token ends with response == '', and
    // that empty assistant turn would make later short replies come back
    // empty (#325).
    if (!emittedFunctionCall) committed.addAll([?_commitText(response)]);
    _throwIfClosed(end);

    await _accountReply(committed, emittedFunctionCall: emittedFunctionCall);

    edgeAiLog(
      'InferenceChat: generateChatResponseAsync completed successfully',
    );
  }

  /// After a committed reply: counts the text it [committed] to the model's
  /// history (a tool call is counted when it is committed), rebuilds the
  /// session when the context is nearly full, and
  /// starts a single-turn model's next turn on a fresh session. After a tool
  /// call nothing is rebuilt: the trim waits until its response is queued,
  /// so the two stay in one session, as on the blocking path.
  ///
  /// A failed rebuild is kept in [_failedRebuild], so every later call
  /// throws it until [clearHistory], and is thrown here too unless
  /// [throwRebuildFailure] is false. A failed count is thrown either way.
  Future<void> _accountReply(
    Iterable<Message> committed, {
    required bool emittedFunctionCall,
    bool throwRebuildFailure = true,
  }) async {
    /// Whether [step] rebuilt the session; a failure is recorded, and
    /// thrown unless [throwRebuildFailure] is false.
    Future<bool> rebuild(Future<void> Function() step) async {
      try {
        await step();
        return true;
      } catch (error, stack) {
        _failedRebuild = (error: error, stack: stack);
        if (throwRebuildFailure) rethrow;
        return false;
      }
    }

    edgeAiLog('InferenceChat: Calculating response tokens...');
    for (final message in committed) {
      _currentTokens += await _tokensOf(message);
    }
    edgeAiLog('InferenceChat: Current total tokens: $_currentTokens');
    final used = _hooks.tokenCount(_engine(session)) ?? _currentTokens;
    if (!emittedFunctionCall && used >= (maxTokens - tokenBuffer)) {
      edgeAiLog('InferenceChat: Token limit reached, recreating session...');
      // A recorded failure fails every later call: no second session.
      var dropped = 0;
      if (!await rebuild(
        () async => dropped = await _recreateSessionWithReducedChunks(),
      )) {
        return;
      }
      if (dropped > 0) _windowChanged(ChatContextWindowChangeKind.trimmed);
      edgeAiLog('InferenceChat: Session recreated successfully');
    }

    // Clear model history for single-turn models (e.g., FunctionGemma)
    // BUT only if this was NOT a function call - we need context for tool response
    if (_isSingleTurnModel && !emittedFunctionCall) {
      edgeAiLog(
        'InferenceChat: Single-turn model detected (text response), clearing model history...',
      );
      _modelHistory.clear();
      _prefixes.clear();
      _currentTokens = 0;
      _toolsInstructionSent = false;

      // Recreate session to clear native state
      final reset = await rebuild(() async {
        await session.close();
        session = await sessionCreator!();
      });
      if (reset) _windowChanged(ChatContextWindowChangeKind.singleTurnReset);
      edgeAiLog('InferenceChat: Model history cleared and session recreated');
    } else if (_isSingleTurnModel && emittedFunctionCall) {
      edgeAiLog(
        'InferenceChat: Single-turn model with function call - keeping history for tool response',
      );
    }
  }

  /// Drive flutter_edge_ai's function-calling loop to completion. Stream this
  /// turn's text/thinking tokens; whenever the model calls a tool, run
  /// [onToolCall] and feed its result back as a tool-response message, then
  /// continue — until a turn has no calls (the model's final answer) or
  /// [maxToolTurns] / [isCancelled] stops it.
  ///
  /// PRECONDITION: the user message must already be staged (call [addQueryChunk]
  /// first), same as [generateChatResponseAsync]. [onToolCall] returns the
  /// `{...}` response map fed back via [Message.toolResponse]. Tool *execution*
  /// is the caller's (tools are app actions); core only parses the call and
  /// drives the loop. [onMaxToolTurns], when supplied, is invoked once if the
  /// loop exhausts [maxToolTurns] without a call-free answer — so a consumer
  /// driving this loop can surface its own terminal signal (e.g. AgentLoop's
  /// MaxIterationsEvent).
  ///
  /// [toolChoice] and [allowedTools], as on [generateChatResponse], apply to
  /// the first round only.
  ///
  /// Errors: an exception from [onToolCall], or a result [jsonEncode] cannot
  /// write, is answered to the model (the call's siblings in that turn as not
  /// run) and then rethrown on the stream; so is an error from the generation
  /// itself, after its committed calls are answered. A balancing answer the
  /// session rejects is printed, never thrown over the original error.
  Stream<ModelResponse> generateChatResponseWithTools({
    required FutureOr<Map<String, dynamic>> Function(FunctionCallResponse call)
    onToolCall,
    int maxToolTurns = 8,
    bool Function()? isCancelled,
    void Function()? onMaxToolTurns,
    ToolChoice? toolChoice,
    Set<String>? allowedTools,
  }) async* {
    if (maxToolTurns < 1) {
      // A cap below 1 would exit before any generation — the already-staged
      // user turn would get NO response and the stream would close empty (a
      // silent no-op). Fail loud (asserts are stripped in release).
      throw RangeError.range(maxToolTurns, 1, null, 'maxToolTurns');
    }
    for (var turn = 0; turn < maxToolTurns; turn++) {
      if (isCancelled?.call() ?? false) return;
      final pending = <FunctionCallResponse>[];
      try {
        await for (final r in generateChatResponseAsync(
          toolChoice: turn == 0 ? toolChoice : null,
          allowedTools: turn == 0 ? allowedTools : null,
        )) {
          // Exhaustive over the sealed ModelResponse: a future subtype fails to
          // compile here instead of silently passing through as text.
          switch (r) {
            case FunctionCallResponse():
              pending.add(r);
            case ParallelFunctionCallResponse(:final calls):
              pending.addAll(calls);
            case TextResponse() || ThinkingResponse():
              yield r; // pass through to the caller's text/thinking stream
          }
        }
      } catch (_) {
        // generateChatResponseAsync commits each tool-call to the persistent
        // history the moment it yields it (see the callsites above). A mid-stream
        // decode error rethrows past the balancing below, leaving a committed
        // call with no tool-response — it dangles and poisons the next turn on
        // this reused chat. Answer the collected calls first, then rethrow the
        // ORIGINAL error (the failure still surfaces to the caller — never
        // hidden).
        // A turn the engine failed was taken back, its calls with it: there
        // is nothing committed to answer.
        if (_lastTurnTakenBack) rethrow;
        if (pending.isNotEmpty) {
          edgeAiLog(
            'InferenceChat.generateChatResponseWithTools: generation stream '
            'errored mid-turn; balancing ${pending.length} committed '
            'tool-call(s) before rethrowing.',
          );
        }
        try {
          await _answerToolCalls(pending, const {
            'status': 'failed',
            'error': 'generation stream errored before this tool call ran',
          });
        } catch (balanceError) {
          // The already-errored session rejected the balancing feed too. Do NOT
          // let that mask the original failure — log loudly and still rethrow the
          // original below. The caller's safe recovery is to recreate the session
          // / clearHistory(replayHistory:), which the Dart-side history makes
          // correct once the session is usable again.
          _logUnbalanced('a stream error', balanceError);
        }
        rethrow;
      }
      if (pending.isEmpty) return; // model's final (call-free) answer

      // generateChatResponseAsync already committed the assistant tool-call(s)
      // to history; EVERY committed call must get a matching tool-response or
      // the (persistent, reused-across-turns) chat is left with a dangling
      // call that poisons the next turn (the model re-issues it or replies
      // empty). So both abnormal exits below balance the history first.
      if (isCancelled?.call() ?? false) {
        // Barge-in after generation, before execution: don't run the tools,
        // but still answer the committed call(s) with a cancelled marker.
        await _answerToolCalls(pending, const {'status': 'cancelled'});
        return;
      }
      for (var i = 0; i < pending.length; i++) {
        if (isCancelled?.call() ?? false) {
          // Barge-in landed mid-turn (between individual tool calls). Don't run
          // the remaining tools' side effects — mirrors AgentLoop's between-call
          // check (agent_loop.dart) — but answer every not-yet-run call (i..end)
          // with a cancelled marker so no committed call is left dangling, then
          // stop. On the voice detach path the per-turn token stays cancelled
          // forever, so a still-running DETACHED loop bails here at the next
          // tool boundary instead of executing the rest of this turn's tools.
          await _answerToolCalls(pending.sublist(i), const {
            'status': 'cancelled',
          });
          return;
        }
        final call = pending[i];
        Map<String, dynamic>? response;
        final Message reply;
        try {
          response = await onToolCall(call);
          // Built inside the try: a result jsonEncode cannot write (a
          // DateTime, say) fails the call like a throwing tool, instead of
          // leaving it committed with no response.
          reply = Message.toolResponse(
            toolName: call.name,
            response: response,
            toolCallId: call.id,
          );
        } catch (e) {
          // The app's tool threw, or its result could not be encoded. Answer
          // the call (and any siblings in this turn not yet run) so the
          // committed call isn't left dangling, then rethrow so the caller
          // sees the failure. A tool that returned has run: saying so keeps
          // the model from running it again.
          try {
            await _answerToolCalls(
              [call],
              response == null
                  ? {'error': '$e'}
                  : const {
                      'status': 'ran',
                      'error': 'the result could not be encoded as JSON',
                    },
            );
          } catch (balanceError) {
            _logUnbalanced('a tool failure', balanceError);
          }
          try {
            await _answerToolCalls(pending.sublist(i + 1), const {
              'status': 'not run — an earlier tool call in this turn failed',
            });
          } catch (balanceError) {
            _logUnbalanced('a tool failure', balanceError);
          }
          // The tool's error, not a balancing one: that is what the caller
          // has to act on.
          rethrow;
        }
        await addQueryChunk(reply);
      }
    }
    // Exhausted maxToolTurns with calls still pending: each turn's calls WERE
    // answered, but no final call-free generation ran, so the reply may be
    // empty/truncated. Log it (and notify [onMaxToolTurns], so a consumer that
    // drives this loop can surface its own terminal — e.g. AgentLoop's
    // MaxIterationsEvent) — silent truncation would violate the
    // no-masking-failure rule.
    onMaxToolTurns?.call();
    edgeAiLog(
      'InferenceChat.generateChatResponseWithTools: hit maxToolTurns '
      '($maxToolTurns) with tool calls still pending; stopping. The reply may '
      'be empty or truncated — the model never produced a call-free answer.',
    );
  }

  /// Feeds a fixed [response] as the tool-response for each of [calls]. Used to
  /// balance history when a turn is cancelled or a tool throws mid-turn, so a
  /// committed tool-call is never left without a matching response. Every call
  /// is tried even when one feed fails; the first failure is rethrown after.
  Future<void> _answerToolCalls(
    List<FunctionCallResponse> calls,
    Map<String, dynamic> response,
  ) async {
    (Object, StackTrace)? firstFailure;
    for (final call in calls) {
      try {
        await addQueryChunk(
          Message.toolResponse(
            toolName: call.name,
            response: response,
            toolCallId: call.id,
          ),
        );
      } catch (e, stack) {
        firstFailure ??= (e, stack);
      }
    }
    if (firstFailure case (final error, final stack)) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Printed, not thrown: a failed balancing feed must not replace the error
  /// that made the loop balance in the first place ([cause]). A release build
  /// is where the next turn goes wrong, and edgeAiLog is silent there.
  void _logUnbalanced(String cause, Object balanceError) {
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: InferenceChat.generateChatResponseWithTools '
      'could not answer a committed tool call after $cause ($balanceError); '
      'the persistent chat history may be left unbalanced. Recover by '
      'recreating the session.',
    );
  }

  /// The `message` of a `{"message": "..."}` reply, which is text rather than
  /// a call, or `null` when [buffer] is not one. A decode error says only that
  /// [buffer] is not bare JSON: a tagged or fenced call is not, and it must
  /// still reach the call parser.
  static String? _jsonMessageField(String buffer) {
    final Object? json;
    try {
      json = jsonDecode(buffer);
    } on FormatException {
      return null;
    }
    if (json is! Map<String, dynamic>) return null;
    final message = json['message'];
    return message is String ? message : null;
  }

  /// What one image adds to [currentTokens], whatever the engine: a rough
  /// figure, the same when a message is queued and when it is dropped.
  static const _tokensPerImage = 257;

  /// The images [message] carries, read as the engines read them:
  /// [Message.images] when it has any, else [Message.imageBytes].
  static int _imageCount(Message message) => message.images.isNotEmpty
      ? message.images.length
      : (message.imageBytes != null ? 1 : 0);

  /// What [message] adds to [currentTokens]: its text (and a call's
  /// narration) as the session counts it, plus [_tokensPerImage] per image
  /// and per video frame.
  /// Audio is not counted.
  Future<int> _tokensOf(Message message) async =>
      await session.sizeInTokens(message.text) +
      await _narrationTokens(message) +
      (_imageCount(message) + message.videoFrames.length) * _tokensPerImage;

  /// A call's narration, which the model generated. Counted on every engine,
  /// also where it is not replayed (Gemma 4, Llama, an engine that does not
  /// read it): an over-count only makes a trim come earlier, never later.
  Future<int> _narrationTokens(Message message) async {
    final narration = message.narration;
    if (message.type != MessageType.toolCall ||
        narration == null ||
        narration.isEmpty) {
      return 0;
    }
    return session.sizeInTokens(narration);
  }

  /// How many of the oldest [_modelHistory] messages a trim may drop: none
  /// of those queued for the coming turn, and none of the tool calls still
  /// waiting for their responses, or answered by a response being queued
  /// ([incoming] or a queued one): a response without its call poisons the
  /// turns after it.
  int _keepFrom(Message? incoming) {
    var keep = _stagedFrom?.model ?? _modelHistory.length;
    final answering =
        incoming?.type == MessageType.toolResponse ||
        (keep < _modelHistory.length &&
            _modelHistory[keep].type == MessageType.toolResponse);
    if (answering) {
      while (keep > 0 &&
          _modelHistory[keep - 1].type == MessageType.toolResponse) {
        keep--;
      }
    }
    while (keep > 0 && _modelHistory[keep - 1].type == MessageType.toolCall) {
      keep--;
    }
    return keep;
  }

  /// How many of the oldest [_modelHistory] messages to drop, and the tokens
  /// they hold, so that the count plus [incoming] is below
  /// `maxTokens - tokenBuffer`, dropping only the first [keep] messages and
  /// in whole exchanges (a tool call with the responses that follow it).
  /// Every message is sized before anything changes, so a count that throws
  /// leaves the chat as it was. With [mustFit], null when dropping all [keep]
  /// would still not fit.
  Future<({int count, int tokens})?> _planDrop({
    required int incoming,
    required int keep,
    bool mustFit = false,
  }) async {
    final limit = maxTokens - tokenBuffer;
    var count = 0;
    var tokens = 0;
    while (_currentTokens - tokens + incoming >= limit && count < keep) {
      var end = count + 1;
      if (_modelHistory[count].type == MessageType.toolCall) {
        while (end < keep &&
            (_modelHistory[end].type == MessageType.toolCall ||
                _modelHistory[end].type == MessageType.toolResponse)) {
          end++;
        }
      }
      for (var i = count; i < end; i++) {
        tokens += await _tokensOf(_modelHistory[i]);
      }
      count = end;
    }
    if (mustFit && _currentTokens - tokens + incoming >= limit) return null;
    return (count: count, tokens: tokens);
  }

  /// Drops the first [count] [_modelHistory] messages, which hold [tokens];
  /// the take-back point of the turn being queued moves with them.
  void _drop(int count, int tokens) {
    if (count == 0) return;
    _modelHistory.removeRange(0, count);
    _currentTokens -= tokens;
    if (_stagedFrom case final staged?) {
      _stagedFrom = (
        full: staged.full,
        model: staged.model - count,
        prefixes: staged.prefixes,
        tokens: staged.tokens - tokens,
        toolsInstructionSent: staged.toolsInstructionSent,
      );
    }
  }

  /// A new session holding the prefixes and [_modelHistory], given to it
  /// the engine's way when its hooks queue messages, then
  /// [ChatTurnHooks.replayFinished]. A chat closed meanwhile closes the new
  /// session and throws.
  Future<void> _replayIntoNewSession() async {
    await session.close();
    session = await sessionCreator!();
    if (_closed) {
      await session.close();
      throw StateError('The chat was closed while it rebuilt its session.');
    }
    final replay = [..._prefixes, ..._modelHistory];
    for (final message in replay) {
      await (_hooks.addQueryChunk(_engine(session), message) ??
          inSessionEngine(session, () => session.addQueryChunk(message)));
    }
    await _hooks.replayFinished(_engine(session));
    _rebuildPending = false;
    _replayUnsent = replay.isNotEmpty;
  }

  /// The rebuild a taken-back turn left for the next call
  /// ([_rebuildPending]), one at a time; none on a closed chat, and none for
  /// a session that keeps the transcript itself (its engine takes the turn
  /// back). A rebuild that fails is this call's error and every later
  /// call's, until [clearHistory].
  Future<void> _rebuildAfterTakeBack() =>
      _rebuilding ??= _rebuildOnce().whenComplete(() => _rebuilding = null);

  Future<void> _rebuildOnce() async {
    if (!_rebuildPending || _closed) return;
    if (_hooks.history(_engine(session)) != null) {
      _rebuildPending = false;
      return;
    }
    try {
      await _replayIntoNewSession();
    } catch (error, stack) {
      // A close during the rebuild is not a failure to report.
      if (_closed) rethrow;
      _failedRebuild = (error: error, stack: stack);
      // A release build is where a failed rebuild shows, and edgeAiLog is
      // silent there.
      // ignore: avoid_print
      print(
        '[flutter_edge_ai] WARNING: InferenceChat could not rebuild its '
        'session after a turn was taken back ($error); every call fails '
        'with this error until clearHistory.',
      );
      rethrow;
    }
  }

  /// Before [message] (and [incoming] tokens with it) is sent, or with no
  /// message before a turn whose trim was put off: when that
  /// takes the count to `maxTokens - tokenBuffer`, drops the oldest history
  /// and rebuilds the session from the rest. Nothing is dropped when even
  /// dropping all of it would not make room: the engine then refuses the
  /// turn and the history stays. A rebuild that fails is thrown by every
  /// later call, as after a reply, until [clearHistory].
  Future<void> _trimBeforeTurn(
    Message? message, {
    required int incoming,
  }) async {
    final used = _hooks.tokenCount(_engine(session)) ?? _currentTokens;
    if (used + incoming < maxTokens - tokenBuffer) return;
    // A session that keeps the transcript itself owns what fits.
    if (_hooks.history(_engine(session)) != null) return;
    final keep = _keepFrom(message);
    if (keep == 0) return;
    final plan = await _planDrop(incoming: incoming, keep: keep, mustFit: true);
    if (plan == null || plan.count == 0) return;
    edgeAiLog('InferenceChat: Token limit reached before a turn, trimming...');
    _drop(plan.count, plan.tokens);
    try {
      await _replayIntoNewSession();
    } catch (error, stack) {
      _failedRebuild = (error: error, stack: stack);
      rethrow;
    }
    _windowChanged(ChatContextWindowChangeKind.trimmed);
  }

  /// Rebuilds the session after a reply took the count to
  /// `maxTokens - tokenBuffer`, from the history left after dropping its
  /// oldest exchanges until the count is below it. Returns how many messages
  /// core dropped (0 for a session that keeps the transcript itself).
  Future<int> _recreateSessionWithReducedChunks() async {
    // A session that keeps the transcript itself is rebuilt from it: the
    // engine owns what fits its context.
    final engineHistory = _hooks.history(_engine(session));
    if (engineHistory != null) {
      final kept = List.of(engineHistory);
      await session.close();
      session = await sessionCreator!();
      for (final message in kept) {
        await (_hooks.addQueryChunk(_engine(session), message) ??
            inSessionEngine(session, () => session.addQueryChunk(message)));
      }
      await _hooks.replayFinished(_engine(session));
      return 0;
    }

    final plan = (await _planDrop(incoming: 0, keep: _keepFrom(null)))!;
    _drop(plan.count, plan.tokens);
    await _replayIntoNewSession();
    return plan.count;
  }

  void _resetHistory() {
    _stagedFrom = null;
    _trimDeferred = false;
    _fullHistory.clear();
    _prefixes.clear();
    _modelHistory.clear();
    _currentTokens = 0;
    _toolsInstructionSent = false;
    _replayUnsent = false;
    _rebuildPending = false;
  }

  /// Starts the chat over on a new session, replaying [replayHistory] into
  /// it when given. A replay that throws does not leave a partly staged
  /// conversation: the chat starts over on another new session, empty, and
  /// the error is rethrown.
  ///
  /// When it ends, sends a [ChatContextWindowChangeKind.cleared] snapshot
  /// to [contextWindowChanges] (after the replay, when there is one), also
  /// when the window still starts at 0, and also when it throws on an open
  /// chat: the history is reset before anything that can fail.
  ///
  /// Throws [StateError] on a closed chat. Called after [close], or when
  /// [close] lands while it waits for a rebuild, it changes nothing: no
  /// session is opened and the history stays. When [close] lands later the
  /// history is already reset: during the old session's close no session
  /// is opened, and during the new session's open or the replay into it
  /// that session is closed before it throws. A [close] while it starts
  /// over after a failed replay rethrows the replay's error.
  Future<void> clearHistory({List<Message>? replayHistory}) async {
    // A rebuild in progress would replace the session after the restart.
    try {
      await _rebuilding;
    } catch (_) {
      // Its error is the call's that started it; the clear starts over.
    }
    if (_closed) throw _ChatClosedError('The chat is closed.');
    _resetHistory();
    try {
      await _restart(replayHistory);
    } finally {
      _windowChanged(ChatContextWindowChangeKind.cleared);
    }
  }

  /// [clearHistory] after the history was reset.
  Future<void> _restart(List<Message>? replayHistory) async {
    await session.close();
    await _openRestartSession();
    _failedRebuild = null;
    if (replayHistory == null) return;
    try {
      for (final message in replayHistory) {
        await addQueryChunk(message);
      }
      await _hooks.replayFinished(_engine(session));
      // close() closed the session the replay went into.
      _throwIfClosedDuringReplay();
      // The replayed messages are history, not a turn being queued: a later
      // trim may drop them and a failed turn does not take them back.
      // The replay stages every message as one turn, which no trim drops,
      // so the clear's event is the only one.
      _stagedFrom = null;
      _replayUnsent = _prefixes.isNotEmpty || _modelHistory.isNotEmpty;
    } catch (error, stack) {
      // A closed chat does not start over: close() closed the session.
      _throwIfClosedDuringReplay();
      try {
        _resetHistory();
        await session.close();
        await _openRestartSession();
        await _hooks.replayFailed(_engine(session), error);
      } on _ChatClosedError {
        // Closed while it started over; the session is closed.
      } catch (recoveryError) {
        // The replay's error is what the caller has to act on; a release
        // build is where a failed recovery shows, and edgeAiLog is silent
        // there.
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: InferenceChat.clearHistory could not '
          'start over after a failed replay ($recoveryError); the chat has no '
          'usable session.',
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  void _throwIfClosedDuringReplay() {
    if (_closed) {
      throw _ChatClosedError(
        'The chat was closed while clearHistory replayed its history.',
      );
    }
  }

  /// A new session for [_restart], none on a chat closed meanwhile; on a
  /// chat closed while it opened, the session is closed and [StateError]
  /// thrown, so none is left open.
  Future<void> _openRestartSession() async {
    if (_closed) throw _ChatClosedError('The chat is closed.');
    session = await sessionCreator!();
    if (_closed) {
      await session.close();
      throw _ChatClosedError(
        'The chat was closed while clearHistory opened its session.',
      );
    }
  }

  /// Same as [supportImage].
  bool get supportsImages => supportImage;

  int get imageMessageCount => fullHistory.where((msg) => msg.hasImage).length;

  Future<void> stopGeneration() {
    _stopAskedThisTurn = true;
    return inSessionEngine(session, session.stopGeneration);
  }

  /// Tokens the model's context holds now, counted by the engine, without the
  /// messages not sent yet; null when the engine cannot say. [currentTokens]
  /// is the chat's estimate. An engine may throw [StateError] while a turn
  /// runs.
  Future<int?> contextTokens() async {
    _throwIfRebuildFailed();
    return inSessionEngine(session, session.contextTokens);
  }

  /// A second chat with this one's history, options and engine context,
  /// messages queued for the next turn included; afterwards the two are
  /// independent. Close both. Leave this chat alone until the copy is there.
  /// The copy's [lastTurnEnd] and [lastTurnMetrics] are null.
  ///
  /// [UnsupportedError] on an engine that cannot copy a session (the history is
  /// not replayed instead) and for a chat that is not from
  /// [InferenceModel.openChat]; [StateError] while a turn runs (a cancelled
  /// stream's runs until its `cancel()` completes), after [close], and when the
  /// model's `maxConcurrentSessions` are open.
  Future<InferenceChat> clone() async {
    // A stream listened to in this same tick starts its turn first.
    await Future<void>.delayed(Duration.zero);
    if (_closed) throw StateError('The chat is closed.');
    if (_runningTurns > 0) {
      throw StateError('A chat cannot be cloned while a turn runs.');
    }
    _throwIfRebuildFailed();
    final cloning = this.cloning;
    if (cloning == null) {
      throw UnsupportedError(
        'Only a chat from InferenceModel.openChat() can be cloned',
      );
    }
    final copy =
        InferenceChat(
            sessionCreator: sessionCreator,
            maxTokens: maxTokens,
            tokenBuffer: tokenBuffer,
            supportImage: supportImage,
            supportAudio: supportAudio,
            supportsFunctionCalls: supportsFunctionCalls,
            maxFunctionBufferLength: maxFunctionBufferLength,
            tools: _tools,
            modelType: modelType,
            enableThinking: enableThinking,
            fileType: fileType,
            toolChoice: toolChoice,
            runtimeInjectsToolDeclarations:
                _runtimeInjectsToolDeclarationsOverride,
            turnHooks: cloning.newHooks(),
          )
          ..cloning = cloning
          .._fullHistory.addAll(_fullHistory)
          .._prefixes.addAll(_prefixes)
          .._modelHistory.addAll(_modelHistory)
          .._currentTokens = _currentTokens
          .._toolsInstructionSent = _toolsInstructionSent
          .._stagedFrom = _stagedFrom
          .._replayUnsent = _replayUnsent
          // Each chat does its own deferred work, at its next call.
          .._rebuildPending = _rebuildPending
          .._trimDeferred = _trimDeferred;
    return copy..session = await cloning.cloneSession(session);
  }

  /// Closes the session, then [contextWindowChanges]. It does not wait for
  /// the stream's listeners: one paused in an `await for` body that calls
  /// this gets its done event once it resumes.
  Future<void> close() async {
    _closed = true;
    try {
      await session.close();
    } finally {
      unawaited(_windowController.close());
    }
  }

  /// Creates tools prompt based on model type and tool choice.
  /// Made package-private for testing.
  @visibleForTesting
  String createToolsPrompt() {
    if (tools.isEmpty) {
      return '';
    }

    // ToolChoice.none — don't inject tools prompt at all
    if (toolChoice == ToolChoice.none) {
      return '';
    }

    // Explicit routing by ModelType using Dart 3 switch expression
    return switch (modelType) {
      ModelType.functionGemma => _createFunctionGemmaToolsPrompt(),
      // All other models use JSON format
      _ => _createJsonToolsPrompt(),
    };
  }

  String _createJsonToolsPrompt() {
    final toolsPrompt = StringBuffer();

    // Instruction varies by ToolChoice mode
    switch (toolChoice) {
      case ToolChoice.auto:
        toolsPrompt.writeln(
          'You have access to functions. ONLY call a function when the user explicitly requests an action or command (like "change color", "show alert", "set title"). For regular conversation, greetings, and questions, respond normally without calling any functions.',
        );
      case ToolChoice.required:
        toolsPrompt.writeln(
          'You have access to functions. You MUST respond with a function call. Do not respond with plain text. Always select the most appropriate function based on the user\'s message.',
        );
      case ToolChoice.none:
        return ''; // Should not reach here, but defensive
    }

    toolsPrompt.writeln(
      'When you do need to call a function, respond with ONLY the JSON in this format: {"name": function_name, "parameters": {argument: value}}',
    );
    toolsPrompt.writeln(
      'After the function is executed, you will get a response. Then provide a helpful message to the user about what was accomplished.',
    );
    toolsPrompt.writeln('<tool_code>');
    for (final tool in tools) {
      toolsPrompt.writeln(
        '${tool.name}: ${tool.description} Parameters: ${jsonEncode(tool.parameters)}',
      );
    }
    toolsPrompt.writeln('</tool_code>');
    return toolsPrompt.toString();
  }

  String _createFunctionGemmaToolsPrompt() {
    if (toolChoice == ToolChoice.required) {
      // The model's chat_template renders a developer turn of declarations plus
      // an optional system text. Nothing in the format expresses "you must call
      // a function", so honouring `required` would mean inventing tokens the
      // model was never trained on. Say so rather than ignore it.
      edgeAiLog(
        'WARNING: ToolChoice.required is not supported by FunctionGemma — its '
        'prompt format cannot express it. Behaving as ToolChoice.auto.',
      );
    }

    final toolsPrompt = StringBuffer();

    // FunctionGemma requires developer turn for tools definition
    toolsPrompt.write('$startTurn$developerPrefix\n');
    toolsPrompt.writeln(
      'You are a model that can do function calling with the following functions',
    );

    for (final tool in tools) {
      toolsPrompt.write(functionGemmaStartDecl);
      toolsPrompt.write('declaration:${tool.name}{');
      toolsPrompt.write(
        'description:$functionGemmaEscape${tool.description}$functionGemmaEscape',
      );

      // The template gates `parameters` on the parameters map itself, and emits
      // `type` independently of `properties`. So a no-argument tool still gets
      // `parameters:{type:<escape>OBJECT<escape>}` — gating on `properties`
      // dropped the whole block for `get_time`-style tools.
      if (tool.parameters.isNotEmpty) {
        final properties =
            tool.parameters['properties'] as Map<String, dynamic>?;
        final required = tool.parameters['required'] as List<dynamic>?;

        final parts = <String>[];
        if (properties != null && properties.isNotEmpty) {
          parts.add(
            'properties:{${_formatFunctionGemmaProperties(properties, tool.name)}}',
          );
        }
        if (required != null && required.isNotEmpty) {
          parts.add('required:[${_formatFunctionGemmaRequired(required)}]');
        }
        parts.add('type:${functionGemmaEscape}OBJECT$functionGemmaEscape');

        toolsPrompt.write(',parameters:{${parts.join(',')}}');
      }

      toolsPrompt.writeln('}$functionGemmaEndDecl');
    }

    toolsPrompt.write('$endTurn\n');
    return toolsPrompt.toString();
  }

  // The helpers below mirror FunctionGemma's own `chat_template.jinja`
  // (`format_function_declaration` / `format_argument`). The template is the
  // spec — the model was trained on what it renders, so any divergence here
  // feeds the model a declaration shape it has never seen.

  /// Property names the template reserves for structure. It skips any property
  /// that collides with one, so we skip it too rather than emit a declaration
  /// the model cannot parse.
  static const _functionGemmaStructuralKeys = {
    'description',
    'type',
    'properties',
    'required',
    'nullable',
  };

  String _formatFunctionGemmaRequired(List<dynamic> required) => required
      .map(
        (r) =>
            '$functionGemmaEscape${functionGemmaScalar(r)}$functionGemmaEscape',
      )
      .join(',');

  /// The declaration must name one concrete type per property. `properties` and
  /// `items` imply their type in JSON Schema — reading them is inference, not a
  /// guess. Anything else is unknowable, and guessing STRING would make the
  /// model quote numbers back at us, so say so instead.
  String _inferFunctionGemmaType(
    Map<String, dynamic> schema,
    String toolName,
    String propertyName,
  ) {
    if (schema.containsKey('properties')) return 'OBJECT';
    if (schema.containsKey('items')) return 'ARRAY';
    throw ArgumentError(
      'FunctionGemma requires an explicit type for property "$propertyName" '
      'of tool "$toolName". '
      'Declare one of: string, number, integer, boolean, array, object.',
    );
  }

  String _formatFunctionGemmaProperties(
    Map<String, dynamic> properties,
    String toolName,
  ) {
    final entries = <String>[];

    // NOT `functionGemmaDictsort`: the template sorts, but a tool's properties
    // reach the model in the order the app declared them, and every model
    // fine-tuned before 1.2.3 — including via our own colab — learned that
    // order. On the base model, sorting changed nothing measurable (device A/B
    // on 12 prompts: same hits, same misses). Fidelity to the template is not
    // worth breaking existing fine-tunes. `items` keys and map arguments still
    // dictsort: they are new in 1.2.3 and no prompt ever depended on them.
    for (final name in properties.keys) {
      if (_functionGemmaStructuralKeys.contains(name)) continue;
      final schema = properties[name];
      if (schema is! Map<String, dynamic>) continue;

      final rawType = schema['type'];
      if (rawType is List) {
        // The template renders a union as a Python list repr the model has
        // never seen.
        throw ArgumentError(
          'FunctionGemma does not support union types (property "$name" of '
          'tool "$toolName" declares type: $rawType). '
          'Declare a single type and mark it nullable: true.',
        );
      }
      if (rawType != null && rawType is! String) {
        throw ArgumentError(
          'FunctionGemma property "$name" of tool "$toolName" declares a '
          'non-string type: $rawType.',
        );
      }

      final type =
          (rawType as String?)?.toUpperCase() ??
          _inferFunctionGemmaType(schema, toolName, name);

      final description = schema['description'];
      final property = StringBuffer(
        '$name:{description:$functionGemmaEscape'
        // An explicit null renders empty here, not as Python's `None`.
        '${description == null ? '' : functionGemmaScalar(description)}'
        '$functionGemmaEscape',
      );

      // Validate before the type check: an enum on a NUMBER property is dropped
      // by the template, but a poisoned value is still a caller bug worth naming.
      final enumValues = schema['enum'] as List<dynamic>?;
      if (enumValues != null && enumValues.isNotEmpty) {
        _assertNoSpecialTokens(enumValues);
      }

      switch (type) {
        case 'STRING':
          if (enumValues != null && enumValues.isNotEmpty) {
            property.write(',enum:${functionGemmaArgument(enumValues)}');
          }
        case 'OBJECT':
          final nested = schema['properties'];
          property.write(',properties:{');
          if (nested is Map<String, dynamic>) {
            property.write(_formatFunctionGemmaProperties(nested, toolName));
          }
          property.write('}');
          final nestedRequired = schema['required'] as List<dynamic>?;
          if (nestedRequired != null && nestedRequired.isNotEmpty) {
            property.write(
              ',required:[${_formatFunctionGemmaRequired(nestedRequired)}]',
            );
          }
        case 'ARRAY':
          final items = schema['items'];
          if (items is Map<String, dynamic> && items.isNotEmpty) {
            property.write(
              ',items:{${_formatFunctionGemmaItems(items, toolName)}}',
            );
          }
      }

      property.write(',type:$functionGemmaEscape$type$functionGemmaEscape}');
      entries.add(property.toString());
    }

    return entries.join(',');
  }

  String _formatFunctionGemmaItems(
    Map<String, dynamic> items,
    String toolName,
  ) {
    final parts = <String>[];

    for (final key in functionGemmaDictsort(items.keys)) {
      final value = items[key];
      if (value == null) continue;

      switch (key) {
        case 'properties':
          final nested = value is Map<String, dynamic>
              ? _formatFunctionGemmaProperties(value, toolName)
              : '';
          parts.add('properties:{$nested}');
        case 'required':
          // No emptiness guard here, unlike the object level: the template
          // guards `required` on a property but not inside `items`, so an
          // empty list still renders as `required:[]`.
          if (value is List<dynamic>) {
            parts.add('required:[${_formatFunctionGemmaRequired(value)}]');
          }
        case 'type':
          // An array's element type may itself be a union, e.g. ['string','number'].
          final upper = value is List
              ? value.map((v) => '$v'.toUpperCase()).toList()
              : '$value'.toUpperCase();
          parts.add('type:${functionGemmaArgument(upper)}');
        default:
          parts.add('$key:${functionGemmaArgument(value)}');
      }
    }

    return parts.join(',');
  }

  void _assertNoSpecialTokens(List<dynamic> enumValues) {
    for (final value in enumValues) {
      final str = value.toString();
      if (str.contains(functionGemmaEscape) ||
          str.contains('<start_') ||
          str.contains('<end_')) {
        throw ArgumentError(
          'Enum value "$str" contains FunctionGemma special tokens',
        );
      }
    }
  }
}

/// What one turn of an [InferenceChat] reports. A late value of an earlier
/// turn lands in that turn's own report, which nobody reads any more.
final class _TurnReport {
  TurnEnd? end;
  TurnMetrics? metrics;

  /// The engine failed the turn: its [end] is final.
  bool failed = false;
}

/// What an engine (or a test) changes about one chat's turns: an engine
/// returns one from `InferenceModel.createChatTurnHooks`, once per chat, and
/// a test passes one to [InferenceChat]'s constructor.
///
/// Core never calls [responses] for a chat with a `responseFormat`: a
/// structured turn always uses the guarded [InferenceModelSession.startTurn]
/// path. When [responses] returns non-null it replaces the whole plain turn;
/// the hook and engine own generation, parsing, history, token accounting,
/// take-back and overflow rebuild behavior. Core does not append that turn to
/// its own history.
///
/// A `base class` (instantiable) whose defaults are core's behaviour, so a
/// member added later arrives with its default. Subclasses are `base` or
/// `final`.
base class ChatTurnHooks {
  ChatTurnHooks();

  /// The whole of one turn — generation, parsing, token accounting, the
  /// history append, the overflow rebuild — or null for core's.
  Stream<ModelResponse>? responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) => null;

  /// [responses] with [options] for this turn only, called instead of it when
  /// the app set one. Only for a chat whose [responses] returns a stream, which
  /// core then drops without listening to it. Throw [UnsupportedError] for an
  /// option the engine cannot apply. Default: [UnsupportedError].
  Stream<ModelResponse> responsesWith(
    InferenceModelSession session, {
    required int tokenBuffer,
    required TurnOptions options,
  }) => throw UnsupportedError(
    'toolChoice and allowedTools for one message are not supported by this '
    'chat on this engine (${session.runtimeType})',
  );

  /// How the turn [responses] ran ended, exactly, or null when the engine
  /// cannot say. Core asks once its stream has ended: done, failed or
  /// cancelled. Of this turn, never of an earlier one.
  TurnEnd? lastTurnEnd(InferenceModelSession session) => null;

  /// That turn's numbers, never an earlier one's; null when the engine has
  /// none.
  TurnMetrics? lastTurnMetrics(InferenceModelSession session) => null;

  /// The transcript, when the session keeps it itself; null = the chat's.
  /// When non-null, core's rebuilds replay this list (through
  /// [addQueryChunk]), and `imageMessageCount` counts it.
  List<Message>? history(InferenceModelSession session) => null;

  /// Tokens in use, when the session counts them; null = the chat's count.
  int? tokenCount(InferenceModelSession session) => null;

  /// Queue [message] the engine's way; null = core's (tool prompt).
  Future<void>? addQueryChunk(InferenceModelSession session, Message message) =>
      null;

  /// The first index of the chat's history that [session]'s model still
  /// holds, or null when the engine cannot say. Core asks when
  /// [InferenceChat.contextWindow] is read and when it sends a change.
  ///
  /// [coreStart] is core's own value: the messages it has dropped from the
  /// front of the history. It is null when the engine keeps its own
  /// transcript ([history]), because core cannot map its drops onto that
  /// list. The default returns [coreStart]; an engine that evicts messages
  /// by itself, or cannot tell what it holds, overrides this. A value
  /// outside `0..history.length` is read as unknown, and printed once per
  /// chat.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @experimental
  int? contextWindowStart(
    InferenceModelSession session, {
    required int? coreStart,
  }) => coreStart;

  /// After `clearHistory(replayHistory:)` replayed every message, and after
  /// a rebuild replayed [history].
  Future<void> replayFinished(InferenceModelSession session) async {}

  /// After a replay threw: the chat has already reopened its session; the
  /// hook may undo engine-side staging. The error is rethrown after it.
  Future<void> replayFailed(
    InferenceModelSession session,
    Object error,
  ) async {}
}

/// Which of an [InferenceChat]'s [fullHistory] its model still holds, at one
/// moment: see [InferenceChat.contextWindow].
///
/// The model holds one contiguous suffix of [history]: everything from
/// [start] on. Whenever [start] is not null, `forgotten == history.sublist(0,
/// start)` and `messages == history.sublist(start)`; the session holds core's
/// generated tools prompt, if the chat has one, and then [messages]. To
/// restore a window after the process died, save [history] (for instance with
/// `MessageTranscriptCodec`) and [start]; after a restart open the chat with
/// the same `systemInstruction` and tools, and call
/// `clearHistory(replayHistory: history.sublist(start ?? 0))`.
///
/// What a change dropped is the difference between two snapshots: the
/// earlier one's [start] to this one's, in the same history (not across a
/// [ChatContextWindowChangeKind.cleared]). With an engine that reports its
/// own start, that difference includes what the engine evicted.
///
/// Messages are in the form the app gave them: neither Qwen3's ` /no_think`
/// nor the tools prompt is in them.
///
/// Experimental: may change in a minor release while the API settles.
@experimental
final class ChatContextWindow {
  ChatContextWindow._({
    required this.history,
    required this.start,
    required this.kind,
  });

  /// [InferenceChat.fullHistory] at this snapshot, which is unmodifiable.
  final List<Message> history;

  /// The first index of [history] the model holds, or null when the engine
  /// cannot say (an engine that keeps its own transcript, or evicts by
  /// itself without telling).
  final int? start;

  /// Whether [start] is known.
  bool get isKnown => start != null;

  /// `history[start..]`: what to replay to restore the window; null when
  /// [start] is unknown.
  late final List<Message>? messages = start == null
      ? null
      : List.unmodifiable(history.sublist(start!));

  /// `history[0, start)`: what the model no longer holds; null when [start]
  /// is unknown.
  late final List<Message>? forgotten = start == null
      ? null
      : List.unmodifiable(history.sublist(0, start!));

  /// What core change produced this snapshot; set on those
  /// [InferenceChat.contextWindowChanges] delivers, null on
  /// [InferenceChat.contextWindow].
  final ChatContextWindowChangeKind? kind;
}

/// Which core change sent a [ChatContextWindow] to
/// [InferenceChat.contextWindowChanges]. The stream follows these three
/// changes only, and only while the start is known: for llama it never
/// fires, and for built-in AI on the web not for a session after the
/// browser's Prompt API reported a context overflow (or the report failed).
///
/// Experimental: may change in a minor release while the API settles. Switch
/// over it with a default: a later release may add a kind.
@experimental
enum ChatContextWindowChangeKind {
  /// Core dropped the oldest messages and rebuilt the session, before a turn
  /// or after a reply.
  trimmed,

  /// A single-turn model (FunctionGemma) started its next turn on a fresh
  /// session: nothing of the history is held.
  singleTurnReset,

  /// `clearHistory` started the chat over: the window starts at 0 of a new
  /// history.
  cleared,
}

/// [InferenceChat.session] read before the chat has one.
final class _NoSessionError extends StateError {
  _NoSessionError()
    : super('This chat has no session yet: call initSession() first.');
}

/// The [StateError] of a call on a closed [InferenceChat], told apart from
/// an engine's own [StateError] where only a close is not worth reporting.
final class _ChatClosedError extends StateError {
  _ChatClosedError(super.message);
}
