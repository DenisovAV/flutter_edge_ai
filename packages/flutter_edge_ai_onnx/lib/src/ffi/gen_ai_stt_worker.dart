// The speech-to-text worker of an ORT-GenAI Whisper folder (src-only): its
// message protocol, its loop over a [GenAiSttEngine], and the main-isolate
// client that spawns it. Every native handle lives on the worker isolate, as
// in the generation worker (`gen_ai_client.dart`); this one runs one request
// at a time and has no sessions, grammar or adapters.

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart'
    show EdgeAiLogLevel, edgeAiLogLevel;

import '../stt/whisper_policy.dart' show checkWhisperMultilingual;
import 'gen_ai_client.dart' show genAiLibsDirEnvVar;
import 'gen_ai_stt_ffi.dart' show ffiSttWorkerEntry;

/// What the worker isolate is spawned with.
final class GenAiSttWorkerInit {
  const GenAiSttWorkerInit({
    required this.replyTo,
    required this.modelDir,
    required this.providers,
    required this.probe,
    required this.libsDir,
    required this.logLevel,
  });

  final SendPort replyTo;

  /// The folder holding `genai_config.json`.
  final String modelDir;

  /// The model's execution providers, in place of its config's; empty = the
  /// CPU.
  final List<String> providers;

  /// Whether the load runs one clip through the model ([GenAiSttEngine.probe]).
  final bool probe;

  /// A directory to open the two libraries from (host tests), or null for
  /// the bundled ones.
  final String? libsDir;

  final EdgeAiLogLevel logLevel;
}

/// The native side the worker loop drives: the FFI engine in production
/// (`gen_ai_stt_ffi.dart`), a scripted one in tests. Every call runs on the
/// worker isolate, one at a time.
abstract interface class GenAiSttEngine {
  /// Creates the model, its tokenizer and its multimodal processor. Throws a
  /// [StateError] for what a device may cause, anything else for what none
  /// can fix.
  void load();

  /// The loaded model's device type (`OgaModelGetDeviceType`); null when the
  /// runtime cannot say.
  String? get deviceType;

  /// The id the loaded tokenizer gives `<|startoftranscript|>`, which tells a
  /// multilingual checkpoint from an English-only one.
  int get startId;

  /// The number of ids [prompt] encodes to with the model's tokenizer.
  int promptIds(String prompt);

  /// Runs one clip and one decode step through the loaded model, so a
  /// provider that creates the model but cannot run it fails the load.
  void probe();

  /// The transcript of [wav] (a 16 kHz mono PCM16 WAV) decoded after
  /// [prompt], greedy, with Whisper's suppression.
  WhisperTranscript transcribe(Uint8List wav, String prompt);

  /// Frees every native handle; the engine is not used again.
  void close();
}

/// A transcript and whether Whisper's token cap ended it ([capped]).
typedef WhisperTranscript = ({String text, bool capped});

/// The worker's entry point: [serveGenAiSttWorker] over the engine it builds.
typedef GenAiSttWorkerEntry = Future<void> Function(GenAiSttWorkerInit init);

// --- Messages ---------------------------------------------------------------

/// Worker → main: the load succeeded.
final class _Ready {
  const _Ready(this.commands, this.deviceType);
  final SendPort commands;
  final String? deviceType;
}

/// Worker → main: the load failed; [fatal] when no other backend can fix it
/// (not a [StateError]).
final class _LoadFailed {
  const _LoadFailed(this.message, {required this.fatal});
  final String message;
  final bool fatal;
}

/// Main → worker.
sealed class _Request {
  const _Request(this.id);
  final int id;
}

final class _PromptIds extends _Request {
  const _PromptIds(super.id, this.prompt);
  final String prompt;
}

final class _Transcribe extends _Request {
  const _Transcribe(super.id, this.wav, this.prompt);
  final Uint8List wav;
  final String prompt;
}

/// Main → worker: free the model and exit.
final class _Close {
  const _Close();
}

/// Worker → main: a request's result, or its error ([errorKind] `argument`,
/// `unsupported` or `state`).
final class _Reply {
  const _Reply(this.id, {this.value, this.error, this.errorKind});
  final int id;
  final Object? value;
  final String? error;
  final String? errorKind;
}

// --- Worker loop ------------------------------------------------------------

/// Serves [init] with [engine]: load, then requests in arrival order until
/// [_Close], then frees the engine and exits.
Future<void> serveGenAiSttWorker(
  GenAiSttWorkerInit init,
  GenAiSttEngine engine,
) async {
  edgeAiLogLevel = init.logLevel;
  try {
    engine.load();
    // Before any probe: a wrong checkpoint is refused as such, not read as a
    // backend that failed.
    checkWhisperMultilingual(engine.startId, init.modelDir);
    if (init.probe) engine.probe();
  } on Object catch (e) {
    try {
      engine.close();
    } on Object {
      // The load's own error is the one to report.
    }
    init.replyTo.send(
      _LoadFailed(_errorText(e), fatal: e is Error && e is! StateError),
    );
    return;
  }
  final commands = ReceivePort();
  init.replyTo.send(_Ready(commands.sendPort, engine.deviceType));
  await for (final message in commands) {
    if (message is _Close) break;
    if (message is! _Request) continue;
    try {
      final Object value = switch (message) {
        _PromptIds(:final prompt) => engine.promptIds(prompt),
        _Transcribe(:final wav, :final prompt) => engine.transcribe(
          wav,
          prompt,
        ),
      };
      init.replyTo.send(_Reply(message.id, value: value));
    } on Object catch (e) {
      init.replyTo.send(
        _Reply(
          message.id,
          error: _errorText(e),
          errorKind: switch (e) {
            ArgumentError() => 'argument',
            UnsupportedError() => 'unsupported',
            _ => 'state',
          },
        ),
      );
    }
  }
  commands.close();
  engine.close();
}

/// [e]'s own message, without the `Invalid argument(s):`, `Unsupported
/// operation:` or `Bad state:` prefix its `toString` adds: the main side
/// wraps it in the same type again. An error whose `toString` says more than
/// its message (a [RangeError]'s bounds, an argument's name or value) or
/// that has none keeps its whole `toString`.
String _errorText(Object e) => switch (e) {
  ArgumentError(:final message?) when '$e' == 'Invalid argument(s): $message' =>
    '$message',
  UnsupportedError(:final message?) => message,
  StateError(:final message) => message,
  _ => '$e',
};

// --- Main-isolate client ----------------------------------------------------

/// The main-isolate handle to one STT worker: one load, then requests, then
/// [shutdown]. A worker is never killed: a killed worker never frees its
/// native model.
class GenAiSttClient {
  GenAiSttClient({@visibleForTesting GenAiSttWorkerEntry? workerEntry})
    : _workerEntry = workerEntry ?? ffiSttWorkerEntry;

  final GenAiSttWorkerEntry _workerEntry;
  ReceivePort? _fromWorker;
  SendPort? _commands;
  final _pending = <int, (Completer<Object?>, String)>{};
  var _nextId = 0;
  var _closing = false;
  String? _deathReason;
  final _exited = Completer<void>();

  /// Called once when the worker ends without being asked to.
  void Function(String reason)? onUnexpectedExit;

  String? _deviceType;

  /// The loaded model's device type, as the worker reported it.
  String? get deviceType => _deviceType;

  /// Spawns the worker and loads [modelDir] on [providers]; [probe] runs one
  /// clip through it. A load that fails throws a [StateError] (a device's
  /// failure) or an [UnsupportedError] (none can fix it); the worker has then
  /// freed what it loaded and exited.
  Future<void> load(
    String modelDir, {
    required List<String> providers,
    required bool probe,
    String? libsDir,
  }) async {
    if (_fromWorker != null) throw StateError('GenAiSttClient loads once');
    final fromWorker = _fromWorker = ReceivePort();
    final ready = Completer<void>();
    fromWorker.listen((message) {
      switch (message) {
        case _Ready(:final commands, :final deviceType):
          _commands = commands;
          _deviceType = deviceType;
          ready.complete();
        case _LoadFailed(:final message, :final fatal):
          if (!ready.isCompleted) {
            ready.completeError(
              fatal ? UnsupportedError(message) : StateError(message),
            );
          }
        case _Reply(:final id, :final value, :final error, :final errorKind):
          final pending = _pending.remove(id);
          if (pending == null) break;
          final (completer, what) = pending;
          if (error == null) {
            completer.complete(value);
          } else {
            completer.completeError(switch (errorKind) {
              'argument' => ArgumentError(error),
              'unsupported' => UnsupportedError(error),
              _ => StateError('$what failed: $error'),
            });
          }
        case [final error, _]:
          _deathReason = '$error';
        case null:
          _onExit(ready);
      }
    });
    try {
      await Isolate.spawn(
        _workerEntry,
        GenAiSttWorkerInit(
          replyTo: fromWorker.sendPort,
          modelDir: modelDir,
          providers: providers,
          probe: probe,
          libsDir: libsDir ?? _envLibsDir,
          logLevel: edgeAiLogLevel,
        ),
        onError: fromWorker.sendPort,
        onExit: fromWorker.sendPort,
        debugName: 'onnx-genai-stt-worker',
      );
    } on Object catch (e) {
      // No worker ran, so nothing was loaded and nothing will exit.
      fromWorker.close();
      _commands = null;
      if (!_exited.isCompleted) _exited.complete();
      throw StateError('the ONNX speech-to-text worker did not start: $e');
    }
    try {
      await ready.future;
    } on Object {
      await _exited.future;
      rethrow;
    }
  }

  static String? get _envLibsDir =>
      switch (Platform.environment[genAiLibsDirEnvVar]) {
        final dir? when dir.isNotEmpty => dir,
        _ => null,
      };

  void _onExit(Completer<void> ready) {
    final reason = _deathReason == null
        ? 'the ONNX speech-to-text worker exited'
        : 'the ONNX speech-to-text worker exited: $_deathReason';
    if (!ready.isCompleted) ready.completeError(StateError(reason));
    for (final (completer, _) in _pending.values) {
      completer.completeError(StateError(reason));
    }
    _pending.clear();
    _commands = null;
    _fromWorker?.close();
    if (!_exited.isCompleted) _exited.complete();
    if (!_closing) onUnexpectedExit?.call(reason);
  }

  /// The number of ids [prompt] encodes to.
  Future<int> promptIds(String prompt) async =>
      await _request((id) => _PromptIds(id, prompt), 'encoding the prompt')
          as int;

  /// The transcript of [wav] after [prompt].
  Future<WhisperTranscript> transcribe(Uint8List wav, String prompt) async =>
      await _request((id) => _Transcribe(id, wav, prompt), 'transcription')
          as WhisperTranscript;

  Future<Object?> _request(_Request Function(int id) build, String what) {
    final commands = _commands;
    if (commands == null || _closing) {
      return Future.error(
        StateError('the ONNX speech-to-text model is closed'),
      );
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = (completer, what);
    commands.send(build(id));
    return completer.future;
  }

  /// Asks the worker to free the model and exit, after the request it is
  /// running; completes when it has exited. Idempotent.
  Future<void> shutdown() {
    if (!_closing) {
      _closing = true;
      final commands = _commands;
      if (commands == null && _fromWorker == null && !_exited.isCompleted) {
        _exited.complete();
      }
      commands?.send(const _Close());
    }
    return _exited.future;
  }
}
