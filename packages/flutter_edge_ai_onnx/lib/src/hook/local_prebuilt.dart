import 'dart:io';

/// The in-tree prebuilt override for the bundle [dirName],
/// `native/onnx_genai/prebuilt/<dirName>/`, whether or not it exists.
Directory localPrebuiltCandidate(Uri packageRoot, String dirName) =>
    Directory.fromUri(
      packageRoot.resolve('native/onnx_genai/prebuilt/$dirName/'),
    );

/// The directory a build watches so that creating or changing the override
/// for [dirName] runs the hook again; `null` when the override is the
/// directory the build already took its libraries from ([libDir]).
///
/// Watched whether or not the override exists: an override added after the
/// first build must change WHICH directory wins. A missing directory may not
/// be named (see [watchableAncestor]), so its nearest existing ancestor is
/// watched instead.
Uri? localPrebuiltDependency(Uri packageRoot, String dirName, Uri libDir) {
  final candidate = localPrebuiltCandidate(packageRoot, dirName);
  if (candidate.uri == libDir) return null;
  return watchableAncestor(candidate).uri;
}

// ---- local prebuilt override: begin --------------------------------------
// Byte-identical in the hooks of litertlm_dart, flutter_edge_ai_onnx,
// flutter_edge_ai_sqlite and flutter_edge_ai_any, held equal by
// tool/test/hook_local_prebuilt_copies_test.dart: the packages publish
// independently and share no dependency a hook could import this from.

/// The nearest ancestor of [dir] that exists — or [dir] itself when it does.
///
/// `output.dependencies` may not name a directory that does not exist. After
/// the hook runs, hooks_runner (1.6.4, the one Flutter 3.50 uses) records
/// every dependency in `DependenciesHashFile.updateHashes`, which first asks
/// each one for its last-modified time, and for a directory that LISTS it: a
/// missing one fails the build with `PathNotFoundException: Directory
/// listing failed`. Its sentinel hash for a missing entry applies only when
/// the recorded hashes are read back (`findOutdatedDependency`), never on
/// that first write.
///
/// Walking up keeps what naming the directory was for: a directory is hashed
/// as the sorted list of its child names, so creating the missing level
/// changes the hash of the ancestor named here, and the hook runs again and
/// finds the override.
Directory watchableAncestor(Directory dir) {
  var d = dir;
  while (!d.existsSync()) {
    final parent = d.parent;
    if (parent.path == d.path) return d; // filesystem root
    d = parent;
  }
  return d;
}

/// The build-log warning for a local prebuilt override [dir] that exists but
/// lacks some of the [files] a build takes from it, so the pinned release is
/// bundled instead; `null` when [dir] does not exist or holds them all.
///
/// A warning, not a failure: the pinned release is a complete, verified set,
/// so the app works, and only the bytes the developer meant to try are not in
/// it. A hook's stderr is shown by `flutter build` (hooks_runner logs it as
/// an error line) whenever the hook runs, and the override directory is a
/// dependency, so adding the missing file runs the hook again.
String? incompleteOverrideWarning(
  String packageName,
  Directory dir,
  List<String> files,
) {
  if (!dir.existsSync()) return null;
  final missing = [
    for (final name in files)
      if (!File.fromUri(dir.uri.resolve(name)).existsSync()) name,
  ];
  if (missing.isEmpty) return null;
  final present = [
    for (final entity in dir.listSync())
      entity.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
  ]..sort();
  return '$packageName: the local prebuilt ${dir.path} is NOT used: it lacks '
      '${missing.join(', ')} (it holds '
      '${present.isEmpty ? 'nothing' : present.join(', ')}). The pinned '
      'release is bundled instead.';
}
// ---- local prebuilt override: end ----------------------------------------
