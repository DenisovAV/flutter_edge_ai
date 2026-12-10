/// What a spec installs as under install storage v2 (design 4.3, 4.4, 22).
///
/// Pure: no storage, no file system. In PR 2 an installation is one of the
/// four old roles with every file from a native network or asset source
/// (D2); any other source is refused by name.
library;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model.dart' show ModelFileType, ModelType;
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/types/model_file_role.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/utils/file_names.dart'
    show isSelfContainedEmbeddingFilename;
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    show recordSourceFromJson, recordSourceToJson;

/// The manifest role of an imageGen file whose role the provider detects.
const String imageGenAutoRole = 'auto';

/// One file of an installation: its install path (also its 2.8 record id),
/// role in the installation, whether it is required, and its source.
final class DraftFile {
  const DraftFile({
    required this.path,
    required this.role,
    required this.required,
    required this.source,
  });

  final String path;

  /// `model`, `tokenizer`, `lora`, `member` or `bundle`.
  final String role;
  final bool required;
  final ModelSource source;
}

/// What one spec installs as: its `idv1` id, role, display name, role-typed
/// identity and files, in the spec's file order.
final class InstallationDraft {
  InstallationDraft._({
    required this.installationId,
    required this.role,
    required this.displayName,
    required this.identity,
    required this.files,
    this.catalog,
  });

  /// This draft installed from a catalog: [catalog] (its `catalogName` and
  /// variant id) is the pin its manifest records (design 13). Not part of
  /// the id: a catalog install and an app's install of the same files from
  /// the same sources are one installation.
  InstallationDraft fromCatalog(({String name, String variant}) catalog) =>
      InstallationDraft._(
        installationId: installationId,
        role: role,
        displayName: displayName,
        identity: identity,
        files: files,
        catalog: catalog,
      );

  /// The draft of [spec]. Throws [UnsupportedError] for a spec install
  /// storage v2 does not hold in this release (it stays on the 2.8 path): a
  /// file from neither the network nor an asset (a `fromFile` or bundled
  /// one, or a built-in OS model's carrier), or any spec on the web; and
  /// [ArgumentError] for a spec no install can hold (two files at one path).
  factory InstallationDraft.of(ModelSpec spec) {
    if (kIsWeb) throw UnsupportedError('${spec.name}: not on the web');
    if (spec is InferenceModelSpec && spec.fileType == ModelFileType.builtIn) {
      throw UnsupportedError('${spec.name} reads no installed file');
    }
    for (final file in spec.files) {
      if (file.source is! NetworkSource && file.source is! AssetSource) {
        throw UnsupportedError(
          '${file.filename}: its source (${file.source.runtimeType}) is not '
          'installed by install storage v2 in this release',
        );
      }
    }
    final role = installationRoleOf(spec);
    final files = _filesOf(spec);
    final (:family, :fileType, :identity) = _identityOf(spec);
    return InstallationDraft._(
      installationId: installationIdV1(
        role: role,
        family: family,
        fileType: fileType,
        files: [
          for (final f in files)
            IdentityFile(
              f.path,
              canonicalSource(f.source),
              // The roles change how the files are read (PR 11).
              role: spec is ImageGenModelSpec ? f.role : null,
            ),
        ],
      ),
      role: role,
      displayName: spec.name,
      identity: identity,
      files: files,
    );
  }

  /// The draft of a built-in OS model's installation (design 11): no file
  /// (`files: []`), and `identity.fileless {kind: builtIn, carrier}` with
  /// its spec's file name as the carrier (what its active identity keeps),
  /// which names no file. Throws [ArgumentError] for any other spec.
  factory InstallationDraft.fileless(ModelSpec spec) {
    if (spec is! InferenceModelSpec || spec.fileType != ModelFileType.builtIn) {
      throw ArgumentError.value(spec.name, 'spec', 'is not a built-in model');
    }
    final fileless = FilelessIdentity(
      kind: 'builtIn',
      carrier: filelessCarrier(spec),
    );
    return InstallationDraft._(
      installationId: installationIdV1(
        role: 'inference',
        family: spec.modelType.name,
        fileType: spec.fileType.name,
        files: const [],
        fileless: fileless,
      ),
      role: 'inference',
      displayName: spec.name,
      identity: {
        'family': spec.modelType.name,
        'fileType': spec.fileType.name,
        'fileless': fileless.toJson(),
      },
      files: const [],
    );
  }

  final String installationId;
  final String role;
  final String displayName;
  final Map<String, Object?> identity;
  final List<DraftFile> files;

  /// The catalog pin of a `fromCatalog` install, else null.
  final ({String name, String variant})? catalog;

  /// The manifest of this installation once every file is written, each of
  /// the size [sizes] gives for its path; [rev] is 1 for the first write and
  /// one more than the stored manifest's for every later one.
  InstallationManifest manifest({
    required Map<String, int> sizes,
    required DateTime installedAt,
    int rev = 1,
    ({String name, String variant})? keptCatalog,
  }) => InstallationManifest(
    catalog: catalog ?? keptCatalog,
    installationId: installationId,
    role: role,
    displayName: displayName,
    state: InstallationState.installed,
    rev: rev,
    identity: identity,
    installedAt: installedAt,
    files: [
      for (final f in files)
        ManifestFile(
          path: f.path,
          role: f.role,
          required: f.required,
          source: recordSourceToJson(f.source),
          // The id's 16 hex digits: its directory is their first 8.
          artifact:
              'v2:${installationId.substring(installationId.indexOf(':') + 1)}/'
              '${f.path}',
          sizeBytes: sizes[f.path]!,
        ),
    ],
  );
}

/// The carrier of a built-in OS model's [spec]: the file name it carries,
/// which names no file.
String filelessCarrier(InferenceModelSpec spec) => spec.files.first.filename;

/// The carrier of [manifest] when it is a built-in OS model's installation
/// (`identity.fileless {kind: builtIn, carrier}`), else null.
String? filelessCarrierOf(InstallationManifest manifest) =>
    filelessCarrierIn(manifest.identity);

/// The carrier of a built-in OS model's installation in [identity] (a
/// manifest's, or a stored value's this release cannot read):
/// `fileless {kind: builtIn, carrier}`, else null.
String? filelessCarrierIn(Object? identity) => switch (identity) {
  {'fileless': {'kind': 'builtIn', 'carrier': final String carrier}} => carrier,
  _ => null,
};

/// A file [specOfManifest] needs is not among the manifest's files: one
/// `uninstallModel` of a file trimmed it. Installing it again repairs it.
final class ManifestFileMissing extends StateError {
  ManifestFileMissing(super.message);
}

/// The spec [manifest]'s installation was installed from, rebuilt from its
/// identity and its files' sources (design 4.4: the identity rebuilds the
/// spec for activation): what an activation by id makes active. Throws
/// [ManifestFileMissing] when a file it needs is not listed, and
/// [StateError] with the reason when the spec rebuilt is not this
/// installation (its id differs) or the manifest is of a shape this release
/// does not rebuild: never another model is made active in its place.
ModelSpec specOfManifest(InstallationManifest manifest) {
  Never unreadable(String why) => throw StateError(
    '${manifest.displayName} (installation ${manifest.installationId}) '
    'cannot be activated by its id: $why.',
  );
  try {
    return _specOfManifest(manifest, unreadable);
  } on StateError {
    rethrow;
  } on TypeError catch (e) {
    unreadable('$e');
  } on ArgumentError catch (e) {
    unreadable('$e');
  } on UnsupportedError catch (e) {
    unreadable('$e');
  } on FormatException catch (e) {
    unreadable('$e');
  }
}

ModelSpec _specOfManifest(
  InstallationManifest manifest,
  Never Function(String why) unreadable,
) {
  final identity = manifest.identity ?? const <String, Object?>{};
  final sources = manifestSources(manifest);
  ModelSource sourceOf(Object? path) => path is String
      ? sources[path] ??
            (throw ManifestFileMissing(
              '${manifest.displayName} (installation '
              '${manifest.installationId}) lists no file $path, which it '
              'needs: install it again',
            ))
      : unreadable('its identity names no file ($path)');
  T byName<T extends Enum>(List<T> values, Object? name) =>
      values.where((v) => v.name == name).firstOrNull ??
      unreadable('its family or file type $name is not known here');

  final ModelSpec spec;
  switch (manifest.role) {
    case 'inference':
      final modelType = byName(ModelType.values, identity['family']);
      final fileType = byName(ModelFileType.values, identity['fileType']);
      if (identity['fileless'] case {'carrier': final String carrier}) {
        spec = InferenceModelSpec(
          name: manifest.displayName,
          modelSource: ModelSource.bundled(carrier),
          modelType: modelType,
          fileType: fileType,
        );
      } else if (identity['directory'] case final String directory) {
        if (manifest.files.isEmpty) unreadable('it lists no file');
        String bare(String path) => path.substring(directory.length + 1);
        final primary = bare(manifest.files.first.path);
        final bundle = [
          for (final f in manifest.files)
            DirectoryBundleFile.member(
              modelId: directory,
              bareName: bare(f.path),
              primaryName: primary,
              source: sourceOf(f.path),
            ),
        ];
        spec = InferenceModelSpec(
          name: directory,
          modelSource: bundle.first.source,
          modelType: modelType,
          fileType: fileType,
          directoryFiles: bundle,
        );
      } else {
        final model = identity['model'];
        final modelSource = sourceOf(model);
        final lora = identity['lora'];
        spec = InferenceModelSpec(
          name: manifest.displayName,
          modelSource: modelSource,
          loraSource: lora == null ? null : sourceOf(lora),
          modelType: modelType,
          fileType: fileType,
          // Only a name the source would not give (`fromNetwork(filename:)`).
          filename: InferenceModelFile.fromSource(modelSource).filename == model
              ? null
              : model as String,
        );
      }
    case 'embedding':
      final model = identity['model'];
      final tokenizer = identity['tokenizer'];
      final modelFilename = identity['explicitModel'] == true
          ? model as String
          : null;
      if (tokenizer == null &&
          !isSelfContainedEmbeddingFilename(model as String? ?? '')) {
        spec = embeddingSpecWithoutTokenizerFile(
          name: manifest.displayName,
          modelSource: sourceOf(model),
          modelFilename: modelFilename,
        );
      } else {
        spec = EmbeddingModelSpec(
          name: manifest.displayName,
          modelSource: sourceOf(model),
          tokenizerSource: tokenizer == null ? null : sourceOf(tokenizer),
          modelFilename: modelFilename,
          tokenizerFilename: identity['explicitTokenizer'] == true
              ? tokenizer as String
              : null,
        );
      }
    case 'stt':
      spec = SttModelSpec(
        name: manifest.displayName,
        modelSource: sourceOf(identity['model']),
        tokenizerSource: sourceOf(identity['tokenizer']),
        sttModelType: byName(SttModelType.values, identity['family']),
      );
    case 'tts':
      final name = identity['name'];
      final type = byName(TtsModelType.values, identity['family']);
      // Its identity names no file: a voice with fewer files than its type
      // needs lost one.
      if (manifest.files.length < type.manifest.length) {
        throw ManifestFileMissing(
          '${manifest.displayName} (installation ${manifest.installationId}) '
          'lists ${manifest.files.length} of the ${type.manifest.length} '
          'files a ${type.name} voice needs: install it again',
        );
      }
      spec = TtsModelSpec(
        name: name is String ? name : unreadable('its identity has no name'),
        sources: [for (final f in manifest.files) sourceOf(f.path)],
        ttsModelType: byName(TtsModelType.values, identity['family']),
      );
    case 'decision':
      final model = identity['model'];
      final file = manifest.files.where((f) => f.path == model).firstOrNull;
      spec = DecisionModelSpec(
        name: manifest.displayName,
        files: [
          DecisionModelFile(
            source: sourceOf(model),
            filename: model as String,
            role: ModelFileRole(file?.role ?? ModelFileRole.model.name),
          ),
        ],
        variantId: manifest.catalog?.variant,
        catalogName: manifest.catalog?.name,
      );
    case 'custom':
      final name = identity['name'];
      if (name is! String) unreadable('its identity has no name');
      spec = CustomModelSpec(
        name: name,
        files: [
          for (final f in manifest.files)
            CustomModelFile(
              source: sourceOf(f.path),
              modelName: name,
              name: customFileNameOf(f.path, name),
            ),
        ],
      );
    case 'imageGen':
      final names = identity['files'];
      if (names is! List || names.isEmpty) unreadable('its files');
      spec = ImageGenModelSpec(
        name: manifest.displayName,
        files: [
          for (final name in names)
            if (manifest.files.where((f) => f.path == name).firstOrNull
                case final file?)
              ImageGenModelFile(
                source: sourceOf(name),
                filename: name as String,
                role: file.role == imageGenAutoRole
                    ? null
                    : ModelFileRole(file.role),
                sha256: file.sha256,
              )
            else
              unreadable('its file $name'),
        ],
        variantId: manifest.catalog?.variant,
        catalogName: manifest.catalog?.name,
      );
    default:
      unreadable('its role ${manifest.role} is not known here');
  }
  final draft = filelessCarrierOf(manifest) == null
      ? InstallationDraft.of(spec)
      : InstallationDraft.fileless(spec);
  if (draft.installationId != manifest.installationId) {
    unreadable('the model rebuilt from it is another installation');
  }
  return spec;
}

/// The source each file of [manifest] was installed from, by path.
Map<String, ModelSource> manifestSources(InstallationManifest manifest) => {
  for (final f in manifest.files)
    f.path: recordSourceFromJson(Map<String, dynamic>.from(f.source)),
};

/// The role [spec]'s installation has: the first part of its id.
String installationRoleOf(ModelSpec spec) => switch (spec.type) {
  ModelManagementType.inference => 'inference',
  ModelManagementType.embedding => 'embedding',
  ModelManagementType.stt => 'stt',
  ModelManagementType.tts => 'tts',
  ModelManagementType.decision => 'decision',
  ModelManagementType.custom => 'custom',
  ModelManagementType.imageGen => 'imageGen',
};

List<DraftFile> _filesOf(ModelSpec spec) {
  final files = spec.files;
  String roleAt(int i) => switch (spec) {
    InferenceModelSpec(:final directoryFiles?) when directoryFiles.isNotEmpty =>
      'member',
    InferenceModelSpec() => i == 0 ? 'model' : 'lora',
    EmbeddingModelSpec() || SttModelSpec() => i == 0 ? 'model' : 'tokenizer',
    TtsModelSpec() => 'bundle',
    DecisionModelSpec(:final files) => files[i].role.name,
    CustomModelSpec() => 'member',
    // A role left to the provider is recorded as `auto`.
    ImageGenModelSpec(:final files) => files[i].role?.name ?? imageGenAutoRole,
    _ => throw ArgumentError.value(spec.runtimeType, 'spec'),
  };
  return [
    for (var i = 0; i < files.length; i++)
      DraftFile(
        path: files[i].filename,
        role: roleAt(i),
        required: files[i].isRequired,
        source: files[i].source,
      ),
  ];
}

/// The `idv1` family and file type of [spec], and its manifest identity:
/// role-typed and source-free (design 22).
({String? family, String? fileType, Map<String, Object?> identity}) _identityOf(
  ModelSpec spec,
) {
  final files = spec.files;
  switch (spec) {
    case InferenceModelSpec(:final modelType, :final fileType):
      final directory = spec.directoryFiles;
      final isDirectory = directory != null && directory.isNotEmpty;
      return (
        family: modelType.name,
        fileType: fileType.name,
        identity: {
          'family': modelType.name,
          'fileType': fileType.name,
          if (isDirectory)
            'directory': spec.name
          else ...{
            'model': files.first.filename,
            if (files.length > 1) 'lora': files[1].filename,
          },
        },
      );
    case EmbeddingModelSpec():
      return (
        family: null,
        fileType: null,
        identity: {
          'model': files.first.filename,
          if (files.length > 1) 'tokenizer': files[1].filename,
          'explicitModel': spec.modelFilename != null,
          if (files.length > 1)
            'explicitTokenizer': spec.tokenizerFilename != null,
        },
      );
    case SttModelSpec(:final sttModelType):
      return (
        family: sttModelType.name,
        fileType: null,
        identity: {
          'family': sttModelType.name,
          'model': files[0].filename,
          'tokenizer': files[1].filename,
        },
      );
    case TtsModelSpec(:final ttsModelType):
      return (
        family: ttsModelType.name,
        fileType: null,
        identity: {'family': ttsModelType.name, 'name': spec.name},
      );
    case DecisionModelSpec():
      return (
        family: null,
        fileType: null,
        identity: {'model': files.first.filename},
      );
    case CustomModelSpec():
      return (family: null, fileType: null, identity: {'name': spec.name});
    case ImageGenModelSpec():
      return (
        family: null,
        fileType: null,
        identity: {
          'files': [for (final f in files) f.filename],
        },
      );
  }
  throw ArgumentError.value(spec.runtimeType, 'spec');
}
