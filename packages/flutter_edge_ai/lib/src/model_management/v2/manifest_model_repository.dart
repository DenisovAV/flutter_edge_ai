/// The records core reads on a native platform from 2.9: every file of an
/// installed manifest, then the 2.8 records (design C6 of PR 2; the 2.8
/// fallback goes in 2c).
library;

import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart'
    show manifestSources;
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show v2FilePath;

/// A [ModelRepository] whose reads answer first from the installed
/// manifests in [store], each file as a [ModelInfo] with its [ModelInfo.v2Path]
/// under [root] (opened once a manifest is there), and otherwise from [legacy]. Of two manifests naming one
/// file, the later install answers. Writes and foreign records are
/// [legacy]'s: an install storage v2 install writes its manifest itself.
final class ManifestModelRepository implements ModelRepository {
  ManifestModelRepository({
    required this._legacy,
    required InstallStateStore store,
    required this._root,
    required this._forgetName,
  }) : _manifests = ManifestStore(store);

  final ModelRepository _legacy;
  final ManifestStore _manifests;
  final Future<String> Function() _root;
  final Future<void> Function(String id) _forgetName;

  /// The file of each installed manifest by path, the later install's when
  /// two name one path.
  Future<Map<String, ModelInfo>> _installedFiles() async {
    final byPath = <String, ModelInfo>{};
    for (final stored in await _manifests.readAll()) {
      if (stored is! OwnManifest) continue;
      final manifest = stored.manifest;
      if (manifest.state != InstallationState.installed) continue;
      final sources = manifestSources(manifest);
      for (final file in manifest.files) {
        final earlier = byPath[file.path];
        if (earlier != null &&
            !manifest.installedAt.isAfter(earlier.installedAt)) {
          continue;
        }
        byPath[file.path] = ModelInfo(
          id: file.path,
          source: sources[file.path]!,
          installedAt: manifest.installedAt,
          sizeBytes: file.sizeBytes,
          type: ModelType.values.byName(manifest.role),
          hasLoraWeights: false,
          v2Path: v2FilePath(await _root(), manifest.installationId, file.path),
        );
      }
    }
    return byPath;
  }

  @override
  Future<ModelInfo?> loadModel(String id) async =>
      (await _installedFiles())[id] ?? await _legacy.loadModel(id);

  @override
  Future<bool> isInstalled(String id) async =>
      (await _installedFiles()).containsKey(id) ||
      await _legacy.isInstalled(id);

  @override
  Future<List<ModelInfo>> listInstalled() async {
    final installed = await _installedFiles();
    return [
      ...installed.values,
      for (final record in await _legacy.listInstalled())
        if (!installed.containsKey(record.id)) record,
    ];
  }

  /// A 2.8 record; a record of an install storage v2 file is its
  /// manifest's, and refused with [ArgumentError].
  @override
  Future<void> saveModel(ModelInfo info) async {
    if (info.v2Path != null) {
      throw ArgumentError.value(
        info.id,
        'info',
        'is a file of an install storage v2 installation',
      );
    }
    await _legacy.saveModel(info);
  }

  /// Removes the file record [id] (design 9.3 (a)): every installed
  /// manifest listing it loses that file and nothing else ([forgetName],
  /// install storage v2's lane step). The 2.8 record of [id] goes only when
  /// no manifest answered for the name: one beside an installation is
  /// another model's (PR 2c keeps one there), and its copy would be left
  /// unrecorded; it answers for the name once the installation's file is
  /// gone.
  @override
  Future<void> deleteModel(String id) async {
    final held = (await _installedFiles()).containsKey(id);
    await _forgetName(id);
    if (!held) await _legacy.deleteModel(id);
  }

  @override
  Future<List<String>> listUnknownRecordFileNames() =>
      _legacy.listUnknownRecordFileNames();

  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() =>
      _legacy.listUnknownRecordOwnedFileNames();

  @override
  Future<bool> isUnknownRecord(String id) => _legacy.isUnknownRecord(id);
}
