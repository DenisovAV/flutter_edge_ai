/// An install over another installation of its role from another source
/// (design 7.5, Q3 = B; between v2 installs the new one first). Pure.
library;

import 'package:flutter_edge_ai/src/model_management/installation_id.dart'
    show canonicalSource;
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart';

/// What makes two installations of a role the same model slot: the main
/// file's path, a directory model's directory, a voice's type.
String? _mainKey(
  String role,
  Map<String, Object?>? identity,
  Iterable<({String path, String role})> files,
) => switch (role) {
  'tts' => 'tts:${identity?['family']}',
  // A custom model is keyed by its name, as a voice by its type.
  'custom' => 'custom:${identity?['name']}',
  // An image generator's files carry the provider's roles, not `model`: its
  // first file is its main one.
  'imageGen' => files.firstOrNull?.path,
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

/// The model slot of [manifest] (its role's main file, directory or voice
/// type), as [slotOf] gives a spec's.
String? manifestSlotOf(InstallationManifest manifest) => _manifestKey(manifest);

/// The model slot of [spec], whatever its sources: an installation of its
/// role with this slot is the same model's (7.5).
String? slotOf(ModelSpec spec) => _mainKey(
  installationRoleOf(spec),
  switch (spec) {
    TtsModelSpec(:final ttsModelType) => {'family': ttsModelType.name},
    CustomModelSpec(:final name) => {'name': name},
    InferenceModelSpec(:final directoryFiles?) when directoryFiles.isNotEmpty =>
      {'directory': spec.name},
    _ => null,
  },
  [if (spec.files.isNotEmpty) (path: spec.files.first.filename, role: 'model')],
);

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
