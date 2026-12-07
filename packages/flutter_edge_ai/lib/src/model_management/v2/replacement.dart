/// An install over another installation of its role from another source
/// (design 7.5, Q3 = B; between v2 installs the new one first). Pure.
library;

import 'package:flutter_edge_ai/src/model_management/installation_id.dart'
    show canonicalSource;
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';

/// What makes two installations of a role the same model slot: the main
/// file's path, a directory model's directory, a voice's type.
String? _mainKey(
  String role,
  Map<String, Object?>? identity,
  Iterable<({String path, String role})> files,
) => switch (role) {
  'tts' => 'tts:${identity?['family']}',
  'inference' when identity?['directory'] is String =>
    'dir:${identity!['directory']}',
  _ => files.where((f) => f.role == 'model').firstOrNull?.path,
};

String? _draftKey(InstallationDraft d) => _mainKey(d.role, d.identity, [
  for (final f in d.files) (path: f.path, role: f.role),
]);

String? _manifestKey(InstallationManifest m) => _mainKey(m.role, m.identity, [
  for (final f in m.files) (path: f.path, role: f.role),
]);

/// The ids of the [installed] manifests [draft] replaces: those of its
/// role, from other sources, whose main file (directory, voice type) is
/// [draft]'s.
List<String> replacedInstallations(
  InstallationDraft draft,
  Iterable<InstallationManifest> installed,
) {
  final key = _draftKey(draft);
  return [
    for (final m in installed)
      if (m.role == draft.role &&
          m.installationId != draft.installationId &&
          key != null &&
          _manifestKey(m) == key)
        m.installationId,
  ];
}

/// The file and display name of an [installed] installation of [draft]'s
/// role that shares a path with it, from another source, while its main file
/// is another: only a companion collides (a pinned tokenizer or LoRA name of
/// another model), which 7.5 refuses. The same companion from the same
/// source is a share: each installation keeps its own copy. Null when there
/// is none.
({String path, String displayName})? companionClash(
  InstallationDraft draft,
  Iterable<InstallationManifest> installed,
) {
  final key = _draftKey(draft);
  final sources = {
    for (final f in draft.files) f.path: canonicalSource(f.source),
  };
  for (final m in installed) {
    if (m.role != draft.role || m.installationId == draft.installationId) {
      continue;
    }
    if (_manifestKey(m) == key) continue;
    final theirs = manifestSources(m);
    for (final f in m.files) {
      final mine = sources[f.path];
      if (mine != null && mine != canonicalSource(theirs[f.path]!)) {
        return (path: f.path, displayName: m.displayName);
      }
    }
  }
  return null;
}
