part of '../model_specs.dart';

/// One file of a decision model.
final class DecisionModelFile extends ModelFile {
  /// [filename] defaults to the source's file name. [expectedSize] is
  /// checked by the install when given.
  DecisionModelFile({
    required ModelSource source,
    String? filename,
    this.role = ModelFileRole.model,
    this.expectedSize,
  }) : _source = source,
       _filename =
           filename ?? InferenceModelFile._extractFilenameFromSource(source);

  final ModelSource _source;
  final String _filename;

  /// What the file is to its model: [ModelFileRole.model] today.
  final ModelFileRole role;

  /// The size the file must have, in bytes, or null.
  final int? expectedSize;

  @override
  ModelSource get source => _source;

  @override
  String get filename => _filename;

  @override
  String get prefsKey => PreferencesKeys.decisionModelFile;

  @override
  bool get isRequired => true;

  /// Any non-empty file, as an inference file: a decision model may be well
  /// under the 1 MB default for its extension, and its size is checked by
  /// `expectedSize` where one is given.
  @override
  int? get minimumSizeBytes => 1;

  @override
  bool operator ==(Object other) =>
      other is DecisionModelFile &&
      other._source == _source &&
      other._filename == _filename &&
      other.role == role &&
      other.expectedSize == expectedSize;

  @override
  int get hashCode => Object.hash(_source, _filename, role, expectedSize);
}

/// A decision model: a file a `DecisionModelProvider` turns
/// into a `DecisionModel`, which answers a question over options
/// (`DecisionModel.createDecider`). One file today.
final class DecisionModelSpec extends ModelSpec {
  DecisionModelSpec({
    required String name,
    required List<DecisionModelFile> files,
    this.variantId,
    this.catalogName,
    ModelReplacePolicy replacePolicy = ModelReplacePolicy.keep,
  }) : _name = name,
       _files = List.unmodifiable(files),
       _replacePolicy = replacePolicy {
    // One file today (design 12.1): the identity, the active model and its
    // load read one.
    if (_files.length != 1) {
      throw ArgumentError.value(
        files.length,
        'files',
        'a decision model is one file in this release',
      );
    }
    final role = _files.single.role;
    checkModelFileRole(role, 'files');
    if (role != ModelFileRole.model) {
      throw ArgumentError.value(
        role.name,
        'files',
        'a decision model\'s one file is its model',
      );
    }
  }

  final String _name;
  final List<DecisionModelFile> _files;
  final ModelReplacePolicy _replacePolicy;

  /// The catalog variant it was installed from (`DecisionVariant.id`), or
  /// null.
  final String? variantId;

  /// The catalog it was installed from, or null.
  final String? catalogName;

  @override
  ModelManagementType get type => ModelManagementType.decision;

  @override
  String get name => _name;

  @override
  ModelReplacePolicy get replacePolicy => _replacePolicy;

  @override
  List<DecisionModelFile> get files => _files;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! DecisionModelSpec) return false;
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
