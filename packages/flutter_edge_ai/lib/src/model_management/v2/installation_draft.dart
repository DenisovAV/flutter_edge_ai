/// What a spec installs as under install storage v2 (design 4.3, 4.4, 22).
///
/// Pure: no storage, no file system. In PR 2 an installation is one of the
/// four old roles with every file from a native network or asset source
/// (D2); any other source is refused by name.
library;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model.dart' show ModelFileType;
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    show recordSourceFromJson, recordSourceToJson;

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
  });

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
            IdentityFile(f.path, canonicalSource(f.source)),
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

  /// The manifest of this installation once every file is written, each of
  /// the size [sizes] gives for its path; [rev] is 1 for the first write and
  /// one more than the stored manifest's for every later one.
  InstallationManifest manifest({
    required Map<String, int> sizes,
    required DateTime installedAt,
    int rev = 1,
  }) => InstallationManifest(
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
};

List<DraftFile> _filesOf(ModelSpec spec) {
  final files = spec.files;
  String roleAt(int i) => switch (spec) {
    InferenceModelSpec(:final directoryFiles?) when directoryFiles.isNotEmpty =>
      'member',
    InferenceModelSpec() => i == 0 ? 'model' : 'lora',
    EmbeddingModelSpec() || SttModelSpec() => i == 0 ? 'model' : 'tokenizer',
    TtsModelSpec() => 'bundle',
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
  }
  throw ArgumentError.value(spec.runtimeType, 'spec');
}
