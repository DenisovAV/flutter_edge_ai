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
/// first build must change WHICH directory wins. Naming a missing directory
/// would abort Flutter's depfile listing, so its nearest existing ancestor is
/// watched instead.
Uri? localPrebuiltDependency(Uri packageRoot, String dirName, Uri libDir) {
  final candidate = localPrebuiltCandidate(packageRoot, dirName);
  if (candidate.uri == libDir) return null;
  return watchableAncestor(candidate).uri;
}

/// The nearest ancestor of [dir] that exists — or [dir] itself when it does.
///
/// `output.dependencies` has TWO readers with different tolerances.
/// package:native_assets_builder hashes a missing directory to a sentinel and
/// is perfectly happy. Flutter writes the same paths into a depfile and its
/// tooling LISTS them, so naming a directory that is not there aborts the build
/// with `PathNotFoundException: Directory listing failed` — measured, on a
/// clean clone where the gitignored `prebuilt/` does not exist.
///
/// Walking up preserves what naming it was for: creating the missing level
/// changes the child-name list of whichever ancestor we did name, so the hook
/// re-runs and notices the local prebuilt appearing.
Directory watchableAncestor(Directory dir) {
  var d = dir;
  while (!d.existsSync()) {
    final parent = d.parent;
    if (parent.path == d.path) return d; // filesystem root
    d = parent;
  }
  return d;
}
