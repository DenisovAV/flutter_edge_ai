// LoRA adapters on the ORT-GenAI path (#944): which adapter each session is
// bound to, and when an adapter is loaded, checked and unloaded. Pure Dart
// over [AdapterOps], so the rules are tested without a native library
// (`test/gen_ai_adapters_test.dart`). The worker loop (`gen_ai_worker.dart`)
// owns one per model over its engine's ops; `_FfiGenAiEngine`'s ops call
// ORT-GenAI's `OgaAdapters`. src-only, not barrel-exported.
//
// What ORT-GenAI 0.20.0 does, measured on macOS arm64 with gemma-3-270m-it
// (2026-12-08), and what each rule here answers:
// - `OgaLoadAdapter` loads an `.onnx_adapter` onto the model, and
//   `OgaSetActiveAdapter` puts it on one generator: an adapter is per session
//   here, set on the session's generator each time one is created.
// - It lets a generator change adapter mid-generation; a session here keeps
//   the one it was opened with for its lifetime.
// - `OgaUnloadAdapter` refuses an adapter a live generator still uses
//   ("Adapter still in use"), so it is unloaded once the last session bound
//   to it has been reset, which destroys its generator first.
// - It takes an adapter onto a base without LoRA inputs without a word; the
//   first generation then fails with "Invalid input name: …lora_B…". So
//   every adapter is checked once, when it is loaded, with one token through
//   a generator that has it active ([AdapterOps.check]).

/// The adapter calls [SessionAdapters] makes on one model.
abstract interface class AdapterOps {
  /// `OgaLoadAdapter([path], [name])`. Throws ORT-GenAI's own error; which
  /// failures are the file's is decided by [SessionAdapters].
  void load(String path, String name);

  /// Runs one token through a generator with the adapter [name], loaded
  /// from [path], active and destroys it. Throws ORT-GenAI's own error;
  /// which failures are a mismatch between the adapter and the model is
  /// decided by [SessionAdapters].
  void check(String name, String path);

  /// `OgaUnloadAdapter([name])`; no generator uses it any more.
  void unload(String name);
}

/// An adapter this model will not take: a file ORT-GenAI cannot load, or a
/// model that cannot run with it. The session asking for it gets an
/// [ArgumentError] on its `loraPath`.
final class GenAiAdapterRefusedException implements Exception {
  const GenAiAdapterRefusedException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Each session's adapter (null keys the legacy session) and each loaded
/// adapter's sessions.
final class SessionAdapters {
  SessionAdapters(this._ops, {this.modelDir = 'this model'});

  final AdapterOps _ops;

  /// The model's directory, for the refusals' messages.
  final String modelDir;

  /// Loaded adapters by path: their ORT-GenAI name and how many sessions are
  /// bound to them.
  final Map<String, ({String name, int sessions})> _loaded = {};

  /// The path each bound session's adapter was loaded from.
  final Map<int?, String> _sessionPath = {};

  /// Refused adapters whose unload failed, by path: still loaded, bound to
  /// no session. The next session naming the path checks this one again
  /// instead of loading a second copy.
  final Map<String, String> _stranded = {};

  int _nextName = 0;

  /// Binds [session] to the adapter at [path] for its lifetime, loading and
  /// checking it first when no session holds it yet. A refusal binds
  /// nothing and leaves nothing loaded. A session that already has an
  /// adapter is a [StateError]: a session's adapter never changes.
  void acquire(int? session, String path) {
    if (_sessionPath[session] case final bound?) {
      throw StateError(
        'ONNX session ${session ?? '(createSession)'} already has the LoRA '
        'adapter $bound; a session keeps its adapter for its lifetime',
      );
    }
    final loaded = _loaded[path];
    if (loaded != null) {
      _loaded[path] = (name: loaded.name, sessions: loaded.sessions + 1);
    } else {
      final stranded = _stranded.remove(path);
      final name = stranded ?? 'adapter${_nextName++}';
      if (stranded == null) {
        try {
          _ops.load(path, name);
        } catch (e) {
          // Only a file ORT-GenAI cannot read as an adapter is the adapter's
          // fault; any other failure keeps its own error.
          if (adapterFileRefusal(_messageOf(e)) case final refusal?) {
            throw GenAiAdapterRefusedException(refusal);
          }
          rethrow;
        }
      }
      try {
        _ops.check(name, path);
      } catch (e, st) {
        // The check's generator is gone, so nothing holds the adapter. A
        // failed unload must not hide why it was refused; `print`, because
        // edgeAiLog is silent in release.
        try {
          _ops.unload(name);
        } catch (unloadError, unloadStack) {
          _stranded[path] = name;
          // ignore: avoid_print
          print(
            '[flutter_edge_ai_onnx] WARNING: unloading the refused LoRA '
            'adapter $path failed, so it stays loaded until a later unload '
            'succeeds or the model is closed: $unloadError\n$unloadStack',
          );
        }
        // Only a mismatch between the adapter and the model is a refusal;
        // anything else — out of memory, say — keeps its own error.
        final message = _messageOf(e);
        if (isAdapterMismatch(message)) {
          Error.throwWithStackTrace(
            GenAiAdapterRefusedException(
              adapterCheckRefusal(message, path: path, modelDir: modelDir),
            ),
            st,
          );
        }
        Error.throwWithStackTrace(e, st);
      }
      _loaded[path] = (name: name, sessions: 1);
    }
    _sessionPath[session] = path;
  }

  /// The ORT-GenAI name of [session]'s adapter, or null when it has none:
  /// what a generator created for it is given.
  String? nameFor(int? session) => switch (_sessionPath[session]) {
    final path? => _loaded[path]!.name,
    null => null,
  };

  /// Unbinds [session], once its generator is destroyed; the adapter is
  /// unloaded when no session is bound to it any more. A session without an
  /// adapter is a no-op. When the unload throws, the session is unbound all
  /// the same and the adapter stays known as loaded with no session, so the
  /// next session naming its path takes it instead of loading a second copy;
  /// the error is rethrown.
  void release(int? session) {
    final path = _sessionPath.remove(session);
    if (path == null) return;
    final loaded = _loaded[path]!;
    _loaded[path] = (name: loaded.name, sessions: loaded.sessions - 1);
    if (loaded.sessions > 1) return;
    _ops.unload(loaded.name);
    _loaded.remove(path);
  }
}

String _messageOf(Object error) =>
    error is StateError ? error.message : '$error';

/// Whether ORT-GenAI's [message] for a failed check says the adapter does not
/// fit the model: ONNX Runtime's validation of the adapter's inputs (name,
/// dtype, rank, fixed dimensions), or — a heuristic, from the one case
/// measured — ORT's "Shape mismatch attempting to re-use buffer" on a LoRA
/// MatMul, which an adapter covering only some inputs at a rank their
/// defaults do not share produced. ONNX Runtime skips symbolic dimensions in
/// its input validation, so a rank conflict shows up only there.
bool isAdapterMismatch(String message) =>
    message.contains('Invalid input name') ||
    message.contains('Unexpected input data type') ||
    message.contains('Invalid rank for input') ||
    message.contains('Got invalid dimensions for input') ||
    (message.contains('Shape mismatch') && message.contains('lora'));

/// What ORT-GenAI's [message] for a failed `OgaLoadAdapter` means when it is
/// the file's fault — not an adapter, an unsupported format version, a file
/// that could not be opened — or null for any other failure.
String? adapterFileRefusal(String message) {
  const fileFaults = [
    'does not appear to be a valid lora parameter format',
    'Unsupported lora format version',
    // A file that could not be opened (measured: a missing one; the main
    // isolate now refuses that first, so a file removed or unreadable since).
    'Invalid fd',
  ];
  if (!fileFaults.any(message.contains)) return null;
  return 'ORT-GenAI could not load it as an adapter: $message';
}

/// What an adapter's check ([AdapterOps.check]) failing with ORT-GenAI's
/// [ortMessage] means for the adapter at [path] on the model in [modelDir].
String adapterCheckRefusal(
  String ortMessage, {
  required String path,
  required String modelDir,
}) {
  if (ortMessage.contains('Invalid input name') &&
      ortMessage.contains('lora_')) {
    return 'cannot apply: the ONNX model $modelDir has no LoRA inputs with '
        'the names in the adapter $path ($ortMessage). Either the base has no '
        'LoRA inputs, or the adapter was made for another export of it. Use a '
        'base exported with every LoRA matrix as a graph input, and an '
        '.onnx_adapter made for that base (flutter_edge_ai_onnx README, LoRA '
        'adapters).';
  }
  return 'cannot apply the adapter $path to the ONNX model $modelDir: '
      '$ortMessage';
}

/// [message] of a failed load, with what to do when the load's probe (one
/// turn without an adapter) was stopped by a LoRA input that has no default
/// value ("Missing Input: …lora_A…"): such a base cannot be loaded, with or
/// without an adapter. Any other failure is returned as it is.
String loraLoadFailure(String message) {
  if (!message.contains('Missing Input') || !message.contains('lora_')) {
    return message;
  }
  final input = RegExp(r'Missing Input: (\S+)').firstMatch(message)?.group(1);
  return '$message. The LoRA input ${input ?? '(unnamed)'} has no default '
      'value, so this ONNX model cannot be loaded: its load is checked with a '
      'turn that has no adapter. A base for LoRA adapters must carry a zero '
      'default value for every LoRA input, so that it also runs without one '
      "(Olive's ExtractAdapters, behind `olive generate-adapter`, writes "
      'them; see the flutter_edge_ai_onnx README, LoRA adapters).';
}
