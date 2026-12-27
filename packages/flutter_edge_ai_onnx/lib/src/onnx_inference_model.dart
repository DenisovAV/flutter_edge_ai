// ORT-GenAI `InferenceModel` (hardened plan Phase 3, Task 2).
// Shape mirrors `FfiInferenceModel`
// (`flutter_edge_ai_litertlm/lib/src/adapter/ffi_inference_model.dart`)'s
// createSession singleton lane (issue #308 pattern) plus its open-session
// cap (`openEngineSession`, behind core's `openSession`); the base
// `InferenceModel.createChat` and core's `openChat`, which route through
// `createSession`/`openSession`, are inherited unchanged.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/engine.dart';

import 'ffi/gen_ai_client.dart';
import 'onnx_media.dart';
import 'onnx_sampling.dart';
import 'onnx_session.dart';

/// An ORT-GenAI model: one [GenAiClient] (and its worker isolate), the
/// legacy [createSession] session and any number of [openSession] sessions —
/// each with a generator of its own, turns served one at a time.
///
/// **Cost of an open session.** Every session that has had a turn holds one
/// ORT-GenAI generator whose KV cache is allocated in full at its first turn:
/// `max_length` (the model's [maxTokens]) × the cache size per token
/// (2 × layers × KV heads × head size × dtype size; 0.75 MiB for Phi-3.5-mini
/// int4, which the figures here are for) — 771 MiB at 1024
/// and 3077 MiB at 4096 for Phi-3.5-mini int4 on Linux CPU — resident from
/// then on; closing the session frees it. Windows gives it back to the OS;
/// on Linux the RSS did not fall at 512 to 2048. That is why
/// [maxConcurrentSessions] defaults to 2 on Android and iOS and to unlimited on
/// desktop.
///
/// It closes itself when its worker dies — an uncaught error, or the isolate
/// ended under it: later calls fail with the reason, and the close runs as
/// [close] runs it (its sessions, the client, [onClose], the close
/// listeners), once, so core drops its cached model. [close] afterwards joins
/// that close.
///
/// **Images and audio.** A model `OnnxEngine` loaded with `supportImage` or
/// `supportAudio` takes them in its sessions and chats: a session opened
/// with them (unset: the model's own), as `flutter_edge_ai_litertlm` decides
/// it. A model built with this constructor takes text only.
base class OnnxInferenceModel extends InferenceModel {
  OnnxInferenceModel({
    required GenAiClient client,
    required int maxTokens,
    required ModelType modelType,
    required PreferredBackend? activeBackend,
    ModelFileType fileType = ModelFileType.onnx,
    int? configTopK,
    int? maxConcurrentSessions,
    required VoidCallback onClose,
  }) : this._(
         _noMedia,
         client: client,
         maxTokens: maxTokens,
         modelType: modelType,
         activeBackend: activeBackend,
         fileType: fileType,
         configTopK: configTopK,
         maxConcurrentSessions: maxConcurrentSessions,
         onClose: onClose,
       );

  OnnxInferenceModel._(
    this._media, {
    required this.client,
    required this.maxTokens,
    required this.modelType,
    required this.activeBackend,
    this.fileType = ModelFileType.onnx,
    this.configTopK,
    this.maxConcurrentSessions,
    required this.onClose,
  }) {
    // A worker that dies on its own turns this model closed and tells its
    // listeners, so core drops its cached model and the next `getActiveModel`
    // builds a fresh one — instead of handing out this one, whose every call
    // would fail.
    final died = unexpectedExitOf(client);
    if (died != null) unawaited(died.then(_onWorkerDied));
  }

  final GenAiClient client;
  final ModelType modelType;

  /// `search.top_k` from the model's `genai_config.json`, when it sets one.
  final int? configTopK;

  @override
  final ModelFileType fileType;

  @override
  final int maxTokens;

  @override
  final PreferredBackend? activeBackend;

  /// What the model was loaded to take besides text, and where its encoders
  /// run. Only [createOnnxInferenceModel] sets anything but text.
  final OnnxModelMedia _media;

  /// The backend the vision encoder runs on: the one its `genai_config.json`
  /// section declares, else the decoder's (ORT-GenAI 0.20.0 sets the
  /// providers of the decoder only); null for a model loaded without images.
  @override
  PreferredBackend? get activeVisionBackend => _media.visionBackend;

  /// The backend the audio encoder runs on, as [activeVisionBackend]; null
  /// for a model loaded without audio.
  @override
  PreferredBackend? get activeAudioBackend => _media.audioBackend;

  /// What a session takes that was opened with [image] and [audio] (unset:
  /// the model's own).
  OnnxSessionMedia _sessionMedia(bool? image, bool? audio) => (
    image: onnxSessionTakes(openedWith: image, loaded: _media.image),
    audio: onnxSessionTakes(openedWith: audio, loaded: _media.audio),
    maxImages: _media.maxImages,
    oneClip: _media.oneClip,
    oneImage: _media.oneImage,
    markers: _media.markers,
  );

  /// Cap on concurrent [openSession] sessions; null = unlimited. The legacy
  /// [createSession] session does not count.
  final int? maxConcurrentSessions;

  /// Legacy hook run at the end of [closeModel], before core fires the close
  /// listeners — the engine passes a no-op; core registers its
  /// singleton-reset via [addCloseListener] instead (same split as
  /// `FfiInferenceModel`).
  final VoidCallback onClose;

  OnnxSession? _session;
  final Set<OnnxSession> _openSessions = {};

  /// [openSession] calls still loading their LoRA adapter: counted against
  /// [maxConcurrentSessions], not yet in [sessions].
  int _opening = 0;
  int _nextSessionId = 1;
  Completer<InferenceModelSession>? _createCompleter;

  /// The `loraPath` of the [createSession] call [_createCompleter] belongs to.
  String? _creatingLoraPath;

  /// Why the worker died, when it did; later calls quote it.
  String? _deathReason;

  @override
  InferenceModelSession? get session => _session;

  @override
  List<InferenceModelSession> get engineSessions => [
    ?_session,
    ..._openSessions,
  ];

  StateError _closedError() {
    final death = _deathReason;
    return StateError(
      death == null
          ? 'Model is closed. Create a new instance to use it again'
          : 'Model is closed because $death. Create a new instance to use it '
                'again',
    );
  }

  /// Opens a session with a generator of its own, independent of [session]
  /// and of every other open session: its history is not replayed, and
  /// closing it gives back its KV cache. Turns of different sessions are
  /// served one at a time.
  ///
  /// Throws [StateError] when [maxConcurrentSessions] sessions are already
  /// open. See the class doc for what an open session costs, and
  /// [createSession] for `loraPath`.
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
      :maxOutputTokens,
      :repetitionPenalty,
      :responseFormat,
    ) = request;
    if (isClosing) throw _closedError();
    _rejectUnsupported(loraPath);
    final cap = maxConcurrentSessions;
    if (cap != null && _openSessions.length + _opening >= cap) {
      throw StateError(
        'Max concurrent sessions ($cap) reached. Close an existing session '
        'before opening a new one. Each open session holds a KV cache that is '
        'allocated at its first turn: per token 2 x layers x KV heads x head '
        'size x dtype size (0.75 MiB for Phi-3.5-mini int4), times '
        'max_length ($maxTokens). The createSession session is not counted '
        'and holds a generator too.',
      );
    }
    final sampling = withSamplingTopK(
      SamplingParams(
        temperature: temperature,
        topK: topK,
        topP: topP,
        randomSeed: randomSeed,
      )..validate(),
      modelType: modelType,
      configTopK: configTopK,
    );
    // Core refuses a format this model cannot enforce before it calls here;
    // checked again, because guidance on a host without it would fail only
    // at the first turn.
    if (responseFormat != null) {
      if (guidanceRefusalOf(client) case final reason?) {
        throw ResponseFormatUnsupportedException(reason);
      }
    }
    // Before the adapter is bound: nothing that can throw may run between
    // the binding and the session that releases it at its close.
    final jsonSchema = responseFormat == null
        ? null
        : genAiGuidanceSchema(responseFormat);
    final sessionId = _nextSessionId++;
    if (loraPath != null) {
      _opening++;
      try {
        await acquireGenAiAdapter(client, sessionId: sessionId, path: loraPath);
      } catch (e) {
        // A close that overtook the load is the reason, not the client's
        // shutdown that followed from it; the load's own error goes with it.
        if (isClosing) {
          throw StateError('${_closedError().message} (loading $loraPath: $e)');
        }
        rethrow;
      } finally {
        _opening--;
      }
      // Closed meanwhile: the client's shutdown freed the adapter with the
      // model.
      if (isClosing) throw _closedError();
    }
    late final OnnxSession opened;
    opened = openOnnxSession(
      client: client,
      modelType: modelType,
      fileType: fileType,
      systemInstruction: systemInstruction,
      maxOutputTokens: maxOutputTokens,
      sampling: sampling,
      sessionId: sessionId,
      onClose: () => _openSessions.remove(opened),
      jsonSchema: jsonSchema,
      repetitionPenalty: repetitionPenalty,
      media: _sessionMedia(enableVisionModality, enableAudioModality),
    );
    _openSessions.add(opened);
    return opened;
  }

  /// ORT-GenAI's `repetition_penalty` search option, set when a session's
  /// generator is created. Only [GenAiFfiClient] is known to apply it.
  @override
  bool get supportsRepetitionPenalty => client is GenAiFfiClient;

  /// The whole dialect, through ORT-GenAI's guidance (llguidance, a
  /// `json_schema` on each open session's own generator), on a
  /// [GenAiFfiClient] on macOS arm64, Linux x64 and Windows x64 with
  /// `tokenizer.json` in the model directory. Refused elsewhere, with the
  /// reason: Windows ARM64 and Android arm64, whose archives include
  /// guidance, until each has passed its run; iOS, whose ORT-GenAI build has
  /// none; any other [GenAiClient]. `createSession` never takes a format.
  @override
  StructuredOutputSupport get engineStructuredOutputSupport =>
      switch (guidanceRefusalOf(client)) {
        final reason? => StructuredOutputSupport.none(reason),
        null => const StructuredOutputSupport(keywords: ResponseFormat.dialect),
      };

  /// [openChat]'s unset model type is this model's own (D8); images and
  /// audio are what the chat's session takes: the request's, unset the
  /// model's own, and only what the model was loaded with; the rest are
  /// core's defaults.
  @override
  ResolvedChatRequest resolveChatRequest(ChatRequest request) =>
      ResolvedChatRequest(
        modelType: request.modelType ?? modelType,
        supportImage: onnxSessionTakes(
          openedWith: request.supportImage,
          loaded: _media.image,
        ),
        supportAudio: onnxSessionTakes(
          openedWith: request.supportAudio,
          loaded: _media.audio,
        ),
        supportsFunctionCalls: request.supportsFunctionCalls ?? false,
        tools: request.tools,
        maxFunctionBufferLength:
            request.maxFunctionBufferLength ?? defaultMaxFunctionBufferLength,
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

  void _rejectUnsupported(String? loraPath) {
    if (loraPath != null && !loraPath.endsWith('.onnx_adapter')) {
      throw ArgumentError.value(
        loraPath,
        'loraPath',
        'is not an ORT-GenAI LoRA adapter: the ONNX GenAI path loads '
            '.onnx_adapter files (onnxruntime AdapterFormat), made for a base '
            'exported with LoRA inputs',
      );
    }
    // Checked here, as LiteRT-LM's adapter checks it, before the legacy
    // lane closes its live session: a path with no file must not cost it.
    if (loraPath != null && !File(loraPath).existsSync()) {
      throw ArgumentError.value(loraPath, 'loraPath', 'is not a file');
    }
  }

  /// [loraPath] is an ORT-GenAI LoRA adapter (`.onnx_adapter`, written with
  /// onnxruntime's `AdapterFormat`) for this model, which must have been
  /// exported with LoRA inputs. The adapter is loaded once per path and
  /// model, checked with one token through a generator that has it active
  /// (a generator as large as a session's, for that moment), and set on
  /// every generator the session creates; it stays the session's for its
  /// lifetime, and is unloaded once the last session using it is closed.
  /// Another session of the same model may have another adapter or none.
  ///
  /// A path that is not an `.onnx_adapter` or has no file is an
  /// [ArgumentError] on `loraPath` before anything else happens, as
  /// LiteRT-LM's adapter checks it, so on the legacy lane it does not cost
  /// the live session. A file ORT-GenAI cannot read as an adapter, and an
  /// adapter that does not fit the model (names, dtype or shapes of its LoRA
  /// inputs, or a model without them) are an [ArgumentError] too, found by
  /// the load and the check after the legacy lane has closed its previous
  /// session. Any other failure of the load or the check keeps its own
  /// error.
  ///
  /// A model whose adapter inputs (LoRA, DoRA, LoHa) have no default values
  /// is refused when it loads, before any backend is tried: `OnnxEngine`
  /// reads the decoder graph's input and initializer names and refuses an
  /// adapter input without one.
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
  }) async {
    if (isClosing) throw _closedError();
    _rejectUnsupported(loraPath);

    // Single-flight guard for concurrent callers; sequential calls fall
    // through and close the previous session before opening a fresh one —
    // same rationale as `FfiInferenceModel.createSession` (issue #308).
    if (_createCompleter case Completer<InferenceModelSession> completer) {
      // A joining caller gets the session being created, sampling and all;
      // one that asks for another adapter must not get a session with the
      // wrong one, or none, without a word.
      if (loraPath != _creatingLoraPath) {
        throw StateError(
          'createSession is already creating a session with '
          '${_creatingLoraPath == null ? 'no LoRA adapter' : 'the LoRA adapter $_creatingLoraPath'}; '
          'await it before creating one with '
          '${loraPath == null ? 'no adapter' : 'the adapter $loraPath'}',
        );
      }
      return completer.future;
    }
    // Decided before the live session is closed: a client that cannot load
    // adapters must not cost it.
    if (loraPath != null && client is! GenAiFfiClient) {
      throw UnsupportedError(
        '${client.runtimeType} cannot load a LoRA adapter: only '
        'GenAiFfiClient loads ORT-GenAI adapters (loraPath=$loraPath).',
      );
    }
    final completer = _createCompleter = Completer<InferenceModelSession>();
    _creatingLoraPath = loraPath;

    try {
      // Checked first: values it rejects must not cost the live session.
      final sampling = withSamplingTopK(
        SamplingParams(
          temperature: temperature,
          topK: topK,
          topP: topP,
          randomSeed: randomSeed,
        )..validate(),
        modelType: modelType,
        configTopK: configTopK,
      );

      // Legacy singleton lane: close the previous session (and, via its
      // close(), reset the client's live generator) BEFORE opening a fresh
      // one, so a new session never inherits stale KV-cache history.
      await _session?.close();

      StateError closedMeanwhile() {
        final death = _deathReason;
        return StateError(
          death == null
              ? 'Model was closed while creating a session'
              : 'Model was closed while creating a session, because $death',
        );
      }

      if (isClosing) throw closedMeanwhile();
      if (loraPath != null) {
        // After the previous session's close, whose reset released the
        // legacy session's adapter.
        try {
          await acquireGenAiAdapter(client, path: loraPath);
        } catch (e) {
          if (isClosing) {
            throw StateError(
              '${closedMeanwhile().message} (loading $loraPath: $e)',
            );
          }
          rethrow;
        }
        if (isClosing) throw closedMeanwhile();
      }

      late final OnnxSession newSession;
      newSession = openOnnxSession(
        client: client,
        modelType: modelType,
        fileType: fileType,
        systemInstruction: systemInstruction,
        maxOutputTokens: maxOutputTokens,
        sampling: sampling,
        sessionId: null,
        media: _sessionMedia(enableVisionModality, enableAudioModality),
        // Identity-guarded so a late close of a superseded session can't
        // null a newer `_session` (mirrors `FfiInferenceModel`).
        onClose: () {
          if (identical(_session, newSession)) _session = null;
        },
      );
      _session = newSession;
      completer.complete(newSession);
    } catch (e, st) {
      completer.completeError(e, st);
    } finally {
      _createCompleter = null;
    }
    return completer.future;
  }

  /// Shuts the client down; core has closed the sessions first. Also after
  /// the worker died: the client's ports still need closing. Every step runs
  /// even when an earlier one threw; the first failure is thrown, a later one
  /// printed.
  @override
  Future<void> closeModel() async {
    // Every step runs even when an earlier one threw: a throwing shutdown — a
    // custom GenAiClient's — must still run [onClose]. The first failure goes
    // to the caller; a later one is printed, because a `finally` that throws
    // would replace the first and lose it.
    Object? firstError;
    StackTrace? firstStack;
    void fail(String step, Object error, StackTrace stack) {
      if (firstError == null) {
        firstError = error;
        firstStack = stack;
        return;
      }
      // `print`, not edgeAiLog, which is silent in release.
      // ignore: avoid_print
      print(
        '[flutter_edge_ai_onnx] WARNING: $step also failed while the ONNX '
        'model was closing: $error\n$stack',
      );
    }

    try {
      // Stops a legacy (`createSession`) turn still running; the sessions
      // stopped their own in their close. Idempotent/cheap on the client and
      // worker either way.
      await client.stopGeneration();
    } catch (e, st) {
      fail('stopping the generation', e, st);
    }
    try {
      await client.shutdown();
    } catch (e, st) {
      fail('shutting the client down', e, st);
    }
    try {
      onClose();
    } catch (e, st) {
      fail('onClose', e, st);
    }
    final error = firstError;
    if (error != null) Error.throwWithStackTrace(error, firstStack!);
  }

  void _onWorkerDied(String reason) {
    _deathReason = reason;
    // The model closes as [close] closes it: its sessions (their own cleanup,
    // which the dead client ignores), the client's ports, the listeners core
    // evicts its cached model on. Nobody awaits this path, so a failure is
    // printed: edgeAiLog is silent in release.
    unawaited(
      close().then<void>(
        (_) {},
        onError: (Object e, StackTrace st) {
          // ignore: avoid_print
          print(
            '[flutter_edge_ai_onnx] WARNING: closing an ONNX model whose '
            'worker had died failed: $e\n$st',
          );
        },
      ),
    );
  }
}

/// What an [OnnxInferenceModel] was loaded to take besides text: images
/// ([image]), at most [maxImages] a message, audio ([audio]), one clip
/// ([oneClip]) or one image ([oneImage]) per conversation, the media
/// [markers] a message's text may not hold; and where its encoders run
/// ([visionBackend], [audioBackend]; null without that medium).
typedef OnnxModelMedia = ({
  bool image,
  bool audio,
  int maxImages,
  bool oneClip,
  bool oneImage,
  List<String> markers,
  PreferredBackend? visionBackend,
  PreferredBackend? audioBackend,
});

const OnnxModelMedia _noMedia = (
  image: false,
  audio: false,
  maxImages: 1,
  oneClip: false,
  oneImage: false,
  markers: [],
  visionBackend: null,
  audioBackend: null,
);

/// An [OnnxInferenceModel] that takes what [media] says: what `OnnxEngine`
/// builds. Not exported.
OnnxInferenceModel createOnnxInferenceModel({
  required GenAiClient client,
  required int maxTokens,
  required ModelType modelType,
  required PreferredBackend? activeBackend,
  required ModelFileType fileType,
  int? configTopK,
  int? maxConcurrentSessions,
  required VoidCallback onClose,
  required OnnxModelMedia media,
}) => OnnxInferenceModel._(
  media,
  client: client,
  maxTokens: maxTokens,
  modelType: modelType,
  activeBackend: activeBackend,
  fileType: fileType,
  configTopK: configTopK,
  maxConcurrentSessions: maxConcurrentSessions,
  onClose: onClose,
);
