/// The records core reads on a native platform from 2.9: every file of an
/// installed manifest, then the 2.8 records (design C6 of PR 2; the 2.8
/// fallback goes in 2c).
library;

import 'dart:io';

import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart'
    show manifestSources;
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show v2FilePath;

/// A [ModelRepository] whose reads answer first from the installed
/// manifests in [store], each file as a [ModelInfo] with its [ModelInfo.v2Path]
/// under [root] (opened once a manifest is there), and otherwise from [legacy]. Of two manifests naming one
/// file, the later install answers. Writes and foreign records are
/// [legacy]'s: an install storage v2 install writes its manifest itself.
final class ManifestModelRepository implements ModelRepository {
  ManifestModelRepository({
    required ModelRepository legacy,
    required InstallStateStore store,
    required Future<String> Function() root,
  }) : _legacy = legacy,
       _manifests = ManifestStore(store),
       _root = root;

  final ModelRepository _legacy;
  final ManifestStore _manifests;
  final Future<String> Function() _root;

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
          v2Path: v2FilePath(
            await _root(),
            _digestOf(manifest.installationId),
            file.path,
          ),
        );
      }
    }
    return byPath;
  }

  static String _digestOf(String installationId) =>
      installationId.substring(installationId.indexOf(':') + 1);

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

  /// Removes the file record [id] (design 9.3 (a)) from every installed
  /// manifest listing it ([forgetFile]), and the 2.8 record of [id].
  @override
  Future<void> deleteModel(String id) async {
    await forgetFile(id);
    await _legacy.deleteModel(id);
  }

  /// Every installed manifest listing [id] loses it, each with its own
  /// bytes. An optional file (a LoRA) leaves its manifest, whose `rev` is
  /// raised; a required one takes its whole installation, manifest and
  /// directory. The manifest is written first; bytes that cannot be deleted
  /// (Windows keeps an open file) are said in release builds and left for
  /// the sweep at the next start. 2.8 records are not touched.
  Future<void> forgetFile(String id) async {
    for (final stored in await _manifests.readAll()) {
      if (stored is! OwnManifest) continue;
      final manifest = stored.manifest;
      final file = manifest.files.where((f) => f.path == id).firstOrNull;
      if (file == null) continue;
      final digest = _digestOf(manifest.installationId);
      final rest = [
        for (final f in manifest.files)
          if (f.path != id) f,
      ];
      if (!file.required && rest.isNotEmpty) {
        await _manifests.put(
          InstallationManifest(
            installationId: manifest.installationId,
            role: manifest.role,
            displayName: manifest.displayName,
            state: manifest.state,
            rev: manifest.rev + 1,
            identity: manifest.identity,
            installedAt: manifest.installedAt,
            files: rest,
          ),
        );
        await _deleteBytes(File(v2FilePath(await _root(), digest, id)));
        continue;
      }
      await _manifests.delete(manifest.installationId);
      await _deleteBytes(Directory(v2FilePath(await _root(), digest, '')));
    }
  }

  static Future<void> _deleteBytes(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } on FileSystemException catch (e) {
      warnInRelease(
        'Install storage: ${entity.path} could not be deleted ($e); the next '
        'start deletes it.',
      );
    }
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
