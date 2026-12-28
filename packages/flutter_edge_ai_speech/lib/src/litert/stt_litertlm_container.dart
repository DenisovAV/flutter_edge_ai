// A speech-to-text `.litertlm` container, as litert-torch's export writes it
// for Whisper: a `Speech2TextMetadata` section (`AsrMetadataProto`), the
// tokenizer (`HF_Tokenizer_Zlib`) and the encoder-decoder graph as one
// `TFLiteModel` section (`tf_lite_encoder_decoder`), byte for byte the
// `asr_model.tflite` the export leaves with `--keep_temporary_files=True`.
//
// LiteRT opens a model by path only (`LiteRtCreateModelFromFile`, no
// offset), so the graph section is copied once into the app's cache
// directory and that copy is what STT loads. The tokenizer is still the
// installed `tokenizer.json`: core installs one with every STT model.
// Not exported.
library;

import 'dart:convert' show jsonDecode;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_edge_ai/engine.dart' show SttModelType;
import 'package:litertlm_dart/litertlm_dart.dart'
    show BundleInfo, BundleSection, readBundleInfo;
import 'package:meta/meta.dart' show visibleForTesting;

import '../model/stt_model_profile.dart';
import '../tokenizer/stt_special_tokens.dart';

/// The `TFLiteModel` section type of a speech container's graph.
const String sttContainerGraphType = 'tf_lite_encoder_decoder';

/// Whether [modelPath] names a `.litertlm` container rather than a bare
/// `.tflite` graph.
bool isSttContainerPath(String modelPath) =>
    modelPath.toLowerCase().endsWith('.litertlm');

/// The fields of `litert.lm.proto.Speech2TextMetadata` this package checks.
/// Unset fields are null or empty; fields not listed here are skipped.
@visibleForTesting
final class SttContainerMetadata {
  const SttContainerMetadata({
    this.modelTypeField,
    this.startTokenIds = const [],
    this.stopTokenId,
  });

  /// The field number set in the `asr_model_type` oneof
  /// (`Speech2TextModelType`: whisper 1, parakeet 2, moonshine 3,
  /// qwen3_asr 4, custom_model 100), or null when the oneof is unset.
  final int? modelTypeField;

  /// `decode_start_token_ids`, in order.
  final List<int> startTokenIds;

  /// `decode_stop_token_id`.
  final int? stopTokenId;
}

/// `Speech2TextModelType`'s oneof field number for each [SttModelType].
int _modelTypeField(SttModelType type) => switch (type) {
  SttModelType.whisper => 1,
  SttModelType.parakeet => 2,
  SttModelType.moonshine => 3,
};

String _modelTypeName(int field) => switch (field) {
  1 => 'whisper',
  2 => 'parakeet',
  3 => 'moonshine',
  4 => 'qwen3_asr',
  100 => 'custom_model',
  _ => 'model type field $field',
};

/// Reads a serialized `Speech2TextMetadata`. Throws [FormatException] on
/// bytes that are not a protocol buffer message.
@visibleForTesting
SttContainerMetadata parseSttContainerMetadata(Uint8List bytes) {
  int? modelType;
  int? stop;
  final start = <int>[];
  final reader = _ProtoReader(bytes);
  while (!reader.done) {
    final key = reader.varint();
    final field = key >> 3;
    final wire = key & 7;
    switch ((field, wire)) {
      case (1, 2):
        final type = _ProtoReader(reader.bytes());
        while (!type.done) {
          final typeKey = type.varint();
          modelType = typeKey >> 3;
          type.skip(typeKey & 7);
        }
      case (5, 0):
        start.add(reader.varint());
      case (5, 2):
        final packed = _ProtoReader(reader.bytes());
        while (!packed.done) {
          start.add(packed.varint());
        }
      case (6, 0):
        stop = reader.varint();
      default:
        reader.skip(wire);
    }
  }
  return SttContainerMetadata(
    modelTypeField: modelType,
    startTokenIds: List.unmodifiable(start),
    stopTokenId: stop,
  );
}

final class _ProtoReader {
  _ProtoReader(this._bytes);

  final Uint8List _bytes;
  int _at = 0;

  bool get done => _at >= _bytes.length;

  int varint() {
    var value = 0;
    for (var shift = 0; shift < 64; shift += 7) {
      if (_at >= _bytes.length) {
        throw const FormatException('Speech2TextMetadata: truncated varint');
      }
      final byte = _bytes[_at++];
      value |= (byte & 0x7f) << shift;
      if (byte < 0x80) return value;
    }
    throw const FormatException('Speech2TextMetadata: varint too long');
  }

  Uint8List bytes() {
    final length = varint();
    if (length < 0 || _at + length > _bytes.length) {
      throw const FormatException(
        'Speech2TextMetadata: a field runs past the end',
      );
    }
    final view = Uint8List.sublistView(_bytes, _at, _at + length);
    _at += length;
    return view;
  }

  void skip(int wire) {
    switch (wire) {
      case 0:
        varint();
      case 1:
        _advance(8);
      case 2:
        bytes();
      case 5:
        _advance(4);
      default:
        throw FormatException('Speech2TextMetadata: wire type $wire');
    }
  }

  void _advance(int count) {
    if (_at + count > _bytes.length) {
      throw const FormatException(
        'Speech2TextMetadata: a field runs past the end',
      );
    }
    _at += count;
  }
}

/// Checks a container's header and metadata against the profile STT will
/// run it with, and returns the graph section. Every refusal is an
/// [ArgumentError] naming [path].
///
/// [promptIds] and [eosId] are the profile's prompt and stop token resolved
/// against the installed tokenizer; the prompt's language slot
/// ([SttModelProfile.languagePromptIndex]) is not compared, since STT
/// replaces it per transcription.
@visibleForTesting
BundleSection checkSttContainer({
  required String path,
  required BundleInfo info,
  required SttContainerMetadata? metadata,
  required SttModelType type,
  required List<int> promptIds,
  required int? languagePromptIndex,
  required int? eosId,
}) {
  Never refuse(String why) => throw ArgumentError.value(path, 'modelPath', why);

  if (!info.isComplete) {
    refuse(
      'the container is ${info.fileLength} bytes but its header lists '
      '${info.expectedLength}: the download is incomplete',
    );
  }
  final models = [
    for (final section in info.sections)
      if (section.dataType == 'TFLiteModel') section,
  ];
  final graph = info.sectionOf(sttContainerGraphType);
  if (graph == null || models.length != 1) {
    refuse(
      'a speech container holds one TFLiteModel section of type '
      '$sttContainerGraphType; this one has '
      '${models.isEmpty ? 'none' : models.map((s) => s.modelType ?? 'tf_lite_prefill_decode').join(', ')}',
    );
  }
  if (graph.npuTarget case final npu?) {
    refuse(
      'its graph is compiled for the $npu NPU; STT loads NPU Whisper '
      'builds as bare .tflite files only',
    );
  }
  if (metadata == null) return graph;

  if (metadata.modelTypeField case final field?
      when field != _modelTypeField(type)) {
    refuse(
      'its metadata says ${_modelTypeName(field)}, but it is installed as '
      '${type.name}',
    );
  }
  final start = metadata.startTokenIds;
  if (start.isNotEmpty) {
    var same = start.length == promptIds.length;
    for (var i = 0; same && i < start.length; i++) {
      if (i != languagePromptIndex && start[i] != promptIds[i]) same = false;
    }
    if (!same) {
      refuse(
        'its metadata starts decoding with $start, the ${type.name} profile '
        'with the installed tokenizer with $promptIds'
        '${languagePromptIndex == null ? '' : ' (slot $languagePromptIndex, the language, not compared)'}'
        ': the tokenizer is not this model\'s',
      );
    }
  }
  if (metadata.stopTokenId case final stop? when stop != eosId) {
    refuse(
      'its metadata stops decoding at $stop, the ${type.name} profile with '
      'the installed tokenizer at $eosId: the tokenizer is not this model\'s',
    );
  }
  return graph;
}

/// The cache directory the graph is copied to in tests, instead of the
/// app's cache directory. Read by the backend, so not marked
/// `@visibleForTesting`; this library is not exported.
Directory? debugSttContainerCacheDir;

/// The `.tflite` STT loads for [modelPath]: [modelPath] itself unless it is
/// a `.litertlm` container, else the checked copy of the container's graph
/// in `<cacheDir>/flutter_edge_ai_speech/stt/`.
///
/// The copy's directory is named after the container's file name, size and
/// modification time, so a replaced container gets a new copy; a copy is
/// trusted when its length is the section's. It is written under a unique
/// name and renamed into place, as the bundled VAD model is.
Future<String> resolveSttModelPath({
  required String modelPath,
  required String tokenizerPath,
  required SttModelProfile profile,
  required SttModelType type,
  required Directory cacheDir,
  @visibleForTesting Future<BundleInfo> Function(String path)? readInfo,
}) async {
  if (!isSttContainerPath(modelPath)) return modelPath;
  final container = File(modelPath);
  final info = await (readInfo ?? readBundleInfo)(modelPath);

  SttContainerMetadata? metadata;
  for (final section in info.sections) {
    if (section.dataType != 'AsrMetadataProto') continue;
    final bytes = await _readRange(container, section.begin, section.end);
    try {
      metadata = parseSttContainerMetadata(bytes);
    } on FormatException catch (e) {
      throw ArgumentError.value(
        modelPath,
        'modelPath',
        'its AsrMetadataProto section could not be read: ${e.message}',
      );
    }
    break;
  }

  final tokenizer =
      jsonDecode(await File(tokenizerPath).readAsString())
          as Map<String, dynamic>;
  final resolver = SttSpecialTokenResolver(tokenizer);
  final graph = checkSttContainer(
    path: modelPath,
    info: info,
    metadata: metadata,
    type: type,
    promptIds: [
      for (final ref in profile.decoderPromptTokens) ref.resolve(resolver),
    ],
    languagePromptIndex: profile.languagePromptIndex,
    eosId: profile.eosToken?.resolve(resolver),
  );

  final stat = await container.stat();
  final name = container.uri.pathSegments.last;
  final key =
      '${sha256.convert(name.codeUnits).toString().substring(0, 8)}-'
      '${info.fileLength.toRadixString(36)}-'
      '${stat.modified.millisecondsSinceEpoch.toRadixString(36)}';
  final dir = Directory('${cacheDir.path}/flutter_edge_ai_speech/stt/$key');
  final copy = File('${dir.path}/$sttContainerGraphType.tflite');
  if (await _isCopy(copy, graph.length)) return copy.path;

  await dir.create(recursive: true);
  await _sweepStalePartials(dir);
  final partial = File(
    '${copy.path}.$pid.${Random().nextInt(1 << 32)}.partial',
  );
  try {
    final sink = partial.openWrite();
    try {
      await sink.addStream(container.openRead(graph.begin, graph.end));
      await sink.flush();
    } finally {
      await sink.close();
    }
    final written = await partial.length();
    if (written != graph.length) {
      throw FileSystemException(
        'copied $written of ${graph.length} bytes of the model section',
        partial.path,
      );
    }
    await partial.rename(copy.path);
  } on FileSystemException {
    // A full disk, or (Windows) another writer's copy open under that name:
    // no partial file is left, and a good copy by another writer is used.
    try {
      if (await partial.exists()) await partial.delete();
    } on FileSystemException {
      // Swept by a later create once stale.
    }
    if (!await _isCopy(copy, graph.length)) rethrow;
  }
  await _sweepReplacedCopies(dir);
  return copy.path;
}

/// Deletes the copies of earlier versions of the same container (same file
/// name, another size or modification time). Best effort: Windows refuses
/// to delete a copy a loaded recognizer still has open, and a later create
/// tries again.
Future<void> _sweepReplacedCopies(Directory current) async {
  final name = current.uri.pathSegments.where((s) => s.isNotEmpty).last;
  final prefix = name.substring(0, name.indexOf('-') + 1);
  await for (final entity in current.parent.list()) {
    if (entity is! Directory) continue;
    final other = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (other == name || !other.startsWith(prefix)) continue;
    try {
      await entity.delete(recursive: true);
    } on FileSystemException {
      // In use, or gone already.
    }
  }
}

Future<bool> _isCopy(File copy, int length) async {
  try {
    return await copy.length() == length;
  } on PathNotFoundException {
    return false;
  }
}

Future<Uint8List> _readRange(File file, int begin, int end) async {
  final raf = await file.open();
  try {
    await raf.setPosition(begin);
    return await raf.read(end - begin);
  } finally {
    await raf.close();
  }
}

/// How old a `.partial` copy must be before a create deletes it: younger
/// ones may belong to a writer in another process that is still at work.
const Duration _stalePartialAge = Duration(hours: 1);

Future<void> _sweepStalePartials(Directory dir) async {
  final now = DateTime.now();
  await for (final entity in dir.list()) {
    if (entity is! File || !entity.path.endsWith('.partial')) continue;
    try {
      final age = now.difference(await entity.lastModified());
      if (age > _stalePartialAge) await entity.delete();
    } on FileSystemException {
      // Gone already (another create swept it), or not ours to delete.
    }
  }
}
