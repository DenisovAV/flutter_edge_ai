// A static reader of ONNX model graphs: names and shapes, read from
// `model.onnx` by position without its weights. `ModelProto.graph` (7) →
// `GraphProto.initializer` (5) → `TensorProto.name` (8), and
// `GraphProto.sparse_initializer` (15) → `SparseTensorProto.values` (1) →
// `TensorProto.name` (8), and
// `GraphProto.input` (11) → `ValueInfoProto.name` (1); every other field —
// nodes, tensor bytes — is skipped by its length, so a 2 GB inline
// `model.onnx` is not read into memory, and external data is never opened.
// Read for the LoRA inputs without a default (`onnx_lora_inputs.dart`) and a
// vision encoder's pixel input (`onnxOneImageVisionEncoder`).
// src-only, not barrel-exported; native only.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The graph input and initializer names of the ONNX model at [path], and
/// how many bytes were read to find them. Throws [FormatException] for a file
/// that is not a well-formed `ModelProto`.
({List<String> inputs, Set<String> initializers, int bytesRead}) onnxGraphNames(
  String path,
) {
  final file = File(path).openSync();
  try {
    final reader = _Reader(file, file.lengthSync());
    final inputs = <String>[];
    final initializers = <String>{};
    var graphs = 0;
    reader.fields(0, reader.length, (field, wire, start, end) {
      if (field != 7 || wire != 2) return;
      graphs++;
      reader.fields(start, end, (field, wire, start, end) {
        if (wire != 2) return;
        if (field == 11) {
          final name = reader.stringField(start, end, 1);
          if (name != null) inputs.add(name);
        } else if (field == 5) {
          final name = reader.stringField(start, end, 8);
          if (name != null) initializers.add(name);
        } else if (field == 15) {
          // A sparse initializer: its name is its values tensor's (field 1).
          reader.fields(start, end, (field, wire, start, end) {
            if (field != 1 || wire != 2) return;
            final name = reader.stringField(start, end, 8);
            if (name != null) initializers.add(name);
          });
        }
      });
    });
    if (graphs == 0) {
      throw const FormatException('no graph (ModelProto field 7)');
    }
    return (
      inputs: inputs,
      initializers: initializers,
      bytesRead: reader.bytesRead,
    );
  } finally {
    file.closeSync();
  }
}

/// The dimensions of the graph input [input] of the ONNX model at [path]
/// (`ValueInfoProto.type` (2) → `TypeProto.tensor_type` (1) →
/// `TypeProto.Tensor.shape` (2) → `TensorShapeProto.dim` (1) →
/// `dim_value` (1), `dim_param` (2)): a fixed size, or null for a named or
/// unknown one. Null when the graph has no such input or it has no shape.
/// Throws [FormatException] for a file that is not a well-formed
/// `ModelProto`.
List<int?>? onnxGraphInputShape(String path, String input) {
  final file = File(path).openSync();
  try {
    final reader = _Reader(file, file.lengthSync());
    List<int?>? shape;
    reader.fields(0, reader.length, (field, wire, start, end) {
      if (shape != null || field != 7 || wire != 2) return;
      reader.fields(start, end, (field, wire, start, end) {
        if (shape != null || field != 11 || wire != 2) return;
        if (reader.stringField(start, end, 1) != input) return;
        final dims = <int?>[];
        var shaped = false;
        reader.message(start, end, 2, (start, end) {
          reader.message(start, end, 1, (start, end) {
            reader.message(start, end, 2, (start, end) {
              shaped = true;
              reader.fields(start, end, (field, wire, start, end) {
                if (field != 1 || wire != 2) return;
                int? size;
                reader.fields(start, end, (field, wire, start, end) {
                  if (field == 1 && wire == 0) size = reader.varintAt(start);
                });
                dims.add(size);
              });
            });
          });
        });
        shape = shaped ? dims : const [];
      });
    });
    return (shape?.isEmpty ?? true) ? null : shape;
  } finally {
    file.closeSync();
  }
}

/// The model types whose vision encoder ORT-GenAI 0.20.0 runs once for all
/// of a prompt's images, one per row of its pixel input: the generic
/// `VisionState` (`multi_modal.cpp`). Gemma 4's `Gemma4VisionState` runs it
/// once per image; the other types were not checked.
const _batchedVisionTypes = {'lfm2_vl'};

/// Whether [modelDir]'s model ([config], its decoded `genai_config.json`)
/// has a vision encoder that takes one image per prompt: a
/// [_batchedVisionTypes] model whose `model.vision.filename` graph has a
/// fixed batch of 1 on its pixel input (`model.vision.inputs.pixel_values`,
/// default `pixel_values`). litetune's InternVL3-1B export is one (ORT then
/// refuses two images with "Got invalid dimensions for input"). An `.ort`
/// file or a missing one is left to ORT-GenAI.
///
/// Throws [StateError] naming the file when its graph cannot be read.
bool onnxOneImageVisionEncoder(Object? config, String modelDir) {
  final model = config is Map ? config['model'] : null;
  if (model is! Map || !_batchedVisionTypes.contains(model['type'])) {
    return false;
  }
  final vision = model['vision'];
  if (vision is! Map) return false;
  final name = vision['filename'];
  if (name is! String || name.isEmpty || name.toLowerCase().endsWith('.ort')) {
    return false;
  }
  final path = '$modelDir/$name';
  if (!File(path).existsSync()) return false;
  final inputs = vision['inputs'];
  final pixels = switch (inputs) {
    {'pixel_values': final String input} => input,
    _ => 'pixel_values',
  };
  try {
    return onnxGraphInputShape(path, pixels)?.first == 1;
  } on FormatException catch (e) {
    throw StateError(
      'ONNX model $path: its graph could not be read to check how many '
      'images its vision encoder takes (${e.message}). Is it a complete ONNX '
      'model file?',
    );
  }
}

/// Protobuf fields read from a file by position: tags and lengths are read,
/// field bodies only when asked for, through a small window buffer, refilled
/// at each jump. 8 KB holds a tag, a name and a length, and packs many small
/// fields: on a 1.1 GB inline gemma-3-270m `model.onnx` it read 2.1 MB
/// (64 KB: 9.8 MB), 2-28 ms over four runs on macOS with the file cached;
/// it runs on the calling isolate.
final class _Reader {
  _Reader(this._file, this.length);

  final RandomAccessFile _file;
  final int length;
  int bytesRead = 0;

  static const _window = 8 * 1024;
  Uint8List _buffer = Uint8List(0);
  int _bufferStart = 0;

  int _byte(int position) {
    if (position >= length) {
      throw const FormatException('truncated: a field runs past the end');
    }
    if (position < _bufferStart || position >= _bufferStart + _buffer.length) {
      _file.setPositionSync(position);
      _buffer = _file.readSync(_window);
      bytesRead += _buffer.length;
      _bufferStart = position;
    }
    return _buffer[position - _bufferStart];
  }

  /// A varint at [position]: its value and the position after it.
  (int, int) _varint(int position) {
    var value = 0;
    var shift = 0;
    var p = position;
    while (true) {
      if (shift > 63) throw const FormatException('malformed varint');
      final b = _byte(p++);
      value |= (b & 0x7f) << shift;
      if (b & 0x80 == 0) return (value, p);
      shift += 7;
    }
  }

  /// Calls [visit] with each field of the message in [start, end): its
  /// number, wire type and, for a length-delimited field, its body's range.
  void fields(
    int start,
    int end,
    void Function(int field, int wire, int start, int end) visit,
  ) {
    var p = start;
    while (p < end) {
      final (tag, afterTag) = _varint(p);
      final field = tag >> 3;
      final wire = tag & 7;
      if (field == 0) throw const FormatException('field number 0');
      switch (wire) {
        case 0:
          p = _varint(afterTag).$2;
          visit(field, wire, afterTag, p);
        case 1:
          p = afterTag + 8;
        case 2:
          final (size, body) = _varint(afterTag);
          // Compared before it is added: a crafted length near 2^63 would
          // wrap the sum around.
          if (size < 0 || size > end - body) {
            throw const FormatException(
              'truncated: a field runs past its message',
            );
          }
          p = body + size;
          if (p > end) {
            throw const FormatException(
              'truncated: a field runs past its '
              'message',
            );
          }
          visit(field, wire, body, p);
        case 5:
          p = afterTag + 4;
        default:
          throw FormatException('unsupported wire type $wire');
      }
      if (p > end) {
        throw const FormatException('truncated: a field runs past its message');
      }
    }
  }

  /// The varint at [position].
  int varintAt(int position) => _varint(position).$1;

  /// Calls [visit] with the body of the first length-delimited field
  /// [number] of the message in [start, end), if any.
  void message(
    int start,
    int end,
    int number,
    void Function(int start, int end) visit,
  ) {
    var found = false;
    fields(start, end, (field, wire, s, e) {
      if (!found && field == number && wire == 2) {
        found = true;
        visit(s, e);
      }
    });
  }

  /// The string field [number] of the message in [start, end), if any.
  String? stringField(int start, int end, int number) {
    String? found;
    fields(start, end, (field, wire, s, e) {
      if (found == null && field == number && wire == 2) {
        found = utf8.decode([for (var p = s; p < e; p++) _byte(p)]);
      }
    });
    return found;
  }
}
