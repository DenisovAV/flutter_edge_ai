part of '../model_specs.dart';

/// One file of a custom model. Recorded as `custom.<model name>/<name>`
/// ([customRecordPrefix]): its own name inside a directory of its model, as
/// a directory model's members are, so formats that name their siblings
/// (ONNX external data, split GGUF shards, a tokenizer beside its model)
/// find them by the names given; the `custom.` prefix keeps the records
/// apart from every other role's (custom names hold no `__`, which every
/// directory model's id does).
final class CustomModelFile extends ModelFile {
  /// [name] defaults to the source's file name; it is one portable file
  /// name segment, as given (a recorded name, with its prefix, is refused).
  /// [expectedSize] is checked by the install when given; a spec read back
  /// from what is installed carries none.
  CustomModelFile({
    required ModelSource source,
    required String modelName,
    String? name,
    this.expectedSize,
  }) : _source = source,
       name = name ?? _nameOf(source),
       _modelName = modelName {
    // A leaf name: one with a path in it would leave the model's directory
    //.
    FileNameUtils.validatePortableFileNameSegment(
      this.name,
      parameterName: 'name',
    );
    _checkSegmentLength(this.name, 'name');
  }

  /// The source's file name; [ArgumentError] for a URL that names none.
  static String _nameOf(ModelSource source) {
    try {
      return InferenceModelFile._extractFilenameFromSource(source);
    } on StateError {
      throw ArgumentError.value(
        source,
        'source',
        'names no file: give the file a name',
      );
    }
  }

  final ModelSource _source;
  final String _modelName;

  /// The file's own name, as the app gave it.
  final String name;

  /// The size the file must have, in bytes, or null.
  final int? expectedSize;

  @override
  ModelSource get source => _source;

  @override
  String get filename => '${customRecordPrefix(_modelName)}$name';

  /// The plain [name], as a TTS bundle file's: each file is answered for by
  /// it (`getModelFilePaths`).
  @override
  String get prefsKey => name;

  @override
  bool get isRequired => true;

  /// Any non-empty file: a custom model's files are the app's to judge
  /// ([expectedSize] checks them exactly).
  @override
  int? get minimumSizeBytes => 1;

  @override
  bool operator ==(Object other) =>
      other is CustomModelFile &&
      other._source == _source &&
      other._modelName == _modelName &&
      other.name == name &&
      other.expectedSize == expectedSize;

  @override
  int get hashCode => Object.hash(_source, _modelName, name, expectedSize);
}

/// A custom model (design 12.2): files core installs and keeps for the app,
/// which no engine of core reads. Keyed by [name].
final class CustomModelSpec extends ModelSpec {
  /// [name] is a portable file name segment without `__`; [files] are at
  /// least one, with distinct names, all of [name].
  CustomModelSpec({required String name, required List<CustomModelFile> files})
    : _name = name,
      _files = List.unmodifiable(files) {
    checkCustomModelName(name);
    if (_files.isEmpty) {
      throw ArgumentError.value(files, 'files', 'names no file');
    }
    // Case-blind: on a case-insensitive file system (macOS, Windows) two
    // names that differ only in case are one file.
    final names = <String>{};
    for (final file in _files) {
      if (file._modelName != name) {
        throw ArgumentError.value(file.name, 'files', 'is not of $name');
      }
      if (!names.add(file.name.toLowerCase())) {
        throw ArgumentError.value(
          file.name,
          'files',
          'names a file twice (names that differ only in case are one file '
              'on macOS and Windows)',
        );
      }
    }
  }

  final String _name;
  final List<CustomModelFile> _files;

  @override
  ModelManagementType get type => ModelManagementType.custom;

  @override
  String get name => _name;

  /// A custom model has no slot: an install never replaces another name's.
  @override
  ModelReplacePolicy get replacePolicy => ModelReplacePolicy.keep;

  @override
  List<CustomModelFile> get files => _files;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! CustomModelSpec || other._files.length != _files.length) {
      return false;
    }
    for (var i = 0; i < _files.length; i++) {
      if (other._files[i] != _files[i]) return false;
    }
    return other._name == _name;
  }

  @override
  int get hashCode => Object.hash(_name, Object.hashAll(_files));
}

/// How the files of the custom model [modelName] are recorded: under
/// `custom.<modelName>/`, a directory of their own in an installation.
String customRecordPrefix(String modelName) => 'custom.$modelName/';

/// The file's own name in the recorded [path] of the custom model
/// [modelName]: [path] without [customRecordPrefix].
String customFileNameOf(String path, String modelName) {
  final prefix = customRecordPrefix(modelName);
  if (!path.startsWith(prefix)) {
    throw FormatException('$path is not a file of the custom model $modelName');
  }
  return path.substring(prefix.length);
}

/// Throws [ArgumentError] unless [name] can key a custom model: a portable
/// file name segment without `__`, which separates it from its files'
/// names.
void checkCustomModelName(String name) {
  FileNameUtils.validatePortableFileNameSegment(name, parameterName: 'name');
  // Its directory is `custom.<name>`, one path segment.
  _checkSegmentLength('custom.$name', 'name');
  if (name.contains('__')) {
    throw ArgumentError.value(name, 'name', 'must not contain "__"');
  }
}

/// Throws [ArgumentError] for a path segment longer than the 255 bytes file
/// systems take for one name.
void _checkSegmentLength(String segment, String argument) {
  if (utf8.encode(segment).length > 255) {
    throw ArgumentError.value(
      segment,
      argument,
      'is longer than the 255 bytes one file name may have',
    );
  }
}
