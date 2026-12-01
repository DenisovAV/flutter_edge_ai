/// Manifests built from what 2.8 stores: the flat records, and the specs of
/// the active models (design 10.1).
library;

import 'dart:convert';

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/installation_id.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Builds manifests for the four old roles.
final class ManifestBuilder {
  ManifestBuilder({required this.locator, this.macHome});

  final ArtifactLocator locator;

  /// The home directory on non-sandboxed macOS ([canonicalFilePath]); set
  /// when install storage starts.
  String? macHome;

  String canonical(ModelSource source) =>
      canonicalSource(source, macHome: macHome);

  /// The source of [record] in the manifest's form.
  static Map<String, Object?> sourceJson(ModelInfo record) =>
      Map<String, Object?>.from(record.toJson()['source'] as Map);

  /// Whether every record [records] holds for a file of [spec] was written
  /// from that file's source: the bytes are still [spec]'s. A spec rebuilt
  /// at restore may read a file through a `FileSource` at its installed
  /// path; that is the record's file, whatever its source.
  bool recordsAreOf(ModelSpec spec, Map<String, ModelInfo> records) {
    for (final file in spec.files) {
      final record = records[file.filename];
      if (record == null || !recordIsOf(file, record)) return false;
    }
    return true;
  }

  /// Whether [record] was written from [file]'s source (see [recordsAreOf]).
  bool recordIsOf(ModelFile file, ModelInfo record) =>
      (file.source is FileSource && record.source is! FileSource) ||
      canonical(file.source) == canonical(record.source);

  /// The `idv1` id [spec] has when its files are the ones [records] name.
  /// Null when a file of [spec] has no record, or when [spec] reads no file.
  String? exactId(ModelSpec spec, Map<String, ModelInfo> records) {
    final files = spec.files;
    if (files.isEmpty) return null;
    final identityFiles = <IdentityFile>[];
    for (final file in files) {
      final record = records[file.filename];
      if (record == null) return null;
      identityFiles.add(IdentityFile(file.filename, canonical(record.source)));
    }
    return installationIdV1(
      role: spec.type.name,
      family: familyOf(spec),
      fileType: spec is InferenceModelSpec ? spec.fileType.name : null,
      files: identityFiles,
    );
  }

  /// The exact manifest of [spec], in state `installed`, in the adopted form
  /// every install of the four old roles has until they move to the v2 root:
  /// `legacy:` artifacts (or `app:`, `bundle:`, web locations) and the 2.8
  /// record of each file. The sources are the records', not the spec's: a
  /// spec rebuilt at restore reads its files through `FileSource`s, and the
  /// id must be the one the install gave.
  InstallationManifest? exact(
    ModelSpec spec,
    Map<String, ModelInfo> records, {
    int rev = 1,
  }) {
    final id = exactId(spec, records);
    if (id == null) return null;
    final files = <ManifestFile>[];
    for (final file in spec.files) {
      final record = records[file.filename]!;
      files.add(
        _file(id, record, role: fileRoleOf(file), required: file.isRequired),
      );
    }
    final directory = spec is InferenceModelSpec && spec.directoryFiles != null
        ? spec.directoryFiles!.first.filename.split('/').first
        : null;
    return InstallationManifest(
      installationId: id,
      role: spec.type.name,
      displayName: spec.name,
      state: InstallationState.installed,
      rev: rev,
      identity: identityOf(spec),
      installedAt: records[spec.files.first.filename]!.installedAt,
      files: files,
      ownsDirectory: directory,
    );
  }

  /// The `legacy` manifests of [records], which no active identity names:
  /// one per record, and one per directory for ORT-GenAI members
  /// (`<dir>/<file>` ids), which owns that directory.
  List<InstallationManifest> legacy(Iterable<ModelInfo> records) {
    final singles = <ModelInfo>[];
    final directories = <String, List<ModelInfo>>{};
    for (final record in records) {
      final slash = record.id.indexOf('/');
      if (slash < 0) {
        singles.add(record);
      } else {
        (directories[record.id.substring(0, slash)] ??= []).add(record);
      }
    }
    return [
      for (final record in singles) legacyOf([record]),
      for (final MapEntry(key: dir, value: members) in directories.entries)
        legacyOf(members, directory: dir),
    ];
  }

  /// One `legacy` manifest over [records]; a directory group when
  /// [directory] is set.
  InstallationManifest legacyOf(
    List<ModelInfo> records, {
    String? directory,
    List<String>? holderFor,
    int rev = 1,
  }) {
    final role = records.first.type.name;
    final id = installationIdV1(
      role: role,
      files: [
        for (final record in records)
          IdentityFile(record.id, canonical(record.source)),
      ],
    );
    final sorted = [...records]..sort((a, b) => a.id.compareTo(b.id));
    return InstallationManifest(
      installationId: id,
      role: role,
      displayName: directory ?? records.first.id,
      state: InstallationState.legacy,
      rev: rev,
      identity: null,
      installedAt: sorted.first.installedAt,
      files: [
        for (final record in sorted)
          _file(
            id,
            record,
            role: directory == null ? 'model' : 'member',
            required: true,
          ),
      ],
      ownsDirectory: directory,
      legacyHolderFor: holderFor,
    );
  }

  ManifestFile _file(
    String installationId,
    ModelInfo record, {
    required String role,
    required bool required,
  }) => ManifestFile(
    path: record.id,
    role: role,
    required: required,
    source: sourceJson(record),
    artifact: locator.locate(
      installationId: installationId,
      path: record.id,
      source: record.source,
    ),
    sizeBytes: record.sizeBytes,
    record: jsonDecode(jsonEncode(record.toJson())) as Map<String, Object?>,
  );

  /// The family of [spec] in `idv1`: the model type of inference, STT and
  /// TTS; none for embedding.
  static String? familyOf(ModelSpec spec) => switch (spec) {
    InferenceModelSpec() => spec.modelType.name,
    SttModelSpec() => spec.sttModelType.name,
    TtsModelSpec() => spec.ttsModelType.name,
    _ => null,
  };

  /// The role of [file] in its installation (`files[].role`).
  static String fileRoleOf(ModelFile file) => switch (file) {
    InferenceModelFile() || EmbeddingModelFile() || SttModelFile() => 'model',
    LoraModelFile() => 'lora',
    EmbeddingTokenizerFile() || SttTokenizerFile() => 'tokenizer',
    DirectoryBundleFile() => 'member',
    TtsBundleFile() => 'bundle',
    _ => 'model',
  };

  /// The identity of [spec] in its manifest (4.4, role-typed; frozen with
  /// schema 1): what rebuilds the spec besides its files' paths and sources,
  /// which `files[]` holds. No source here, so a spec rebuilt at restore,
  /// which reads its files through `FileSource`s, has the identity of the
  /// spec that installed it.
  /// - inference: `family`, `fileType`, `model`, and `lora` or `directory`;
  /// - embedding: `model`, `tokenizer` when there is one, and whether each
  ///   name was given explicitly;
  /// - STT: `family`, `model`, `tokenizer`;
  /// - TTS: `family` and `name` (one installation per type, Q8).
  static Map<String, Object?> identityOf(ModelSpec spec) {
    String pathOf(String prefsKey) =>
        spec.files.firstWhere((f) => f.prefsKey == prefsKey).filename;
    return switch (spec) {
      InferenceModelSpec() => {
        'family': spec.modelType.name,
        'fileType': spec.fileType.name,
        'model': pathOf(PreferencesKeys.installedModelFileName),
        if (spec.directoryFiles case final members?)
          'directory': members.first.filename.split('/').first
        else if (spec.files
                .where(
                  (f) => f.prefsKey == PreferencesKeys.installedLoraFileName,
                )
                .firstOrNull
            case final lora?)
          'lora': lora.filename,
      },
      EmbeddingModelSpec() => {
        'model': spec.files.first.filename,
        if (spec.files.length > 1) 'tokenizer': spec.files[1].filename,
        'modelFilenameExplicit': spec.modelFilename != null,
        if (spec.files.length > 1)
          'tokenizerFilenameExplicit': spec.tokenizerFilename != null,
      },
      SttModelSpec() => {
        'family': spec.sttModelType.name,
        'model': pathOf(PreferencesKeys.sttModelFile),
        'tokenizer': pathOf(PreferencesKeys.sttTokenizerFile),
      },
      TtsModelSpec() => {'family': spec.ttsModelType.name, 'name': spec.name},
      _ => throw ArgumentError.value(
        spec,
        'spec',
        'is not a spec of the four old roles',
      ),
    };
  }
}
