import 'dart:async';
import 'dart:collection';
import 'dart:convert';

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
  final bool supportImage;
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
  /// NOTE: this governs the INPUT side only (skipping declaration injection).
  /// Reading tool calls BACK is keyed off the same format (see
  /// [generateChatResponse] / [generateChatResponseAsync]) and is not per-chat
  /// overridable — so an engine that sets this `true` on a non-passthrough
  /// model gets calls parsed from the text stream, not from a structured SDK
  /// response.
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

  /// Calls come from the session's structured response, not from the text.
  bool get _sdkPassthrough => _callFormat is SdkPassthroughFunctionCallFormat;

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
      'them and no call is parsed. Use a .litertlm (or, for Gemma 4, a .task) '
      'model for function calling. Shown once per chat.',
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
    bool?
    runtimeInjectsToolDeclarations, // engine override; null → derive from format
    String?
    systemInstruction, // kept for API compatibility, forwarded to session via sessionCreator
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
  /// message's text as the session counts it, 257 per image, and each reply;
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

  /// Which of [fullHistory] the model still holds, as a snapshot:
  /// [ChatContextWindow.start] is the first index it holds, and the messages
  /// before it were dropped by a trim, a single-turn model's reset or the
  /// engine. It is null when the engine cannot say (llama keeps its own
  /// transcript; Chrome's Prompt API evicts by itself).
  ///
  /// Reads the engine's hooks ([ChatTurnHooks.contextWindowStart],
  /// [ChatTurnHooks.history], [ChatTurnHooks.tokenCount]) and throws whatever
  /// they throw; [contextWindowChanges] never throws, it prints a
  /// failed read and sends no event. [ChatContextWindow.change] is null on
  /// this snapshot: it is set on the ones [contextWindowChanges] delivers.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @experimental
  ChatContextWindow get contextWindow {
    final read = _readWindow();
    return ChatContextWindow._(
      history: List.unmodifiable(read.history),
      start: read.start,
      tokens: currentTokens,
      maxTokens: maxTokens,
      change: null,
    );
  }

  /// A snapshot each time [ChatContextWindow.start] changes: a trim before a
  /// turn or after a reply, a single-turn model's reset, [clearHistory], or
  /// a value the engine reports ([clearHistory] only when the start ends up
  /// elsewhere than it was before the call, with one event after a replay,
  /// none for the replayed messages themselves). A broadcast stream that delivers
  /// synchronously, before the call that caused the change completes (before
  /// [addQueryChunk]'s future, before the response stream is done). A
  /// rebuild that dropped nothing, a rebuild that failed and a
  /// [ContextLimitException] refusal send nothing; a missed event costs
  /// nothing, [contextWindow] always has the truth.
  ///
  /// A listener must not call back into the chat synchronously. A throwing
  /// listener never breaks the turn: the `onData` given to `listen` is
  /// reported with `print`, one set later with `onData` goes to the zone.
  /// [close] closes the stream.
  ///
  /// Experimental: may change in a minor release while the API settles.
  @experimental
  Stream<ChatContextWindow> get contextWindowChanges => _windowChanges;

  final StreamController<ChatContextWindow> _windowController =
      StreamController<ChatContextWindow>.broadcast(sync: true);
  late final Stream<ChatContextWindow> _windowChanges = _ListenerGuardedStream(
    _windowController.stream,
  );

  /// [ChatContextWindow.start] as it stood at the last [_syncWindow] or
  /// [_adoptWindow]; before them, as [_ensureWindowBaseline] read it ahead of
  /// the chat's first change.
  int? _lastStart;
  bool _hasLastStart = false;

  /// Set by [close] at once: a closed chat reads nothing from the engine for
  /// the window.
  bool _closed = false;

  /// More than 0 while [clearHistory] replays: its messages send no event of
  /// their own, the clear sends one after them.
  int _windowMuted = 0;

  /// Whether the engine's hook warned about an out-of-range start.
  bool _badStartWarned = false;

  /// Whether a failed token count was printed.
  bool _tokenCountWarned = false;

  /// The first index of [history] the model holds, as the engine says (core's
  /// own value by default; null when unknown), core's own value, and the
  /// history it indexes (what [fullHistory] would copy, from the same read;
  /// not a copy). The engine's transcript is asked for once. Throws what a
  /// hook throws.
  ({int? start, int? coreStart, List<Message> history}) _readWindow() {
    final current = _sessionIfAny;
    final transcript = current == null
        ? null
        : _hooks.history(_engine(current));
    final history = transcript ?? _fullHistory;
    final historyLength = history.length;
    // Core's value: the messages it dropped from the front. A transcript the
    // engine keeps itself is not the list core drops from.
    final core = transcript != null
        ? null
        : _fullHistory.length - _modelHistory.length;
    if (current == null) {
      return (start: core, coreStart: core, history: history);
    }
    final reported = _hooks.contextWindowStart(
      _engine(current),
      coreStart: core,
    );
    if (reported == null || (reported >= 0 && reported <= historyLength)) {
      return (start: reported, coreStart: core, history: history);
    }
    if (!_badStartWarned) {
      _badStartWarned = true;
      // ignore: avoid_print
      print(
        '[flutter_edge_ai] WARNING: ${_engine(current).runtimeType} reported '
        'a context window start of $reported for a history of '
        '$historyLength messages; it is treated as unknown. Shown once per '
        'chat.',
      );
    }
    return (start: null, coreStart: core, history: history);
  }

  /// [currentTokens], or core's own count when the engine cannot be asked:
  /// a session that is already closed throws [StateError]; any other error
  /// is printed, once per chat. Feeds the change events, which never break a
  /// turn.
  int _tokensNow() {
    try {
      return currentTokens;
    } on StateError {
      return _currentTokens;
    } catch (error) {
      if (!_tokenCountWarned) {
        _tokenCountWarned = true;
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: InferenceChat could not read the token '
          'count ($error); its own estimate is used. Shown once per chat.',
        );
      }
      return _currentTokens;
    }
  }

  /// Asks the engine where the window starts and, when that is not where it
  /// last was, delivers a snapshot of the change to [contextWindowChanges].
  /// [kind] is what core did that may have moved it; a value the engine
  /// reports that is not core's is [ChatContextWindowChangeKind.engineReported]
  /// whatever [kind] says. [tokensBefore] is the count read before the change.
  /// Never throws: a failed ask is printed and the turn goes on. Nothing for
  /// a closed chat, nor while [clearHistory] replays.
  void _syncWindow({
    ChatContextWindowChangeKind? kind,
    required int tokensBefore,
  }) {
    if (_closed || _windowMuted > 0) return;
    try {
      final read = _readWindow();
      final start = read.start;
      // A chat whose baseline read failed has no start to move from: this
      // read becomes the baseline, and nothing is known to have moved.
      if (!_hasLastStart) {
        _lastStart = start;
        _hasLastStart = true;
        return;
      }
      final previous = _lastStart;
      _lastStart = start;
      if (start == previous || !_windowController.hasListener) return;
      final reported = start != read.coreStart;
      final effective = reported
          ? ChatContextWindowChangeKind.engineReported
          : (kind ?? ChatContextWindowChangeKind.engineReported);
      // The range exists only when the start moved forward from a known one
      // within the same history: a clear starts a new history, whose indices
      // are not the old one's, and an unknown start has no range.
      final moved =
          kind != ChatContextWindowChangeKind.cleared &&
          previous != null &&
          start != null &&
          start > previous;
      _windowController.add(
        ChatContextWindow._(
          history: List.unmodifiable(read.history),
          start: start,
          tokens: _tokensNow(),
          maxTokens: maxTokens,
          change: ChatContextWindowChange._(
            kind: effective,
            droppedStart: moved ? previous : null,
            droppedEnd: moved ? start : null,
            tokensBefore: tokensBefore,
          ),
        ),
      );
    } catch (error) {
      // ignore: avoid_print
      print(
        '[flutter_edge_ai] WARNING: InferenceChat could not read the context '
        'window ($error); no change event was sent.',
      );
    }
  }

  /// Records where the window starts now without an event: a rebuild that
  /// failed changed it, and a failed rebuild sends none.
  void _adoptWindow() {
    // Never muted: a replay stages its messages as one turn, which no trim
    // may drop, so no rebuild runs inside it.
    if (_closed) return;
    try {
      _lastStart = _readWindow().start;
      _hasLastStart = true;
    } catch (_) {
      // The next ask reads it again and reports its own failure.
    }
  }

  /// Reads where the window starts before the chat's first change, once, the
  /// way every later start is read (the engine's value, range-checked), so
  /// the first change is measured from it. Called first by every way in that
  /// may change the window; nothing happens without a session yet or after
  /// the first read.
  void _ensureWindowBaseline() {
    if (_closed || _hasLastStart || _sessionIfAny == null) return;
    try {
      _lastStart = _readWindow().start;
      _hasLastStart = true;
    } catch (_) {
      // Read again by the next call, which reports its own failure.
    }
  }

  Future<void> initSession() async {
    session = await sessionCreator!();
    _ensureWindowBaseline();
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
  Future<void> addQueryChunk(
    Message message, [
    bool noTool = false,
    @Deprecated('No longer pins a message; use openChat(systemInstruction:)')
    bool prefix = false,
  ]) async {
    _ensureWindowBaseline();
    _throwIfRebuildFailed();
    // Read before the engine is given the message: it may count it on the
    // spot.
    final tokensBeforeHook = _tokensNow();
    final hooked = _hooks.addQueryChunk(_engine(session), message);
    if (hooked != null) {
      try {
        await hooked;
      } finally {
        _syncWindow(tokensBefore: tokensBeforeHook);
      }
      return;
    }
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
    // After the trim, which reported its own change: what this message (and
    // the tools prompt before it) adds is the rest.
    final tokensBefore = _tokensNow();

    _stagedFrom ??= (
      full: _fullHistory.length,
      model: _modelHistory.length,
      prefixes: _prefixes.length,
      tokens: _currentTokens,
      toolsInstructionSent: _toolsInstructionSent,
    );

    if (toolsPromptMessage != null) {
      await session.addQueryChunk(toolsPromptMessage);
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

    await session.addQueryChunk(messageToSend);

    // The app's history keeps the caller's message; the replay lists keep
    // what the model received, so a rebuilt session gets the same input.
    _fullHistory.add(message);
    _modelHistory.add(messageToSend);

    _currentTokens += size;
    _syncWindow(tokensBefore: tokensBefore);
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
  /// taken back as well. Turns an engine runs through
  /// [ChatTurnHooks.responses] keep their own history.
  ///
  /// In a chat with a [responseFormat] the reply is text, and a reply that
  /// fails the format's check is committed to [fullHistory], then thrown: a
  /// [StructuredOutputException] ([IncompleteStructuredOutputException] or
  /// [NonConformingStructuredOutputException]). Such a turn always runs
  /// core's path; [ChatTurnHooks.responses] is not called for it.
  ///
  /// Core implements this once for every engine (`@nonVirtual`); an engine
  /// changes a chat's turns through [ChatTurnHooks].
  @nonVirtual
  Future<ModelResponse> generateChatResponse() async {
    _ensureWindowBaseline();
    _throwIfRebuildFailed();
    var tokensBefore = _tokensNow();
    try {
      if (responseFormat != null) {
        return await _collectResponses(
          _streamingTurn(_streamStructuredResponse),
        );
      }
      final hooked = _hooks.responses(
        _engine(session),
        tokenBuffer: tokenBuffer,
      );
      if (hooked != null) return await _collectResponses(hooked);
      await _runDeferredTrim();
      // The trim reported its own change.
      tokensBefore = _tokensNow();
      return await _generateCoreResponse();
    } finally {
      // The engine is asked once more after the turn, whatever its end.
      _syncWindow(tokensBefore: tokensBefore);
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
    late final StreamController<String> out;
    StreamSubscription<String>? source;
    (Object, StackTrace)? failure;
    var sawText = false;
    var finished = false;
    Timer? bound;

    void takeBack() {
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
      if (failed != null) {
        if (takesBack?.call(failed.$1) ?? true) takeBack();
        out.addError(failed.$1, failed.$2);
      } else if (!sawText && await wasStopped()) {
        takeBack();
      }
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
        return source?.cancel();
      },
    );
    return out.stream;
  }

  /// How [turn] ended, once its text has: null when the engine does not say,
  /// or does not say within [chatTurnErrorEndTimeout] (an engine that keeps
  /// the SPI contract completes it with the text).
  static Future<TurnEnd?> _endOf(EngineTurn turn) async {
    final end = turn.end;
    if (end == null) return null;
    try {
      return await end.timeout(chatTurnErrorEndTimeout);
    } on TimeoutException {
      return null;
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

  Future<ModelResponse> _generateCoreResponse() async {
    edgeAiLog('InferenceChat: Getting response from native model...');
    final turn = startEngineTurn(session);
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

    // SDK-passthrough path (Gemma 4 and FunctionGemma on .litertlm): the SDK
    // already parsed the model's call tokens into structured `tool_calls` JSON.
    // Read it from session.lastRawResponse before falling back to the legacy
    // regex parser on cleanedResponse. Keyed off the format (mirrors the
    // streaming path below), not a hardcoded model type.
    if (_sdkPassthrough &&
        tools.isNotEmpty &&
        supportsFunctionCalls &&
        toolChoice != ToolChoice.none &&
        session is RawSdkResponseSession) {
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
          // Only the call objects: text written before the call is not part
          // of the call (see toolCallsRawForHistory).
          final cleanRaw = toolCallsRawForHistory(raw);
          final toolCallMessage = Message.toolCall(
            text: cleanRaw,
            calls: allCalls,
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

    // Try to parse as function call if tools are available and model supports function calls
    if (tools.isNotEmpty &&
        supportsFunctionCalls &&
        toolChoice != ToolChoice.none) {
      final allCalls = _parseCalls(cleanedResponse);
      if (allCalls.isNotEmpty) {
        edgeAiLog(
          'InferenceChat: Detected ${allCalls.length} function call(s) in sync response',
        );
        final toolCallMessage = Message.toolCall(
          text: _functionGemmaText
              ? _functionGemmaCallText(cleanedResponse)
              : cleanedResponse,
          calls: allCalls,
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
      final tokensBefore = _tokensNow();
      _modelHistory.clear();
      _prefixes.clear();
      _currentTokens = 0;
      _toolsInstructionSent = false;

      // Recreate session to clear native state
      try {
        await session.close();
        session = await sessionCreator!();
      } catch (_) {
        _adoptWindow();
        rethrow;
      }
      _syncWindow(
        kind: ChatContextWindowChangeKind.singleTurnReset,
        tokensBefore: tokensBefore,
      );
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
  /// taken back as well. Turns an engine runs through
  /// [ChatTurnHooks.responses] keep their own history.
  ///
  /// In a chat with a [responseFormat] the stream yields the reply's text,
  /// and a reply that fails the format's check is committed to
  /// [fullHistory], then the stream's error: a [StructuredOutputException].
  /// Such a turn always runs core's path; [ChatTurnHooks.responses] is not
  /// called for it. Cancelling the subscription stops the generation.
  ///
  /// Core implements this once for every engine (`@nonVirtual`); an engine
  /// changes a chat's turns through [ChatTurnHooks].
  @nonVirtual
  Stream<ModelResponse> generateChatResponseAsync() {
    _ensureWindowBaseline();
    // A rebuild that failed earlier is this turn's error, not the closed
    // session's.
    if (_failedRebuild case (:final error, :final stack)) {
      return Stream.error(error, stack);
    }
    _lastTurnTakenBack = false;
    // Without a session yet, core's stream fails when it is listened to, as
    // it always has.
    final current = _sessionIfAny;
    if (current != null && responseFormatOf(current) != null) {
      return _streamingTurn(_streamStructuredResponse);
    }
    final hooked = current == null
        ? null
        : _hooks.responses(_engine(current), tokenBuffer: tokenBuffer);
    if (hooked != null) return _syncedAfter(hooked);
    return _streamingTurn(_streamCoreResponse);
  }

  /// [turn] (an engine's own), then one more ask of the engine for the
  /// window, before the stream is done.
  Stream<ModelResponse> _syncedAfter(Stream<ModelResponse> turn) async* {
    final tokensBefore = _tokensNow();
    try {
      yield* turn;
    } finally {
      _syncWindow(tokensBefore: tokensBefore);
    }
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
  Stream<ModelResponse> _streamStructuredResponse() async* {
    _throwIfRebuildFailed();
    // The same take-back and the same bounded wait after an error as a
    // plain turn; the format's own failures are not the engine failing.
    final text = _takingBackOnError(
      EngineTurn(text: session.getResponseAsync(), end: null),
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
    await _runDeferredTrim();
    final tokensBefore = _tokensNow();
    _streaming = true;
    try {
      yield* body();
    } finally {
      _streaming = false;
      // The engine is asked once more after the turn, whatever its end.
      _syncWindow(tokensBefore: tokensBefore);
    }
  }

  /// The trim a message queued during a streamed turn put off: the stream
  /// has ended, so the messages queued since (a tool response with its call
  /// among them) are kept and replayed together.
  Future<void> _runDeferredTrim() async {
    if (!_trimDeferred) return;
    // Cleared only once the trim ran: a count that throws leaves it for the
    // retry, which must not send the queued messages over the limit.
    await _trimBeforeTurn(null, incoming: 0);
    _trimDeferred = false;
  }

  void _throwIfRebuildFailed() {
    if (_failedRebuild case (:final error, :final stack)) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  Stream<ModelResponse> _streamCoreResponse() async* {
    edgeAiLog('InferenceChat: Starting async stream generation');
    final buffer = StringBuffer();

    // The text this turn commits to the model's history, counted at its end
    // (a tool call is counted when it is committed).
    final committed = <Message>[];

    // Smart function handling mode - continuous scanning for JSON patterns
    String funcBuffer = '';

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
    // anything else is plain text and streams normally. Other formats are
    // excluded by the guard below, so this first-char probe only ever runs for
    // the passthrough format — it never misfires on a text-stream format's
    // JSON-ish output. A turn may also be prose and then a call: Gemma 4 often
    // writes a sentence before it calls a tool. The call then arrives as a
    // chunk of its own, a `tool_calls` object with no content
    // (isSdkToolCallChunk), which is taken out of the stream before the
    // thinking filter; the prose streams, and the call is surfaced at
    // end-of-stream like any other. Such a chunk is kept, and surfaced as text
    // if no call can be read from it. Without this guard (calls not handled)
    // such a chunk stays in the text as JSON. The prose written before a call
    // is not recorded in history (see toolCallsRawForHistory).
    final bool sdkPassthrough =
        _sdkPassthrough &&
        tools.isNotEmpty &&
        supportsFunctionCalls &&
        toolChoice != ToolChoice.none &&
        session is RawSdkResponseSession;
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
    final turn = startEngineTurn(session);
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

        // Gemma 4 SDK-passthrough classification (see `sdkPassthrough` above).
        // Runs before the generic funcBuffer scanning, which is a no-op for the
        // passthrough format anyway (it never detects a call in the text stream).
        if (sdkPassthrough) {
          if (sdkSwallow) {
            // Inside a tool-call JSON stream — swallow every token.
            sdkSwallowed.write(token);
            continue;
          }
          if (!sdkClassified) {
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
                // so tool response from caller comes AFTER in history order
                final toolCallMessage = Message.toolCall(
                  // FunctionGemma's prefix may have streamed before the
                  // buffer started.
                  text: _functionGemmaText
                      ? _functionGemmaCallText('$buffer$funcBuffer')
                      : funcBuffer,
                  calls: allCalls,
                );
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
              shouldAddToBuffer =
                  false; // Don't add to main buffer while we determine if it's JSON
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
          // not part of it (see toolCallsRawForHistory).
          final cleanRaw = toolCallsRawForHistory(raw);
          final toolCallMessage = Message.toolCall(
            text: cleanRaw,
            calls: allCalls,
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
          final toolCallMessage = Message.toolCall(
            text: _functionGemmaText
                ? _functionGemmaCallText(contentToCheck)
                : contentToCheck,
            calls: allCalls,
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
        // No event for a failed rebuild; the window reads as it now is.
        _adoptWindow();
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
      if (!await rebuild(_recreateSessionWithReducedChunks)) return;
      _syncWindow(
        kind: ChatContextWindowChangeKind.trimmed,
        tokensBefore: used,
      );
      edgeAiLog('InferenceChat: Session recreated successfully');
    }

    // Clear model history for single-turn models (e.g., FunctionGemma)
    // BUT only if this was NOT a function call - we need context for tool response
    if (_isSingleTurnModel && !emittedFunctionCall) {
      edgeAiLog(
        'InferenceChat: Single-turn model detected (text response), clearing model history...',
      );
      final tokensBefore = _tokensNow();
      _modelHistory.clear();
      _prefixes.clear();
      _currentTokens = 0;
      _toolsInstructionSent = false;

      // Recreate session to clear native state
      final reset = await rebuild(() async {
        await session.close();
        session = await sessionCreator!();
      });
      if (reset) {
        _syncWindow(
          kind: ChatContextWindowChangeKind.singleTurnReset,
          tokensBefore: tokensBefore,
        );
      }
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
        await for (final r in generateChatResponseAsync()) {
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

  /// What [message] adds to [currentTokens]: its text as the session counts
  /// it, plus [_tokensPerImage] per image. Audio is not counted.
  Future<int> _tokensOf(Message message) async =>
      await session.sizeInTokens(message.text) +
      _imageCount(message) * _tokensPerImage;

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

  /// A new session holding the prefixes and [_modelHistory].
  Future<void> _replayIntoNewSession() async {
    await session.close();
    session = await sessionCreator!();
    for (final prefix in _prefixes) {
      await session.addQueryChunk(prefix);
    }
    for (final message in _modelHistory) {
      await session.addQueryChunk(message);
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
      // No event for a failed rebuild; the window reads as it now is.
      _adoptWindow();
      rethrow;
    }
    _syncWindow(kind: ChatContextWindowChangeKind.trimmed, tokensBefore: used);
  }

  /// Rebuilds the session after a reply took the count to
  /// `maxTokens - tokenBuffer`, from the history left after dropping its
  /// oldest exchanges until the count is below it.
  Future<void> _recreateSessionWithReducedChunks() async {
    // A session that keeps the transcript itself is rebuilt from it: the
    // engine owns what fits its context.
    final engineHistory = _hooks.history(_engine(session));
    if (engineHistory != null) {
      final kept = List.of(engineHistory);
      await session.close();
      session = await sessionCreator!();
      for (final message in kept) {
        await (_hooks.addQueryChunk(_engine(session), message) ??
            session.addQueryChunk(message));
      }
      await _hooks.replayFinished(_engine(session));
      return;
    }

    final plan = (await _planDrop(incoming: 0, keep: _keepFrom(null)))!;
    _drop(plan.count, plan.tokens);
    await _replayIntoNewSession();
  }

  void _resetHistory() {
    _stagedFrom = null;
    _trimDeferred = false;
    _fullHistory.clear();
    _prefixes.clear();
    _modelHistory.clear();
    _currentTokens = 0;
    _toolsInstructionSent = false;
  }

  /// Starts the chat over on a new session, replaying [replayHistory] into
  /// it when given. A replay that throws does not leave a partly staged
  /// conversation: the chat starts over on another new session, empty, and
  /// the error is rethrown.
  ///
  /// Sends one event to [contextWindowChanges] when the window start ends up
  /// elsewhere than it was before the call: after the replay when there is
  /// one (none for the replayed messages), and also when the new session or
  /// the recovery fails, unless the engine cannot be read then. Its kind is
  /// [ChatContextWindowChangeKind.cleared], or
  /// [ChatContextWindowChangeKind.engineReported] when the engine reports a
  /// start that is not core's. Its snapshot has no dropped range: the old
  /// history's indices are not the new one's.
  Future<void> clearHistory({List<Message>? replayHistory}) async {
    _ensureWindowBaseline();
    final tokensBefore = _tokensNow();
    _resetHistory();
    try {
      await session.close();
      session = await sessionCreator!();
    } catch (_) {
      // The history is already gone: that is a clear, not the engine's move.
      _syncWindow(
        kind: ChatContextWindowChangeKind.cleared,
        tokensBefore: tokensBefore,
      );
      rethrow;
    }
    _failedRebuild = null;
    if (replayHistory == null) {
      _syncWindow(
        kind: ChatContextWindowChangeKind.cleared,
        tokensBefore: tokensBefore,
      );
      return;
    }
    // One event for the whole clear, sent once the replayed messages are in
    // (the snapshot holds them): none of them sends its own.
    Object? failure;
    StackTrace? failureStack;
    _windowMuted++;
    try {
      for (final message in replayHistory) {
        await addQueryChunk(message);
      }
      await _hooks.replayFinished(_engine(session));
      // The replayed messages are history, not a turn being queued: a later
      // trim may drop them and a failed turn does not take them back.
      _stagedFrom = null;
    } catch (error, stack) {
      failure = error;
      failureStack = stack;
    } finally {
      _windowMuted--;
    }
    if (failure == null) {
      _syncWindow(
        kind: ChatContextWindowChangeKind.cleared,
        tokensBefore: tokensBefore,
      );
      return;
    }
    try {
      _resetHistory();
      try {
        await session.close();
        session = await sessionCreator!();
      } finally {
        // Sent whether or not the new session came up: the history is gone.
        _syncWindow(
          kind: ChatContextWindowChangeKind.cleared,
          tokensBefore: tokensBefore,
        );
      }
      await _hooks.replayFailed(_engine(session), failure);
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
    Error.throwWithStackTrace(failure, failureStack!);
  }

  bool get supportsImages => supportImage;

  int get imageMessageCount => fullHistory.where((msg) => msg.hasImage).length;

  Future<void> stopGeneration() {
    _stopAskedThisTurn = true;
    return session.stopGeneration();
  }

  /// Closes the session and [contextWindowChanges]; the chat sends no more
  /// events afterwards.
  Future<void> close() {
    _closed = true;
    unawaited(_windowController.close());
    return session.close();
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
  /// holds, or null when the engine cannot say. Core asks after every queued
  /// message, turn and rebuild.
  ///
  /// [coreStart] is core's own value: the messages it has dropped from the
  /// front of the history. It is null when the engine keeps its own
  /// transcript ([history]), because core cannot map its drops onto that
  /// list. The default returns [coreStart]; an engine that evicts messages
  /// by itself, or cannot tell what it holds, overrides this. A value
  /// outside `0..history.length` is treated as unknown.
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
/// Messages are in the form the app gave them: neither Qwen3's ` /no_think`
/// nor the tools prompt is in them.
///
/// Experimental: may change in a minor release while the API settles.
@experimental
final class ChatContextWindow {
  ChatContextWindow._({
    required this.history,
    required this.start,
    required this.tokens,
    required this.maxTokens,
    required this.change,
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

  /// [InferenceChat.currentTokens]: the engine's count, or core's estimate.
  final int tokens;

  /// The chat's `maxTokens`, the context window the count is held against.
  final int maxTokens;

  /// What produced this snapshot; set on those [InferenceChat.contextWindowChanges]
  /// delivers, null on [InferenceChat.contextWindow].
  final ChatContextWindowChange? change;
}

/// What moved a [ChatContextWindow]: see [ChatContextWindow.change].
///
/// Experimental: may change in a minor release while the API settles.
@experimental
final class ChatContextWindowChange {
  ChatContextWindowChange._({
    required this.kind,
    required this.droppedStart,
    required this.droppedEnd,
    required this.tokensBefore,
  });

  /// What changed the window.
  final ChatContextWindowChangeKind kind;

  /// `history[droppedStart, droppedEnd)` left the window, as indices of the
  /// snapshot's [ChatContextWindow.history]. Null when no range of it did:
  /// after [InferenceChat.clearHistory] (the history itself was replaced),
  /// whether the event says [ChatContextWindowChangeKind.cleared] or the
  /// engine reported the new start, and when the start was or became unknown
  /// or moved back.
  final int? droppedStart;

  /// See [droppedStart].
  final int? droppedEnd;

  /// [InferenceChat.currentTokens] before the change.
  final int tokensBefore;
}

/// What changed an [InferenceChat]'s [ChatContextWindow].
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

  /// The engine reported a start that is not core's own
  /// ([ChatTurnHooks.contextWindowStart]).
  engineReported,
}

/// A broadcast stream whose listeners' callbacks cannot throw into the
/// chat: a throwing one is printed, and the turn that caused the event goes on.
final class _ListenerGuardedStream<T> extends Stream<T> {
  _ListenerGuardedStream(this._source);

  final Stream<T> _source;

  @override
  bool get isBroadcast => true;

  @override
  StreamSubscription<T> listen(
    void Function(T event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _source.listen(
    onData == null
        ? null
        : (event) {
            try {
              onData(event);
            } catch (error) {
              // ignore: avoid_print
              print(
                '[flutter_edge_ai] WARNING: a contextWindowChanges listener '
                'threw ($error); the chat is not affected.',
              );
            }
          },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

/// [InferenceChat.session] read before the chat has one.
final class _NoSessionError extends StateError {
  _NoSessionError()
    : super('This chat has no session yet: call initSession() first.');
}
