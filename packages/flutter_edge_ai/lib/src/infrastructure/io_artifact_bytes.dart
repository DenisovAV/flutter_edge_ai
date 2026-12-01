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
  Future<ArtifactProbe> probe(String key) async {
    final colon = key.indexOf(':');
    final kind = key.substring(0, colon);
    final rest = key.substring(colon + 1);
    final String file;
    try {
      switch (kind) {
        case 'legacy':
          file = p.join(await legacyRoot(), rest);
        case 'app':
          file = rest;
        case 'v2':
          final root = v2Root;
          if (root == null) return ArtifactProbe.unknown;
          // A root that did not open is unknown, not empty.
          file = p.join(root.path, 'installs', rest);
        default:
          // An iOS bundle resource is read in place, and web keys are not
          // files.
          return ArtifactProbe.unknown;
      }
    } on Object {
      return ArtifactProbe.unknown;
    }
    return probeFile(file);
  }

  /// [path]'s presence: present with its size when it can be stat'ed as a
  /// file; absent only when its directory exists and lists without error
  /// and holds no entry of its name; unknown otherwise.
  static Future<ArtifactProbe> probeFile(String path) async {
    try {
      final stat = await FileStat.stat(path);
      if (stat.type == FileSystemEntityType.file) {
        return ArtifactProbe(ArtifactPresence.present, sizeBytes: stat.size);
      }
      if (stat.type != FileSystemEntityType.notFound) {
        return ArtifactProbe.unknown;
      }
      final parent = Directory(p.dirname(path));
      if (!await parent.exists()) return ArtifactProbe.unknown;
      final name = p.basename(path);
      await for (final entry in parent.list(followLinks: false)) {
        if (p.basename(entry.path) == name) return ArtifactProbe.unknown;
      }
      return ArtifactProbe.absent;
    } on Object {
      return ArtifactProbe.unknown;
    }
  }
}
