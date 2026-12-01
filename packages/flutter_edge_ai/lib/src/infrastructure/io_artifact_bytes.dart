import 'dart:io';

import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/v2_root.dart';
import 'package:path/path.dart' as p;

/// [ArtifactBytes] over the file system: Android, iOS, macOS, Linux,
/// Windows.
final class IoArtifactBytes implements ArtifactBytes {
  IoArtifactBytes({required this.legacyRoot, this.v2Root});

  /// The legacy storage root, resolved at each start.
  final Future<String> Function() legacyRoot;
  final V2Root? v2Root;

  @override
  Future<void> settle(String key) async {}

  @override
  Future<ArtifactPresence> probe(String key) async {
    final colon = key.indexOf(':');
    final kind = key.substring(0, colon);
    final rest = key.substring(colon + 1);
    final String file;
    switch (kind) {
      case 'legacy':
        file = p.join(await legacyRoot(), rest);
      case 'app':
        file = rest;
      case 'v2':
        final root = v2Root;
        if (root == null) return ArtifactPresence.unknown;
        file = p.join(root.path, 'installs', rest);
      default:
        // An iOS bundle resource is read in place, and web keys are not
        // files.
        return ArtifactPresence.unknown;
    }
    try {
      final type = await FileSystemEntity.type(file);
      return type == FileSystemEntityType.notFound
          ? ArtifactPresence.absent
          : ArtifactPresence.present;
    } on FileSystemException {
      return ArtifactPresence.unknown;
    }
  }
}
