// Registry evidence for any LiteRT-LM variant of the model registry
// (model_registry/README.md, "Evidence"): it installs the variant named by
// VARIANT, loads it on BACKEND and records what passed through
// registry_evidence.dart:
// - `text`: a greedy one-word answer names the capital of France;
// - `thinking`, when the variant supports it: with thinking on the chat gives
//   a thought and an answer, with it off an answer and no thought;
// - `vision`, when the variant takes images: the bundled photo is named
//   (a black puppy), recorded on the vision encoder's backend.
// Every answer is matched as a whole word and must be short, and every turn
// has an output cap, so a reply that loops until the cap fails.
//
// `litertlm_ffi_test.dart` is the Gemma 4 release suite; this one is for the
// other registry builds, one variant and one backend per run.
//
// The model file: a staged copy when there is one (Android
// /data/local/tmp/flutter_gemma_test/, Linux ~/models, Windows
// %USERPROFILE%\models, macOS ~/models then the container's Documents),
// otherwise the catalog build from Hugging Face. A staged file counts as
// evidence only when its bytes are the registry's.
//
// Run, from packages/flutter_edge_ai/example:
//   flutter test integration_test/litertlm_registry_variant_test.dart \
//     -d <device> --dart-define=VARIANT=qwen3.5-0.8b/mixed48-h1024 \
//     --dart-define=BACKEND=gpu
// BACKEND defaults to the variant's own (the run fails when another backend
// ran). The registry describes what an app gets from the defaults, so any of
// these makes the run a probe that records no evidence: PROBE=true (also for
// a backend the registry withholds), ACTIVATION=float16|float32 (the GPU
// activation type; unset: the engine's own choice), MAX_TOKENS (the context;
// unset: the variant's) and THINKING_BUDGET (`LiteRtLmEngine.
// thinkingTokenBudget`). Without a budget, a Qwen3.5 0.8B thought can run past
// the 2048-token cap of the thinking turn with no answer (2026-12-08: dynamic-
// wi8 on the RTX 3050 and the vivo CPU, mixed48 on the Linux CPU); the thinking
// check then fails and only the cells that answered record it. VERBOSE=true
// prints LiteRT-LM's native log, which names the GPU adapter; it does not
// change what the run records.
import 'dart:io';
import 'dart:math' show min;

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_diagnostics/flutter_edge_ai_diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtLmEngine;

import 'local_model_file_io.dart' show macosStagedFilePath;
import 'registry_evidence.dart';

const _variantId = String.fromEnvironment('VARIANT');
const _backendName = String.fromEnvironment('BACKEND');
const _maxTokens = int.fromEnvironment('MAX_TOKENS');
const _thinkingBudget = int.fromEnvironment('THINKING_BUDGET');
const _activationName = String.fromEnvironment('ACTIVATION');
const _memory = bool.fromEnvironment('MEMORY');
const _verbose = bool.fromEnvironment('VERBOSE');
const _probe =
    bool.fromEnvironment('PROBE') ||
    _activationName != '' ||
    _maxTokens > 0 ||
    _thinkingBudget > 0;

/// Output caps: a one-word answer, and a thought plus a short answer.
const _answerTokens = 32;
const _thinkingTurnTokens = 2048;

/// The longest answer, in characters, that still counts as a short one.
const _shortAnswer = 40;

/// [reply] holds [word] (a pattern) as a whole word, and is short.
void _expectShortAnswer(String reply, String word) {
  expect(
    reply.trim().length,
    lessThanOrEqualTo(_shortAnswer),
    reason: 'not a short answer: "$reply"',
  );
  expect(
    RegExp('\\b(?:$word)\\b', caseSensitive: false).hasMatch(reply),
    isTrue,
    reason: 'no whole-word "$word" in "$reply"',
  );
}

/// The model, loaded once by the first test that needs it.
InferenceModel? _model;

/// The backend the run asked for; every test checks the model ran on it.
PreferredBackend? _askedBackend;
InferenceVariant? _variant;

/// The staged file the model was installed from, or null for the catalog.
String? _stagedPath;

String? _stagedCandidate(String name) {
  final home = Platform.environment['HOME'];
  if (Platform.isAndroid) return '/data/local/tmp/flutter_gemma_test/$name';
  if (Platform.isMacOS) return macosStagedFilePath(name);
  if (Platform.isLinux) return '$home/models/$name';
  if (Platform.isWindows) {
    return '${Platform.environment['USERPROFILE']}\\models\\$name';
  }
  return null;
}

/// The variant VARIANT names; fails the test for any other value.
InferenceVariant _variantOrFail() {
  if (_variantId.isEmpty) {
    fail('set --dart-define=VARIANT=<model id>/<slug>');
  }
  final variant = FlutterEdgeAi.catalog.variantById(_variantId);
  if (variant is! InferenceVariant) {
    fail('$_variantId is not an LLM variant of the catalog (got $variant)');
  }
  if (variant.fileType != ModelFileType.litertlm) {
    fail('$_variantId is a ${variant.fileType.name} build, not .litertlm');
  }
  return variant;
}

/// Registers the engines and resolves VARIANT, once; every test calls it
/// first, so each one also runs alone (`--plain-name`).
Future<InferenceVariant> _init() async {
  if (_variant case final variant?) return variant;
  if (_verbose) FlutterEdgeAi.logLevel = EdgeAiLogLevel.verbose;
  await FlutterEdgeAi.initialize(
    inferenceEngines: const [
      LiteRtLmEngine(
        backendFallback: false,
        thinkingTokenBudget: _thinkingBudget > 0 ? _thinkingBudget : null,
      ),
    ],
  );
  return _variant = _variantOrFail();
}

Future<InferenceModel> _ensureModel() async {
  if (_model case final model?) {
    _expectAskedBackend(model);
    return model;
  }
  final variant = await _init();
  final backend = _backendName.isEmpty
      ? variant.runtimeDefaults.preferredBackend
      : PreferredBackend.values.byName(_backendName);
  _askedBackend = backend;
  if (!_probe && !variant.backendsHere.contains(backend)) {
    fail(
      '$_variantId does not run on ${backend?.name} here '
      '(${variant.backendsHere.map((b) => b.name).join(', ')})',
    );
  }
  final name = variant.file!.installFilename;
  final staged = _stagedCandidate(name);
  if (staged != null && File(staged).existsSync()) {
    await FlutterEdgeAi.installModel(
      modelType: variant.modelType,
      fileType: variant.fileType,
    ).fromFile(staged).install();
    _stagedPath = staged;
  } else {
    await FlutterEdgeAi.installModelFromCatalog(variant).install();
  }
  await _printMemory('before load');
  final watch = Stopwatch()..start();
  final model = await FlutterEdgeAi.getActiveModel(
    maxTokens: _maxTokens > 0 ? _maxTokens : variant.runtimeDefaults.maxTokens,
    preferredBackend: backend,
    supportImage: variant.supportsImage,
    activationDataType: _activationName.isEmpty
        ? null
        : ActivationDataType.values.byName(_activationName),
  );
  // Kept before anything that can throw (the memory read, the backend
  // check), so tearDownAll closes it.
  _model = model;
  await _printMemory('after load');
  _expectAskedBackend(model);
  print(
    '[variant] $_variantId: asked ${backend?.name}, activation '
    '${_activationName.isEmpty ? 'default' : _activationName}, ran '
    '${model.activeBackend?.name}, vision ${model.activeVisionBackend?.name}, '
    'loaded in ${watch.elapsedMilliseconds} ms from '
    '${_stagedPath ?? 'the catalog'}',
  );
  return model;
}

void _expectAskedBackend(InferenceModel model) => expect(
  model.activeBackend,
  _askedBackend,
  reason: 'asked ${_askedBackend?.name}, ran ${model.activeBackend?.name}',
);

/// MEMORY=true: one `[memory]` line, the process's own figures.
Future<void> _printMemory(String when) async {
  if (!_memory) return;
  final m = await FlutterEdgeAiDiagnostics.memorySnapshot();
  const mib = 1024 * 1024;
  print(
    '[memory] $when: anonymous ${(m.anonymousBytes ?? 0) / mib} MiB, '
    'fileBacked ${m.fileBackedBytes == null ? 'n/a' : m.fileBackedBytes! / mib} MiB, '
    'available ${m.availableBytes == null ? 'n/a' : m.availableBytes! / mib} MiB',
  );
}

/// Records that [check] passed, on [backend] (what ran, not what was asked).
Future<void> _evidence(String check, PreferredBackend? backend) async {
  if (_probe) {
    print(
      '[variant] $check passed in a probe (PROBE, ACTIVATION, MAX_TOKENS or '
      'THINKING_BUDGET): not recorded',
    );
    return;
  }
  if (backend == null) fail('$check passed, but no backend is reported');
  final path = _stagedPath;
  if (path != null) {
    await recordEvidence(path: path, backend: backend, check: check);
  } else {
    await recordCatalogEvidence(_variant!, backend: backend, check: check);
  }
}

/// One greedy turn of a fresh session.
Future<String> _ask(Message message) async {
  final model = await _ensureModel();
  final session = await model.openSession(
    topK: 1,
    maxOutputTokens: _answerTokens,
    enableVisionModality: message.hasImage,
  );
  try {
    await session.addQueryChunk(message);
    final watch = Stopwatch()..start();
    final reply = await session.getResponseAsync().join();
    print('[variant] ${watch.elapsedMilliseconds} ms: "$reply"');
    return reply;
  } finally {
    await session.close();
  }
}

/// A chat turn on the model's own sampler with a fixed seed: what it thought
/// and what it answered. Not greedy: Qwen's cards advise against greedy
/// decoding with thinking on, and Qwen3.5 0.8B then repeats one line until
/// the context is full (measured on Linux CPU).
Future<(String, String)> _chatTurn({required bool thinking}) async {
  final model = await _ensureModel();
  final chat = await model.openChat(
    randomSeed: 1,
    enableThinking: thinking,
    maxOutputTokens: thinking ? _thinkingTurnTokens : _answerTokens,
  );
  try {
    await chat.addQueryChunk(
      const Message(
        text: 'What is 17 + 25? Reply with just the number.',
        isUser: true,
      ),
    );
    final thought = StringBuffer();
    final answer = StringBuffer();
    await for (final r in chat.generateChatResponseAsync()) {
      switch (r) {
        case ThinkingResponse(:final content):
          thought.write(content);
        case TextResponse(:final token):
          answer.write(token);
        default:
          fail('unexpected response $r');
      }
    }
    print(
      '[variant] thinking=$thinking: thought ${thought.length} chars, '
      'answer "$answer"',
    );
    if (thought.isNotEmpty) {
      final t = '$thought';
      print(
        '[variant] thought ends: "${t.substring(t.length - min(t.length, 200))}"',
      );
    }
    return ('$thought', '$answer');
  } finally {
    await chat.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  tearDownAll(() async {
    await _model?.close();
  });

  testWidgets('text', (_) async {
    final reply = await _ask(
      const Message(
        text: 'What is the capital of France? Answer with one word.',
        isUser: true,
      ),
    );
    _expectShortAnswer(reply, 'paris');
    await _evidence('text', _model!.activeBackend);
  });

  testWidgets('thinking on and off', (_) async {
    final variant = await _init();
    if (!variant.supportsThinking) {
      markTestSkipped('$_variantId does not support thinking');
      return;
    }
    final (thought, answer) = await _chatTurn(thinking: true);
    expect(thought.trim(), isNotEmpty, reason: 'no thought with thinking on');
    expect(answer.trim(), isNotEmpty, reason: 'no answer with thinking on');
    _expectShortAnswer(answer, '42');
    final (offThought, offAnswer) = await _chatTurn(thinking: false);
    expect(offThought, isEmpty, reason: 'a thought with thinking off');
    _expectShortAnswer(offAnswer, '42');
    await _evidence('thinking', _model!.activeBackend);
  });

  testWidgets('vision', (_) async {
    final variant = await _init();
    if (!variant.supportsImage) {
      markTestSkipped('$_variantId does not take images');
      return;
    }
    final image = await rootBundle.load('assets/test/test_image.jpg');
    final reply = await _ask(
      Message(
        text: 'What animal is in this photo? Answer with one word.',
        isUser: true,
        imageBytes: image.buffer.asUint8List(),
      ),
    );
    _expectShortAnswer(reply, 'dog|puppy');
    await _evidence('vision', _model!.activeVisionBackend);
  });
}
