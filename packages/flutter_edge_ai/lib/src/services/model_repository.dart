import 'package:flutter_edge_ai/src/domain/model_source.dart';

/// Abstraction for model metadata persistence
/// Stores information about installed models (NOT the model files themselves)
///
/// Platform implementations:
/// - SharedPreferencesModelRepository: uses SharedPreferences
/// - SQLiteModelRepository: uses SQLite database
/// - InMemoryModelRepository: for testing
abstract interface class ModelRepository {
  /// Saves model metadata after successful installation
  ///
  /// Stores:
  /// - Model source (where it came from)
  /// - Installation timestamp
  /// - File paths
  /// - Model type (inference/embedding)
  Future<void> saveModel(ModelInfo info);

  /// Loads model metadata by ID
  ///
  /// Returns null if model not found
  Future<ModelInfo?> loadModel(String id);

  /// Deletes model metadata
  ///
  /// Note: This only deletes metadata, not the actual model files
  /// Use FileSystemService to delete actual files
  Future<void> deleteModel(String id);

  /// Lists all installed models
  Future<List<ModelInfo>> listInstalled();

  /// Whether a model of this release is installed under [id]: a foreign
  /// record ([isUnknownRecord]) is not one, since this release can neither
  /// activate nor load it.
  Future<bool> isInstalled(String id);

  /// The file names that foreign records (see [ModelInfo.isForeignRecord])
  /// refer to, each once: the record's id and every string it holds, in any
  /// field, as written (a relative path keeps its directory; an absolute one
  /// stays absolute). Such a record was written by a later release; it
  /// is kept as it is, and cleanup must not delete its files. A name that is
  /// not a file (a date, a host) is harmless here: a false positive only keeps
  /// more files.
  Future<List<String>> listUnknownRecordFileNames();

  /// The file names foreign records own, each once: each record's id, for a
  /// `file` source its `source.path`, for a `bundled` source its
  /// `resourceName` where bundled resources are copied into storage
  /// (Android; the iOS bundle is read in place), and for a source
  /// type this release does not know every string in that source but its
  /// type, as written. Only these stop an
  /// install of the same name; a name a record merely mentions
  /// ([listUnknownRecordFileNames]), such as the model a decision was fitted
  /// on, stays its owner's to remove and install again.
  Future<List<String>> listUnknownRecordOwnedFileNames();

  /// Whether the record stored under [id] is foreign
  /// ([ModelInfo.isForeignRecord]): installed by a later release, which this
  /// release must neither replace nor remove.
  Future<bool> isUnknownRecord(String id);
}

/// Thrown by [ModelInfo.fromJson] for a record naming a model type or a source
/// type this release does not know, or keeping a `location` that is not
/// text. Whether it is a later release's record or
/// a corrupt one is decided by [ModelInfo.isForeignRecord].
final class UnknownModelRecordException implements Exception {
  const UnknownModelRecordException(this.reason);

  /// What this release does not know, such as `type ModelType.imageGen`.
  final String reason;

  @override
  String toString() => 'UnknownModelRecordException: $reason';
}

/// Model metadata stored in repository
class ModelInfo {
  final String id;
  final ModelSource source;
  final DateTime installedAt;
  final int sizeBytes;
  final ModelType type;
  final bool hasLoraWeights;

  /// Where the file is under the install storage v2 root, for a file of an
  /// installed manifest; null for a 2.8 record. Not stored with the record.
  final String? v2Path;

  /// Where a web install stored the file's bytes (`WebLocation`'s text),
  /// stored as `location`; null for a record written without one (2.8's, a
  /// native one, a `fromFile` one). 2.8 reads known keys only and ignores
  /// it.
  final String? webLocation;

  const ModelInfo({
    required this.id,
    required this.source,
    required this.installedAt,
    required this.sizeBytes,
    required this.type,
    required this.hasLoraWeights,
    this.v2Path,
    this.webLocation,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'source': _sourceToJson(source),
    'installedAt': installedAt.toIso8601String(),
    'sizeBytes': sizeBytes,
    'type': type.toString(),
    'hasLoraWeights': hasLoraWeights,
    'location': ?webLocation,
  };

  /// Throws [FormatException] when [json] does not have the shape every
  /// record shares ([_hasRecordShape]), whatever its type; then
  /// [UnknownModelRecordException] when `type` names no [ModelType] of this
  /// release, or `source.type` names no source type of this release.
  factory ModelInfo.fromJson(Map<String, dynamic> json) {
    if (!_hasRecordShape(json)) {
      throw const FormatException('malformed model record');
    }
    final typeName = json['type'] as String;
    final type = ModelType.values
        .where((e) => e.toString() == typeName)
        .firstOrNull;
    if (type == null) throw UnknownModelRecordException('type $typeName');
    final sourceType = _sourceTypeOf(json);
    if (sourceType != null && !_knownSourceTypes.contains(sourceType)) {
      throw UnknownModelRecordException('source type $sourceType');
    }
    final location = json['location'];
    if (location != null && location is! String) {
      throw const UnknownModelRecordException('a location that is not text');
    }
    return ModelInfo(
      id: json['id'] as String,
      source: _sourceFromJson(json['source'] as Map<String, dynamic>),
      installedAt: DateTime.parse(json['installedAt'] as String),
      sizeBytes: json['sizeBytes'] as int,
      type: type,
      hasLoraWeights: json['hasLoraWeights'] as bool,
      webLocation: location as String?,
    );
  }

  /// Whether [json], stored under [id], is a later release's record, which
  /// this release keeps as it is: a record of the shared shape
  /// ([_hasRecordShape]) whose `id` is [id] (the record names itself) and
  /// whose `type` or `source.type` this release does not know, or whose
  /// `location` is not text. Anything else that fails [ModelInfo.fromJson]
  /// is corrupt.
  static bool isForeignRecord(Map<String, dynamic> json, String id) {
    if (!_hasRecordShape(json) || json['id'] != id) return false;
    final typeName = json['type'] as String;
    if (!ModelType.values.any((e) => e.toString() == typeName)) return true;
    // `location` is text in every release that writes it (B124): another
    // kind of value is a later release's.
    final location = json['location'];
    if (location != null && location is! String) return true;
    final sourceType = _sourceTypeOf(json);
    return sourceType != null && !_knownSourceTypes.contains(sourceType);
  }

  /// The shape every record shares, whatever its type: string `id` and
  /// `type`, an ISO 8601 `installedAt`, int `sizeBytes`, bool
  /// `hasLoraWeights`, and a `source` object with a string `type` and, for a
  /// source type this release knows, its string field. Checked before the
  /// type is read, so a malformed record is corrupt, never foreign.
  ///
  /// `location` is a reserved key, not part of the shape: text where a web
  /// install wrote it (B124), absent elsewhere. A record whose `location` is
  /// anything else is a later release's ([isForeignRecord]), kept as it is.
  static bool _hasRecordShape(Map<String, dynamic> json) {
    final installedAt = json['installedAt'];
    final source = json['source'];
    if (json['id'] is! String ||
        json['type'] is! String ||
        json['sizeBytes'] is! int ||
        json['hasLoraWeights'] is! bool ||
        installedAt is! String ||
        DateTime.tryParse(installedAt) == null ||
        source is! Map<String, dynamic>) {
      return false;
    }
    final sourceType = source['type'];
    if (sourceType is! String) return false;
    final field = _sourceFields[sourceType];
    return field == null || source[field] is String;
  }

  /// The source types [_sourceFromJson] reads, each with its string field.
  static const _sourceFields = {
    'network': 'url',
    'asset': 'path',
    'bundled': 'resourceName',
    'file': 'path',
  };

  /// The source types [_sourceFromJson] reads.
  static final _knownSourceTypes = _sourceFields.keys.toSet();

  /// Whether [type] is a `source.type` this release reads.
  static bool isKnownSourceType(String type) =>
      _knownSourceTypes.contains(type);

  /// `source.type` when it is a string, else null.
  static String? _sourceTypeOf(Map<String, dynamic> json) {
    final source = json['source'];
    if (source is! Map) return null;
    final type = source['type'];
    return type is String ? type : null;
  }

  static Map<String, dynamic> _sourceToJson(ModelSource source) =>
      recordSourceToJson(source);

  static ModelSource _sourceFromJson(Map<String, dynamic> json) =>
      recordSourceFromJson(json);
}

/// [source] in the form a 2.8 install record stores it, which a v2
/// installation manifest stores too: `{"type": "network", "url": …}`. An auth
/// token is not stored.
Map<String, dynamic> recordSourceToJson(ModelSource source) => switch (source) {
  NetworkSource(:final url) => {'type': 'network', 'url': url},
  AssetSource(:final path) => {'type': 'asset', 'path': path},
  BundledSource(:final resourceName) => {
    'type': 'bundled',
    'resourceName': resourceName,
  },
  FileSource(:final path) => {'type': 'file', 'path': path},
};

/// The source [recordSourceToJson] wrote as [json].
ModelSource recordSourceFromJson(Map<String, dynamic> json) {
  final type = json['type'] as String;
  return switch (type) {
    'network' => ModelSource.network(json['url'] as String),
    'asset' => ModelSource.asset(json['path'] as String),
    'bundled' => ModelSource.bundled(json['resourceName'] as String),
    'file' => ModelSource.file(json['path'] as String),
    _ => throw ArgumentError('Unknown source type: $type'),
  };
}

/// Type of model
enum ModelType { inference, embedding, stt, tts, decision, custom, imageGen }
