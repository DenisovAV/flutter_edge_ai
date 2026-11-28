import 'dart:async';

import 'package:flutter/services.dart';

/// The ExecuTorch accelerator this engine asks the Android runtime for.
///
/// ExecuTorch selects a backend at model-load time; the names are the
/// delegate registry keys of the ExecuTorch Android runtime. `qnn` is
/// Qualcomm's AI Engine Direct backend — the NPU path on Snapdragon.
enum ExecuTorchBackend {
  /// CPU through XNNPACK. Works on every arm64 device; the default.
  xnnpack('Xnnpack'),

  /// GPU through the Vulkan delegate.
  vulkan('Vulkan'),

  /// Qualcomm Hexagon NPU through the AI Engine Direct (QNN) backend. The
  /// model must be exported for that backend, and the device needs the
  /// QNN runtime libraries the export targeted.
  qnn('Qnn');

  const ExecuTorchBackend(this.wireName);

  /// The backend key passed to the Android plugin.
  final String wireName;

  /// The backend whose wire name is [name]; XNNPACK for anything unknown,
  /// the runtime's always-present default.
  static ExecuTorchBackend fromWireName(String name) => ExecuTorchBackend
      .values
      .firstWhere((b) => b.wireName == name, orElse: () => ExecuTorchBackend.xnnpack);
}

/// What the Android plugin reports after loading a `.pte` model.
final class ExecuTorchLoadReport {
  /// [runtime] and [backend] as the plugin named them.
  const ExecuTorchLoadReport({required this.runtime, required this.backend});

  /// `'extension-llm'` when the ExecuTorch LLM extension
  /// (`org.pytorch.executorch.extension.llm.LlmModule`) is available and was
  /// used — the path that streams tokens and applies stop tokens itself;
  /// `'module'` when the generic `org.pytorch.executorch.Module` API was
  /// used (the program is run through its exported method).
  final String runtime;

  /// The backend the plugin chose (an [ExecuTorchBackend.wireName], or the
  /// runtime's own default when the requested one was unavailable).
  final String backend;

  /// Decodes the plugin's load reply.
  static ExecuTorchLoadReport fromMap(Object? map) {
    final m = map! as Map<Object?, Object?>;
    return ExecuTorchLoadReport(
      runtime: m['runtime']! as String,
      backend: m['backend']! as String,
    );
  }
}

/// Sampling parameters of one turn.
final class ExecuTorchTurnParams {
  /// Null sampling values use the runtime's own defaults.
  const ExecuTorchTurnParams({
    required this.maxOutputTokens,
    this.temperature,
    this.topK,
    this.randomSeed,
  });

  /// Cap on GENERATED tokens of this turn.
  final int maxOutputTokens;

  /// Sampling temperature; null is the runtime's own default.
  final double? temperature;

  /// Nucleus cutoff; null is the runtime's own default.
  final int? topK;

  /// Greedy seed; null lets the runtime pick.
  final int? randomSeed;

  /// The wire map the method channel carries.
  Map<Object?, Object?> toMap() => {
    'maxOutputTokens': maxOutputTokens,
    'temperature': temperature,
    'topK': topK,
    'randomSeed': randomSeed,
  };
}

/// One streamed token of a turn, from the plugin's event channel.
final class ExecuTorchTurnEvent {
  /// A token event; [done] ends the turn.
  const ExecuTorchTurnEvent({
    required this.sessionId,
    this.token,
    this.done = false,
    this.error,
  });

  /// Whether a fatal turn error ended generation; [error] carries the reason.
  const ExecuTorchTurnEvent.failure(this.sessionId, this.error)
    : token = null,
      done = true;

  /// The conversation the event belongs to.
  final int sessionId;

  /// The decoded token text, null on a terminal event.
  final String? token;

  /// Whether this event ends the turn (stop token, length, stop() or error).
  final bool done;

  /// The failure reason when the turn ended in an error.
  final String? error;

  /// Decodes one plugin event.
  static ExecuTorchTurnEvent fromMap(Object? map) {
    final m = map! as Map<Object?, Object?>;
    return ExecuTorchTurnEvent(
      sessionId: m['sessionId']! as int,
      token: m['token'] as String?,
      done: m['done'] as bool? ?? false,
      error: m['error'] as String?,
    );
  }
}

/// The platform seam this engine drives the ExecuTorch runtime through.
///
/// The default implementation is a MethodChannel/EventChannel pair against
/// the bundled Android plugin; tests inject a fake. Every method may throw
/// [UnsupportedError] on a platform without the plugin.
abstract interface class ExecuTorchPlatform {
  /// Loads [modelPath] (a `.pte` program) and optionally [tokenizerPath]
  /// (a SentencePiece `.bin` the LLM extension detokenizes with), asking for
  /// [backend]. Fails with [ArgumentError] for a missing file the plugin can
  /// see and [UnsupportedError] where the plugin is absent.
  Future<ExecuTorchLoadReport> load({
    required String modelPath,
    String? tokenizerPath,
    required ExecuTorchBackend backend,
  });

  /// Opens the event lane of [sessionId]'s NEXT turn: a single-subscription
  /// stream carrying that turn's events, closed by the turn's terminal
  /// done event (or the lane's own cancellation). Call before [generate] —
  /// events that arrive with no lane open are dropped.
  Stream<ExecuTorchTurnEvent> openTurn(int sessionId);

  /// Runs one turn: renders nothing here — [prompt] arrives fully templated.
  /// Returns the complete reply; its tokens also arrive on the lane
  /// [openTurn] returned for this turn.
  Future<String> generate(
    int sessionId,
    String prompt,
    ExecuTorchTurnParams params,
  );

  /// Stops the running turn of [sessionId] at the next token boundary.
  Future<void> stop(int sessionId);

  /// Releases [sessionId]'s conversation state (KV cache in the extension).
  Future<void> close(int sessionId);

  /// Unloads the model. The platform seam is dead afterwards.
  Future<void> unload();
}

/// The MethodChannel implementation against the bundled Android plugin.
final class _MethodChannelExecuTorchPlatform implements ExecuTorchPlatform {
  _MethodChannelExecuTorchPlatform()
    : _channel = const MethodChannel('flutter_edge_ai/executortorch');

  final MethodChannel _channel;
  final EventChannel _eventChannel = const EventChannel(
    'flutter_edge_ai/executortorch/turn',
  );

  /// The one permanent tap on the plugin's event stream. Installed on the
  /// first [openTurn] and never cancelled: per-turn subscribe/cancel races
  /// are exactly what the lane design removes.
  StreamSubscription<Object?>? _tap;

  /// The lane open per session, and events that arrived before their lane.
  final _lanes = <int, StreamController<ExecuTorchTurnEvent>>{};
  final _early = <int, List<ExecuTorchTurnEvent>>{};

  static Never _mapPlatformError(Object error) {
    if (error is MissingPluginException) {
      throw UnsupportedError(
        'The flutter_edge_ai_executortorch Android plugin is not in this '
        'build: ExecuTorch runs on Android only, and the app must depend on '
        'the ExecuTorch runtime AAR (see the package README).',
      );
    }
    throw error;
  }

  void _installTap() {
    if (_tap != null) return;
    _tap = _eventChannel.receiveBroadcastStream().listen(
      (event) => _route(ExecuTorchTurnEvent.fromMap(event)),
      onError: (Object error) {
        // A platform-stream failure fails every open lane once.
        for (final lane in _lanes.values) {
          if (!lane.isClosed) lane.addError(error);
        }
      },
    );
  }

  void _route(ExecuTorchTurnEvent event) {
    final lane = _lanes[event.sessionId];
    if (lane == null) {
      // The lane opens before generate, so an event ahead of it is a race:
      // hold it for the lane to pick up on open.
      (_early[event.sessionId] ??= []).add(event);
      if (event.done) _early.remove(event.sessionId);
      return;
    }
    if (lane.isClosed) return;
    lane.add(event);
    if (event.done || event.error != null) {
      _lanes.remove(event.sessionId);
      lane.close();
    }
  }

  @override
  Stream<ExecuTorchTurnEvent> openTurn(int sessionId) {
    _installTap();
    final early = _early.remove(sessionId);
    final lane = StreamController<ExecuTorchTurnEvent>(
      onCancel: () => _lanes.remove(sessionId),
    );
    _lanes[sessionId] = lane;
    if (early != null) {
      for (final event in early) {
        if (lane.isClosed) break;
        lane.add(event);
      }
    }
    return lane.stream;
  }

  @override
  Future<ExecuTorchLoadReport> load({
    required String modelPath,
    String? tokenizerPath,
    required ExecuTorchBackend backend,
  }) async {
    try {
      final report = await _channel.invokeMethod<Object?>('load', {
        'modelPath': modelPath,
        'tokenizerPath': tokenizerPath,
        'backend': backend.wireName,
      });
      return ExecuTorchLoadReport.fromMap(report);
    } on PlatformException {
      rethrow;
    } on Object catch (error) {
      _mapPlatformError(error);
    }
  }

  @override
  Future<String> generate(
    int sessionId,
    String prompt,
    ExecuTorchTurnParams params,
  ) async {
    try {
      final reply = await _channel.invokeMethod<String>('generate', {
        'sessionId': sessionId,
        'prompt': prompt,
        ...params.toMap(),
      });
      return reply ?? '';
    } on PlatformException {
      rethrow;
    } on Object catch (error) {
      _mapPlatformError(error);
    }
  }

  @override
  Future<void> stop(int sessionId) async {
    try {
      await _channel.invokeMethod<void>('stop', {'sessionId': sessionId});
    } on PlatformException {
      rethrow;
    } on Object catch (error) {
      _mapPlatformError(error);
    }
  }

  @override
  Future<void> close(int sessionId) async {
    try {
      await _channel.invokeMethod<void>('close', {'sessionId': sessionId});
    } on PlatformException {
      rethrow;
    } on Object catch (error) {
      _mapPlatformError(error);
    }
  }

  @override
  Future<void> unload() async {
    try {
      await _channel.invokeMethod<void>('unload');
    } on PlatformException {
      rethrow;
    } on Object catch (error) {
      _mapPlatformError(error);
    }
  }
}

/// The process-wide default platform seam.
ExecuTorchPlatform get methodChannelExecuTorchPlatform =>
    _MethodChannelExecuTorchPlatform();
