part of '../model_specs.dart';

/// One file of an image generation model (design 12.3).
final class ImageGenModelFile extends ModelFile {
  /// [filename] defaults to the source's file name. [role] says what the
  /// file is to its model (a checkpoint, a VAE, …), in the provider's terms;
  /// null leaves it to the provider, which reads it from the file. [sha256]
  /// (lowercase hex) and [expectedSize] are checked by the install when
  /// given.
  ImageGenModelFile({
    required ModelSource source,
    String? filename,
    this.role,
    this.sha256,
    this.expectedSize,
  }) : _source = source,
       _filename =
           filename ?? InferenceModelFile._extractFilenameFromSource(source) {
    // `auto` is how an installation records a role left to the provider.
    if (role case final r? when r.name.trim().isEmpty || r.name == 'auto') {
      throw ArgumentError.value(
        r.name,
        'role',
        'must name a role: empty and "auto" (a role the provider detects, '
            'which null asks for) are not',
      );
    }
  }

  final ModelSource _source;
  final String _filename;

  /// What the file is to its model, or null: the provider detects it.
  final ModelFileRole? role;

  /// The SHA-256 the file must have (lowercase hex), or null.
  final String? sha256;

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
      other.sha256 == sha256 &&
      other.expectedSize == expectedSize;

  @override
  int get hashCode =>
      Object.hash(_source, _filename, role, sha256, expectedSize);
}

/// An image generation model (design 12.3): its files, which an
/// `ImageGeneratorProvider` turns into an `ImageGenerator`.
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
