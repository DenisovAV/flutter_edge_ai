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

import 'dart:convert' show jsonDecode, utf8;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_edge_ai/engine.dart' show SttModelType;
import 'package:litertlm_dart/litertlm_dart.dart'
    show BundleInfo, BundleSection, LiteRtLmBundleException, readBundleInfo;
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
    this.skipUntilTokenId,
    this.statefullyAfter,
  });

  /// The field number set in the `asr_model_type` oneof
  /// (`Speech2TextModelType`: whisper 1, parakeet 2, moonshine 3,
  /// qwen3_asr 4, custom_model 100), or null when the oneof is unset.
  final int? modelTypeField;

  /// `decode_start_token_ids`, in order.
  final List<int> startTokenIds;

  /// `decode_stop_token_id`.
  final int? stopTokenId;

  /// `decode_skip_until_token_id`: output before this token is dropped.
  final int? skipUntilTokenId;

  /// `decode_statefully_after`: the decoder runs statefully after this many
  /// tokens (1 in litert-torch's stateful Whisper export: one token a run).
  final int? statefullyAfter;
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
  int? skipUntil;
  int? statefullyAfter;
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
      case (7, 0):
        skipUntil = reader.varint();
      case (8, 0):
        statefullyAfter = reader.varint();
      default:
        reader.skip(wire);
    }
  }
  return SttContainerMetadata(
    modelTypeField: modelType,
    startTokenIds: List.unmodifiable(start),
    stopTokenId: stop,
    skipUntilTokenId: skipUntil,
    statefullyAfter: statefullyAfter,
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

/// The largest `AsrMetadataProto` section read: a real one is a few dozen
/// bytes, so anything larger is a corrupt header, not metadata.
const int _maxMetadataBytes = 64 * 1024;

Never _refuse(String path, String why) =>
    throw ArgumentError.value(path, 'modelPath', why);

/// Checks a container's header, before any section is read: the file holds
/// every section it lists, one `TFLiteModel` section of type
/// [sttContainerGraphType] not compiled for an NPU, and one
/// `AsrMetadataProto` section. Returns those two. Every refusal is an
/// [ArgumentError] naming [path].
@visibleForTesting
({BundleSection graph, BundleSection metadata}) checkSttContainerHeader(
  String path,
  BundleInfo info,
) {
  if (!info.isComplete) {
    _refuse(
      path,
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
    _refuse(
      path,
      'a speech container holds one TFLiteModel section of type '
      '$sttContainerGraphType; this one has '
      '${models.isEmpty ? 'none' : models.map((s) => s.modelType ?? 'tf_lite_prefill_decode').join(', ')}',
    );
  }
  if (graph.begin < 0 || graph.length < 8) {
    _refuse(
      path,
      'its graph section (${graph.begin}..${graph.end}) is too short to be a '
      'TFLite model',
    );
  }
  if (graph.npuTarget case final npu?) {
    _refuse(
      path,
      'its graph is compiled for the $npu NPU; STT loads NPU Whisper '
      'builds as bare .tflite files only',
    );
  }
  final metadata = [
    for (final section in info.sections)
      if (section.dataType == 'AsrMetadataProto') section,
  ];
  if (metadata.length != 1) {
    _refuse(
      path,
      'a speech container holds one AsrMetadataProto section; this one has '
      '${metadata.length}',
    );
  }
  final section = metadata.single;
  if (section.begin < 0 ||
      section.end < section.begin ||
      section.length > _maxMetadataBytes) {
    _refuse(
      path,
      'its AsrMetadataProto section (${section.begin}..${section.end}) is not '
      'metadata',
    );
  }
  return (graph: graph, metadata: section);
}

/// Checks what the metadata says about the model against what it is
/// installed as, before the tokenizer is read: the model type, and the two
/// decode fields this package has run (`decode_statefully_after` 1 or
/// unset, no `decode_skip_until_token_id`).
@visibleForTesting
void checkSttContainerModel(
  String path,
  SttContainerMetadata metadata,
  SttModelType type,
) {
  final field = metadata.modelTypeField;
  if (field == null) {
    _refuse(path, 'its metadata does not say which model it is');
  }
  if (field != _modelTypeField(type)) {
    _refuse(
      path,
      'its metadata says ${_modelTypeName(field)}, but it is installed as '
      '${type.name}',
    );
  }
  if (metadata.statefullyAfter case final n? when n > 1) {
    _refuse(
      path,
      'its metadata decodes statefully after $n tokens; STT runs a stateful '
      'decoder one token a run',
    );
  }
  if (metadata.skipUntilTokenId case final id?) {
    _refuse(
      path,
      'its metadata skips output until token $id, which STT does not do',
    );
  }
}

/// Checks the metadata's prompt and stop token against the profile's,
/// resolved with the installed tokenizer: [promptIds] and [eosId]. The
/// prompt's language slot ([SttModelProfile.languagePromptIndex]) is not
/// compared, since STT replaces it per transcription.
@visibleForTesting
void checkSttContainerTokens(
  String path,
  SttContainerMetadata metadata,
  SttModelType type, {
  required List<int> promptIds,
  required int? languagePromptIndex,
  required int? eosId,
}) {
  final start = metadata.startTokenIds;
  if (start.isNotEmpty) {
    var same = start.length == promptIds.length;
    for (var i = 0; same && i < start.length; i++) {
      if (i != languagePromptIndex && start[i] != promptIds[i]) same = false;
    }
    if (!same) {
      _refuse(
        path,
        'its metadata starts decoding with $start, the ${type.name} profile '
        'with the installed tokenizer with $promptIds'
        '${languagePromptIndex == null ? '' : ' (slot $languagePromptIndex, the language, not compared)'}'
        ': the tokenizer is not this model\'s',
      );
    }
  }
  if (metadata.stopTokenId case final stop? when stop != eosId) {
    _refuse(
      path,
      eosId == null
          ? 'its metadata stops decoding at $stop, but the ${type.name} '
                'profile has no stop token'
          : 'its metadata stops decoding at $stop, the ${type.name} profile '
                'with the installed tokenizer at $eosId: the tokenizer is not '
                'this model\'s',
    );
  }
}

/// The `.tflite` STT loads for [modelPath]: [modelPath] itself unless it is
/// a `.litertlm` container, else the checked copy of the container's graph
/// in `<cacheDir>/flutter_edge_ai_speech/stt/`.
///
/// Checked in this order, so each refusal names its cause: the header
/// ([checkSttContainerHeader]), the metadata's model and decode fields
/// ([checkSttContainerModel]), then the prompt and stop token against the
/// installed tokenizer ([checkSttContainerTokens]). Every refusal is an
/// [ArgumentError] naming [modelPath]; a copy that cannot be written is a
/// [FileSystemException] saying what was copied where.
///
/// The copy's directory is named after the container's absolute path, size
/// and modification time, so a replaced container gets a new copy, and
/// records that path in a `source` file. The copy is written under a unique
/// name, synced to disk and renamed into place, as the bundled VAD model
/// is; it is reused when its length, its first 8 bytes and its last 4 KiB
/// are the section's. Every load then deletes the copies of earlier
/// versions of this container and the copies whose container is gone (an
/// uninstalled model, or an app container that moved, as iOS's does on an
/// update); a copy whose container is gone stays until any container
/// loads, or the OS clears the cache.
Future<String> resolveSttModelPath({
  required String modelPath,
  required String tokenizerPath,
  required SttModelProfile profile,
  required SttModelType type,
  required Directory cacheDir,
  @visibleForTesting Future<BundleInfo> Function(String path)? readInfo,
}) async {
  if (!isSttContainerPath(modelPath)) return modelPath;
  final container = File(modelPath).absolute;
  final BundleInfo info;
  try {
    info = await (readInfo ?? readBundleInfo)(modelPath);
  } on LiteRtLmBundleException catch (e) {
    _refuse(
      modelPath,
      'it is not a readable .litertlm container: ${e.message}',
    );
  }
  final (:graph, metadata: metadataSection) = checkSttContainerHeader(
    modelPath,
    info,
  );

  final SttContainerMetadata metadata;
  try {
    metadata = parseSttContainerMetadata(
      await _readRange(container, metadataSection.begin, metadataSection.end),
    );
  } on FormatException catch (e) {
    _refuse(
      modelPath,
      'its AsrMetadataProto section could not be read: ${e.message}',
    );
  }
  checkSttContainerModel(modelPath, metadata, type);

  final resolver = SttSpecialTokenResolver(
    jsonDecode(await File(tokenizerPath).readAsString())
        as Map<String, dynamic>,
  );
  checkSttContainerTokens(
    modelPath,
    metadata,
    type,
    promptIds: [
      for (final ref in profile.decoderPromptTokens) ref.resolve(resolver),
    ],
    languagePromptIndex: profile.languagePromptIndex,
    eosId: profile.eosToken?.resolve(resolver),
  );

  final stat = await container.stat();
  final pathHash = sha256
      .convert(utf8.encode(container.path))
      .toString()
      .substring(0, 16);
  final key =
      '$pathHash-${info.fileLength.toRadixString(36)}-'
      '${stat.modified.millisecondsSinceEpoch.toRadixString(36)}';
  final dir = Directory('${cacheDir.path}/flutter_edge_ai_speech/stt/$key');
  final copy = File('${dir.path}/$sttContainerGraphType.tflite');
  if (!await _isCopy(copy, container, graph)) {
    await dir.create(recursive: true);
    await _sweepStalePartials(dir);
    final partial = File(
      '${copy.path}.$pid.${Random().nextInt(1 << 32)}.partial',
    );
    try {
      await _copySection(container, graph, partial);
      await partial.rename(copy.path);
    } on FileSystemException catch (e) {
      // A full disk, or (Windows) another writer's copy open under that
      // name: that writer's copy is used when it checks.
      var good = false;
      try {
        good = await _isCopy(copy, container, graph);
      } on FileSystemException {
        // Reading the other copy failed too: report the write's error.
      }
      if (!good) {
        throw FileSystemException(
          'STT: could not copy the ${graph.length}-byte model section of '
          '$modelPath to ${copy.path}: ${e.message}',
          e.path,
          e.osError,
        );
      }
    } finally {
      try {
        if (await partial.exists()) await partial.delete();
      } on FileSystemException {
        // Left for a later create's sweep once it is stale.
      }
    }
  }
  await _recordSource(dir, container);
  await _sweepCopies(dir, container);
  return copy.path;
}

/// The file in a copy's directory naming the container it was copied from.
const String _sourceFile = 'source';

/// Writes [dir]'s `source` file once. Best effort: without it the copy is
/// still used, and is only kept by later sweeps until the OS clears it.
Future<void> _recordSource(Directory dir, File container) async {
  final source = File('${dir.path}/$_sourceFile');
  try {
    if (await source.exists()) return;
    // Written aside and renamed into place, so a sweep never reads half a
    // path (and takes the copy for one whose container is gone).
    final partial = File(
      '${source.path}.$pid.${Random().nextInt(1 << 32)}.partial',
    );
    try {
      await partial.writeAsString(container.path, flush: true);
      await partial.rename(source.path);
    } finally {
      if (await partial.exists()) await partial.delete();
    }
  } on FileSystemException {
    // A full disk: the next load tries again.
  }
}

/// Copies [section] of [container] to [to] and syncs it to disk, so a
/// power loss after the rename cannot leave a copy of the right length
/// holding unwritten blocks.
Future<void> _copySection(
  File container,
  BundleSection section,
  File to,
) async {
  final out = await to.open(mode: FileMode.writeOnly);
  try {
    await for (final chunk in container.openRead(section.begin, section.end)) {
      await out.writeFrom(chunk);
    }
    await out.flush();
    final written = await out.length();
    if (written != section.length) {
      throw FileSystemException(
        'read $written of ${section.length} bytes',
        container.path,
      );
    }
  } finally {
    await out.close();
  }
}

/// Bytes at the end of the section compared with the copy's end.
const int _tailBytes = 4096;

/// Whether [copy] is [section] of [container]: its length, its first 8
/// bytes (a TFLite file's root offset and `TFL3` identifier), and its last
/// [_tailBytes] bytes.
Future<bool> _isCopy(File copy, File container, BundleSection section) async {
  final RandomAccessFile raf;
  try {
    raf = await copy.open();
  } on PathNotFoundException {
    return false;
  }
  try {
    final length = section.length;
    if (await raf.length() != length || length < 8) return false;
    bool same(Uint8List a, Uint8List b) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }

    final head = await raf.read(8);
    if (!same(
      head,
      await _readRange(container, section.begin, section.begin + 8),
    )) {
      return false;
    }
    final tail = length < _tailBytes ? length : _tailBytes;
    await raf.setPosition(length - tail);
    return same(
      await raf.read(tail),
      await _readRange(container, section.end - tail, section.end),
    );
  } finally {
    await raf.close();
  }
}

/// Deletes the other copy directories whose `source` names [container]
/// (earlier versions of it) or a file that no longer exists (an
/// uninstalled model, or a container that moved). A container this load
/// cannot reach counts as gone (an unmounted SD card or drive): its copy
/// is made again the next time it loads. A directory without a readable
/// absolute path in `source` is a copy being written, or one whose
/// `source` could not be written, and is kept. Best effort: Windows refuses to delete a copy
/// a loaded recognizer still has open, and the next load tries again.
Future<void> _sweepCopies(Directory current, File container) async {
  final name = current.uri.pathSegments.where((s) => s.isNotEmpty).last;
  try {
    await for (final entity in current.parent.list()) {
      if (entity is! Directory) continue;
      final other = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (other == name) continue;
      try {
        final source = File('${entity.path}/$_sourceFile');
        if (!await source.exists()) continue;
        final from = await source.readAsString();
        if (from.isEmpty || !File(from).isAbsolute) continue;
        if (from == container.path || !await File(from).exists()) {
          // The copy first and its `source` last: a copy Windows will not
          // delete (a loaded recognizer holds it) keeps its `source`, so
          // the next load tries again.
          try {
            await File('${entity.path}/$sttContainerGraphType.tflite').delete();
          } on PathNotFoundException {
            // A copy that was never renamed into place.
          }
          await entity.delete(recursive: true);
        }
      } on FileSystemException {
        // In use (Windows), or deleted by another load.
      }
    }
  } on FileSystemException {
    // The listing failed (another load swept at the same time): this
    // load's copy is in place, so it goes on.
  }
}

Future<Uint8List> _readRange(File file, int begin, int end) async {
  final raf = await file.open();
  try {
    await raf.setPosition(begin);
    final bytes = await raf.read(end - begin);
    if (bytes.length != end - begin) {
      throw FileSystemException(
        'read ${bytes.length} of ${end - begin} bytes at $begin',
        file.path,
      );
    }
    return bytes;
  } finally {
    await raf.close();
  }
}

/// How old a `.partial` copy must be before a create deletes it: younger
/// ones may belong to a writer in another process that is still at work.
const Duration _stalePartialAge = Duration(hours: 1);

Future<void> _sweepStalePartials(Directory dir) async {
  final now = DateTime.now();
  try {
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.endsWith('.partial')) continue;
      try {
        final age = now.difference(await entity.lastModified());
        if (age > _stalePartialAge) await entity.delete();
      } on FileSystemException {
        // Gone already (another create swept it), or not ours to delete.
      }
    }
  } on FileSystemException {
    // The directory went away under another create's sweep: the copy below
    // recreates what it needs.
  }
}
