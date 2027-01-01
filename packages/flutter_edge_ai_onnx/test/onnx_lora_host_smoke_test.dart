// Host smoke test for LoRA adapters (#944) — REAL ORT-GenAI through the real
// `dart:ffi` worker and `OnnxInferenceModel`: sessions of one model with an
// `.onnx_adapter` and without it answer as the adapter and as the base, and
// each refusal reads as the design says.
//
// Skips each case whose files are not given. Written against gemma-3-270m-it
// and a rank-16 LoRA trained to answer like a pirate, on macOS arm64 CPU. The
// bases were exported with the model builder (`adapter_path`, and for int4
// `nodes_to_exclude` on the LoRA MatMuls); a script of the #944 research then
// turned the baked LoRA matrices into graph inputs with zero defaults and
// wrote the adapter with onnxruntime's `AdapterFormat`. litetune does not
// write these files yet.
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=/dir/with/libonnxruntime+libonnxruntime-genai
//   ONNX_LORA_ADAPTER=/path/pirate.onnx_adapter
//   ONNX_LORA_BASE_DIR=/dir    base with LoRA inputs and zero defaults (fp32)
//   ONNX_LORA_INT4_BASE_DIR=/dir   the same, int4, LoRA MatMuls kept fp32
//   ONNX_LORA_NO_DEFAULTS_DIR=/dir base with LoRA inputs, no default values
//   ONNX_LORA_LARGE_DIR=/dir       optional: a large model for the static
//                                  check's timing (Phi-3.5-mini int4)
//   ONNX_LORA_NO_SLOTS_DIR=/dir    base exported without LoRA inputs
//   ONNX_LORA_MODEL_TYPE=qwen      optional: a Qwen base (default Gemma)
//   ONNX_LORA_PROVIDERS=WebGPU     optional: load on WebGPU (outside a
//                                  sandbox that hides Metal)
// Gemma 3 needs a context of at least 512 (its sliding window).
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/onnx_graph_reader.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/onnx_lora_inputs.dart';
import 'package:flutter_test/flutter_test.dart';

const _context = 1024;
const _question = 'What is the capital of Italy?';

String? _env(String name) {
  final value = Platform.environment[name];
  return value == null || value.isEmpty ? null : value;
}

final _libs = _env(genAiLibsDirEnvVar);
final _adapter = _env('ONNX_LORA_ADAPTER');

/// A skip reason, or false when [dir] and the libraries are there.
Object _skipUnless(String? dir, {bool adapter = true}) {
  if (_libs == null) return 'set $genAiLibsDirEnvVar';
  if (dir == null || !File('$dir/genai_config.json').existsSync()) {
    return 'model directory not given';
  }
  if (adapter && (_adapter == null || !File(_adapter!).existsSync())) {
    return 'set ONNX_LORA_ADAPTER';
  }
  return false;
}

/// `ONNX_LORA_PROVIDERS=WebGPU` loads on that execution provider (the
/// engine's `preferredBackend: gpu` on macOS arm64), `cpu` on the CPU; unset
/// keeps the model's own.
final _providers = switch (_env('ONNX_LORA_PROVIDERS')) {
  'cpu' => const <String>[],
  final String names => names.split(','),
  null => null,
};

Future<OnnxInferenceModel> _load(String dir) async {
  final client = GenAiFfiClient();
  await client.loadWithProviders(
    dir,
    contextWindow: _context,
    providers: _providers,
  );
  addTearDown(client.shutdown);
  // ignore: avoid_print
  print('[lora] loaded $dir on ${client.deviceType}');
  if (_providers case [final provider]) {
    expect(client.deviceType, provider);
  }
  final model = OnnxInferenceModel(
    client: client,
    maxTokens: _context,
    modelType: _env('ONNX_LORA_MODEL_TYPE') == 'qwen'
        ? ModelType.qwen
        : ModelType.gemmaIt,
    activeBackend: null,
    onClose: () {},
  );
  addTearDown(model.close);
  return model;
}

Future<String> _ask(InferenceModelSession session) async {
  final sw = Stopwatch()..start();
  await session.addQueryChunk(const Message(text: _question, isUser: true));
  final reply = (await session.getResponse()).trim();
  final tps = session.getSessionMetrics().tokensPerSecond;
  // ignore: avoid_print
  print(
    '[lora] ${sw.elapsedMilliseconds} ms, '
    '${tps?.toStringAsFixed(1)} tok/s: $reply',
  );
  return reply;
}

Future<InferenceModelSession> _open(
  OnnxInferenceModel model, {
  String? loraPath,
}) async {
  final sw = Stopwatch()..start();
  final session = await model.openSession(
    topK: 1,
    maxOutputTokens: 24,
    loraPath: loraPath,
  );
  // ignore: avoid_print
  print(
    '[lora] openSession(${loraPath == null ? 'no adapter' : 'adapter'}) '
    '${sw.elapsedMilliseconds} ms',
  );
  return session;
}

bool _isPirate(String reply) =>
    RegExp(r'arr|matey|ahoy', caseSensitive: false).hasMatch(reply);

/// [body], failing on any warning the client prints — among them a reset
/// whose adapter could not be unloaded ("Adapter still in use").
Future<void> _withoutWarnings(Future<void> Function() body) async {
  final warnings = <String>[];
  await runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        if (line.contains('WARNING')) warnings.add(line);
        parent.print(zone, line);
      },
    ),
  );
  expect(warnings, isEmpty);
}

Future<void> _adapterAndBaseSideBySide(String dir) =>
    _withoutWarnings(() => _sideBySide(dir));

Future<void> _sideBySide(String dir) async {
  final model = await _load(dir);
  final a = await _open(model, loraPath: _adapter);
  final b = await _open(model);
  final c = await _open(model, loraPath: _adapter);

  final a1 = await _ask(a);
  final b1 = await _ask(b);
  final c1 = await _ask(c);
  await b.close();
  final b2 = await _ask(await _open(model));
  expect(_isPirate(a1), isTrue, reason: a1);
  expect(_isPirate(c1), isTrue, reason: c1);
  expect(b1.toLowerCase(), contains('rome'));
  expect(_isPirate(b1), isFalse, reason: b1);
  expect(b2.toLowerCase(), contains('rome'));

  // Unloaded after both are closed, then loaded again by the next session.
  await a.close();
  await c.close();
  final d = await _open(model, loraPath: _adapter);
  expect(_isPirate(await _ask(d)), isTrue);

  // The legacy lane: with the adapter, then without it.
  final legacy = await model.createSession(
    topK: 1,
    maxOutputTokens: 24,
    loraPath: _adapter,
  );
  expect(_isPirate(await _ask(legacy)), isTrue);
  final plain = await model.createSession(topK: 1, maxOutputTokens: 24);
  expect((await _ask(plain)).toLowerCase(), contains('rome'));
  await model.close();
}

void main() {
  test(
    'fp32 base: sessions with the adapter and without it, side by side',
    () => _adapterAndBaseSideBySide(_env('ONNX_LORA_BASE_DIR')!),
    skip: _skipUnless(_env('ONNX_LORA_BASE_DIR')),
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'int4 base with fp32 LoRA inputs: the same adapter applies',
    () => _adapterAndBaseSideBySide(_env('ONNX_LORA_INT4_BASE_DIR')!),
    skip: _skipUnless(_env('ONNX_LORA_INT4_BASE_DIR')),
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a file that is not an adapter, and one that is not there, are '
    'ArgumentErrors naming the path',
    () async {
      final model = await _load(_env('ONNX_LORA_BASE_DIR')!);
      final tmp = await Directory.systemTemp.createTemp('lora_smoke');
      addTearDown(() => tmp.delete(recursive: true));
      final junk = File('${tmp.path}/junk.onnx_adapter')
        ..writeAsStringSync('not an adapter');
      for (final path in [junk.path, '${tmp.path}/missing.onnx_adapter']) {
        Object? error;
        try {
          await model.openSession(loraPath: path);
        } catch (e) {
          error = e;
        }
        // ignore: avoid_print
        print('[lora] $path: $error');
        expect(error, isA<ArgumentError>());
        expect('$error', contains(path));
      }
      expect(model.sessions, isEmpty);
      expect((await _ask(await _open(model))).toLowerCase(), contains('rome'));
    },
    skip: _skipUnless(_env('ONNX_LORA_BASE_DIR'), adapter: false),
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a base without LoRA inputs refuses the adapter at open and runs '
    'without it',
    () async {
      final dir = _env('ONNX_LORA_NO_SLOTS_DIR')!;
      final model = await _load(dir);
      Object? error;
      try {
        await _open(model, loraPath: _adapter);
      } catch (e) {
        error = e;
      }
      // ignore: avoid_print
      print('[lora] no LoRA inputs: $error');
      expect(error, isA<ArgumentError>());
      expect('$error', contains('has no LoRA inputs'));
      expect(model.sessions, isEmpty);
      expect((await _ask(await _open(model))).toLowerCase(), contains('rome'));
    },
    skip: _skipUnless(_env('ONNX_LORA_NO_SLOTS_DIR')),
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a base whose LoRA inputs have no defaults is refused at load by '
    'OnnxEngine, on the CPU and the GPU alike, naming the input; a base '
    'with them loads',
    () async {
      Future<Object?> engineLoad(String dir, PreferredBackend backend) async {
        try {
          final model = await const OnnxEngine(backendFallback: false)
              .createModel(
                InferenceModelSpec(
                  name: 'lora-defaults',
                  modelSource: FileSource('$dir/genai_config.json'),
                  modelType: ModelType.gemmaIt,
                  fileType: ModelFileType.onnx,
                ),
                RuntimeConfig(
                  maxTokens: _context,
                  preferredBackend: backend,
                  modelPath: '$dir/genai_config.json',
                ),
              );
          await model.close();
          return null;
        } catch (e) {
          return e;
        }
      }

      final noDefaults = _env('ONNX_LORA_NO_DEFAULTS_DIR')!;
      final missing = onnxLoraInputsWithoutDefault(noDefaults);
      // ignore: avoid_print
      print('[lora] ${missing.length} LoRA inputs without a default');
      expect(missing, isNotEmpty);
      for (final backend in [PreferredBackend.cpu, PreferredBackend.gpu]) {
        final error = await engineLoad(noDefaults, backend);
        // ignore: avoid_print
        print('[lora] no defaults on ${backend.name}: $error');
        expect(error, isA<UnsupportedError>());
        expect('$error', contains(missing.first));
        expect('$error', contains('must carry a zero default'));
      }
      if (_env('ONNX_LORA_BASE_DIR') case final withDefaults?) {
        expect(onnxLoraInputsWithoutDefault(withDefaults), isEmpty);
        expect(await engineLoad(withDefaults, PreferredBackend.cpu), isNull);
      }
    },
    skip: _skipUnless(_env('ONNX_LORA_NO_DEFAULTS_DIR'), adapter: false),
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'the static check reads names only: timing and bytes read on a large '
    'model (ONNX_LORA_LARGE_DIR, e.g. Phi-3.5-mini int4)',
    () {
      final dir = _env('ONNX_LORA_LARGE_DIR')!;
      final config = File('$dir/genai_config.json').readAsStringSync();
      final name = RegExp(r'"filename":\s*"([^"]+)"').firstMatch(config)!;
      final path = '$dir/${name.group(1)}';
      final sw = Stopwatch()..start();
      final graph = onnxGraphNames(path);
      final ms = sw.elapsedMicroseconds / 1000;
      final size = File(path).lengthSync();
      // ignore: avoid_print
      print(
        '[lora] $path: ${size >> 20} MiB, ${graph.inputs.length} inputs, '
        '${graph.initializers.length} initializers, read ${graph.bytesRead} '
        'bytes in ${ms.toStringAsFixed(1)} ms; '
        '${onnxLoraInputsWithoutDefault(dir).length} LoRA inputs without a '
        'default',
      );
      expect(graph.inputs, isNotEmpty);
    },
    skip: _env('ONNX_LORA_LARGE_DIR') == null
        ? 'set ONNX_LORA_LARGE_DIR'
        : false,
  );
}
