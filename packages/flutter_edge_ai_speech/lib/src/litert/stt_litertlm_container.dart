// A speech-to-text `.litertlm` container, as litert-torch's export writes it
// for Whisper: a `Speech2TextMetadata` section (`AsrMetadataProto`), the
// tokenizer (`HF_Tokenizer_Zlib`) and the encoder-decoder graph as one
// `TFLiteModel` section (`tf_lite_encoder_decoder`), byte for byte the
// `asr_model.tflite` the export leaves with `--keep_temporary_files=True`.
//
// LiteRT can open a model from a file, a buffer or a file descriptor, but
// the bindings STT uses bind only `LiteRtCreateModelFromFile` (no offset),
// so the graph section is copied once into the app's cache directory and
// that copy is what STT loads. The tokenizer is still the installed
// `tokenizer.json`: core installs one with every STT model. Whisper only:
// a container's metadata must describe what STT's Whisper pipeline runs.
// Not exported.
library;

import 'dart:convert' show jsonDecode, utf8;
import 'dart:io';
import 'dart:isolate' show Isolate;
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
    this.sampleRateHz,
    this.inputMilliseconds,
    this.logMelFields = const {},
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

  /// `sample_rate_hz`.
  final int? sampleRateHz;

  /// `input_milliseconds`: the encoder's input window.
  final int? inputMilliseconds;

  /// The fields set in `log_mel_spectrogram_config`, by field number: the
  /// value of a varint field, null for a field of another wire type (the
  /// float and enum fields' values are not needed, only that they are set).
  final Map<int, int?> logMelFields;
}

/// `LogMelSpectrogramConfig`'s field names, for refusals.
const Map<int, String> _logMelFieldNames = {
  1: 'n_fft',
  2: 'n_mels',
  3: 'n_frames',
  4: 'fft_length',
  5: 'input_scale',
  6: 'preemphasis',
  7: 'mel_low_hz',
  8: 'mel_high_hz',
  9: 'mel_floor',
  10: 'normalize_mel',
  11: 'add_floor_to_mel_before_log',
  12: 'transpose',
  13: 'norm_type',
  14: 'hop_length',
  15: 'slaney_mel',
  16: 'power_spectrum',
};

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
  int? sampleRate;
  int? inputMs;
  final logMel = <int, int?>{};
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
      case (2, 0):
        sampleRate = reader.varint();
      case (3, 0):
        inputMs = reader.varint();
      case (4, 2):
        final config = _ProtoReader(reader.bytes());
        while (!config.done) {
          final configKey = config.varint();
          final configWire = configKey & 7;
          if (configWire == 0) {
            logMel[configKey >> 3] = config.varint();
          } else {
            logMel[configKey >> 3] = null;
            config.skip(configWire);
          }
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
    sampleRateHz: sampleRate,
    inputMilliseconds: inputMs,
    logMelFields: Map.unmodifiable(logMel),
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
    // `length > _bytes.length - _at`, not `_at + length > …`: a varint near
    // 2^63 wraps the sum negative.
    if (length < 0 || length > _bytes.length - _at) {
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
    if (count > _bytes.length - _at) {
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
/// [sttContainerGraphType] not compiled for an NPU, no `TFLiteWeights`
/// section (weights outside the graph, which the copy would leave behind),
/// and one `AsrMetadataProto` section. Returns those two. Every refusal is an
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
  final weights = info.sections.where((s) => s.dataType == 'TFLiteWeights');
  if (weights.isNotEmpty) {
    _refuse(
      path,
      'it holds ${weights.length} TFLiteWeights section(s): STT loads a graph '
      'that carries its own weights',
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

/// Refuses a container installed as anything but Whisper: the only
/// speech container this package has run. Checked before the file is read.
@visibleForTesting
void checkSttContainerType(String path, SttModelType type) {
  if (type != SttModelType.whisper) {
    _refuse(
      path,
      'STT loads Whisper .litertlm containers only, and this one is installed '
      'as ${type.name}; install that model\'s bare .tflite instead',
    );
  }
}

/// Checks what the metadata says about the model against what it is
/// installed as, before the tokenizer is read: the model type; the two
/// decode fields this package has run (`decode_statefully_after` 1 or
/// unset, no `decode_skip_until_token_id`); and the input fields, which
/// must be unset or [profile]'s, because STT computes the input from the
/// profile and never reads them: `sample_rate_hz`, `input_milliseconds`,
/// and in `log_mel_spectrogram_config` only `n_fft`, `n_mels`, `n_frames`
/// and `hop_length`, each the profile's (any other field set is refused).
/// `vocab_size` and `blank_token_id` are not checked: the vocabulary is the
/// installed tokenizer's, which the prompt check ties to the model, and the
/// blank token is CTC's (Parakeet), not Whisper's.
@visibleForTesting
void checkSttContainerModel(
  String path,
  SttContainerMetadata metadata,
  SttModelType type,
  SttModelProfile profile,
) {
  checkSttContainerType(path, type);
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
  void same(String name, int value, int? expected) {
    if (value != expected) {
      _refuse(
        path,
        'its metadata has $name $value, but STT\'s ${type.name} input has '
        '${expected ?? 'none'}',
      );
    }
  }

  if (metadata.sampleRateHz case final hz?) {
    same('sample_rate_hz', hz, profile.sampleRate);
  }
  if (metadata.inputMilliseconds case final ms?) {
    same(
      'input_milliseconds',
      ms,
      profile.windowSamples * 1000 ~/ profile.sampleRate,
    );
  }
  final expected = <int, int?>{
    1: profile.nFft,
    2: profile.nMels,
    3: profile.melFrames,
    14: profile.hopLength,
  };
  for (final MapEntry(key: number, :value) in metadata.logMelFields.entries) {
    final name = _logMelFieldNames[number] ?? 'field $number';
    if (!expected.containsKey(number) || value == null) {
      _refuse(
        path,
        'its log_mel_spectrogram_config sets $name, which STT does not read: '
        'its ${type.name} input is computed from n_fft, n_mels, n_frames and '
        'hop_length only',
      );
    }
    same('log_mel_spectrogram_config $name', value, expected[number]);
  }
}

/// Checks the metadata's prompt and stop token against the profile's,
/// resolved with the installed tokenizer: [promptIds] and [eosId]. The
/// language slot ([SttModelProfile.languagePromptIndex]) is compared too:
/// STT starts a transcription in the recognizer's language, English unless
/// set, so a container whose prompt names another language is refused
/// rather than silently transcribed as English.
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
    final differ = [
      if (start.length != promptIds.length)
        -1
      else
        for (var i = 0; i < start.length; i++)
          if (start[i] != promptIds[i]) i,
    ];
    if (differ.length == 1 && differ.single == languagePromptIndex) {
      final i = languagePromptIndex!;
      _refuse(
        path,
        'its metadata starts decoding in language token ${start[i]}; a '
        'container\'s default language must be <|en|> (${promptIds[i]}), the '
        'language STT starts in unless the recognizer sets one',
      );
    }
    if (differ.isNotEmpty) {
      _refuse(
        path,
        'its metadata starts decoding with $start, the ${type.name} profile '
        'with the installed tokenizer with $promptIds: the tokenizer is not '
        'this model\'s',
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
/// Checked in this order, so each refusal names its cause: the installed
/// type ([checkSttContainerType], before the file is read), the header
/// ([checkSttContainerHeader]), the metadata's model, decode and input
/// fields ([checkSttContainerModel]), then the prompt and stop token against
/// the installed tokenizer ([checkSttContainerTokens], decoded on another
/// isolate). Every refusal is an [ArgumentError] naming [modelPath]; a copy
/// that cannot be written is a [FileSystemException] saying what was copied
/// where.
///
/// The copy's directory is named after the container's absolute path, size
/// and modification time, so a replaced container gets a new copy, and
/// records that path in a `source` file. Before anything is copied, the
/// cache is swept: the copies of earlier versions of this container, the
/// copies whose container is gone (an uninstalled model, or an app
/// container that moved, as iOS's does on an update), directories without a
/// `source` and `.partial` files untouched for an hour. The copy is written
/// under a unique name on another isolate, synced to disk and
/// length-checked; its `verified` record (length and modification time) is
/// then written beside it, and the copy and the record are renamed into
/// place, in that order. A later load reuses the copy only while its length
/// and modification time are the recorded ones. A record that cannot be
/// written fails the load before the copy is in place, so nothing is left
/// for a retry to make room around. A crash between the two renames still
/// leaves a copy without its record: it stays until the next load of the
/// container writes the copy again over it (needing room for a second copy
/// while it does) or the directory is swept. A copy whose container is gone
/// stays until any container loads, or the OS clears the cache.
Future<String> resolveSttModelPath({
  required String modelPath,
  required String tokenizerPath,
  required SttModelProfile profile,
  required SttModelType type,
  required Directory cacheDir,
  @visibleForTesting Future<BundleInfo> Function(String path)? readInfo,
  @visibleForTesting Future<void> Function(File record)? beforeRecord,
  @visibleForTesting Future<void> Function(File copy)? afterPlace,
}) async {
  if (!isSttContainerPath(modelPath)) return modelPath;
  checkSttContainerType(modelPath, type);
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
  checkSttContainerModel(modelPath, metadata, type, profile);

  // A tokenizer.json is a few MB of JSON: 40-100 ms on an M5 Pro, off the
  // calling (often the UI) isolate.
  final (promptIds, eosId) = await Isolate.run(
    () => _profileTokens(tokenizerPath, profile),
  );
  checkSttContainerTokens(
    modelPath,
    metadata,
    type,
    promptIds: promptIds,
    languagePromptIndex: profile.languagePromptIndex,
    eosId: eosId,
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
  await _sweepCopies(dir, container);
  if (!await _isCopy(copy, graph)) {
    await dir.create(recursive: true);
    final partial = File(
      '${copy.path}.$pid.${Random().nextInt(1 << 32)}.partial',
    );
    final record = File(
      '${dir.path}/$_verifiedFile.$pid.${Random().nextInt(1 << 32)}.partial',
    );
    // The length and modification time of the copy this load put in place,
    // once it has.
    _Stamp? placed;
    try {
      final from = container.path;
      final to = partial.path;
      final (begin, end) = (graph.begin, graph.end);
      await Isolate.run(() => _copySection(from, begin, end, to));
      // The record before the copy is in place: a disk too full for it
      // fails here, and the partial is deleted below. A rename keeps the
      // modification time, so the partial's is the copy's.
      await beforeRecord?.call(record);
      final written = await _writeRecord(record, partial);
      await partial.rename(copy.path);
      placed = written;
      await afterPlace?.call(copy);
      await record.rename('${dir.path}/$_verifiedFile');
    } on FileSystemException catch (e) {
      // A full disk, or (Windows) another writer's copy open under that
      // name: that writer's copy is used when it checks.
      if (!await _isCopy(copy, graph)) {
        // This load's copy, left without its record, is never reused:
        // delete it, so a retry has its room. Not when its length and
        // modification time are no longer the ones this load recorded:
        // another load's copy may be between its own two renames. That
        // narrows the race, it does not close it: a copy another load puts
        // in place between this stat and the delete is deleted (that load
        // then fails, or writes it again at its next load). Windows keeps
        // a copy a recognizer has open.
        try {
          if (_stampOf(await copy.stat()) == placed) await copy.delete();
        } on FileSystemException {
          // Gone, or open.
        }
        throw FileSystemException(
          'STT: could not copy the ${graph.length}-byte model section of '
          '$modelPath to ${copy.path}: ${e.message}',
          e.path,
          e.osError,
        );
      }
    } finally {
      for (final f in [partial, record]) {
        try {
          if (await f.exists()) await f.delete();
        } on FileSystemException {
          // Left for a later load's sweep once it is stale.
        }
      }
    }
  }
  await _recordSource(dir, container);
  return copy.path;
}

/// [profile]'s prompt ids and stop token id, resolved with the tokenizer
/// at [tokenizerPath]. Runs on its own isolate.
(List<int>, int?) _profileTokens(
  String tokenizerPath,
  SttModelProfile profile,
) {
  final resolver = SttSpecialTokenResolver(
    jsonDecode(File(tokenizerPath).readAsStringSync()) as Map<String, dynamic>,
  );
  return (
    [for (final ref in profile.decoderPromptTokens) ref.resolve(resolver)],
    profile.eosToken?.resolve(resolver),
  );
}

/// The file in a copy's directory naming the container it was copied from.
const String _sourceFile = 'source';

/// The file in a copy's directory recording the copy as written: its
/// length and its modification time in microseconds, one per line.
const String _verifiedFile = 'verified';

/// Writes [path] with [contents] aside and renames it into place, so a
/// reader never sees half of it.
Future<void> _writeWhole(String path, String contents) async {
  final partial = File('$path.$pid.${Random().nextInt(1 << 32)}.partial');
  try {
    await partial.writeAsString(contents, flush: true);
    await partial.rename(path);
  } finally {
    if (await partial.exists()) await partial.delete();
  }
}

/// Writes [dir]'s `source` file once. Best effort: without it the copy is
/// still used, and is swept as a directory without a `source` once it has
/// not been touched for an hour.
Future<void> _recordSource(Directory dir, File container) async {
  final source = File('${dir.path}/$_sourceFile');
  try {
    if (await source.exists()) return;
    await _writeWhole(source.path, container.path);
  } on FileSystemException {
    // A full disk: the next load tries again.
  }
}

/// Writes [partial]'s `verified` record to [record], for the caller to
/// rename into place once [partial] is. Throws when it cannot be written:
/// without it every later load writes the copy again, and fails where this
/// one could not (a nearly full disk; on Windows, the copy open). Returns
/// the length and modification time it recorded.
Future<_Stamp> _writeRecord(File record, File partial) async {
  final stamp = _stampOf(await partial.stat());
  await record.writeAsString(
    '${stamp.size}\n${stamp.modifiedMicros}\n',
    flush: true,
  );
  return stamp;
}

/// A file's length and modification time in microseconds: what a
/// `verified` record holds.
typedef _Stamp = ({int size, int modifiedMicros});

_Stamp _stampOf(FileStat stat) =>
    (size: stat.size, modifiedMicros: stat.modified.microsecondsSinceEpoch);

/// Copies bytes [begin]..[end] of [from] to [to] and syncs [to] to disk, so
/// a power loss after the rename cannot leave a copy of the right length
/// holding unwritten blocks. Runs on its own isolate.
Future<void> _copySection(String from, int begin, int end, String to) async {
  final out = await File(to).open(mode: FileMode.writeOnly);
  try {
    await for (final chunk in File(from).openRead(begin, end)) {
      await out.writeFrom(chunk);
    }
    await out.flush();
    final written = await out.length();
    if (written != end - begin) {
      throw FileSystemException('read $written of ${end - begin} bytes', from);
    }
  } finally {
    await out.close();
  }
}

/// Whether [copy] is a written copy of [section]: its `verified` record
/// exists, names the section's length, and the copy's length and
/// modification time are the recorded ones (a copy written to after its
/// check, in part or whole, is not reused). On a file system whose
/// modification times are coarse (1-2 s on HFS+ and FAT) a same-size write
/// within that interval is not seen; app cache directories are on APFS,
/// ext4, f2fs or NTFS.
Future<bool> _isCopy(File copy, BundleSection section) async {
  final FileStat stat;
  final List<String> record;
  try {
    stat = await copy.stat();
    if (stat.type != FileSystemEntityType.file) return false;
    record = (await File(
      '${copy.parent.path}/$_verifiedFile',
    ).readAsString()).split('\n');
  } on FileSystemException {
    // No record, or one that cannot be read (bad bytes, no permission):
    // the copy is written again, and so is its record.
    return false;
  }
  if (record.length < 2) return false;
  final length = int.tryParse(record[0]);
  final modified = int.tryParse(record[1]);
  return length == section.length &&
      stat.size == length &&
      stat.modified.microsecondsSinceEpoch == modified;
}

/// Sweeps the other copy directories, and the stale `.partial` files of
/// every directory, [current]'s included. A directory is deleted when its
/// `source` names [container] (an earlier version of it) or a file that no
/// longer exists (an uninstalled model, or a container that moved; a
/// container this load cannot reach, such as one on an unmounted SD card,
/// counts as gone and is copied again the next time it loads), or when it
/// has no `source` file, or one not holding an absolute path, and nothing in
/// it has been touched for [_staleAge] (a load that died before recording
/// one). A `source` that exists but cannot be read (too many open files, a
/// sharing violation, bad bytes) keeps the directory: it may be another
/// model's good copy.
/// Best effort: Windows refuses to delete a copy a loaded recognizer still
/// has open, and the next load tries again.
Future<void> _sweepCopies(Directory current, File container) async {
  final name = current.uri.pathSegments.where((s) => s.isNotEmpty).last;
  final root = current.parent;
  try {
    if (!await root.exists()) return;
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      try {
        final other = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (other == name) {
          await _sweepStalePartials(entity);
          continue;
        }
        final source = File('${entity.path}/$_sourceFile');
        var from = '';
        try {
          from = await source.readAsString();
        } on PathNotFoundException {
          // None: a load that died before recording it.
        } on FileSystemException {
          // There, but unreadable now: kept.
          await _sweepStalePartials(entity);
          continue;
        }
        final bool delete;
        if (from.isEmpty || !File(from).isAbsolute) {
          delete = await _untouchedFor(entity, _staleAge);
        } else {
          delete = from == container.path || !await File(from).exists();
        }
        if (!delete) {
          // After the staleness check, which counts these files as touches.
          await _sweepStalePartials(entity);
          continue;
        }
        // The copy first and the directory (its `source`) last: a copy
        // Windows will not delete (a loaded recognizer holds it) keeps its
        // `source`, so the next load tries again.
        try {
          await File('${entity.path}/$sttContainerGraphType.tflite').delete();
        } on PathNotFoundException {
          // A copy that was never renamed into place.
        }
        await entity.delete(recursive: true);
      } on FileSystemException {
        // In use (Windows), or deleted by another load.
      }
    }
  } on FileSystemException {
    // The listing failed (another load swept at the same time): the copy
    // below is made or reused all the same.
  }
}

/// Whether nothing in [dir] has been modified for [age]: the newest of its
/// files, or the directory itself when it holds none.
Future<bool> _untouchedFor(Directory dir, Duration age) async {
  var newest = (await dir.stat()).modified;
  var files = 0;
  await for (final entity in dir.list()) {
    final modified = (await entity.stat()).modified;
    if (files++ == 0 || modified.isAfter(newest)) newest = modified;
  }
  return DateTime.now().difference(newest) > age;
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

/// How long a `.partial` file, or a directory without a `source`, must be
/// untouched before a load deletes it: younger ones may belong to a writer
/// in another process that is still at work.
const Duration _staleAge = Duration(hours: 1);

Future<void> _sweepStalePartials(Directory dir) async {
  final now = DateTime.now();
  try {
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.endsWith('.partial')) continue;
      try {
        final age = now.difference(await entity.lastModified());
        if (age > _staleAge) await entity.delete();
      } on FileSystemException {
        // Gone already (another load swept it), or not ours to delete.
      }
    }
  } on FileSystemException {
    // The directory went away under another load's sweep.
  }
}
