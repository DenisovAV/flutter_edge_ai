// A fake ORT-GenAI worker — a REAL isolate, REAL ports, ZERO FFI. It runs the
// production worker loop (`serveGenAiWorker`, `lib/src/ffi/gen_ai_worker.dart`)
// over a scripted [GenAiWorkerEngine], so `test/gen_ai_client_lifecycle_test.dart`
// can inject it via `GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry)` and
// exercise the REAL client's dispatch/mutex/`_closed`-recheck machinery AND
// the real worker's queue/stop/close rules end-to-end (hardened plan Task
// 2b/2c) — something a `FakeGenAiClient`-based session test cannot reach,
// since that fake skips `GenAiFfiClient` entirely. This fake has NO FFI and
// no native pointers, so it cannot prove that the FFI engine's native handle
// teardown is use-after-free-safe — see `onnx_generation_host_smoke_test.dart`
// for that.
//
// A call that must be held — a native call that has not returned yet —
// blocks on a gate: it waits, without yielding, until the file
// `<log>.release` exists. The test creates that file when it is ready, so the
// order of events is fixed by the test, not by how fast the machine is. A
// gate gives up on its own after 30 s, so a failing test never leaves a
// worker blocked for good.
//
// Engine configuration — the `modelDir` passed to `GenAiFfiClient.load` —
// is JSON when the test needs it, or a directory whose `fake_config.json`
// holds that JSON (a directory the test can also put a `tokenizer.json` in);
// anything else means the defaults:
//   {"log": "/tmp/x.log", "failLoad": true, "throwOnClose": true}
// - `log`: the engine appends one line per call (`load`, `generate`,
//   `count`, `reset`, `close`, `tail` for a turn's last call, and how an
//   `untilStopped` turn ended, and `media:<session>:images=<tags>:audios=
//   <tags>` for a turn handed media, each medium's tag its last byte) to
//   this file — the only way the test, on the main isolate, can see what ran
//   inside the worker. The writes are
//   synchronous, so a line can be read before the call returns. They are not
//   fsync'd: the test reads them from the same machine's page cache, and an
//   fsync makes every logged call wait for the disk — up to half a second a
//   call in a Linux VM with another process writing (measured), the worker
//   blocked and deaf to the client meanwhile. Gates use `<log>.release`.
// - `failLoad`: `load` throws after it "allocated" something.
// - `deviceType`: what the loaded model reports as its device (default
//   `CPU`; null = the runtime cannot say; always `CPU` for an empty provider
//   list). A load asked for providers logs `providers <json list>` after
//   `load`.
// - `failProbe`: the one-token probe the worker runs after every load throws
//   on a device other than the CPU, as a model a GPU loads but cannot run.
// - `failProbeEverywhere`: the probe throws on every device, as a model that
//   cannot run at all.
// - `logProbe`: logs `probe` (also logged with either failure key).
// - `gateLoad`: `load` blocks on the gate.
// - `gateClose`: `close` blocks on the gate before it logs.
// - `throwOnClose`: `close` throws.
// - `gateReset`: `resetGenerator` logs, then blocks on the gate.
// - `throwOnReset`: `resetGenerator` throws.
// - `killOnReset`: `resetGenerator` kills the isolate.
// - `dieAfterMs`: the isolate kills itself this long after load, with nothing
//   in flight — a worker that dies while idle.
//
// Turn script — [GenAiTurn.userContent] — is JSON too (falls back to a single
// verbatim echo chunk if it doesn't parse):
//   {"chunks": ["a", "b"], "delayMs": 10, "echoIsFirstTurn": true}
// - `chunks`: pieces emitted in order, one per (simulated) decode step.
// - `delayMs`: real-clock delay before each chunk (0 = yield-only, still
//   enough for a queued StopSignal to land between chunks — mirrors the
//   real engine's per-token yield).
// - `echoIsFirstTurn`: when true, a marker chunk `[isFirstTurn=<bool>]` is
//   sent FIRST, echoing what the worker received on [GenAiTurn.isFirstTurn]
//   — lets a test assert the client-observable effect of `resetSession()`
//   without reaching into worker-private state.
// - `echoSystem`: when true, a marker chunk `[system=<instruction>]` is sent
//   first: the system message the session's context holds (`|` between
//   them, were there several; `null` when none), kept by the real
//   [SessionTurns] as the FFI engine keeps it.
// - `echoSeed`: when true, a marker chunk `[seed=<json>]` is sent first: the
//   history the turn's fresh generator was seeded with (null when none).
// - `echoSession`: when true, a marker chunk `[session=<id> turn=<n>]` is sent
//   first: the session the turn ran on and how many turns that session has had
//   since its generator was last reset (the fake's per-session "KV cache").
// - `gate`: blocks on the gate before the first chunk — a prompt's prefill,
//   one native call nothing can interrupt.
// - `gateAtTail`: once the chunks are done, logs `tail` and blocks on the
//   gate before the turn returns — a last native call, during which the test
//   sends what it wants queued behind the turn.
// - `untilStopped`: after the chunks, yields until a stop is requested and
//   logs `stopped`, so the turn ends only when something stops it. After
//   30 s without one it logs `deadline` and returns instead — a stop that
//   never arrived, which a test can then tell apart from one that did.
// - `kill`: when true, the isolate kills ITSELF (`Isolate.current.kill`)
//   instead of ever replying — simulates an unexpected native crash
//   mid-generation. Never sends a Chunk/GenerateDone.
// - `crash`: when true, an uncaught error takes the isolate down at the
//   turn's first yield — a death mid-turn that reports its reason.
// - `throw`: when true, the turn throws — a native call that failed.
// - `badMedia`: the turn throws [GenAiMediaRefusedException] with this
//   message — media ORT-GenAI could not load or process.
// - `throwUnprintable`: the turn throws an error whose `toString` throws, so
//   serving it fails and the serving loop itself throws.
// - `end`: the name of the [RuntimeTurnEnd] a turn that ran its chunks reports
//   (default `endOfSequence`); a turn a stop cut short reports `stopped`.
// - `contextFull`: the turn throws [GenAiContextFullException] before its
//   first chunk — a prompt that does not fit.
// After every turn the worker settles it (unless it is closing): with
// `logSettle: true` in the engine configuration the engine logs
// `settle:<session>:<keep|keepStopped|keepCut|rewind>`. A rewind takes the
// turn back off the session's turn count (`echoSession`), while keepCut, like
// keep, leaves it on, and keepStopped does unless the turn emitted no chunk; a turn that threw before its "prefill" (`contextFull`) counts
// as not run.
// A guided turn whose session has no "generator" yet (its first turn, or the
// first after a reset) logs `guidance:<session>:<schema>`: the schema the
// generator would be created with.
//
// LoRA adapters run through the real worker loop's bookkeeping
// (`SessionAdapters`) over adapter calls that only log: `adapter-load:<path>`, `adapter-check:<path>`,
// `adapter-unload:<path>`, and `activate:<session>:<path>` when a "generator"
// is created for a session bound to an adapter. Engine configuration:
// - `adapterLoadRefusal`: the load of every adapter throws a [StateError]
//   with this ORT-GenAI message, as the real ops do.
// - `adapterCheckFailure`: the check of every adapter throws a [StateError]
//   with this ORT-GenAI message, as the real ops do.
// - `adapterCheckEngineFailure`: the check itself cannot run (its generator
//   is not created) and throws a [StateError] with this message.
// - `gateAdapterCheck`: the check blocks on the gate after it logs.
// - `adapterUnloadFailure`: every unload throws a [StateError] with this
//   message, as ORT-GenAI refuses an adapter still in use.
// Turn script:
// - `echoOptions`: the turn's search options come first, as JSON;
// - `echoLogLevel`: the level this worker logs at comes first, by name;
// - `dropGenerator`: the session's "generator" is dropped when the turn is
//   settled, as a failed rewind drops it; the next turn creates it again.
// - `throwMessage`: the turn throws a [StateError] with this message.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_edge_ai_onnx/src/runtime/runtime_log.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/runtime_types.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_adapters.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_protocol.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_turns.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_worker.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/load_probe_steps.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_media.dart';

Future<void> fakeGenAiWorkerEntry(WorkerInit init) =>
    serveGenAiWorker(init, _ScriptedEngine(init.modelDir, init.providers));

/// Reads [json] as a JSON object, or null when it is not one.
Map<String, dynamic>? _objectOrNull(String json) {
  try {
    final decoded = jsonDecode(json);
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}

/// An error whose `toString` throws: serving it as a reply throws too.
class _UnprintableError {
  @override
  String toString() =>
      throw StateError('fake error that cannot describe itself');
}

/// Adapter calls that only log, for [SessionAdapters].
final class _LoggedAdapterOps implements AdapterOps {
  _LoggedAdapterOps(this._engine);

  final _ScriptedEngine _engine;
  final Map<String, String> _paths = {};

  String pathOf(String name) => _paths[name]!;

  @override
  void load(String path, String name) {
    _engine._log('adapter-load:$path');
    if (_engine._config['adapterLoadRefusal'] case final String message) {
      throw StateError(message);
    }
    _paths[name] = path;
  }

  @override
  void check(String name, String path) {
    _engine._log('adapter-check:$path');
    if (_engine._config['gateAdapterCheck'] == true) {
      _engine._blockUntilReleased();
    }
    if (_engine._config['adapterCheckFailure'] case final String message) {
      throw StateError(message);
    }
    if (_engine._config['adapterCheckEngineFailure'] case final String m) {
      throw StateError(m);
    }
  }

  @override
  void unload(String name) {
    _engine._log('adapter-unload:${_paths[name]}');
    if (_engine._config['adapterUnloadFailure'] case final String message) {
      throw StateError(message);
    }
    _paths.remove(name);
  }
}

class _ScriptedEngine implements GenAiWorkerEngine {
  _ScriptedEngine(String modelDir, this._providers)
    : _config = _configOf(modelDir);

  /// The execution providers the client asked for ([WorkerInit.providers]).
  final List<String>? _providers;

  /// `deviceType` in the engine configuration (`CPU` when it sets none);
  /// a load asked for no providers at all (an empty list) is on the CPU.
  @override
  String? get deviceType {
    if (_providers case final p? when p.isEmpty) return 'CPU';
    return _config.containsKey('deviceType')
        ? _config['deviceType'] as String?
        : 'CPU';
  }

  /// Whether a test asks about the probe (or its prompt): only then are
  /// `render` and `probe` logged, so the many logs that do not stay as they
  /// were.
  bool get _logsProbe =>
      _config['logProbe'] == true ||
      _config['failProbe'] == true ||
      _config['failProbeEverywhere'] == true ||
      _config['failRenderEverywhere'] == true ||
      _config['declaresAccelerator'] == true;

  @override
  Future<void> checkPrompt() async {
    if (_logsProbe) _log('render');
    // `failRenderEverywhere`: the tokenizer has no chat template (any device).
    if (_config['failRenderEverywhere'] == true) {
      throw StateError('Empty chat template.');
    }
    // `failWindowEverywhere`: the context window holds no one-word turn.
    if (_config['failWindowEverywhere'] == true) {
      throw ProbeWindowTooSmall(
        'the context window cannot hold even a one-word turn',
      );
    }
  }

  @override
  bool get declaresAccelerator => _config['declaresAccelerator'] == true;

  @override
  Future<void> probe() async {
    // Logged only when a test asks about the probe, so the many logs that
    // predate it keep their lines.
    if (_logsProbe) {
      _log('probe');
    }
    // `failProbe`: the accelerator cannot run it (the CPU can);
    // `failProbeEverywhere`: the model cannot run on any device.
    if (_config['failProbe'] == true && deviceType != 'CPU') {
      throw StateError('fake probe: GatherBlockQuantized requires f16');
    }
    if (_config['failProbeEverywhere'] == true) {
      throw StateError('fake probe: the model refuses a text prefill');
    }
  }

  @override
  late final _LoggedAdapterOps adapterOps = _LoggedAdapterOps(this);

  /// Sessions whose "generator" the settle of their turn drops.
  final Set<int?> _dropAfterTurn = {};

  static Map<String, dynamic> _configOf(String modelDir) {
    final file = File('$modelDir/fake_config.json');
    if (file.existsSync()) return _objectOrNull(file.readAsStringSync()) ?? {};
    return _objectOrNull(modelDir) ?? {};
  }

  final Map<String, dynamic> _config;

  /// Turns each session has had since its generator was last reset; the
  /// stand-in for a per-session KV cache.
  final Map<int?, int> _turns = {};

  /// Each session's context as the FFI engine's [SessionTurns] keeps it,
  /// read for its system message (`echoSystem`).
  final SessionTurns _context = SessionTurns(
    contextWindow: 1 << 30,
    onRewindFailure: (_) {},
  );

  String? get _logPath => _config['log'] as String?;

  void _log(String line) {
    final path = _logPath;
    if (path == null) return;
    File(path).writeAsStringSync('$line\n', mode: FileMode.append);
  }

  /// Blocks this isolate — no events, no microtasks — until the test creates
  /// `<log>.release`, the way a synchronous native call does.
  void _blockUntilReleased() {
    final release = File('$_logPath.release');
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!release.existsSync()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('fake gate was never released');
      }
      sleep(const Duration(milliseconds: 5));
    }
  }

  @override
  Future<void> load() async {
    _log('load');
    if (_providers case final providers?) {
      _log('providers ${jsonEncode(providers)}');
    }
    if (_config['failLoad'] == true) {
      throw StateError('fake GenAI engine refused to load');
    }
    if (_config['gateLoad'] == true) _blockUntilReleased();
    final dieAfterMs = _config['dieAfterMs'];
    if (dieAfterMs is num) {
      Timer(
        Duration(milliseconds: dieAfterMs.toInt()),
        () => Isolate.current.kill(priority: Isolate.immediate),
      );
    }
  }

  @override
  Future<GenAiTurnResult> generate(
    GenAiTurn turn, {
    String? guidance,
    String? adapter,
    List<Map<String, Object>>? seedHistory,
    List<Uint8List> images = const [],
    List<Uint8List> audios = const [],
    required void Function(String piece) emit,
    required bool Function() stopRequested,
  }) async {
    _log(turn.sessionId == null ? 'generate' : 'generate:${turn.sessionId}');
    if (images.isNotEmpty || audios.isNotEmpty) {
      _log(
        'media:${turn.sessionId}:images=${_lastBytes(images)}'
        ':audios=${_lastBytes(audios)}',
      );
    }
    if (_context.startsSession(turn.sessionId, isFirstTurn: turn.isFirstTurn)) {
      _context.begin(
        turn.sessionId,
        system: turn.systemInstruction,
        seed: seedHistory,
      );
      _turns.remove(turn.sessionId);
      _generators.remove(turn.sessionId);
      // As the real worker's `begin()`: the history starts again from the
      // seed, whatever becomes of the prompt.
      _held[turn.sessionId] = onnxMediaOf(
        seedHistory ?? const [],
        onnxImagesKey,
      ).length;
    }
    _context.started(turn.sessionId, 0);
    _pending[turn.sessionId] = images.length;
    if (_generators.add(turn.sessionId)) {
      if (guidance != null) _log('guidance:${turn.sessionId}:$guidance');
      if (adapter != null) {
        _log('activate:${turn.sessionId}:${adapterOps.pathOf(adapter)}');
      }
    }
    final turnNumber = _turns[turn.sessionId] =
        (_turns[turn.sessionId] ?? 0) + 1;
    final script = _objectOrNull(turn.userContent);
    if (script != null && script['kill'] == true) {
      // Simulate an unexpected native crash: the isolate dies while a
      // request is in flight, never sending a reply — what the client's
      // `onExit` handling (`_dispatch`'s `msg == null` branch) is built for.
      Isolate.current.kill(priority: Isolate.immediate);
      // Unreachable in practice — kill() terminates before this returns —
      // but the function must still return on every path.
      return const GenAiTurnResult(
        GenAiGenerationStats(promptTokens: 0, generatedTokens: 0, decodeMs: 0),
        RuntimeTurnEnd.closed,
      );
    }
    final chunks = script == null
        ? [turn.userContent]
        : (script['chunks'] as List? ?? const []).cast<String>();
    final delayMs = (script?['delayMs'] as num?)?.toInt() ?? 0;

    if (script?['gate'] == true) _blockUntilReleased();
    if (script?['throw'] == true) {
      throw StateError('fake generation failed');
    }
    if (script?['throwMessage'] case final String message) {
      throw StateError(message);
    }
    if (script?['badMedia'] case final String message) {
      throw GenAiMediaRefusedException(message);
    }
    if (script?['dropGenerator'] == true) _dropAfterTurn.add(turn.sessionId);
    if (script?['throwUnprintable'] == true) throw _UnprintableError();
    if (script?['contextFull'] == true) {
      // Nothing reached the "generator": undo the count this turn took.
      final turns = _turns[turn.sessionId]! - 1;
      if (turns == 0) {
        _turns.remove(turn.sessionId);
      } else {
        _turns[turn.sessionId] = turns;
      }
      throw const GenAiContextFullException('fake prompt does not fit');
    }
    _ran[turn.sessionId] = true;
    _emitted[turn.sessionId] = 0;
    if (script?['crash'] == true) {
      scheduleMicrotask(() => throw StateError('fake native crash'));
    }

    var generated = 0;
    if (script?['echoSession'] == true) {
      // A generator per session: the count is how many turns this session has
      // had since its last reset, so it shows whose context a turn ran on.
      emit('[session=${turn.sessionId} turn=$turnNumber]');
      generated++;
    }
    if (script?['echoIsFirstTurn'] == true) {
      emit('[isFirstTurn=${turn.isFirstTurn}]');
      generated++;
    }
    if (script?['echoSystem'] == true) {
      final system = [
        for (final message in _context.history(turn.sessionId))
          if (message['role'] == 'system') message['content'],
      ];
      emit('[system=${system.isEmpty ? null : system.join('|')}]');
      generated++;
    }
    if (script?['echoSeed'] == true) {
      emit('[seed=${jsonEncode(_seedTags(seedHistory))}]');
      generated++;
    }

    if (script?['echoLogLevel'] == true) {
      emit(runtimeLogLevel.name);
      generated++;
    }

    if (script?['echoOptions'] == true) {
      emit(jsonEncode(turn.searchOptions));
      generated++;
    }

    var stopped = false;
    for (final chunk in chunks) {
      if (delayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      } else {
        // Yield-only pacing still gives a queued StopSignal a chance to
        // interleave, same shape as the real engine's `await Future(() {})`.
        await Future<void>(() {});
      }
      if (stopRequested()) {
        stopped = true;
        break;
      }
      emit(chunk);
      _emitted[turn.sessionId] = (_emitted[turn.sessionId] ?? 0) + 1;
      generated++;
    }

    if (script?['untilStopped'] == true) {
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (!stopRequested() && DateTime.now().isBefore(deadline)) {
        await Future<void>(() {});
      }
      stopped = stopRequested();
      _log(stopped ? 'stopped' : 'deadline');
    }

    if (script?['gateAtTail'] == true) {
      _log('tail');
      _blockUntilReleased();
    }

    final scriptedEnd = script?['end'];
    return GenAiTurnResult(
      GenAiGenerationStats(
        promptTokens: chunks.length,
        generatedTokens: generated,
        decodeMs: generated,
      ),
      stopped
          ? RuntimeTurnEnd.stopped
          : scriptedEnd is String
          ? RuntimeTurnEnd.values.byName(scriptedEnd)
          : RuntimeTurnEnd.endOfSequence,
    );
  }

  @override
  bool endTurn({int? sessionId, required AfterTurn how}) {
    if (_config['logSettle'] == true) _log('settle:$sessionId:${how.name}');
    if (_dropAfterTurn.remove(sessionId)) _generators.remove(sessionId);
    final ran = _ran.remove(sessionId) ?? false;
    final emitted = _emitted.remove(sessionId) ?? 0;
    final turns = _turns[sessionId];
    // As the real engine: a stop that streamed no text is rewound. Unlike
    // it, a stop with text is always kept here: the real engine rewinds one
    // when no end-of-turn token is known yet (`SessionTurns`, held in
    // gen_ai_turns_test.dart), and a model that cannot rewind rebuilds from
    // its history, which this fake does not model either.
    final rewound =
        how == AfterTurn.rewind ||
        (how == AfterTurn.keepStopped && emitted == 0);
    final pending = _pending.remove(sessionId) ?? 0;
    if (ran && !rewound) {
      _held[sessionId] = (_held[sessionId] ?? 0) + pending;
    }
    if (rewound && ran && turns != null) {
      if (turns <= 1) {
        _turns.remove(sessionId);
      } else {
        _turns[sessionId] = turns - 1;
      }
    }
    return true;
  }

  /// Chunks the last turn of each session emitted.
  final Map<int?, int> _emitted = {};

  /// The images each session's "history" holds, and those of its turn in
  /// flight: kept by a turn that got past its prefill and was not rewound.
  final Map<int?, int> _held = {};
  final Map<int?, int> _pending = {};

  @override
  int imagesHeld({int? sessionId}) => _held[sessionId] ?? 0;

  /// Sessions with a "generator": created by a turn, gone at a reset.
  final Set<int?> _generators = {};

  /// Sessions whose last turn got past its "prefill".
  final Map<int?, bool> _ran = {};

  @override
  int countTokens(String text) {
    _log('count');
    // Deterministic zero-native token count — good enough for lifecycle
    // assertions, which only care about the reply round-tripping.
    return (text.length / 4).ceil();
  }

  /// Ten tokens a turn.
  @override
  int? contextTokens({int? sessionId}) {
    final turns = _turns[sessionId] ?? 0;
    if (_generators.contains(sessionId)) return turns * 10;
    return turns == 0 ? 0 : null;
  }

  @override
  void resetGenerator({int? sessionId}) {
    _context.forget(sessionId);
    _turns.remove(sessionId);
    _held.remove(sessionId);
    _generators.remove(sessionId);
    _log(sessionId == null ? 'reset' : 'reset:$sessionId');
    if (_config['gateReset'] == true) _blockUntilReleased();
    if (_config['killOnReset'] == true) {
      Isolate.current.kill(priority: Isolate.immediate);
    }
    if (_config['throwOnReset'] == true) {
      throw StateError('fake generator reset blew up');
    }
  }

  @override
  void close() {
    if (_config['gateClose'] == true) _blockUntilReleased();
    _log('close');
    if (_config['throwOnClose'] == true) {
      throw StateError('fake GenAI close blew up');
    }
  }
}

/// Each medium of [media] as its last byte, the tag the tests give it.
String _lastBytes(List<Uint8List> media) =>
    media.map((m) => m.isEmpty ? '-' : '${m.last}').join(',');

/// [seed] with each message's media lists as their last bytes.
List<Map<String, Object>>? _seedTags(List<Map<String, Object>>? seed) => seed
    ?.map(
      (m) => {
        for (final MapEntry(:key, :value) in m.entries)
          key: value is List<Uint8List> ? _lastBytes(value) : value,
      },
    )
    .toList();
