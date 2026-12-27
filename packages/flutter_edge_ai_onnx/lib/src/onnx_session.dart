// ORT-GenAI `InferenceModelSession` (hardened plan Phase 3, Task 2): text,
// and images and audio for a model loaded to take them. Shape mirrors `FfiInferenceModelSession`
// (`flutter_edge_ai_litertlm/lib/src/adapter/ffi_inference_model.dart`) but drives
// [GenAiClient] instead of the LiteRT-LM conversation handle.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/engine.dart';

import 'chat_messages.dart';
import 'ffi/gen_ai_client.dart';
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
         _textOnly,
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

  /// What this session takes besides text: images, audio, at most
  /// `maxImages` images a message, whether its model takes one audio clip
  /// (`onnxOneClipPerConversation`) or one image (`onnxOneImageVisionEncoder`)
  /// per conversation, and the media markers its text may not hold
  /// (`onnxMediaMarkers`). Only [openOnnxSession] sets anything but text.
  final OnnxSessionMedia _media;

  /// Audio clips and images staged and not sent yet, and those sent in turns
  /// whose exchange the worker kept: what a model that takes one clip or one
  /// image per conversation counts.
  int _clipsStaged = 0;
  int _clipsSent = 0;
  int _imagesStaged = 0;
  int _imagesSent = 0;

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
  /// raw-mode (SDK-owns-history) engine.
  bool _isFirstTurn = true;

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

  /// Refuses a message this session cannot send, before anything is staged:
  /// video always, an image or audio the session does not take
  /// ([UnsupportedError]: a model loaded without `supportImage` or
  /// `supportAudio`, or a session opened without them); an image that is not
  /// JPEG or PNG, a clip that is not WAV, MP3 or FLAC, or more images in one
  /// message than the model's `maxNumImages` (unset: 1), as LiteRT-LM counts
  /// them natively ([ArgumentError] on `message`); and, on a model whose
  /// processor takes one clip per prompt (Gemma 4), a second clip in one
  /// conversation ([UnsupportedError]): every turn that brings media
  /// replays the whole conversation. So, on a model whose vision encoder has
  /// a fixed batch of 1 (InternVL3), is a second image in one conversation.
  /// In a session that takes media, text holding a marker the model's
  /// processor counts as an image's or a clip's place is refused
  /// ([ArgumentError] on `message`): the processor would count it in every
  /// later prompt.
  @override
  void validateMessage(Message message) {
    final refusal = onnxMessageRefusal(
      message,
      supportImage: _media.image,
      supportAudio: _media.audio,
      maxImages: _media.maxImages,
      clipHeld: _media.oneClip && _clipsStaged + _clipsSent > 0,
      oneImage: _media.oneImage,
      imagesHeld: _imagesStaged + _imagesSent,
      // A reply the model wrote is replayed as it is: only the app's own
      // text is held to the markers.
      content: message.isUser ? message.text : null,
      markers: _media.markers,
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
    if (onnxChatMessage(message, modelType: modelType, fileType: fileType)
        case final staged?) {
      _stagedMessages.add({...staged, ...onnxMediaEntries(message)});
    }
    if (message.hasAudio) _clipsStaged++;
    _imagesStaged += onnxImagesOf(message).length;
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
  ({
    GenAiTurn turn,
    List<Map<String, Object>>? seed,
    List<Uint8List> images,
    List<Uint8List> audios,
  })
  _drainTurn() {
    final flat = _queryBuffer.toString();
    _queryBuffer.clear();
    final staged = List.of(_stagedMessages);
    _stagedMessages.clear();
    final startFresh = _isFirstTurn || _forceResetOnNextTurn;
    final replay = startFresh && client is GenAiFfiClient
        ? splitOnnxReplay(staged)
        : null;
    if (replay == null &&
        _stagedToolCall &&
        startFresh &&
        client is GenAiFfiClient) {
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
      systemInstruction: startFresh ? systemInstruction : null,
      isFirstTurn: startFresh,
      maxOutputTokens: maxOutputTokens,
      searchOptions: onnxSearchOptions(
        sampling,
        repetitionPenalty: _repetitionPenalty,
      ),
      sessionId: sessionId,
    );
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
    _clipsSent += _clipsStaged;
    _clipsStaged = 0;
    _imagesSent += _imagesStaged;
    _imagesStaged = 0;
    return (turn: turn, seed: replay?.seed, images: images, audios: audios);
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
  @override
  EngineTurn startTurn() {
    _assertNotClosed();
    final clipsBefore = _clipsSent;
    final imagesBefore = _imagesSent;
    final (:turn, :seed, :images, :audios) = _drainTurn();
    final clips = _clipsSent - clipsBefore;
    final sentImages = _imagesSent - imagesBefore;
    final started = startGenAiTurn(
      client,
      turn,
      guidance: _guidance,
      seedHistory: seed,
      images: images,
      audios: audios,
    );
    // The turn's media count only while the worker keeps its exchange:
    // one it takes back (a refused prompt, a failure, a stop that streamed
    // no text) gives them back, as core's chat takes such a turn back.
    if (clips > 0 || sentImages > 0) {
      unawaited(
        started.kept?.then((kept) {
          if (kept) return;
          _clipsSent -= clips;
          _imagesSent -= sentImages;
        }),
      );
    }
    final workerEnd = started.end;
    return EngineTurn(
      text: _streamTurn(started.text, workerEnd),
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

  Stream<String> _streamTurn(Stream<String> text, Future<TurnEnd>? end) async* {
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
    _clipsStaged = 0;
    _imagesStaged = 0;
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

/// What an [OnnxSession] takes besides text: images ([image]), audio
/// ([audio]), at most [maxImages] images a message, one clip ([oneClip])
/// or one image ([oneImage]) per conversation, and the media [markers] its
/// text may not hold.
typedef OnnxSessionMedia = ({
  bool image,
  bool audio,
  int maxImages,
  bool oneClip,
  bool oneImage,
  List<String> markers,
});

const OnnxSessionMedia _textOnly = (
  image: false,
  audio: false,
  maxImages: 1,
  oneClip: false,
  oneImage: false,
  markers: [],
);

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
  OnnxSessionMedia media = _textOnly,
}) {
  if ((media.image || media.audio) && systemInstruction != null) {
    for (final marker in media.markers) {
      if (systemInstruction.contains(marker)) {
        throw ArgumentError(
          'holds $marker, which this model\'s multimodal processor reads as '
              'the place of an image or a clip in every prompt of the '
              'session: remove it from the text',
          'systemInstruction',
        );
      }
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
