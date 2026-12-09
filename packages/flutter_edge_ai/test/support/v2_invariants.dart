import 'dart:io';

import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show FileSource;
import 'package:flutter_edge_ai/src/model_management/installation_id.dart'
    show canonicalSource;
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart'
    show manifestSources;
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show installationDirName, v2FilePath, v2InstallsDir;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'v2_test_root.dart';

/// The strict test checker (r21 "test mode"): after an operation in a
/// storage test, with no install running,
/// - no name has both an installed manifest and a 2.8 record of its role
///   and source while its file is there (seam rule B; another model's, or
///   one whose optional file a death kept from moving in, may);
/// - every installed manifest's required files are there at their sizes;
/// - every directory under `i/` is an installed manifest's, or holds only
///   parts kept for the next install.
Future<void> expectStorageInvariants() async {
  final root = await testV2Root();
  final installed = [
    for (final stored in await ManifestStore(
      SharedPreferencesInstallStateStore(),
    ).readAll())
      if (stored case OwnManifest(
        :final manifest,
      ) when manifest.state == InstallationState.installed)
        manifest,
  ];
  final legacy = SharedPreferencesModelRepository();
  for (final manifest in installed) {
    final sources = manifestSources(manifest);
    for (final file in manifest.files) {
      final record = await legacy.loadModel(file.path);
      final own = File(v2FilePath(root, manifest.installationId, file.path));
      expect(
        record != null &&
            own.existsSync() &&
            record.type.name == manifest.role &&
            record.source is! FileSource &&
            canonicalSource(record.source) ==
                canonicalSource(sources[file.path]!),
        isFalse,
        reason: '${file.path}: a name is either 2.8 or install storage v2',
      );
      if (!file.required) continue;
      final bytes = File(v2FilePath(root, manifest.installationId, file.path));
      expect(
        bytes.existsSync() ? bytes.lengthSync() : null,
        file.sizeBytes,
        reason: '${manifest.displayName}: ${file.path} at its size',
      );
    }
  }
  final installs = Directory(p.join(root, v2InstallsDir));
  if (!installs.existsSync()) return;
  final named = {
    for (final m in installed) installationDirName(m.installationId),
  };
  for (final dir in installs.listSync().whereType<Directory>()) {
    final kept = dir
        .listSync(recursive: true)
        .whereType<File>()
        .every((f) => f.path.endsWith('.part'));
    if (kept) continue;
    expect(
      named,
      contains(p.basename(dir.path)),
      reason: '${dir.path} is no installed manifest\'s',
    );
  }
}
