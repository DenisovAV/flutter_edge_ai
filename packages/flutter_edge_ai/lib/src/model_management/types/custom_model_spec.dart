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
  /// [expectedSize] is checked by the install when given.
  CustomModelFile({
    required ModelSource source,
    required String modelName,
    String? name,
    this.expectedSize,
  }) : _source = source,
       name = name ?? InferenceModelFile._extractFilenameFromSource(source),
       _modelName = modelName {
    // A leaf name: one with a path in it would leave the model's directory
    // (codex on PR 9).
    FileNameUtils.validatePortableFileNameSegment(
      this.name,
      parameterName: 'name',
    );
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
  CustomModelSpec({
    required String name,
    required List<CustomModelFile> files,
    ModelReplacePolicy replacePolicy = ModelReplacePolicy.keep,
  }) : _name = name,
       _files = List.unmodifiable(files),
       _replacePolicy = replacePolicy {
    checkCustomModelName(name);
    if (_files.isEmpty) {
      throw ArgumentError.value(files, 'files', 'names no file');
    }
    final names = <String>{};
    for (final file in _files) {
      if (file._modelName != name) {
        throw ArgumentError.value(file.name, 'files', 'is not of $name');
      }
      if (!names.add(file.name)) {
        throw ArgumentError.value(file.name, 'files', 'names a file twice');
      }
    }
  }

  final String _name;
  final List<CustomModelFile> _files;
  final ModelReplacePolicy _replacePolicy;

  @override
  ModelManagementType get type => ModelManagementType.custom;

  @override
  String get name => _name;

  @override
  ModelReplacePolicy get replacePolicy => _replacePolicy;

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
    return other._name == _name && other._replacePolicy == _replacePolicy;
  }

  @override
  int get hashCode =>
      Object.hash(_name, Object.hashAll(_files), _replacePolicy);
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
  if (name.contains('__')) {
    throw ArgumentError.value(name, 'name', 'must not contain "__"');
  }
}
