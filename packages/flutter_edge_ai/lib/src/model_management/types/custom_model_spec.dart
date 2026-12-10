part of '../model_specs.dart';

/// One file of a custom model (design 12.2). Installed as
/// `<model name>__<name>`, as a TTS bundle file is named by its type, so the
/// files of a name are found by that prefix wherever they are recorded.
final class CustomModelFile extends ModelFile {
  /// [name] defaults to the source's file name (a name already carrying
  /// [modelName]'s prefix is taken as the plain one). [sha256] (lowercase
  /// hex) and [expectedSize] are checked by the install when given.
  CustomModelFile({
    required ModelSource source,
    required String modelName,
    String? name,
    this.sha256,
    this.expectedSize,
  }) : _source = source,
       name = _plainName(
         name ?? InferenceModelFile._extractFilenameFromSource(source),
         modelName,
       ),
       _modelName = modelName {
    // A leaf name: one with a path in it would leave the model's directory
    // (codex on PR 9).
    FileNameUtils.validatePortableFileNameSegment(
      this.name,
      parameterName: 'name',
    );
  }

  static String _plainName(String name, String modelName) {
    final prefix = '${modelName}__';
    return name.startsWith(prefix) ? name.substring(prefix.length) : name;
  }

  final ModelSource _source;
  final String _modelName;

  /// The file's own name, as the app gave it.
  final String name;

  /// The SHA-256 the file must have (lowercase hex), or null.
  final String? sha256;

  /// The size the file must have, in bytes, or null.
  final int? expectedSize;

  @override
  ModelSource get source => _source;

  @override
  String get filename => FileNameUtils.namespaced(_modelName, name);

  /// The plain [name], as a TTS bundle file's: each file is answered for by
  /// it (`getModelFilePaths`).
  @override
  String get prefsKey => name;

  @override
  bool get isRequired => true;

  /// Any non-empty file: a custom model's files are the app's to judge
  /// ([expectedSize] and [sha256] check them exactly).
  @override
  int? get minimumSizeBytes => 1;

  @override
  bool operator ==(Object other) =>
      other is CustomModelFile &&
      other._source == _source &&
      other._modelName == _modelName &&
      other.name == name &&
      other.sha256 == sha256 &&
      other.expectedSize == expectedSize;

  @override
  int get hashCode =>
      Object.hash(_source, _modelName, name, sha256, expectedSize);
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

/// Throws [ArgumentError] unless [name] can key a custom model: a portable
/// file name segment without `__`, which separates it from its files'
/// names.
void checkCustomModelName(String name) {
  FileNameUtils.validatePortableFileNameSegment(name, parameterName: 'name');
  if (name.contains('__')) {
    throw ArgumentError.value(name, 'name', 'must not contain "__"');
  }
}
