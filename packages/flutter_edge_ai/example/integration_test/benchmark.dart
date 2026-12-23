// The benchmark shared by benchmark_comparison_test.dart here and
// benchmark_test.dart in flutter_edge_ai_llama's example: the same prompts on
// any engine and native platform. The token numbers are the engine's own
// (`InferenceChat.lastTurnMetrics`); one it does not report stays null.
//
// Set with --dart-define:
//   BENCHMARK_MODEL       absolute path on the device (an ONNX model's
//                         directory, a built-in model's name)
//   BENCHMARK_FILE_TYPE   a ModelFileType: litertlm (default), onnx,
//                         gguf, builtIn
//   BENCHMARK_MODEL_TYPE  a ModelType: gemmaIt (default), qwen3, phi, general...
//   BENCHMARK_BACKEND     gpu (default), cpu, npu
//   BENCHMARK_MAX_TOKENS  the context window, 4096 by default
//   BENCHMARK_MAX_OUTPUT_TOKENS  the cap on every reply, 256 by default
//   BENCHMARK_PHASES      of text, multi_turn, vision, audio, long; the first
//                         two by default for BENCHMARK_MODEL
//   BENCHMARK_PROMPT_FILE device path of the prompt the long phase asks
//   BENCHMARK_REPEATS     measured asks of it after one warm-up, 5 by default
//   PEAK_INTERVAL_MS      see [_peakIntervalMs]
//
// On macOS a path outside the app's container needs the App Sandbox off in
// macos/Runner/DebugProfile.entitlements.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_diagnostics/flutter_edge_ai_diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

import 'benchmark_peak_sampler.dart';

/// The backend every phase asks for. Recorded in each result next to the one
/// that actually ran, so the two cannot drift apart.
final _requestedBackend = PreferredBackend.values.byName(
  const String.fromEnvironment('BENCHMARK_BACKEND', defaultValue: 'gpu'),
);

const _maxTokens = int.fromEnvironment(
  'BENCHMARK_MAX_TOKENS',
  defaultValue: 4096,
);

/// The same for every engine, so that their replies are of comparable length.
const _maxOutputTokens = int.fromEnvironment(
  'BENCHMARK_MAX_OUTPUT_TOKENS',
  defaultValue: 256,
);

/// Greedy decoding, so every run of a model decodes the same tokens.
const _benchmarkTopK = 1;

/// A device path to a long prompt for the `long` phase (about 1024 tokens,
/// as in SADAIR's 1024-in / 256-out method).
const _promptFile = String.fromEnvironment('BENCHMARK_PROMPT_FILE');

/// How many times the `long` phase asks its prompt, each on a fresh chat,
/// after one warm-up (recorded as `warmup`, so it can be left out).
const _repeats = int.fromEnvironment('BENCHMARK_REPEATS', defaultValue: 5);

/// How often the sampled peak reads memory while a load or a prompt runs, in
/// milliseconds; 0 switches the sampler off (`interval_ms: null` in the JSON).
/// Set with `--dart-define=PEAK_INTERVAL_MS=250`.
///
/// One read of `smaps_rollup` took ~150 ms on the vivo 1933 (Android 11, kernel
/// 4.9), so this cannot be small: sampling every 250 ms delayed the first token
/// by +3.8% overall (+14% to +23% on short prompts), every 1000 ms by +1.5%.
/// The read also costs more on kernels before 5.10, where the `smaps_rollup`
/// walk holds `mmap_lock` and stalls the model's threads. Every record carries
/// `read_ms`, so its own bias is visible; run with 0 for clean timings.
const _peakIntervalMs = int.fromEnvironment(
  'PEAK_INTERVAL_MS',
  defaultValue: 1000,
);

/// A model to measure and the phases to run on it.
class BenchmarkModel {
  const BenchmarkModel({
    required this.name,
    required this.path,
    this.fileType = ModelFileType.litertlm,
    this.modelType = ModelType.gemmaIt,
    this.phases = const ['text', 'multi_turn', 'vision', 'audio'],
  });

  final String name;

  /// What BENCHMARK_MODEL takes.
  final String path;
  final ModelFileType fileType;
  final ModelType modelType;
  final List<String> phases;

  /// The model of the --dart-defines, or null without BENCHMARK_MODEL.
  static BenchmarkModel? fromEnvironment() {
    const path = String.fromEnvironment('BENCHMARK_MODEL');
    if (path.isEmpty) return null;
    return BenchmarkModel(
      name: path.split(RegExp(r'[/\\]')).lastWhere((part) => part.isNotEmpty),
      path: path,
      fileType: ModelFileType.values.byName(
        const String.fromEnvironment(
          'BENCHMARK_FILE_TYPE',
          defaultValue: 'litertlm',
        ),
      ),
      modelType: ModelType.values.byName(
        const String.fromEnvironment(
          'BENCHMARK_MODEL_TYPE',
          defaultValue: 'gemmaIt',
        ),
      ),
      phases: _parsePhases(
        const String.fromEnvironment(
          'BENCHMARK_PHASES',
          defaultValue: 'text,multi_turn',
        ),
      ),
    );
  }
}

// --- Benchmark result ---

class BenchmarkResult {
  final BenchmarkModel model;
  final String engine;
  final String testCategory;
  final String testName;
  final String question;
  final String response;
  final int durationMs;

  /// From sending the message to the first text, by the app's clock; null
  /// when the reply had none.
  final int? firstTokenMs;
  final DateTime timestamp;
  final BenchmarkMemory memory;

  /// The engine's own numbers for this turn; null when it reports none.
  final TurnMetrics? metrics;
  final TurnEnd? turnEnd;

  BenchmarkResult({
    required this.model,
    required this.engine,
    required this.testCategory,
    required this.testName,
    required this.question,
    required this.response,
    required this.durationMs,
    required this.firstTokenMs,
    required this.timestamp,
    required this.memory,
    this.metrics,
    this.turnEnd,
  });

  Map<String, dynamic> toJson() => {
    'model': model.name,
    'engine': engine,
    'file_type': model.fileType.name,
    'category': testCategory,
    'test': testName,
    'question': question,
    'response': response,
    'duration_ms': durationMs,
    'first_token_ms': firstTokenMs,
    'timestamp': timestamp.toIso8601String(),
    // What decides whether two records' numbers can be compared: available
    // memory is device-wide MemAvailable on Android but per-app headroom on
    // iOS, and anonymous memory understates a GPU model.
    'platform': Platform.operatingSystem,
    'backend': {
      'requested': _requestedBackend.name,
      'active': memory.activeBackend?.name,
    },
    'memory': memory.toJson(),
    'max_tokens': _maxTokens,
    'max_output_tokens': _maxOutputTokens,
    'turn_end': turnEnd?.name,
    'tokens': switch (metrics) {
      null => null,
      final metrics => {
        'input_tokens': metrics.inputTokens,
        'output_tokens': metrics.outputTokens,
        'native_time_to_first_token_ms':
            metrics.timeToFirstToken?.inMilliseconds,
        'native_tokens_per_second': metrics.tokensPerSecond,
      },
    },
  };
}

// --- Memory ---

/// Anonymous bytes around one model load, the backend that ran, and any read
/// errors (null bytes where unreadable). One per phase, shared by every record
/// of that phase.
typedef LoadMemory = ({
  int? before,
  int? after,
  PeakReading peak,
  PreferredBackend? activeBackend,
  List<String> errors,
});

/// What the OS charged this app around one prompt, from
/// `flutter_edge_ai_diagnostics`.
///
/// The `anonymous_bytes` values are single readings at the boundaries of the
/// load and of the prompt. `sampled_peak_bytes` is the highest anonymous
/// reading among those and the periodic reads taken every `interval_ms` during
/// the load and during the prompt. It is a sampled peak, not a high-water
/// mark: a spike shorter than the interval can be missed, and Android keeps no
/// anonymous-only peak to read instead. `samples` counts the periodic reads
/// that returned a value and `failed` those that failed, per window, so 0
/// samples means only the boundary readings. `read_ms` is `{mean, max}` of the
/// successful reads. The reads run on the main isolate while the stopwatch
/// runs, so they add a cost to `first_token_ms` and `duration_ms` (see
/// `_peakIntervalMs` for what was measured); `interval_ms` is null when the
/// sampler was off.
///
/// The windows do not cover everything. For vision and audio, `openChat`
/// runs between `after_load` and `before_prompt`, and that is where the
/// encoder's kernels compile: a transient there lands in neither window.
///
/// `anonymous_bytes` is memory the OS cannot reclaim by dropping file pages.
/// It excludes weights read from an mmapped file. On Android it largely
/// excludes GPU-only memory (KGSL, Mali and dmabuf sit mostly outside smaps),
/// so with `PreferredBackend.gpu` the load delta understates what the model
/// costs; on Adreno, KGSL buffers mapped into the CPU (`/dev/kgsl-3d0`) can
/// land in `Private_Dirty`, so it is not zero either. Compare numbers only
/// between records with the same `platform` and `backend`.
///
/// `before_load`, `after_load` and the load's sampled peak belong to the phase
/// and repeat in every record of it: summing load deltas across records counts
/// one load once per record. `before_prompt` - `after_load` is everything since the load:
/// creating the chat, plus any earlier prompts in the same phase.
///
/// A null with no entry in `read_errors` means the platform has no such value.
/// A null with an entry means the read failed.
class BenchmarkMemory {
  const BenchmarkMemory({
    this.beforeLoad,
    this.afterLoad,
    this.beforePrompt,
    this.afterPrompt,
    this.availableAfterPrompt,
    this.activeBackend,
    this.loadPeak,
    this.promptPeak,
    this.readErrors = const [],
  });

  final int? beforeLoad;
  final int? afterLoad;
  final int? beforePrompt;
  final int? afterPrompt;

  /// Device-wide `MemAvailable` on Android: an optimistic upper bound, since
  /// lmkd kills well before it reaches zero.
  final int? availableAfterPrompt;

  /// The backend the model actually ran on, when the runtime says.
  final PreferredBackend? activeBackend;

  /// Sampled peaks over the load and over this prompt; see the class docs.
  final PeakReading? loadPeak;
  final PeakReading? promptPeak;

  /// Failed reads, as `"<sample>: <error>"`. The load's own errors repeat in
  /// every record of the phase, like `before_load` and `after_load`.
  final List<String> readErrors;

  Map<String, dynamic> toJson() => {
    'anonymous_bytes': {
      'before_load': beforeLoad,
      'after_load': afterLoad,
      'before_prompt': beforePrompt,
      'after_prompt': afterPrompt,
    },
    'available_bytes_after_prompt': availableAfterPrompt,
    'sampled_peak_bytes': {
      'load': loadPeak?.bytes,
      'prompt': promptPeak?.bytes,
      'interval_ms': promptPeak?.intervalMs ?? loadPeak?.intervalMs,
      'samples': {'load': loadPeak?.samples, 'prompt': promptPeak?.samples},
      'failed': {'load': loadPeak?.failures, 'prompt': promptPeak?.failures},
      'read_ms': {
        'load': _readMsJson(loadPeak),
        'prompt': _readMsJson(promptPeak),
      },
    },
    'read_errors': readErrors,
  };

  /// One line for the live log:
  /// `load +812.3 MiB, prompt +4.1 MiB (anonymous), sampled peak 1043.7 MiB`.
  String describe() =>
      'load ${_signedMiB(beforeLoad, afterLoad)}, '
      'prompt ${_signedMiB(beforePrompt, afterPrompt)} (anonymous), '
      'sampled peak ${_mib(promptPeak?.bytes)}'
      '${readErrors.isEmpty ? '' : ', ${readErrors.length} read error(s)'}';
}

Map<String, dynamic>? _readMsJson(PeakReading? peak) {
  final readMs = peak?.readMs;
  return readMs == null ? null : {'mean': readMs.mean, 'max': readMs.max};
}

String _mib(int? bytes) =>
    bytes == null ? 'n/a' : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';

String _signedMiB(int? before, int? after) {
  if (before == null || after == null) return 'n/a';
  final mib = (after - before) / (1024 * 1024);
  return '${mib >= 0 ? '+' : ''}${mib.toStringAsFixed(1)} MiB';
}

// --- Test data ---

const _textQuestions = <(String name, String question)>[
  ('simple_fact', 'What is the capital of France?'),
  ('explanation', 'Explain quantum entanglement in simple terms'),
  ('creative', 'Write a short poem about the sea'),
  ('technical', 'What are the main differences between TCP and UDP?'),
  (
    'multilingual',
    "Translate 'Hello, how are you?' to Spanish, French, and German",
  ),
];

const _chatSteps = <String>[
  "My name is Alex and I'm a software developer",
  "I'm working on a Flutter project for a hospital",
  "What's my name and what am I working on?",
  'Can you suggest a good architecture pattern for my project?',
  'Summarize our entire conversation in 2 sentences',
];

const _imageQuestions = <(String name, String question)>[
  ('describe_object', 'What do you see in this image? Describe it briefly.'),
  ('describe_detail', 'Describe everything you see in this image in detail.'),
];

const _audioQuestions = <(String name, String question)>[
  ('transcribe_short', 'What was said in this audio?'),
  (
    'transcribe_summarize',
    'Transcribe this audio and summarize what was said.',
  ),
];

// --- Helpers ---

final _allResults = <BenchmarkResult>[];

/// Reads this process's memory from the OS. Null where the package does not
/// run, or where a read fails. A failure is logged and added to [errors] under
/// [label], so the saved JSON keeps it instead of letting a null look like "no
/// such value on this platform". It is not thrown: it must not abort a
/// 60-minute run. The package itself still throws; that a benchmark outlives a
/// failed read is this consumer's call.
Future<MemorySnapshot?> _sampleMemory(String label, List<String> errors) async {
  if (!FlutterEdgeAiDiagnostics.isSupported) return null;
  try {
    return await FlutterEdgeAiDiagnostics.memorySnapshot();
  } on MemoryReadException catch (e) {
    errors.add('$label: $e');
    print('[Benchmark] memory read failed ($label): $e');
    return null;
  }
}

/// One anonymous-bytes reading for the peak sampler. Null where the package
/// does not run; a failed read throws `MemoryReadException`, which the sampler
/// counts.
Future<int?> _readAnonymous() async => FlutterEdgeAiDiagnostics.isSupported
    ? (await FlutterEdgeAiDiagnostics.memorySnapshot()).anonymousBytes
    : null;

PeakSampler _newPeakSampler() => PeakSampler(
  read: _readAnonymous,
  interval: const Duration(milliseconds: _peakIntervalMs),
);

/// A failed periodic read goes into `read_errors` once per window, summarised,
/// so a persistent failure cannot flood the record.
List<String> _peakErrors(String label, PeakReading peak) => peak.failures == 0
    ? const []
    : [
        '$label: ${peak.failures} periodic read(s) failed '
            '(first: ${peak.firstFailure})',
      ];

/// Loads the installed model and reports the anonymous memory before and after:
/// what holding it costs before any prompt runs. Also returns the backend the
/// runtime says it used, and the errors of the two reads.
Future<(InferenceModel, LoadMemory)> _measuredLoad({
  bool supportImage = false,
  bool supportAudio = false,
}) async {
  final errors = <String>[];
  final before = (await _sampleMemory('before_load', errors))?.anonymousBytes;
  final sampler = _newPeakSampler()
    ..observe(before)
    ..start();
  final InferenceModel model;
  try {
    model = await FlutterEdgeAi.getActiveModel(
      maxTokens: _maxTokens,
      preferredBackend: _requestedBackend,
      supportImage: supportImage,
      supportAudio: supportAudio,
      maxNumImages: supportImage ? 1 : null,
    );
  } catch (_) {
    await sampler.cancel();
    rethrow;
  }
  final int? after;
  final PeakReading peak;
  try {
    after = (await _sampleMemory('after_load', errors))?.anonymousBytes;
    peak = await sampler.stop(last: after);
  } catch (_) {
    // The caller never receives the model, so close it here.
    await sampler.cancel();
    try {
      await model.close();
    } catch (_) {}
    rethrow;
  }
  errors.addAll(_peakErrors('sampled_peak_bytes.load', peak));
  return (
    model,
    (
      before: before,
      after: after,
      peak: peak,
      activeBackend: model.activeBackend,
      errors: errors,
    ),
  );
}

/// Runs [run] between a `before_prompt` and an `after_prompt` reading with a
/// peak sampler over it, and returns its result with the memory record. The
/// sampler is stopped on every path, and a failure while stopping never
/// replaces an error from [run].
Future<(T, BenchmarkMemory)> _measuredPrompt<T>(
  LoadMemory load,
  Future<T> Function() run,
) async {
  final readErrors = <String>[];
  final before = await _sampleMemory('before_prompt', readErrors);
  final sampler = _newPeakSampler()
    ..observe(before?.anonymousBytes)
    ..start();
  final T value;
  final MemorySnapshot? after;
  final PeakReading peak;
  try {
    value = await run();
    after = await _sampleMemory('after_prompt', readErrors);
    peak = await sampler.stop(last: after?.anonymousBytes);
  } catch (_) {
    await sampler.cancel();
    rethrow;
  }
  return (value, _promptMemory(load, before, after, peak, readErrors));
}

/// One streamed answer and its timing.
typedef _Answer = ({String text, int? firstTokenMs, int durationMs});

Future<_Answer> _streamAnswer(InferenceChat chat, Message message) async {
  final sw = Stopwatch()..start();
  int? firstTokenMs;
  await chat.addQueryChunk(message);
  final buffer = StringBuffer();
  await for (final response in chat.generateChatResponseAsync()) {
    if (response is TextResponse) {
      firstTokenMs ??= sw.elapsedMilliseconds;
      buffer.write(response.token);
    }
  }
  sw.stop();
  return (
    text: buffer.toString(),
    firstTokenMs: firstTokenMs,
    durationMs: sw.elapsedMilliseconds,
  );
}

BenchmarkMemory _promptMemory(
  LoadMemory load,
  MemorySnapshot? before,
  MemorySnapshot? after,
  PeakReading promptPeak,
  List<String> promptErrors,
) => BenchmarkMemory(
  beforeLoad: load.before,
  afterLoad: load.after,
  beforePrompt: before?.anonymousBytes,
  afterPrompt: after?.anonymousBytes,
  availableAfterPrompt: after?.availableBytes,
  activeBackend: load.activeBackend,
  loadPeak: load.peak,
  promptPeak: promptPeak,
  readErrors: [
    ...load.errors,
    ...promptErrors,
    ..._peakErrors('sampled_peak_bytes.prompt', promptPeak),
  ],
);

Future<Uint8List> _loadAsset(String name) async =>
    (await rootBundle.load('assets/test/$name')).buffer.asUint8List();

Future<void> _install(BenchmarkModel model) async {
  print('[Benchmark] Installing ${model.name} from ${model.path}');
  final installation = FlutterEdgeAi.installModel(
    modelType: model.modelType,
    fileType: model.fileType,
  );
  await switch (model.fileType) {
    ModelFileType.builtIn => installation.fromBundled(model.path),
    ModelFileType.onnx => installation.fromFile(
      '${model.path}/genai_config.json',
    ),
    _ => installation.fromFile(model.path),
  }.install();
}

/// Opens a greedy chat, runs [body] on it and closes it.
Future<void> _withChat(
  InferenceModel model,
  ModelType modelType,
  Future<void> Function(InferenceChat chat) body, {
  bool supportImage = false,
  bool supportAudio = false,
}) async {
  final chat = await model.openChat(
    topK: _benchmarkTopK,
    maxOutputTokens: _maxOutputTokens,
    modelType: modelType,
    supportImage: supportImage,
    supportAudio: supportAudio,
  );
  try {
    await body(chat);
  } finally {
    await chat.close();
  }
}

/// Sends [message] on [chat] and records its answer.
Future<void> _runQuery({
  required BenchmarkModel model,
  required String engine,
  required InferenceChat chat,
  required String category,
  required String testName,
  required Message message,
  required LoadMemory load,
}) async {
  final (answer, memory) = await _measuredPrompt(
    load,
    () => _streamAnswer(chat, message),
  );
  final result = BenchmarkResult(
    model: model,
    engine: engine,
    testCategory: category,
    testName: testName,
    question: message.text,
    response: answer.text,
    durationMs: answer.durationMs,
    firstTokenMs: answer.firstTokenMs,
    timestamp: DateTime.now(),
    memory: memory,
    metrics: chat.lastTurnMetrics,
    turnEnd: chat.lastTurnEnd,
  );
  _allResults.add(result);

  final text = answer.text.replaceAll('\n', ' ');
  print(
    '[Benchmark] $engine ${memory.activeBackend?.name} / ${model.name} / '
    '$category / $testName',
  );
  print(
    '  First token: ${result.firstTokenMs} ms, total: ${result.durationMs} ms, '
    'end: ${result.turnEnd?.name}',
  );
  print('  ${result.metrics ?? 'The engine reports no metrics'}');
  print('  Memory: ${memory.describe()}');
  print(
    '  Response: "${text.length > 100 ? '${text.substring(0, 100)}...' : text}"',
  );
}

/// One phase: its own load of the installed model, then its prompts.
Future<void> _runPhase(
  BenchmarkModel config,
  List<InferenceEngineProvider> engines,
  String phase,
) async {
  final (model, load) = await _measuredLoad(
    supportImage: phase == 'vision',
    supportAudio: phase == 'audio',
  );
  try {
    final spec = FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel;
    final engine = engines
        .firstWhere((engine) => engine.canHandle(spec as InferenceModelSpec))
        .name;
    Future<void> ask(InferenceChat chat, String testName, Message message) =>
        _runQuery(
          model: config,
          engine: engine,
          chat: chat,
          category: phase,
          testName: testName,
          message: message,
          load: load,
        );

    switch (phase) {
      case 'text':
        // A new chat per question.
        for (final (name, question) in _textQuestions) {
          await _withChat(
            model,
            config.modelType,
            (chat) =>
                ask(chat, name, Message.text(text: question, isUser: true)),
          );
        }
      case 'multi_turn':
        await _withChat(model, config.modelType, (chat) async {
          for (final (i, step) in _chatSteps.indexed) {
            await ask(
              chat,
              'step_${i + 1}',
              Message.text(text: step, isUser: true),
            );
          }
        });
      case 'vision':
        final image = await _loadAsset('test_image.jpg');
        for (final (name, question) in _imageQuestions) {
          await _withChat(
            model,
            config.modelType,
            supportImage: true,
            (chat) => ask(
              chat,
              name,
              Message.withImage(
                text: question,
                imageBytes: image,
                isUser: true,
              ),
            ),
          );
        }
      case 'audio':
        final audio = await _loadAsset('test_audio.wav');
        for (final (name, question) in _audioQuestions) {
          await _withChat(
            model,
            config.modelType,
            supportAudio: true,
            (chat) => ask(
              chat,
              name,
              Message.withAudio(
                text: question,
                audioBytes: audio,
                isUser: true,
              ),
            ),
          );
        }
      case 'long':
        final prompt = _longPrompt!;
        for (var i = 0; i <= _repeats; i++) {
          await _withChat(
            model,
            config.modelType,
            (chat) => ask(
              chat,
              i == 0 ? 'warmup' : 'long_$i',
              Message.text(text: prompt, isUser: true),
            ),
          );
        }
      default:
        throw ArgumentError.value(phase, 'BENCHMARK_PHASES');
    }
  } finally {
    await model.close();
  }
}

const _knownPhases = {'text', 'multi_turn', 'vision', 'audio', 'long'};

/// The phases of [value], a comma-separated list, checked before any model
/// loads: an unknown or empty phase is refused here, not after the others ran.
List<String> _parsePhases(String value) {
  final phases = [for (final phase in value.split(',')) phase.trim()];
  for (final phase in phases) {
    if (!_knownPhases.contains(phase)) {
      throw ArgumentError.value(
        value,
        'BENCHMARK_PHASES',
        'each phase must be one of ${_knownPhases.join(', ')}',
      );
    }
  }
  return phases;
}

/// The prompt of the `long` phase, read by [_checkPhases] before any model
/// loads.
String? _longPrompt;

/// Checks the phases of every model before the first install, the default
/// models' too, and reads the `long` phase's prompt, so a bad phase, a
/// missing or unreadable prompt file or a repeat count below 1 costs no load.
Future<void> _checkPhases(List<BenchmarkModel> models) async {
  final phases = {for (final model in models) ...model.phases};
  for (final phase in phases) {
    if (!_knownPhases.contains(phase)) {
      throw ArgumentError.value(
        phase,
        'phases',
        'must be one of ${_knownPhases.join(', ')}',
      );
    }
  }
  if (!phases.contains('long')) return;
  if (_promptFile.isEmpty) {
    throw ArgumentError('The long phase needs BENCHMARK_PROMPT_FILE');
  }
  if (_repeats < 1) {
    throw ArgumentError.value(_repeats, 'BENCHMARK_REPEATS', 'must be >= 1');
  }
  _longPrompt = await File(_promptFile).readAsString();
}

Future<void> _saveResults() async {
  // The app's own temporary directory, writable on every platform (on
  // Android read it with `adb shell run-as <package> cat <path>`).
  final directory = Directory.systemTemp.path;
  final path =
      '$directory/benchmark_results_'
      '${DateTime.now().millisecondsSinceEpoch}.json';
  await File(path).writeAsString(
    const JsonEncoder.withIndent(
      '  ',
    ).convert(_allResults.map((r) => r.toJson()).toList()),
  );
  print('[Benchmark] ${_allResults.length} results saved to $path');
}

/// Registers [engines] and measures the model of the --dart-defines, or
/// [defaultModels] without one. Call it from the body of a test.
Future<void> runBenchmark({
  required List<InferenceEngineProvider> engines,
  List<BenchmarkModel> defaultModels = const [],
}) async {
  final model = BenchmarkModel.fromEnvironment();
  final models = model == null ? defaultModels : [model];
  if (models.isEmpty) {
    markTestSkipped('Pass --dart-define=BENCHMARK_MODEL=<path>');
    return;
  }
  await _checkPhases(models);
  await FlutterEdgeAi.initialize(inferenceEngines: engines);
  try {
    for (final model in models) {
      await _install(model);
      for (final phase in model.phases) {
        await _runPhase(model, engines, phase);
      }
    }
  } finally {
    await _saveResults();
  }
}
