part of '../model_specs.dart';

/// One file of an image generation model.
final class ImageGenModelFile extends ModelFile {
  /// [filename] defaults to the source's file name. [role] says what the
  /// file is to its model (a checkpoint, a VAE, …), in the provider's terms;
  /// null leaves it to the provider, which reads it from the file.
  /// [expectedSize] is checked by the install when given.
  ImageGenModelFile({
    required ModelSource source,
    String? filename,
    this.role,
    this.expectedSize,
  }) : _source = source,
       _filename =
           filename ?? InferenceModelFile._extractFilenameFromSource(source) {
    // `auto` is how an installation records a role left to the provider.
    if (role case final r?) checkModelFileRole(r, 'role');
  }

  final ModelSource _source;
  final String _filename;

  /// What the file is to its model, or null: the provider detects it.
  final ModelFileRole? role;

  /// The size the file must have, in bytes, or null.
  final int? expectedSize;

  @override
  ModelSource get source => _source;

  @override
  String get filename => _filename;

  /// The file's own name, as a TTS bundle file's: a model has several
  /// files, each answered for by name (`getModelFilePaths`).
  @override
  String get prefsKey => _filename;

  @override
  bool get isRequired => true;

  @override
  bool operator ==(Object other) =>
      other is ImageGenModelFile &&
      other._source == _source &&
      other._filename == _filename &&
      other.role == role &&
      other.expectedSize == expectedSize;

  @override
  int get hashCode => Object.hash(_source, _filename, role, expectedSize);
}

/// An image generation model: its files, which an `ImageGeneratorProvider`
/// turns into an `ImageGenerator`. The first file is its main file: an
/// install whose first file has the active generator's name replaces it
/// (new first), as an embedder with the same model file does; the others
/// are companions (a VAE, a text encoder).
final class ImageGenModelSpec extends ModelSpec {
  /// [files]: at least one, with distinct file names, in the order the
  /// provider gets them.
  ImageGenModelSpec({
    required String name,
    required List<ImageGenModelFile> files,
    this.variantId,
    this.catalogName,
    ModelReplacePolicy replacePolicy = ModelReplacePolicy.keep,
  }) : _name = name,
       _files = List.unmodifiable(files),
       _replacePolicy = replacePolicy {
    if (_files.isEmpty) {
      throw ArgumentError.value(files, 'files', 'names no file');
    }
    final names = <String>{};
    for (final file in _files) {
      if (!names.add(file.filename)) {
        throw ArgumentError.value(file.filename, 'files', 'names a file twice');
      }
    }
  }

  final String _name;
  final List<ImageGenModelFile> _files;
  final ModelReplacePolicy _replacePolicy;

  /// The catalog variant it was installed from (`ImageGenVariant.id`), or
  /// null.
  final String? variantId;

  /// The catalog it was installed from, or null.
  final String? catalogName;

  @override
  ModelManagementType get type => ModelManagementType.imageGen;

  @override
  String get name => _name;

  @override
  ModelReplacePolicy get replacePolicy => _replacePolicy;

  @override
  List<ImageGenModelFile> get files => _files;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! ImageGenModelSpec) return false;
    if (other._files.length != _files.length) return false;
    for (var i = 0; i < _files.length; i++) {
      if (other._files[i] != _files[i]) return false;
    }
    return other._name == _name &&
        other.variantId == variantId &&
        other.catalogName == catalogName &&
        other._replacePolicy == _replacePolicy;
  }

  @override
  int get hashCode => Object.hash(
    _name,
    Object.hashAll(_files),
    variantId,
    catalogName,
    _replacePolicy,
  );
}
