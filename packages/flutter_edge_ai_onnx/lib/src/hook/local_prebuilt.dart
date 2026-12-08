import 'dart:io';

import 'package:hooks/hooks.dart';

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
// Byte-identical in the hooks of litertlm_dart, flutter_edge_ai_sqlite and
// flutter_edge_ai_any and in flutter_edge_ai_onnx's
// lib/src/hook/local_prebuilt.dart, held equal by
// tool/test/hook_local_prebuilt_copies_test.dart: the packages publish
// independently and share no dependency a hook could import this from.

/// The nearest ancestor of [dir] that is a directory — or [dir] itself when
/// it is one. A file in [dir]'s place is passed over like a missing level
/// (on Windows, asking whether such a path exists as a directory throws).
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
  while (!FileSystemEntity.isDirectorySync(d.path)) {
    final parent = d.parent;
    if (parent.path == d.path) return d; // filesystem root
    d = parent;
  }
  return d;
}

/// Whether the local prebuilt override [dir] is used: `false` when nothing
/// is there, `true` when it holds every one of [files], the libraries a
/// build for this target takes from it. The build log says so when it is
/// used: a leftover override beats the pinned release in every build.
///
/// An override that exists without all of them, or a file where the
/// directory should be, fails the build ([BuildError]), naming the path and
/// what is wrong: building from part of an override, or passing it over for
/// the pinned release, would leave the developer testing bytes they did not
/// mean to. A failed hook leaves no cached result, so the build fails again
/// until the override is completed or removed. The message starts with
/// `error:` because Flutter's Xcode, Linux and Windows builds show only
/// such lines of a hook's output unless run verbose.
bool requireCompleteOverride(
  String packageName,
  Directory dir,
  List<String> files,
) {
  final path = dir.uri.toFilePath();
  final entity = path.substring(0, path.length - 1);
  switch (FileSystemEntity.typeSync(entity)) {
    case FileSystemEntityType.notFound:
      return false;
    case FileSystemEntityType.directory:
      break;
    default:
      throw BuildError(
        message:
            'error: $packageName: the local prebuilt override $entity is not a '
            'directory. Remove it.',
      );
  }
  final missing = [
    for (final name in files)
      if (!File('$path$name').existsSync()) name,
  ];
  if (missing.isNotEmpty) {
    throw BuildError(
      message:
          'error: $packageName: the local prebuilt override $path lacks '
          '${missing.join(', ')}. Add the missing files, or remove the '
          'directory.',
    );
  }
  stderr.writeln(
    '$packageName: using the local prebuilt override $path instead of the '
    'pinned release',
  );
  return true;
}
// ---- local prebuilt override: end ----------------------------------------
