// Finding a native library on the HOST, for dev and test runs. The runtime's
// copy of core's host_native_library.dart, which it cannot import; the
// LiteRT-LM lookup (ffi/litert_bindings.dart) is its only user here.
//
// In a real app nothing here is used: the library is in the app bundle and
// dlopen resolves it by its bundled name. On the host there is no bundle, so
// every package that runs native code under `flutter test` has to look for the
// file itself — and three of them had written that search separately
// (litert_bindings.dart, vec0_locator.dart, and a qdrant locator that is gone
// since rag_qdrant 1.3.0 handed native loading to the qdrant_edge SDK). The
// copies had already stopped agreeing, which is how this kind of duplication
// always ends and why the rule now lives in one place.
//
// TWO ORDERING RULES, both bought with incidents rather than chosen:
//
//   1. The order is the build hook's: a local prebuilt
//      (native/litert_lm/prebuilt/<host>/, walked up from the working
//      directory) before the hook's download cache. hook/build.dart bundles
//      the local prebuilt when there is one, so a host test (flutter test or
//      dart test outside an app) has to load the same bytes. Up to
//      litertlm_dart 0.20.1 this lookup put the cache first: a rebuilt
//      archive dropped into prebuilt/ under the same release tag was bundled
//      by the hook while host tests loaded the old cached dylib, and an int8
//      STT GPU check ran against the published bytes (2026-12-06). A stale
//      local prebuilt now shadows the cache for host tests exactly as it
//      does for the hook's builds: delete it after a release.
//
//   2. Package-relative paths are walked UP from the working directory rather
//      than assumed. Assuming cost nine red speech tests once: the error named
//      a path and said "not found", so it read as "the library was never built"
//      rather than "I looked in the wrong place", and nobody questioned it.
//      The walk stops at the workspace root (a pubspec.yaml with a
//      `workspace:` key): the hook reads its own package's prebuilt/ only,
//      and above the root lies another checkout, as for a worktree nested
//      inside the main one, whose prebuilt this checkout's builds never
//      bundle (core's copy since #947).
//
// An explicit environment override stays ahead of both — it is an instruction
// from whoever started the run, and an override that can be overridden is not
// one.
library;

import 'dart:io';

/// Root the Native Assets hooks cache downloaded bundles under.
///
/// Mirrors `_cacheBaseDir()` in the hooks. Null when the platform's home
/// directory is not readable, in which case the cache is simply not a
/// candidate — callers still have their local paths.
String? hostNativeCacheBase() {
  final env = Platform.environment;
  if (Platform.isWindows) {
    final local = env['LOCALAPPDATA'];
    return (local == null || local.isEmpty)
        ? null
        : '$local\\litertlm_dart\\native';
  }
  final home = env['HOME'];
  if (home == null || home.isEmpty) return null;
  if (Platform.isMacOS) return '$home/Library/Caches/litertlm_dart/native';
  return '$home/.cache/litertlm_dart/native';
}

/// Host platform subdirectory used by both the hooks' cache layout and the
/// in-repo `prebuilt/` trees.
///
/// Linux ships both x86_64 and arm64, so this asks `uname -m` rather than
/// guessing: on an arm64 host the x86_64 file also exists, and preferring it by
/// existence hands the caller an incompatible ELF.
String? hostNativeDirName() {
  if (Platform.isMacOS) return 'macos_arm64';
  if (Platform.isWindows) return 'windows_x86_64';
  if (Platform.isLinux) {
    final arch = _unameMachine();
    if (arch == 'aarch64' || arch == 'arm64') return 'linux_arm64';
    return 'linux_x86_64';
  }
  return null;
}

String? _unameMachine() {
  try {
    final r = Process.runSync('uname', const ['-m']);
    if (r.exitCode != 0) return null;
    return r.stdout.toString().trim();
  } on ProcessException {
    return null;
  }
}

/// Platform-correct file name for a library called [baseName].
String hostNativeLibraryFileName(String baseName) {
  if (Platform.isMacOS || Platform.isIOS) return 'lib$baseName.dylib';
  if (Platform.isWindows) return '$baseName.dll';
  return 'lib$baseName.so';
}

/// Every path to try for a host-side native library, in order: [envOverride],
/// then [relativePaths] at every level walked up from the working directory
/// up to the workspace root (the first directory whose pubspec.yaml has a
/// `workspace:` key) or [walkUpLevels] levels, then the hook's cache: the
/// order in which hook/build.dart picks what it bundles (a local prebuilt
/// before its cache).
///
/// [from] is where the walk starts (the working directory when null; tests
/// pass one instead of changing the process-wide working directory).
///
/// [envOverride] is the value of a caller-specific environment variable, or
/// null. [cacheNamespace] is the bundle's subdirectory under the cache root —
/// null for the flat layout LiteRT uses. [relativePaths] are package-relative,
/// and each is tried at every level walked up from the working directory.
///
/// Returns the list rather than the first hit so callers can name every path
/// they tried: a wrong working directory and a genuinely absent library
/// otherwise produce the same message, which is what made the search look like
/// a build failure.
List<String> hostNativeLibraryCandidates({
  required String libFileName,
  String? envOverride,
  String? cacheNamespace,
  List<String> relativePaths = const [],
  int walkUpLevels = 8,
  Directory? from,
}) {
  final out = <String>[];
  if (envOverride != null && envOverride.isNotEmpty) out.add(envOverride);

  if (relativePaths.isNotEmpty) {
    var dir = (from ?? Directory.current).absolute;
    for (var hop = 0; hop < walkUpLevels; hop++) {
      for (final rel in relativePaths) {
        out.add('${dir.path}/$rel');
      }
      // The workspace root is as far as the hook's package can be: above it
      // is another checkout, whose prebuilt this one's hook never bundles.
      if (_isWorkspaceRoot(dir)) break;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
  }

  // After the local prebuilt, as hook/build.dart orders them (rule 1).
  final base = hostNativeCacheBase();
  final host = hostNativeDirName();
  if (base != null && host != null) {
    final ns = cacheNamespace == null ? '' : '$cacheNamespace/';
    out.add('$base/$ns$host/$libFileName');
  }
  return out;
}

bool _isWorkspaceRoot(Directory dir) {
  final pubspec = File('${dir.path}/pubspec.yaml');
  try {
    return pubspec.existsSync() &&
        RegExp(
          r'^workspace:',
          multiLine: true,
        ).hasMatch(pubspec.readAsStringSync());
  } on FileSystemException {
    return false;
  }
}

/// First candidate that exists, as an absolute path, or null.
String? firstExistingPath(List<String> candidates) {
  for (final p in candidates) {
    if (File(p).existsSync()) return File(p).absolute.path;
  }
  return null;
}
