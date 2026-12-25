import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data';

import '../runtime/types.dart';

import 'litertlm_flatbuffer.dart';

// Moved to the web-safe flatbuffer file (the web EmbeddingGemma 2 pass reads
// the same header); re-exported for the readers that import it from here.
export 'litertlm_flatbuffer.dart' show litertlmHeaderEnd;

/// The sampler a `.litertlm` bundle ships, read from the file itself: the
/// container header and its `LlmMetadata` section, a few kilobytes.
///
/// Not LiteRT-LM's `litert_lm_loaded_file_create`: that runs a capability scan
/// which copies vision sections, and the whole main graph when the metadata
/// sets no `max_num_tokens`, into the heap — about 1 GB for Gemma 4 E2B — to
/// return four numbers.
///
/// The layout is LiteRT-LM's `schema/core/litertlm_read.cc` and
/// `litertlm_header_schema.fbs` (pin b2f686e2): the magic `LITERTLM`, three
/// uint32 version fields, 4 bytes of padding and a uint64 header end; from
/// byte 32 to the header end a `LiteRTLMMetaData` flatbuffer listing the
/// sections; the `LlmMetadataProto` section is a serialized
/// `litert.lm.proto.LlmMetadata`.
Future<BundleSampler> readBundleSampler(String modelPath) async =>
    (await readBundleMetadata(modelPath)).sampler;

/// What [readBundleSampler] reads, plus whether the bundle's `LlmMetadata`
/// declares an output channel ([llmMetadataDeclaresChannel]) and its Jinja
/// prompt template ([llmMetadataJinjaTemplate]). A bundle with no
/// `LlmMetadata` section ships none of them.
Future<({BundleSampler sampler, bool declaresChannel, String? jinjaTemplate})>
readBundleMetadata(String modelPath) async {
  final metadata = await _readLlmMetadata(modelPath);
  if (metadata == null) {
    return (
      sampler: const BundleSampler(),
      declaresChannel: false,
      jinjaTemplate: null,
    );
  }
  return (
    sampler: samplerFromLlmMetadata(metadata),
    declaresChannel: llmMetadataDeclaresChannel(metadata),
    jinjaTemplate: llmMetadataJinjaTemplate(metadata),
  );
}

/// The serialized `LlmMetadata` of the bundle at [modelPath], or null when it
/// has no such section.
Future<Uint8List?> _readLlmMetadata(String modelPath) async {
  final file = await File(modelPath).open();
  try {
    final headerEnd = litertlmHeaderEnd(await _readExactly(file, 0, 32));
    final header = await _readExactly(file, 32, headerEnd - 32);
    final section = llmMetadataRange(header);
    if (section == null) return null;
    final (begin, end) = section;
    return await _readExactly(file, begin, end - begin);
  } finally {
    await file.close();
  }
}

/// The model families whose `LlmModelType` the runtime acts on (the GPU
/// activation rules of `Engine.create`, and which apply a tool choice other
/// than auto); every other family is [other]. [qwen4] (LiteRT-LM 0.21) is named
/// so its refusal of a tool choice other than auto can say why.
enum LlmModelFamily { gemma3, gemma3n, gemma4, functionGemma, qwen4, other }

/// The family `LlmMetadata.llm_model_type` (field 6) names: its oneof
/// `gemma3 = 4`, `gemma3n = 2`, `gemma4 = 8`, `function_gemma = 3` (LiteRT-LM
/// v0.20.0 `runtime/proto/llm_model_type.proto`), `qwen4 = 14` (LiteRT-LM
/// 3c272308, the 0.21 line), [LlmModelFamily.other] for
/// any other case, and null when the bundle has no `LlmMetadata` or no model type.
LlmModelFamily? llmModelFamilyFrom(Uint8List llmMetadata) {
  try {
    for (final f in _ProtoReader(llmMetadata).fields()) {
      if (f.number != 6 || f.bytes == null) continue;
      for (final type in _ProtoReader(f.bytes!).fields()) {
        if (type.bytes == null) continue;
        return switch (type.number) {
          4 => LlmModelFamily.gemma3,
          2 => LlmModelFamily.gemma3n,
          8 => LlmModelFamily.gemma4,
          3 => LlmModelFamily.functionGemma,
          14 => LlmModelFamily.qwen4,
          _ => LlmModelFamily.other,
        };
      }
    }
    return null;
  } on RangeError {
    throw const FormatException('LlmMetadata proto is truncated');
  }
}

/// [llmModelFamilyFrom] of the bundle at [modelPath]; null when it has no
/// `LlmMetadata` or no model type.
Future<LlmModelFamily?> readLlmModelFamily(String modelPath) async {
  final metadata = await _readLlmMetadata(modelPath);
  return metadata == null ? null : llmModelFamilyFrom(metadata);
}

/// What a bundle's `LlmMetadata` says about the tool calls LiteRT-LM renders
/// and parses itself: which data processor reads them ([modelType]), the Jinja
/// template that renders the tools ([jinjaTemplate]), and whether a
/// `tool_call_config` is set ([hasToolCallConfig]; LiteRT-LM 0.21 takes one on
/// `generic_model` and `qwen4` only, and fails every conversation of a bundle
/// whose config does not compile).
final class BundleToolCalling {
  const BundleToolCalling({
    this.modelType,
    this.jinjaTemplate,
    this.hasToolCallConfig = false,
    this.supportsFunctionCalling,
  });

  /// The `LlmModelType` oneof case `llm_model_type` (field 6) sets, by its
  /// proto name (`qwen3`, `qwen2p5`, `lfm2`, `generic_model`, …; LiteRT-LM
  /// v0.21.0 `runtime/proto/llm_model_type.proto`), `case_<n>` for a case
  /// this reader does not name, and null when the bundle sets none.
  final String? modelType;

  /// [llmMetadataJinjaTemplate].
  final String? jinjaTemplate;

  /// Whether `LlmMetadata.tool_call_config` (field 15) is set.
  final bool hasToolCallConfig;

  /// `LlmMetadata.supports_function_calling` (field 12); null when the bundle
  /// does not set it.
  final bool? supportsFunctionCalling;
}

/// The proto names of the `LlmModelType` oneof cases (LiteRT-LM v0.21.0).
const _llmModelTypeNames = {
  1: 'generic_model',
  2: 'gemma3n',
  3: 'function_gemma',
  4: 'gemma3',
  5: 'qwen3',
  7: 'qwen2p5',
  8: 'gemma4',
  9: 'fast_vlm',
  11: 'lfm2',
  12: 'minicpm5',
  13: 'minicpmv4',
  14: 'qwen4',
};

/// [BundleToolCalling] of a serialized `LlmMetadata`. Throws
/// [FormatException] for a truncated proto.
BundleToolCalling llmMetadataToolCalling(Uint8List llmMetadata) {
  try {
    String? modelType;
    var hasToolCallConfig = false;
    bool? supportsFunctionCalling;
    for (final f in _ProtoReader(llmMetadata).fields()) {
      if (f.number == 6 && f.bytes != null) {
        for (final type in _ProtoReader(f.bytes!).fields()) {
          if (type.bytes == null) continue;
          modelType = _llmModelTypeNames[type.number] ?? 'case_${type.number}';
          break;
        }
      } else if (f.number == 15 && f.bytes != null) {
        hasToolCallConfig = true;
      } else if (f.number == 12 && f.varint != null) {
        supportsFunctionCalling = f.varint != 0;
      }
    }
    return BundleToolCalling(
      modelType: modelType,
      jinjaTemplate: llmMetadataJinjaTemplate(llmMetadata),
      hasToolCallConfig: hasToolCallConfig,
      supportsFunctionCalling: supportsFunctionCalling,
    );
  } on RangeError {
    throw const FormatException('LlmMetadata proto is truncated');
  }
}

/// [llmMetadataToolCalling] of the bundle at [modelPath]; an empty
/// [BundleToolCalling] when it has no `LlmMetadata`.
Future<BundleToolCalling> readBundleToolCalling(String modelPath) async {
  final metadata = await _readLlmMetadata(modelPath);
  return metadata == null
      ? const BundleToolCalling()
      : llmMetadataToolCalling(metadata);
}

/// The context window `LlmMetadata.max_num_tokens` (field 5) declares; null
/// when the bundle has no `LlmMetadata`, or the field is absent or 0, which
/// LiteRT-LM reads as "not set" (proto3 `int32`, LiteRT-LM v0.19.1
/// `runtime/proto/llm_metadata.proto`).
int? llmMetadataMaxNumTokens(Uint8List llmMetadata) {
  try {
    int? declared;
    for (final f in _ProtoReader(llmMetadata).fields()) {
      if (f.number == 5 && f.varint != null) declared = f.varint;
    }
    // A negative int32 is encoded as ten bytes and reads back as a large
    // number here; LiteRT-LM takes only a positive value.
    return declared != null && declared > 0 && declared <= 0x7fffffff
        ? declared
        : null;
  } on RangeError {
    throw const FormatException('LlmMetadata proto is truncated');
  }
}

/// [llmMetadataMaxNumTokens] of the bundle at [modelPath].
Future<int?> readLlmMaxNumTokens(String modelPath) async {
  final metadata = await _readLlmMetadata(modelPath);
  return metadata == null ? null : llmMetadataMaxNumTokens(metadata);
}

/// [readBundleSampler], with a file it cannot read or parse returned instead
/// of thrown: a [FileSystemException], a [FormatException], or an
/// [ArgumentError] (a [RangeError], or a value no engine can sample with).
/// Any other error is a bug in this reader and is thrown.
Future<BundleSamplerRead> tryReadBundleSampler(String modelPath) async {
  try {
    final metadata = await readBundleMetadata(modelPath);
    return BundleSamplerRead(
      metadata.sampler,
      declaresChannel: metadata.declaresChannel,
      jinjaTemplate: metadata.jinjaTemplate,
    );
  } on Object catch (e, st) {
    if (e is! FileSystemException &&
        e is! FormatException &&
        e is! ArgumentError) {
      rethrow;
    }
    return BundleSamplerRead.failed('${e.runtimeType}: $e\n$st');
  }
}

/// The outcome of reading a bundle's sampler: [sampler], empty when the bundle
/// ships none, or the [error] that stopped the read.
final class BundleSamplerRead {
  const BundleSamplerRead(
    this.sampler, {
    this.declaresChannel,
    this.jinjaTemplate,
  }) : error = null;

  const BundleSamplerRead.failed(String this.error)
    : sampler = const BundleSampler(),
      declaresChannel = null,
      jinjaTemplate = null;

  const BundleSamplerRead.notRead()
    : sampler = const BundleSampler(),
      error = null,
      declaresChannel = null,
      jinjaTemplate = null;

  final BundleSampler sampler;

  /// Whether the bundle declares an output channel, which LiteRT-LM's
  /// thinking budget caps; null when the bundle was not read, or the read
  /// failed.
  final bool? declaresChannel;

  /// The bundle's Jinja prompt template (`LlmMetadata.jinja_prompt_template`);
  /// null when it has none, or was not read.
  final String? jinjaTemplate;

  /// Why the read failed, with its type and stack; null when it worked.
  final String? error;
}

/// Larger than any `LlmMetadata` seen (a few KB); a bigger value is a corrupt
/// file, not one to read into memory.
const _maxLlmMetadataBytes = 10 << 20;

/// `AnySectionDataType.LlmMetadataProto` in `litertlm_header_schema.fbs`.
const _llmMetadataProto = 5;

/// The `[begin, end)` byte range of the `LlmMetadataProto` section, from the
/// header flatbuffer, or null when the bundle has none.
(int, int)? llmMetadataRange(Uint8List header) {
  try {
    final fb = LitertlmFlatBuffer(header);
    final root = fb.root();
    final sectionMetadata = fb.table(root, 1);
    if (sectionMetadata == null) return null;
    final objects = fb.vector(sectionMetadata, 0);
    if (objects == null) return null;
    for (var i = 0; i < fb.length(objects); i++) {
      final object = fb.element(objects, i);
      if (fb.uint8(object, 3) != _llmMetadataProto) continue;
      final begin = fb.uint64(object, 1);
      final end = fb.uint64(object, 2);
      if (end < begin || end - begin > _maxLlmMetadataBytes) {
        throw FormatException('LlmMetadata section $begin..$end is invalid');
      }
      return (begin, end);
    }
    return null;
  } on RangeError {
    throw const FormatException('.litertlm header flatbuffer is truncated');
  }
}

/// Whether a serialized `ExecutorMetadata` (an `ExecutorMetadataProto`
/// section) declares a linear attention state buffer: a `StateBuffer` in
/// `llm_executor_metadata.state_buffers` of type `TYPE_LINEAR_ATTENTION` (5).
/// LiteRT-LM builds a bundle's state from this section when it has one
/// (`LitertState::MetadataBasedCreate`), under whatever tensor names it
/// gives. Throws [FormatException] or [RangeError] for bytes it cannot walk.
bool executorMetadataHasLinearAttention(Uint8List executorMetadata) {
  const llmExecutorMetadata = 1, stateBuffers = 2, type = 6;
  const linearAttention = 5;
  for (final field in _ProtoReader(executorMetadata).fields()) {
    if (field.number != llmExecutorMetadata || field.bytes == null) continue;
    for (final buffer in _ProtoReader(field.bytes!).fields()) {
      if (buffer.number != stateBuffers || buffer.bytes == null) continue;
      for (final f in _ProtoReader(buffer.bytes!).fields()) {
        if (f.number == type && f.varint == linearAttention) return true;
      }
    }
  }
  return false;
}

/// The sampler in a serialized `LlmMetadata`; empty when it has none.
BundleSampler samplerFromLlmMetadata(Uint8List llmMetadata) {
  try {
    Uint8List? samplerParams;
    for (final f in _ProtoReader(llmMetadata).fields()) {
      // LlmMetadata.sampler_params = 4.
      if (f.number == 4 && f.bytes != null) samplerParams = f.bytes;
    }
    if (samplerParams == null) return const BundleSampler();
    var type = 0, k = 0;
    var p = 0.0, temperature = 0.0;
    int? seed;
    for (final f in _ProtoReader(samplerParams).fields()) {
      switch (f.number) {
        case 1:
          type = f.varint ?? 0;
        case 2:
          k = (f.varint ?? 0).toSigned(32);
        case 3:
          p = f.float32 ?? 0;
        case 4:
          temperature = f.float32 ?? 0;
        case 5:
          seed = f.varint?.toSigned(32);
      }
    }
    return bundleSamplerFrom(
      type: type,
      temperature: _shortestFloat32(temperature),
      topK: k,
      topP: _shortestFloat32(p),
      seed: seed,
    );
  } on RangeError {
    throw const FormatException('LlmMetadata proto is truncated');
  }
}

/// Whether a serialized `LlmMetadata` declares an output channel
/// (`LlmMetadata.channels = 8`). LiteRT-LM caps the thinking of the first one
/// (`runtime/conversation/conversation.cc` at b2f686e2); with none, a thinking
/// budget caps nothing.
bool llmMetadataDeclaresChannel(Uint8List llmMetadata) {
  try {
    return _ProtoReader(
      llmMetadata,
    ).fields().any((f) => f.number == 8 && f.bytes != null);
  } on RangeError {
    throw const FormatException('LlmMetadata proto is truncated');
  }
}

/// The Jinja prompt template of a serialized `LlmMetadata`
/// (`jinja_prompt_template = 7`), or null when it has none. Throws
/// [FormatException] for a truncated proto; bytes that are not UTF-8 are
/// decoded with replacement characters, so they cost the read of nothing
/// else (such a template matches no known one).
String? llmMetadataJinjaTemplate(Uint8List llmMetadata) {
  try {
    String? template;
    for (final f in _ProtoReader(llmMetadata).fields()) {
      if (f.number == 7 && f.bytes != null) {
        template = utf8.decode(f.bytes!, allowMalformed: true);
      }
    }
    return template;
  } on RangeError {
    throw const FormatException('LlmMetadata proto is truncated');
  }
}

/// `SamplerParameters.Type`.
const _typeUnspecified = 0;
const _typeTopK = 1;
const _typeTopP = 2;
const _typeGreedy = 3;

/// The bundle's `SamplerParameters` as [BundleSampler].
///
/// The engine is always sent a TOP_P sampler, because LiteRT-LM's CPU sampler
/// rejects the other types, so the other types are written as TOP_P: a greedy
/// bundle becomes `topK: 1`, and a TOP_K bundle gets `topP: 1.0` so no
/// nucleus cut is added to it. A zero field is unset: proto3 does not store
/// one. Throws a [FormatException] for a type this reader does not know and an
/// [ArgumentError] for a value no engine can sample with.
BundleSampler bundleSamplerFrom({
  required int type,
  required double temperature,
  required int topK,
  required double topP,
  int? seed,
}) {
  final BundleSampler sampler;
  switch (type) {
    case _typeUnspecified:
      return const BundleSampler();
    case _typeGreedy:
      sampler = BundleSampler(topK: 1, randomSeed: seed);
    case _typeTopK || _typeTopP:
      sampler = BundleSampler(
        temperature: temperature > 0 ? temperature : null,
        topK: topK > 0 ? topK : null,
        topP: type == _typeTopK ? 1.0 : (topP > 0 ? topP : null),
        randomSeed: seed,
      );
    default:
      throw FormatException('unknown sampler type $type in the bundle');
  }
  sampler.validate();
  return sampler;
}

/// The shortest decimal that is the same float32 as [f]: the bundle stores
/// 0.95, which arrives as 0.949999988079071 and would not equal a caller's
/// 0.95.
double _shortestFloat32(double f) {
  final f32 = Float32List(1);
  for (var digits = 1; digits <= 9; digits++) {
    final d = double.parse(f.toStringAsPrecision(digits));
    f32[0] = d;
    if (f32[0] == f) return d;
  }
  return f;
}

Future<Uint8List> _readExactly(
  RandomAccessFile file,
  int position,
  int length,
) async {
  await file.setPosition(position);
  final bytes = await file.read(length);
  if (bytes.length != length) {
    throw FormatException(
      '.litertlm file ends at ${position + bytes.length}, '
      'expected ${position + length}',
    );
  }
  return bytes;
}

typedef _ProtoField = ({
  int number,
  int? varint,
  double? float32,
  Uint8List? bytes,
});

/// Just enough of the protobuf wire format for two messages: varints,
/// fixed32/fixed64 and length-delimited fields. Out-of-range reads throw
/// [RangeError].
final class _ProtoReader {
  _ProtoReader(this._bytes) : _data = ByteData.sublistView(_bytes);

  final Uint8List _bytes;
  final ByteData _data;
  int _at = 0;

  Iterable<_ProtoField> fields() sync* {
    while (_at < _bytes.length) {
      final key = _varint();
      final number = key >> 3;
      switch (key & 7) {
        case 0:
          yield (number: number, varint: _varint(), float32: null, bytes: null);
        case 1:
          _skip(8);
        case 2:
          final length = _varint();
          final start = _at;
          _skip(length);
          yield (
            number: number,
            varint: null,
            float32: null,
            bytes: Uint8List.sublistView(_bytes, start, start + length),
          );
        case 5:
          final value = _data.getFloat32(_at, Endian.little);
          _skip(4);
          yield (number: number, varint: null, float32: value, bytes: null);
        default:
          throw FormatException('unsupported protobuf wire type ${key & 7}');
      }
    }
  }

  void _skip(int n) {
    if (n < 0 || _at + n > _bytes.length) {
      throw RangeError.range(n, 0, _bytes.length - _at);
    }
    _at += n;
  }

  int _varint() {
    var result = 0;
    for (var shift = 0; shift < 64; shift += 7) {
      final b = _bytes[_at++];
      result |= (b & 0x7f) << shift;
      if (b < 0x80) return result;
    }
    throw const FormatException('protobuf varint is too long');
  }
}
