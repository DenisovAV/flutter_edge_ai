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
import 'package:flutter_edge_ai_onnx/src/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_engine.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/onnx_graph_reader.dart';
import 'package:flutter_edge_ai_onnx/src/runtime/onnx_lora_inputs.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';
import 'fakes/fake_gen_ai_worker.dart';

// --- a minimal protobuf writer for ModelProto ---------------------------
//
// A message is a list of byte chunks: a large tensor body is one chunk,
// written to the file as it is, never copied or spread into a List<int>.

final class _Msg {
  final List<Uint8List> parts = [];
  int length = 0;

  _Msg add(List<int> bytes) {
    final chunk = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    parts.add(chunk);
    length += chunk.length;
    return this;
  }

  _Msg addAll(Iterable<_Msg> messages) {
    for (final m in messages) {
      parts.addAll(m.parts);
      length += m.length;
    }
    return this;
  }
}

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

_Msg _msg(List<_Msg> fields) => _Msg().addAll(fields);

_Msg _ld(int field, _Msg body) => _Msg()
    .add([..._varint(field << 3 | 2), ..._varint(body.length)])
    .addAll([body]);

_Msg _int(int field, int value) =>
    _Msg().add([..._varint(field << 3), ..._varint(value)]);

_Msg _str(int field, String s) => _ld(field, _Msg().add(utf8.encode(s)));

/// A fixed64 (wire type 1) field.
_Msg _fixed64(int field) =>
    _Msg().add([..._varint(field << 3 | 1), ...Uint8List(8)]);

/// A fixed32 (wire type 5) field.
_Msg _fixed32(int field) =>
    _Msg().add([..._varint(field << 3 | 5), ...Uint8List(4)]);

/// ValueInfoProto with [name] (field 1) and a type (field 2) after it.
_Msg _valueInfo(String name) => _msg([_str(1, name), _ld(2, _int(1, 1))]);

/// TensorProto: dims (1), data_type (2), float_data unpacked (4, fixed32),
/// name (8), raw_data (9), double_data unpacked (10, fixed64).
_Msg _tensor(String name, {int rawBytes = 4}) => _msg([
  _int(1, 1),
  _int(2, 1),
  _fixed32(4),
  _str(8, name),
  _ld(9, _Msg().add(Uint8List(rawBytes))),
  _fixed64(10),
]);

/// ModelProto: ir_version (1), producer (2), graph (7) with nodes (1),
/// initializers (5), sparse initializers (15) and inputs (11), then
/// opset_import (8). [bigInitializer], when set, is one more initializer of
/// [bigBytes] bytes.
_Msg _model({
  required List<String> inputs,
  required List<String> initializers,
  List<String> sparseInitializers = const [],
  String? bigInitializer,
  int bigBytes = 0,
}) {
  final graph = _msg([
    _ld(1, _msg([_str(4, 'MatMul'), _str(1, 'x')])),
    _str(2, 'main'),
    if (bigInitializer != null)
      _ld(5, _tensor(bigInitializer, rawBytes: bigBytes)),
    for (final name in initializers) _ld(5, _tensor(name)),
    // SparseTensorProto: values (1, a TensorProto carrying the name),
    // indices (2), dims (3).
    for (final name in sparseInitializers)
      _ld(15, _msg([_ld(1, _tensor(name)), _ld(2, _tensor('')), _int(3, 1)])),
    for (final name in inputs) _ld(11, _valueInfo(name)),
  ]);
  return _msg([
    _int(1, 10),
    _str(2, 'onnxruntime-genai'),
    _ld(7, graph),
    _ld(8, _int(2, 21)),
  ]);
}

Uint8List _flat(_Msg m) {
  final b = BytesBuilder(copy: false);
  for (final p in m.parts) {
    b.add(p);
  }
  return b.takeBytes();
}

/// ValueInfoProto [name] typed as a float tensor (`TypeProto.tensor_type`
/// (1) → elem_type (1), shape (2) → dim (1)) of [dims]: an int is a
/// `dim_value` (1), a string a `dim_param` (2).
_Msg _shapedInput(String name, List<Object> dims) => _msg([
  _str(1, name),
  _ld(
    2,
    _ld(
      1,
      _msg([
        _int(1, 1),
        _ld(
          2,
          _msg([
            for (final d in dims)
              _ld(1, d is int ? _int(1, d) : _str(2, d as String)),
          ]),
        ),
      ]),
    ),
  ),
]);

/// A vision encoder graph whose only input is [input] of [dims].
_Msg _vision(String input, List<Object> dims) => _msg([
  _int(1, 10),
  _ld(7, _msg([_str(2, 'vision'), _ld(11, _shapedInput(input, dims))])),
]);

const _lora = [
  'model.layers.0.attn.q_proj.lora_A.MatMul.weight',
  'model.layers.0.attn.q_proj.lora_B.MatMul.weight',
];

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('lora_in'));
  tearDown(() => tmp.delete(recursive: true));

  String modelDir(Object model, {Object? decoder, String file = 'model.onnx'}) {
    final dir = Directory('${tmp.path}/m${tmp.listSync().length}')
      ..createSync();
    final out = File('${dir.path}/$file').openSync(mode: FileMode.write);
    try {
      if (model is _Msg) {
        for (final part in model.parts) {
          out.writeFromSync(part);
        }
      } else {
        out.writeFromSync(model as List<int>);
      }
    } finally {
      out.closeSync();
    }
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
          initializers: _lora,
          bigInitializer: 'big',
          bigBytes: 64 << 20,
        ),
      );
      final names = onnxGraphNames('$dir/model.onnx');
      expect(names.inputs, _lora);
      expect(names.initializers, {'big', ..._lora});
      expect(File('$dir/model.onnx').lengthSync(), greaterThan(64 << 20));
      expect(names.bytesRead, lessThan(1 << 20));
    });

    test('a truncated or garbage model.onnx is a FormatException', () {
      final whole = _model(inputs: _lora, initializers: const []);
      final flat = _flat(whole);
      final truncated = modelDir(flat.sublist(0, flat.length - 7));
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

  group('loraDefaultsRefusal', () {
    test('says adapter input, and claims Olive writes zero defaults only for '
        'float LoRA inputs', () {
      final message = loraDefaultsRefusal('/m', [
        'model.layers.0.attn.q_proj.dora_A.weight',
        'model.layers.0.attn.q_proj.lora_A.MatMul.weight',
      ]);
      expect(
        message,
        contains(
          'the adapter input model.layers.0.attn.q_proj.dora_A.weight has no '
          'default value (and 1 more adapter input without one)',
        ),
      );
      expect(
        message,
        contains(
          'must carry a zero default value for every '
          'adapter input',
        ),
      );
      expect(message, isNot(contains('the LoRA input')));
      expect(
        message,
        contains(
          'for float LoRA inputs, not for DoRA magnitude or quantized '
          'scale and zero-point inputs',
        ),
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

    test('DoRA and LoHa inputs (Olive names them dora_*, hada_*) are '
        'checked too', () {
      const dora = 'model.layers.0.attn.q_proj.dora_A.weight';
      const loha = 'model.layers.0.attn.q_proj.hada_w1_a';
      final dir = modelDir(
        _model(inputs: ['input_ids', dora, loha], initializers: const []),
      );
      expect(onnxLoraInputsWithoutDefault(dir), [dora, loha]);
    });

    test('a decoder file that is not .ort is read, whatever its name (ONNX '
        'Runtime loads it as ONNX)', () {
      for (final file in ['MODEL.ONNX', 'decoder.pb', 'decoder']) {
        final dir = modelDir(
          _model(inputs: _lora, initializers: const []),
          file: file,
        );
        expect(onnxLoraInputsWithoutDefault(dir), _lora, reason: file);
      }
    });

    test('an ORT-format (.ort) decoder is left to ORT-GenAI', () {
      final dir = modelDir(
        utf8.encode('\x00\x00\x00\x00ORTM not protobuf'),
        file: 'model.ORT',
      );
      expect(onnxLoraInputsWithoutDefault(dir), isEmpty);
    });

    test('a length past the end of the file is the StateError naming it, '
        'also one that overflows', () {
      // 2^63 - 1: adding it to the body's position wraps around.
      final huge = modelDir(const [
        0x3a, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f, //
      ]);
      expect(
        () => onnxLoraInputsWithoutDefault(huge),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('model.onnx'),
          ),
        ),
      );
      final pastEnd = modelDir(const [0x3a, 0xff, 0xff, 0x03, 0x00]);
      expect(
        () => onnxLoraInputsWithoutDefault(pastEnd),
        throwsA(isA<StateError>()),
      );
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
      ).writeAsBytesSync(_flat(_model(inputs: ['x'], initializers: const [])));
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

  group('vision encoder batch', () {
    String visionDir(_Msg graph) {
      final dir = Directory('${tmp.path}/v${tmp.listSync().length}')
        ..createSync();
      File('${dir.path}/vision.onnx').writeAsBytesSync(_flat(graph));
      return dir.path;
    }

    Map<String, Object> config({String type = 'lfm2_vl', String? input}) => {
      'model': {
        'type': type,
        'vision': {
          'filename': 'vision.onnx',
          if (input != null) 'inputs': {'pixel_values': input},
        },
      },
    };

    test('reads an input shape: fixed sizes, null for named ones', () {
      final dir = visionDir(_vision('pixel_values', [1, 1024, 588]));
      expect(onnxGraphInputShape('$dir/vision.onnx', 'pixel_values'), [
        1,
        1024,
        588,
      ]);
      final named = visionDir(_vision('pixel_values', ['num_images', 1024]));
      expect(onnxGraphInputShape('$named/vision.onnx', 'pixel_values'), [
        null,
        1024,
      ]);
      expect(onnxGraphInputShape('$dir/vision.onnx', 'other'), isNull);
    });

    test('a fixed batch of 1 on an lfm2_vl encoder takes one image', () {
      final one = visionDir(_vision('pixel_values', [1, 1024, 588]));
      expect(onnxOneImageVisionEncoder(config(), one), isTrue);
      final many = visionDir(_vision('pixel_values', ['num_images', 1024]));
      expect(onnxOneImageVisionEncoder(config(), many), isFalse);
      // Gemma 4 runs its encoder once per image: a batch of 1 is no limit.
      expect(onnxOneImageVisionEncoder(config(type: 'gemma4'), one), isFalse);
    });

    test('OnnxEngine reads the fixed batch at load: the model holds one '
        'image in the context at a time', () async {
      final dir = visionDir(_vision('pixel_values', [1, 1024, 588]));
      File('$dir/genai_config.json').writeAsStringSync(jsonEncode(config()));
      final engine = OnnxEngine(
        clientFactory: () => GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry),
      );
      final spec = InferenceModelSpec(
        name: 'm',
        modelSource: FileSource('$dir/genai_config.json'),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
      );
      // The engine itself takes the folder on this host, not a test path.
      expect(engine.canHandle(spec), isTrue);
      final model = await engine.createModel(
        spec,
        RuntimeConfig(
          maxTokens: 1024,
          preferredBackend: PreferredBackend.cpu,
          modelPath: '$dir/genai_config.json',
          supportImage: true,
          maxNumImages: 2,
        ),
      );
      addTearDown(model.close);
      final session = await model.openSession();
      final png = Uint8List.fromList([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, //
      ]);
      expect(
        () => session.addQueryChunk(
          Message.withImages(text: 'x', imageBytes: [png, png], isUser: true),
        ),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => '${e.message}',
            'message',
            allOf(contains('one image'), contains('fixed batch of 1')),
          ),
        ),
      );
      // One image is taken.
      await session.addQueryChunk(
        Message.withImage(text: 'x', imageBytes: png, isUser: true),
      );
    });

    test('the pixel input is the one genai_config.json names', () {
      final dir = visionDir(_vision('pixels', [1, 3, 224, 224]));
      expect(onnxOneImageVisionEncoder(config(), dir), isFalse);
      expect(onnxOneImageVisionEncoder(config(input: 'pixels'), dir), isTrue);
    });

    test('an unreadable encoder is a StateError naming it', () {
      final dir = Directory('${tmp.path}/bad')..createSync();
      File('${dir.path}/vision.onnx').writeAsBytesSync([0xff, 0xff, 0xff]);
      expect(
        () => onnxOneImageVisionEncoder(config(), dir.path),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('vision.onnx'),
          ),
        ),
      );
    });
  });
}

final _spec = InferenceModelSpec(
  name: 'm',
  modelSource: FileSource('/x/genai_config.json'),
  modelType: ModelType.general,
  fileType: ModelFileType.onnx,
);
