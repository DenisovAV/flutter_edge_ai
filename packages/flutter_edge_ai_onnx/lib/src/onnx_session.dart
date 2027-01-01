// ORT-GenAI `InferenceModelSession` (hardened plan Phase 3, Task 2): text,
// and images and audio for a model loaded to take them. Shape mirrors `FfiInferenceModelSession`
// (`flutter_edge_ai_litertlm/lib/src/adapter/ffi_inference_model.dart`) but drives
// [GenAiClient] instead of the LiteRT-LM conversation handle.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/engine.dart';

import 'chat_messages.dart';
import 'ffi/gen_ai_client.dart' as runtime show GenAiFfiClient;
import 'gen_ai_client.dart';
import 'onnx_media.dart';
import 'onnx_sampling.dart';

/// `InferenceModelSession` over ORT-GenAI. Buffers query chunks (raw text —
/// Task 3 routes onnx through the SDK-owns-templates path, so no manual turn
/// markers land in the buffer) until [getResponse]/[getResponseAsync] drains
/// them into one [GenAiTurn].
///
/// A session built with this constructor takes text only: an image or audio
/// message is refused ([validateMessage]). `OnnxInferenceModel` opens its
/// sessions for images and audio when the model was loaded with them.
base class OnnxSession extends InferenceModelSession {
  OnnxSession({
    required GenAiClient client,
    required ModelType modelType,
    required ModelFileType fileType,
    String? systemInstruction,
    int? maxOutputTokens,
    SamplingParams sampling = const SamplingParams(),
    int? sessionId,
    required VoidCallback onClose,
  }) : this._(
         null,
         null,
         onnxTextOnly,
         client: client,
         modelType: modelType,
         fileType: fileType,
         systemInstruction: systemInstruction,
         maxOutputTokens: maxOutputTokens,
         sampling: sampling,
         sessionId: sessionId,
         onClose: onClose,
       );

  OnnxSession._(
    this._guidance,
    this._repetitionPenalty,
    this._media, {
    required this.client,
    required this.modelType,
    required this.fileType,
    this.systemInstruction,
    this.maxOutputTokens,
    this.sampling = const SamplingParams(),
    this.sessionId,
    required this.onClose,
  });

  /// The JSON schema ORT-GenAI's guidance enforces on every reply of this
  /// session, set on its generator; null = unguided. Only
  /// [openOnnxSession] sets it.
  final String? _guidance;

  /// ORT-GenAI's `repetition_penalty` for this session's generator; null =
  /// the model's `genai_config.json` value. Only [openOnnxSession] sets it.
  final double? _repetitionPenalty;

  final OnnxMedia _media;

  /// The images of this session's context, for a model whose context
  /// holds one at a time ([OnnxOneImage]): [_imagesHeld] the worker's
  /// history held at its last report, [_imagesInFlight] those of turns sent
  /// and not reported yet, [_imagesStaged] those staged and not sent. Their
  /// sum is never below what the next prompt hands the processor: a turn
  /// can only keep its own images, and its report can only lower the sum.
  /// Only a message that reaches the prompt counts (not a `systemInfo` or
  /// `thinking` one). A client other than [GenAiFfiClient] sends no report,
  /// so there [_imagesInFlight] only grows: on the safe side, and no such
  /// client takes media today.
  int _imagesHeld = 0;
  int _imagesInFlight = 0;
  int _imagesStaged = 0;

  /// The role of the last staged message, and the images of the run of
  /// staged messages of that role: one turn of the chat template.
  String? _runRole;
  int _runImages = 0;

  /// Which generator this session drives: null is the legacy singleton
  /// session (`createSession`), any other value an `openSession` session with
  /// a generator — and KV cache — of its own.
  final int? sessionId;

  final GenAiClient client;
  final ModelType modelType;
  final ModelFileType fileType;
  final String? systemInstruction;
  final int? maxOutputTokens;

  /// What the caller set; unset fields keep the model's `genai_config.json`.
  final SamplingParams sampling;
  final VoidCallback onClose;

  final StringBuffer _queryBuffer = StringBuffer();

  /// What [_queryBuffer] holds, message by message, as the chat template's
  /// messages ([onnxChatMessage]): a turn on a fresh generator that replays
  /// a history sends them by role.
  /// A message's images and clip go with it (`onnxMediaEntries`).
  final List<Map<String, Object>> _stagedMessages = [];

  /// Whether a tool call is among [_stagedMessages].
  bool _stagedToolCall = false;

  /// True until the first [getResponse]/[getResponseAsync] call completes —
  /// tells the worker to (re)create the generator and, if set, send
  /// [systemInstruction] as the `system` role. Later turns rely on the
  /// persistent generator's KV cache, same posture as every other
  /// raw-mode (SDK-owns-history) engine; a [GenAiFfiClient]'s worker also
  /// starts a session whose first turn it never ran on the next turn it
  /// gets (`SessionTurns.startsSession`).
  bool _isFirstTurn = true;

  /// How many turns [_drainTurn] has taken: a first turn the worker never
  /// ran puts [_isFirstTurn] back only while it is still the last one taken.
  int _drains = 0;

  /// True while a turn currently streaming has had [stopGeneration] called
  /// on it.
  bool _stoppedThisTurn = false;

  /// Set after a turn that was cut short by [stopGeneration] — forces the
  /// NEXT turn to start a fresh generator (fresh KV cache) instead of
  /// continuing the live one.
  ///
  /// A stopped generation leaves the generator's KV cache holding a
  /// DANGLING, incomplete assistant turn — no closing template tag, no
  /// natural stop token. Continuing generation on top of it (as a normal
  /// next turn would) lets the model resume finishing that abandoned
  /// sentence instead of answering the new prompt (verified on the macOS
  /// host smoke: turn 3 bled turn 2's cut-off "rock cycle" answer after a
  /// mid-stream stop). Forcing a reset trades away KV-cache reuse across
  /// that one boundary for correctness — the ORT-GenAI analogue of core's
  /// F2 dangling-tool-call fix (`generateChatResponseWithTools` balancing a
  /// mid-stream error on a reused chat).
  bool _forceResetOnNextTurn = false;

  void _assertNotClosed() {
    if (isClosing) {
      throw StateError('Session is closed');
    }
  }

  /// Refuses a message this session cannot send (`onnxMessageRefusal`).
  @override
  void validateMessage(Message message) {
    final staged = onnxChatMessage(
      message,
      modelType: modelType,
      fileType: fileType,
    );
    final refusal = onnxMessageRefusal(
      message,
      media: _media,
      imagesInTurn: staged?['role'] == _runRole ? _runImages : 0,
      imagesHeld: _imagesHeld + _imagesInFlight + _imagesStaged,
      content: staged?['content'],
      reachesPrompt: staged != null,
    );
    if (refusal != null) throw refusal;
  }

  @override
  Future<void> addQueryChunk(Message message) async {
    _assertNotClosed();
    validateMessage(message);
    final prompt = message.transformToReplayPrompt(
      type: modelType,
      fileType: fileType,
    );
    _queryBuffer.write(prompt);
    final images = onnxImagesOf(message).length;
    if (onnxChatMessage(message, modelType: modelType, fileType: fileType)
        case final staged?) {
      _stagedMessages.add({...staged, ...onnxMediaEntries(message)});
      if (staged['role'] != _runRole) {
        _runRole = staged['role'];
        _runImages = 0;
      }
      _runImages += images;
      _imagesStaged += images;
    }
    if (message.type == MessageType.toolCall) _stagedToolCall = true;
  }

  /// The turn of what was staged, and the history its fresh generator starts
  /// from. A turn on a fresh generator whose staged messages replay a
  /// history (core's rebuild, `clearHistory(replayHistory:)`, a Genkit
  /// request) sends them by role: the turns before the last as [seed], the
  /// last user turn as the prompt ([splitOnnxReplay]), so the model sees the
  /// conversation it had rather than one user message holding every turn.
  /// Any other turn — a live generator, nothing replayed, a client other
  /// than [GenAiFfiClient], which takes no history — sends everything staged
  /// as one user turn, as before.
  ///
  /// [unsent] is for a turn the worker never ran (stopped while it waited,
  /// a closed session or client, a dead worker): when the turn was the
  /// first and no later turn has been taken since, the next turn is the
  /// first again. A later turn taken before the report went out as a
  /// continuation; with a [GenAiFfiClient], whose turns all carry the system
  /// instruction, the worker starts the session on it, the system
  /// instruction in its context once, and the session goes on from it (with
  /// any other client that turn runs without the system instruction). A
  /// later turn the worker never ran changes nothing.
  /// Nothing staged is put back: core's chat replays a taken-back turn
  /// into a new session.
  ({
    GenAiTurn turn,
    List<Map<String, Object>>? seed,
    List<Uint8List> images,
    List<Uint8List> audios,
    int imagesSent,
    void Function() unsent,
  })
  _drainTurn() {
    final flat = _queryBuffer.toString();
    _queryBuffer.clear();
    final staged = List.of(_stagedMessages);
    _stagedMessages.clear();
    final startFresh = _isFirstTurn || _forceResetOnNextTurn;
    final replay = startFresh && client is runtime.GenAiFfiClient
        ? splitOnnxReplay(staged)
        : null;
    if (replay == null &&
        _stagedToolCall &&
        startFresh &&
        client is runtime.GenAiFfiClient) {
      print(onnxFlatReplayNotice()); // ignore: avoid_print
    }
    _stagedToolCall = false;
    final turn = GenAiTurn(
      userContent: replay?.prompt ?? flat,
      // Send the system instruction whenever a FRESH generator is created —
      // not only on the very first turn. `startFresh` also covers the
      // post-stop/post-cancel/post-error reset turn: that turn rebuilds the
      // generator with an empty KV cache, so a `_isFirstTurn`-only gate
      // silently drops the system prompt for the rest of the conversation
      // the first time the turn is interrupted (see `_forceResetOnNextTurn`).
      // [GenAiFfiClient] gets it on every turn: its worker puts it in the
      // context once, on the turn that starts the session there, which is
      // not this turn's flag alone when an earlier first turn never reached
      // it (see [unsent] below).
      systemInstruction: startFresh || client is runtime.GenAiFfiClient
          ? systemInstruction
          : null,
      isFirstTurn: startFresh,
      maxOutputTokens: maxOutputTokens,
      searchOptions: onnxSearchOptions(
        sampling,
        repetitionPenalty: _repetitionPenalty,
      ),
      sessionId: sessionId,
    );
    final wasFirstTurn = _isFirstTurn;
    final drain = ++_drains;
    _isFirstTurn = false;
    _forceResetOnNextTurn = false;
    _stoppedThisTurn = false;
    // The turn's media: the last user turn's of a replay, else every staged
    // message's, in order — the history's are in the seed.
    final media = replay?.promptMedia;
    final images = media == null
        ? onnxMediaOf(staged, onnxImagesKey)
        : onnxMediaOfMessage(media, onnxImagesKey);
    final audios = media == null
        ? onnxMediaOf(staged, onnxAudiosKey)
        : onnxMediaOfMessage(media, onnxAudiosKey);
    final sent = _imagesStaged;
    _imagesInFlight += sent;
    _imagesStaged = 0;
    _runRole = null;
    _runImages = 0;
    return (
      turn: turn,
      seed: replay?.seed,
      images: images,
      audios: audios,
      imagesSent: sent,
      unsent: () {
        if (wasFirstTurn && drain == _drains) _isFirstTurn = true;
      },
    );
  }

  /// Records whether [stopGeneration] was called during the turn that just
  /// finished streaming — see [_forceResetOnNextTurn]'s doc.
  void _noteGenerationFinished() {
    if (_stoppedThisTurn) _forceResetOnNextTurn = true;
  }

  @override
  Future<String> getResponse() async => getResponseAsync().join();

  // Lazy, as before: the query is drained, and a closed session fails, when
  // the stream is listened to.
  @override
  Stream<String> getResponseAsync() async* {
    yield* startTurn().text;
  }

  /// One turn, with how it ended and its numbers when the client can say (a
  /// [GenAiFfiClient]; any other client gives null for them). The end is
  /// exact except after a failure, when `exactEnd` is null; `metrics` is null
  /// for a turn that failed, was stopped or was closed. A turn of a
  /// session closed while it ran ends [TurnEnd.closed]; one that
  /// [stopGeneration] or a cancelled subscription stopped,
  /// [TurnEnd.stopped]; otherwise the worker's end-of-sequence, output or
  /// context limit. A failed turn's error is on the text, and its end is
  /// [TurnEnd.closed], as core's own structured session reports a turn that
  /// failed to start (never read after an error).
  ///
  /// What a turn leaves behind is settled by the worker of a
  /// [GenAiFfiClient] before it serves anything else (`afterTurn`), so that a
  /// turn that streamed text stays in the model's context exactly as core's
  /// chat keeps it: an end of sequence is kept, and so is an unguided turn at
  /// `maxOutputTokens`; a stop, a guided turn at its cap and a window filled
  /// during decode keep their exchange — the prompt and the reply as far as
  /// the user saw it, closed with the model's end-of-turn token where there
  /// is room for it; a refused prompt, a failure and a close are rewound, so
  /// the session keeps its earlier turns without this one. A guided
  /// session's grammar starts again either way. With any
  /// other client the session itself starts the next turn fresh after a stop
  /// or a failure.
  ///
  /// A prompt that does not fit is refused: the text ends with a
  /// [ContextLimitException] and the turn ends [TurnEnd.contextLimit], on a plain and a
  /// guided session alike, and nothing of the turn is kept — the prompt never
  /// reaches the generator (design 2.6.0 §3: an error with `contextLimit` is
  /// a refused input, whose messages core's chat takes back).
  ///
  /// The turn is sent when this is called, as core's chat and structured
  /// session expect; listen to [EngineTurn.text] right away. A text never
  /// listened to cannot stop the turn, which then decodes to its end.
  ///
  /// Turns of one session may overlap: each is queued behind the last, and
  /// a first turn the worker never runs (stopped while it waits) leaves the
  /// session to the next turn the worker gets, which a [GenAiFfiClient]'s
  /// worker starts with the system instruction, whether it was started
  /// before or after that report. With any other client a turn started
  /// before the report runs without it.
  @override
  EngineTurn startTurn() {
    _assertNotClosed();
    final (:turn, :seed, :images, :audios, :imagesSent, :unsent) = _drainTurn();
    final started = startGenAiTurn(
      client,
      turn,
      guidance: _guidance,
      seedHistory: seed,
      images: images,
      audios: audios,
    );
    final workerEnd = started.end;
    // The worker's report settles the count, whether or not the text is
    // listened to: the images its history holds now, or null for a turn
    // the worker never ran, whose images are released; [unsent] then says
    // whether the next turn is the first again.
    final accounted = started.imagesHeld?.then((held) {
      _imagesInFlight -= imagesSent;
      if (held != null) {
        _imagesHeld = held;
      } else {
        unsent();
      }
    });
    return EngineTurn(
      text: _streamTurn(started.text, workerEnd, accounted: accounted),
      end: workerEnd?.then((end) => isClosing ? TurnEnd.closed : end),
      // `closed` without a close of this session is a turn that failed.
      exactEnd: workerEnd?.then(
        (end) => isClosing
            ? TurnEnd.closed
            : end == TurnEnd.closed
            ? null
            : end,
      ),
      metrics: started.metrics?.then((metrics) => isClosing ? null : metrics),
    );
  }

  /// [text] as the turn's stream. It ends once [accounted] (the worker's
  /// report of the session's images) is in, so a message staged after the
  /// stream ends is checked against the new count. The report comes with
  /// the turn's end, before the text closes (after it only when the send
  /// itself failed), so this barely waits.
  Stream<String> _streamTurn(
    Stream<String> text,
    Future<TurnEnd>? end, {
    required Future<void>? accounted,
  }) async* {
    final genSw = Stopwatch()..start();
    int? firstChunkMs;
    var chunkCount = 0;
    var completedNormally = false;
    try {
      await for (final chunk in text) {
        firstChunkMs ??= genSw.elapsedMilliseconds;
        chunkCount++;
        yield chunk;
      }
      completedNormally = true;
      _logGenerationStats(genSw, firstChunkMs, chunkCount);
      await accounted;
    } on Object {
      await accounted;
      rethrow;
    } finally {
      // Only for a client whose worker does not settle its turns (end ==
      // null): a turn that did not complete normally — a mid-stream native
      // error, or the consumer cancelling the subscription (barge-in,
      // breaking out of `await for`, which Dart unwinds through this
      // finally block) — leaves the generator's KV cache holding the same
      // kind of dangling, incomplete assistant turn an explicit
      // stopGeneration() does. Force the next turn to start a fresh
      // generator either way (see `_forceResetOnNextTurn`'s doc).
      if (end == null) {
        if (!completedNormally) _forceResetOnNextTurn = true;
        _noteGenerationFinished();
      }
    }
  }

  void _logGenerationStats(Stopwatch sw, int? firstChunkMs, int chunks) {
    final total = sw.elapsedMilliseconds;
    if (firstChunkMs == null || chunks == 0) {
      edgeAiLog(
        '[OnnxSession/perf] generation total: ${total}ms (no chunks emitted)',
      );
      return;
    }
    final decodeMs = total - firstChunkMs;
    edgeAiLog(
      '[OnnxSession/perf] generation total: ${total}ms '
      '(prefill ${firstChunkMs}ms + decode ${decodeMs}ms over $chunks chunks)',
    );
  }

  // `async` so a client whose countTokens throws synchronously still fails
  // through the returned Future, as GenAiFfiClient.countTokens does.
  @override
  Future<int> sizeInTokens(String text) async => client.countTokens(text);

  /// What ORT-GenAI's generator of this session holds
  /// (`OgaGenerator_GetSequenceCount`): 0 before the first turn. Null when the
  /// next turn has to rebuild the context from the conversation's text, and
  /// for a client other than [GenAiFfiClient]. Waits for any running turn of
  /// the model, another session's too; a [StateError] when the session closes
  /// meanwhile.
  @override
  Future<int?> contextTokens() async {
    _assertNotClosed();
    final tokens = await genAiContextTokens(client, sessionId: sessionId);
    _assertNotClosed();
    return tokens;
  }

  @override
  Future<void> stopGeneration() {
    // A closed legacy session shares its key with the session that replaced
    // it, so its stop would stop that session's turn; closeSession stops this
    // session's own turn through the client.
    if (isClosing) return Future.value();
    _stoppedThisTurn = true;
    return client.stopGeneration(sessionId: sessionId);
  }

  @override
  SessionMetrics getSessionMetrics() {
    final stats = client.generationStatsOf(sessionId);
    if (stats == null) return SessionMetrics();
    return SessionMetrics(
      inputTokens: stats.promptTokens,
      outputTokens: stats.generatedTokens,
      totalTokens: stats.promptTokens + stats.generatedTokens,
      tokensPerSecond: stats.tokensPerSecond,
    );
  }

  /// Completes once the worker has reset the session; core runs it once,
  /// and every [close] call shares it. createSession() closes the previous
  /// singleton session before creating a new one, and a caller may also
  /// close it directly without awaiting; the new session's requests must
  /// still reach the worker after that reset (it releases the session's LoRA
  /// adapter).
  @override
  Future<void> closeSession() async {
    _queryBuffer.clear();
    _stagedMessages.clear();
    _stagedToolCall = false;
    _imagesStaged = 0;
    _runRole = null;
    _runImages = 0;
    // Stop any turn still streaming BEFORE asking the worker to tear down
    // the generator — resetSession()/close() on the client race an
    // in-flight generate() on the worker side (the ORT-GenAI analogue of
    // the litertlm FFI engine's "close previous conversation before
    // creating a new one" ordering). The worker itself also stops the turn
    // in flight when a reset or close arrives, and serves one request at a
    // time, so it never frees a handle a suspended generation still holds
    // (defense-in-depth, see `serveGenAiWorker` in gen_ai_worker.dart), but
    // sending the stop first here keeps this session from sitting on an
    // abandoned decode any longer than necessary.
    try {
      await client.stopGeneration(sessionId: sessionId);
      await client.resetSession(sessionId: sessionId);
    } finally {
      // Even when a custom client throws: the model must not keep a cap slot
      // for a session that is closed.
      onClose();
    }
  }
}

/// An [OnnxSession] of [sessionId] (null = the legacy `createSession`
/// session): every reply held to [jsonSchema] by ORT-GenAI's guidance when it
/// is set, decoded with [repetitionPenalty], and the images and audio [media]
/// says it takes (unset: text only). A schema needs a [GenAiFfiClient] whose
/// host has guidance (`guidanceRefusalOf`);
/// `OnnxInferenceModel.openEngineSession` checks that first. Not exported.
OnnxSession openOnnxSession({
  required GenAiClient client,
  required ModelType modelType,
  required ModelFileType fileType,
  String? systemInstruction,
  int? maxOutputTokens,
  SamplingParams sampling = const SamplingParams(),
  required int? sessionId,
  required VoidCallback onClose,
  String? jsonSchema,
  double? repetitionPenalty,
  OnnxMedia media = onnxTextOnly,
}) {
  if ((media.image || media.audio) && systemInstruction != null) {
    if (onnxMarkerIn(systemInstruction, media) case final marker?) {
      throw ArgumentError(
        "holds $marker, which this model's multimodal processor reads as the "
            'place of an image or a clip in every prompt of the session: '
            'remove it from the text',
        'systemInstruction',
      );
    }
  }
  return OnnxSession._(
    jsonSchema,
    repetitionPenalty,
    media,
    client: client,
    modelType: modelType,
    fileType: fileType,
    systemInstruction: systemInstruction,
    maxOutputTokens: maxOutputTokens,
    sampling: sampling,
    sessionId: sessionId,
    onClose: onClose,
  );
}
