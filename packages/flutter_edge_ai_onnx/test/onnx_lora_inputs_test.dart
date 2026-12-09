// The static check at load (#944, decision 2026-12-09): a base whose LoRA
// inputs have no zero defaults is refused before any backend is tried. The
// walker reads only names from `model.onnx` — `graph.input` and
// `graph.initializer` — and skips everything else by its length, so a large
// inline model is not read into memory. Synthetic graphs here; the real
// exports are in `onnx_lora_host_smoke_test.dart`.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_lora_inputs.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';

// --- a minimal protobuf writer for ModelProto ---------------------------

List<int> _varint(int value) {
  final out = <int>[];
  var v = value;
  while (v >= 0x80) {
    out.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  out.add(v);
  return out;
}

List<int> _ld(int field, List<int> bytes) => [
  ..._varint(field << 3 | 2),
  ..._varint(bytes.length),
  ...bytes,
];

List<int> _int(int field, int value) => [
  ..._varint(field << 3),
  ..._varint(value),
];

List<int> _str(int field, String s) => _ld(field, utf8.encode(s));

/// ValueInfoProto with [name] (field 1) and a type (field 2) after it.
List<int> _valueInfo(String name) => [
  ..._str(1, name),
  ..._ld(2, [..._int(1, 1)]),
];

/// TensorProto: dims (1), data_type (2), name (8), raw_data (9).
List<int> _tensor(String name, {int rawBytes = 4}) => [
  ..._int(1, 1),
  ..._int(2, 1),
  ..._str(8, name),
  ..._ld(9, Uint8List(rawBytes)),
];

/// ModelProto: ir_version (1), producer (2), graph (7) with nodes (1),
/// initializers (5) and inputs (11), then opset_import (8).
List<int> _model({
  required List<String> inputs,
  required List<String> initializers,
  List<String> sparseInitializers = const [],
  int rawBytes = 4,
}) {
  final graph = <int>[
    ..._ld(1, [..._str(4, 'MatMul'), ..._str(1, 'x')]),
    ..._str(2, 'main'),
    for (final name in initializers)
      ..._ld(5, _tensor(name, rawBytes: rawBytes)),
    // SparseTensorProto: values (1, a TensorProto carrying the name),
    // indices (2), dims (3).
    for (final name in sparseInitializers)
      ..._ld(15, [
        ..._ld(1, _tensor(name)),
        ..._ld(2, _tensor('')),
        ..._int(3, 1),
      ]),
    for (final name in inputs) ..._ld(11, _valueInfo(name)),
  ];
  return [
    ..._int(1, 10),
    ..._str(2, 'onnxruntime-genai'),
    ..._ld(7, graph),
    ..._ld(8, [..._int(2, 21)]),
  ];
}

const _lora = [
  'model.layers.0.attn.q_proj.lora_A.MatMul.weight',
  'model.layers.0.attn.q_proj.lora_B.MatMul.weight',
];

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('lora_in'));
  tearDown(() => tmp.delete(recursive: true));

  String modelDir(
    List<int> model, {
    Object? decoder,
    String file = 'model.onnx',
  }) {
    final dir = Directory('${tmp.path}/m${tmp.listSync().length}')
      ..createSync();
    File('${dir.path}/$file').writeAsBytesSync(model);
    File('${dir.path}/genai_config.json').writeAsStringSync(
      jsonEncode({
        'model': {
          'decoder': decoder ?? {'filename': file},
        },
      }),
    );
    return dir.path;
  }

  group('onnxGraphNames', () {
    test('reads the inputs and the initializers by name', () {
      final dir = modelDir(
        _model(inputs: ['input_ids', ..._lora], initializers: ['w0', _lora[0]]),
      );
      final names = onnxGraphNames('$dir/model.onnx');
      expect(names.inputs, ['input_ids', ..._lora]);
      expect(names.initializers, {'w0', _lora[0]});
    });

    test('skips tensor bytes: a 64 MB inline initializer is not read', () {
      final dir = modelDir(
        _model(
          inputs: [..._lora],
          initializers: ['big', ..._lora],
          rawBytes: 64 << 20,
        ),
      );
      final names = onnxGraphNames('$dir/model.onnx');
      expect(names.inputs, _lora);
      expect(File('$dir/model.onnx').lengthSync(), greaterThan(64 << 20));
      expect(names.bytesRead, lessThan(1 << 20));
    });

    test('a truncated or garbage model.onnx is a FormatException', () {
      final whole = _model(inputs: _lora, initializers: const []);
      final truncated = modelDir(whole.sublist(0, whole.length - 7));
      expect(
        () => onnxGraphNames('$truncated/model.onnx'),
        throwsFormatException,
      );
      // A file that ends inside a varint: graph (7), length-delimited, its
      // length's continuation byte the last one.
      final cut = modelDir(const [0x3a, 0x80]);
      expect(() => onnxGraphNames('$cut/model.onnx'), throwsFormatException);
      final garbage = modelDir(utf8.encode('not a real model'));
      expect(
        () => onnxGraphNames('$garbage/model.onnx'),
        throwsFormatException,
      );
    });
  });

  group('onnxLoraInputsWithoutDefault', () {
    test('none when every LoRA input has an initializer', () {
      final dir = modelDir(
        _model(inputs: ['input_ids', ..._lora], initializers: _lora),
      );
      expect(onnxLoraInputsWithoutDefault(dir), isEmpty);
    });

    test('a sparse initializer is a default too, as ONNX Runtime reads it', () {
      final dir = modelDir(
        _model(
          inputs: _lora,
          initializers: [_lora[0]],
          sparseInitializers: [_lora[1]],
        ),
      );
      expect(onnxLoraInputsWithoutDefault(dir), isEmpty);
    });

    test('names each LoRA input without one; other inputs are not LoRA', () {
      final dir = modelDir(
        _model(inputs: ['input_ids', ..._lora], initializers: [_lora[0]]),
      );
      expect(onnxLoraInputsWithoutDefault(dir), [_lora[1]]);
    });

    test('reads every stage of a pipeline config', () {
      final dir = modelDir(
        _model(inputs: _lora, initializers: const []),
        file: 'stage2.onnx',
        decoder: {
          'pipeline': [
            {
              'stage1': {'filename': 'stage1.onnx'},
            },
            {
              'stage2': {'filename': 'stage2.onnx'},
            },
          ],
        },
      );
      File(
        '$dir/stage1.onnx',
      ).writeAsBytesSync(_model(inputs: ['x'], initializers: const []));
      expect(onnxLoraInputsWithoutDefault(dir), _lora);
    });

    test('a config naming no decoder file, or a missing file, checks '
        'nothing (ORT-GenAI reports it)', () {
      final dir = modelDir(
        _model(inputs: _lora, initializers: const []),
        decoder: <String, Object>{},
      );
      expect(onnxLoraInputsWithoutDefault(dir), isEmpty);
      final missing = modelDir(
        _model(inputs: _lora, initializers: const []),
        decoder: {'filename': 'elsewhere.onnx'},
      );
      expect(onnxLoraInputsWithoutDefault(missing), isEmpty);
    });

    test('an unreadable graph is a StateError naming the file', () {
      final dir = modelDir(utf8.encode('not a real model'));
      expect(
        () => onnxLoraInputsWithoutDefault(dir),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('model.onnx'),
          ),
        ),
      );
    });
  });

  group('OnnxEngine', () {
    Future<Object?> load(String dir, PreferredBackend? backend) async {
      try {
        await OnnxEngine(clientFactory: FakeGenAiClient.new).createModel(
          InferenceModelSpec(
            name: 'm',
            modelSource: FileSource('$dir/genai_config.json'),
            modelType: ModelType.general,
            fileType: ModelFileType.onnx,
          ),
          RuntimeConfig(
            maxTokens: 1024,
            preferredBackend: backend,
            modelPath: '$dir/genai_config.json',
          ),
        );
        return null;
      } catch (e) {
        return e;
      }
    }

    test('refuses a base whose LoRA inputs have no defaults before any '
        'backend, on the CPU and the GPU alike, naming the input', () async {
      if (!OnnxEngine().canHandle(_spec)) return;
      final dir = modelDir(_model(inputs: _lora, initializers: const []));
      for (final backend in [
        PreferredBackend.cpu,
        PreferredBackend.gpu,
        null,
      ]) {
        final error = await load(dir, backend);
        expect(error, isA<UnsupportedError>(), reason: '$backend');
        final message = (error! as UnsupportedError).message!;
        expect(message, contains(_lora[0]));
        expect(message, contains('must carry a zero default'));
      }
    });

    test('loads a base whose LoRA inputs all have defaults', () async {
      if (!OnnxEngine().canHandle(_spec)) return;
      final dir = modelDir(_model(inputs: _lora, initializers: _lora));
      expect(await load(dir, PreferredBackend.cpu), isNull);
    });
  });
}

final _spec = InferenceModelSpec(
  name: 'm',
  modelSource: FileSource('/x/genai_config.json'),
  modelType: ModelType.general,
  fileType: ModelFileType.onnx,
);
