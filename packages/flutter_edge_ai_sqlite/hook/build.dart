// Native Assets hook for flutter_edge_ai_sqlite.
//
// Registers the per-platform `sqlite-vec` (`vec0`) loadable extension as a
// CodeAsset so the bundled library is resolvable at runtime via
// `DynamicLibrary.open` (see SqliteVectorStore._resolveVec0Path).
//
// The loadables are FETCHED from a versioned GitHub Release, the same shape
// `flutter_edge_ai_litertlm` uses. They used to be committed into the package
// under `native/sqlite_vec/prebuilt/` and read locally, on the reasoning that
// ~1 MB was too small to be worth a download. That was wrong twice over:
//
//   * every consumer received all seven targets — 1.2 MB of the 2.6 MB
//     published 1.2.0 unpacks to — to use exactly one of them;
//   * the local path carries no version, so it is the same path across an
//     upgrade. The build cache hashes a DIRECTORY as its sorted child NAMES
//     (`_hashDirectory` in package:hooks_runner — no content, no
//     mtime), and `stage()` compared file LENGTHS, so a rebuilt library that
//     kept its name and size was invisible end to end. That is not theory:
//     re-stamping `ios_arm64/libvec0.dylib` from LC_VERSION_MIN_IPHONEOS to
//     LC_BUILD_VERSION consumed 8 bytes of Mach-O header slack, so the device
//     slice went 158440 -> 158440 and the corrected binary never reached an
//     incremental build.
//
// A versioned SOURCE removes that class of bug rather than guarding against
// it: the pin moves, the marker disagrees, and the cache is dropped. Note the
// cache PATH is deliberately not version-keyed — see [_cacheRoot] for why the
// version lives in a marker file instead.
//
// Local prebuilts still win when present (`native/sqlite_vec/prebuilt/<target>/`)
// — that is the maintainer path, so `build_local.sh` output can be tested
// before it is ever released. They are gitignored and `.pubignore`d; consumers
// only ever see the download path.
//
// The android `.so` is OUR rebuild from the amalgamation with 16 KB ELF
// LOAD-segment alignment (`-Wl,-z,max-page-size=16384`) for Android 15 / Play
// targetSdk 35+ (#319). The rest are asg017 upstream loadables, with the two
// Apple slices re-stamped to minos 13.0 (see build_local.sh). Regenerate
// them all with `native/sqlite_vec/build_local.sh`, then follow the release
// steps in that script's header.
import 'dart:io';
import 'dart:typed_data';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';

const _packageName = 'flutter_edge_ai_sqlite';

/// Logical CodeAsset name (the runtime resolves the bundled file by its
/// filename; this is just the asset identity inside the package).
const _assetName = 'src/native/vec0';

/// Bundle version — the upstream `sqlite-vec` release these bytes come from.
///
/// Same convention as the `native-v*` tags this repo already uses for LiteRT-LM
/// (`native-v0.16.0` carries upstream v0.16.0), including how it handles the
/// case the number alone cannot express: a REBUILD of an unchanged upstream
/// takes a letter suffix — `native-v0.12.0-a`, `-b`, `native-v0.13.1-a`.
///
/// The suffix is for RE-releasing: the bytes for a version already published
/// have changed and that tag cannot be reused. It is not a marker for "we
/// patched upstream" — this very bundle carries the 16 KB-alignment android
/// rebuild and two Apple `vtool` re-stamps and is still plainly `0.1.9`,
/// because `0.1.9` names the upstream these bytes were built FROM.
///
/// What must never happen is publishing different bytes under a version that
/// already shipped. The marker file (not the cache path) is keyed on this
/// string, so a consumer who already has the old bytes keeps them.
const _bundleVersion = '0.1.9';

const _releaseTag = 'native-sqlite-vec-v$_bundleVersion';
const _markerFileName = '.flutter_gemma_sqlite_vec_version';
const _releaseBase =
    'https://github.com/DenisovAV/flutter_edge_ai/releases/download/$_releaseTag';

/// SHA256 of each published archive.
///
/// A registered checksum is a PROMISE that the platform is supported: if the
/// archive then fails to arrive or fails to verify, that is a broken build and
/// the hook throws. A target absent from this map is one we ship nothing for
/// on purpose — the build proceeds without the CodeAsset.
///
/// These sums must equal both the bytes GitHub serves and the
/// `checksums_sqlite_vec.txt` published alongside them on the release. A stale
/// txt sent a user down the wrong path while debugging a mismatch (#316).
const Map<String, String> _checksums = {
  'sqlite-vec-android_arm64.tar.gz':
      'c9bbff1b96af70d95c1b72feb22e8e14c1e992371f0422487693fb301c58c71b',
  'sqlite-vec-ios_arm64.tar.gz':
      '1d78726208dd730fb0cb600720a3fc8162a3be44505b88f167b1ec62e948fb62',
  'sqlite-vec-ios_sim_arm64.tar.gz':
      '5a156be144658f96a84cb9e5d74485e5a8934795e9f8875dea2e55e9a3d5abca',
  'sqlite-vec-linux_arm64.tar.gz':
      'a1d440391722a51b265ff20d911fa2eca930248596acc54d1b5030428b6eda92',
  'sqlite-vec-linux_x86_64.tar.gz':
      '45f10babcc5f771b5600913ecc57cafec6c943f60cb4c74ca29b15f8e9cbf18c',
  'sqlite-vec-macos_arm64.tar.gz':
      'd27399725b74b8ecf35de42bfc10b909cff4c9318786b85476ab7a5e7b5e6cc3',
  'sqlite-vec-windows_x86_64.tar.gz':
      'b9817ea1d734778dfbfdc1df8253ebcfb89bac3106b3b0e6cd99937a7ba6df86',
};

String _archiveName(String dirName) => 'sqlite-vec-$dirName.tar.gz';

/// The version marker this hook keeps in its download cache and what it
/// holds. Public for the hook's tests, which seed a cache.
const cacheMarker = (fileName: _markerFileName, version: _bundleVersion);

// ============================================================================
// Per-platform name resolution
// ============================================================================

/// Resolve the prebuilt directory name for (OS, arch, iOS sdk). iOS
/// distinguishes device vs simulator via IOSSdk.
String? _prebuiltDirName(OS os, Architecture arch, {IOSSdk? iOSSdk}) {
  if (os == OS.iOS) {
    if (arch != Architecture.arm64) return null; // arm64 only
    return iOSSdk == IOSSdk.iPhoneSimulator ? 'ios_sim_arm64' : 'ios_arm64';
  }
  final archName = switch (arch) {
    Architecture.arm64 => 'arm64',
    Architecture.x64 => 'x86_64',
    _ => null,
  };
  if (archName == null) return null;
  final osName = switch (os) {
    OS.macOS => 'macos',
    OS.linux => 'linux',
    OS.windows => 'windows',
    OS.android => 'android',
    _ => null,
  };
  if (osName == null) return null;
  return '${osName}_$archName';
}

/// Bundled filename the runtime loader expects, keeping parity with the
/// litert convention: `lib<name>.so` on Unix-like, `lib<name>.dylib` on Apple,
/// `<name>.dll` on Windows. The published archives use this exact name (see
/// `native/sqlite_vec/build_local.sh`).
String _bundledFileName(OS os) => switch (os) {
  OS.windows => 'vec0.dll',
  OS.macOS || OS.iOS => 'libvec0.dylib',
  _ => 'libvec0.so',
};

// ============================================================================
// Cache
// ============================================================================

/// Cache root for downloaded archives: `<base>/sqlite_vec`.
///
/// NAMESPACED but not versioned, matching `onnx_genai/` and `qdrant_edge/`
/// already on disk. Staleness is handled by [_markerFile] plus an explicit
/// wipe, which is this repo's convention and what
/// `hostNativeLibraryCandidates(cacheNamespace:)` — the shared locator the
/// host-side tests use — knows how to find. Putting the version in the path
/// instead works, but only the hook would know the layout: the locator would
/// look under `sqlite_vec/<target>/`, find nothing, and every store suite would
/// skip itself.
Directory _cacheRoot() {
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
  final Directory base;
  if (Platform.isWindows) {
    final localAppData =
        Platform.environment['LOCALAPPDATA'] ?? '$home\\AppData\\Local';
    base = Directory('$localAppData\\flutter_gemma\\native');
  } else if (Platform.isMacOS) {
    base = Directory('$home/Library/Caches/flutter_gemma/native');
  } else {
    base = Directory('$home/.cache/flutter_gemma/native');
  }
  return Directory('${base.path}${Platform.pathSeparator}sqlite_vec');
}

/// Records which bundle version populated [_cacheRoot].
File _markerFile() =>
    File('${_cacheRoot().path}${Platform.pathSeparator}$_markerFileName');

/// Drops cached libraries left by a DIFFERENT bundle version.
///
/// Without this the cache path — which carries no version — would keep serving
/// the previous release's files forever: the archive is only downloaded when
/// the library is absent, so a version bump alone would never be noticed. Same
/// Same idea as `_invalidateBundleCacheIfStale` in the litertlm hook, with a
/// simpler marker: that one carries JSON `{version, owner}` because three
/// packages share its bundle, and it treats a plain-text marker as LEGACY.
/// Nothing shares this one.
void _invalidateCacheIfStale() {
  final marker = _markerFile();
  final cached = marker.existsSync() ? marker.readAsStringSync().trim() : null;
  if (cached == _bundleVersion) return;

  final root = _cacheRoot();
  if (root.existsSync()) {
    for (final entry in root.listSync()) {
      // Only OUR per-platform directories, matched by name — litertlm filters
      // the same way. A bare "every subdirectory" also swept `.tmp-<target>-
      // <pid>`, which is a CONCURRENT invocation's staging directory: hooks run
      // per target, so an iOS-device and iOS-simulator build sharing one $HOME
      // could have one wipe the other's half-extracted archive mid-rename. The
      // victim then failed with "archive extracted but libvec0 is not in it",
      // blaming the release for a local race.
      if (entry is! Directory) continue;
      if (!_targetDirName.hasMatch(
        entry.uri.pathSegments.where((p) => p.isNotEmpty).last,
      )) {
        continue;
      }
      entry.deleteSync(recursive: true);
    }
    if (cached != null) {
      stderr.writeln(
        'flutter_edge_ai_sqlite: dropped cached sqlite-vec $cached '
        '(now pinned to $_bundleVersion)',
      );
    }
  }
  if (marker.existsSync()) marker.deleteSync();
}

/// The per-platform subdirectory names this hook owns inside [_cacheRoot].
final _targetDirName = RegExp(r'^(android|ios|linux|macos|windows)_');

bool _hasLib(Directory dir, OS os) => File(
  '${dir.path}${Platform.pathSeparator}${_bundledFileName(os)}',
).existsSync();

/// Local prebuilt first (the maintainer path — `build_local.sh` output is
/// testable before it is released), then the download cache.
Directory _localPrebuiltDir(String dirName, Uri packageRoot) =>
    Directory.fromUri(
      packageRoot.resolve('native/sqlite_vec/prebuilt/$dirName/'),
    );

Directory? _resolveLibDir(String dirName, Uri packageRoot, OS os) {
  final localDir = _localPrebuiltDir(dirName, packageRoot);
  if (requireCompleteOverride(_packageName, localDir, [_bundledFileName(os)])) {
    return localDir;
  }

  final cacheDir = Directory('${_cacheRoot().path}/$dirName');
  if (_hasLib(cacheDir, os)) return cacheDir;

  return null;
}

// ============================================================================
// Download + verify + extract
// ============================================================================

Future<Directory?> _downloadAndExtract(String dirName, OS os) async {
  final archiveName = _archiveName(dirName);
  final expectedChecksum = _checksums[archiveName];
  if (expectedChecksum == null) {
    // No checksum registered — the ONLY legitimate reason this returns null.
    // The build proceeds without the CodeAsset and the runtime fails at first
    // use with a clear dlopen error. Every other failure below THROWS: a
    // registered checksum promises the platform is supported, so failing to
    // produce the library is a broken build, not a skip — and a hook that
    // returns null there reports success, ships an app with no native library,
    // and surfaces as an opaque crash on the user's device (#316's shape).
    return null;
  }

  final cacheRoot = _cacheRoot();
  final targetDir = Directory('${cacheRoot.path}/$dirName');
  final archiveFile = File('${cacheRoot.path}/$archiveName');

  try {
    if (!cacheRoot.existsSync()) cacheRoot.createSync(recursive: true);

    final url = '$_releaseBase/$archiveName';
    stderr.writeln(
      'flutter_edge_ai_sqlite: downloading sqlite-vec $_bundleVersion '
      'for $dirName from $url ...',
    );

    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode != 200) {
        throw StateError(
          'flutter_edge_ai_sqlite: could not download sqlite-vec for '
          '$dirName — HTTP ${response.statusCode} from $url.\n'
          'This platform HAS a registered checksum, so the archive is expected '
          'to exist. Check network access to github.com, or that release tag '
          '"$_releaseTag" still carries $archiveName.',
        );
      }
      final sink = archiveFile.openWrite();
      await response.pipe(sink);
    } finally {
      client.close();
    }

    final bytes = await archiveFile.readAsBytes();
    final actualChecksum = sha256.convert(bytes).toString();
    if (actualChecksum != expectedChecksum) {
      archiveFile.deleteSync();
      // An integrity failure has no benign reading, so this is the one case
      // that must never degrade to "build succeeded". It means the bytes
      // GitHub served are not the bytes this package version was built against
      // — a re-uploaded tag (#316), a corrupted transfer, or a MITM.
      throw StateError(
        'flutter_edge_ai_sqlite: CHECKSUM MISMATCH for $archiveName.\n'
        '  expected $expectedChecksum\n'
        '  actual   $actualChecksum\n'
        'The archive served by $_releaseBase does not match what sqlite-vec '
        '$_bundleVersion was pinned to. Re-run to rule out a corrupt transfer; '
        'if it persists, the release asset was replaced after publication and '
        'the pin can no longer be satisfied — do NOT work around it by '
        'clearing the checksum.',
      );
    }

    // Extract into a sibling temp dir on the SAME filesystem, then rename into
    // place. A torn extract leaves only the temp dir, never a half-populated
    // targetDir that the next run would mistake for a complete one.
    final tmpDir = Directory('${cacheRoot.path}/.tmp-$dirName-$pid');
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    tmpDir.createSync(recursive: true);
    try {
      final result = await Process.run('tar', [
        '-xzf',
        archiveFile.path,
        '-C',
        tmpDir.path,
      ]);
      if (result.exitCode != 0) {
        throw StateError(
          'flutter_edge_ai_sqlite: failed to extract $archiveName '
          '(tar exit ${result.exitCode}): ${result.stderr}',
        );
      }
      if (!_hasLib(tmpDir, os)) {
        throw StateError(
          'flutter_edge_ai_sqlite: $archiveName extracted but '
          '${_bundledFileName(os)} is not in it. The archive on $_releaseTag '
          'is not the one this hook expects.',
        );
      }
      if (targetDir.existsSync()) targetDir.deleteSync(recursive: true);
      tmpDir.renameSync(targetDir.path);
    } finally {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    }

    archiveFile.deleteSync();
    // The marker is written by the caller, once a target has resolved by
    // EITHER path — see the note there.
    stderr.writeln(
      'flutter_edge_ai_sqlite: sqlite-vec $dirName ready (checksum verified)',
    );
    return targetDir;
  } on StateError {
    rethrow;
  } catch (e) {
    throw StateError(
      'flutter_edge_ai_sqlite: could not prepare sqlite-vec for $dirName: $e',
    );
  }
}

// ============================================================================
// Apple minimum-OS gate
// ============================================================================

/// Throws unless [lib] is an iOS Mach-O declaring minos 13.0.
///
/// Flutter hardcodes `MinimumOSVersion 13.0` into the Native-Assets framework
/// wrapper it generates for iOS (`targetIOSVersion` in flutter_tools'
/// `ios/native_assets.dart` — verified against Flutter 3.44.0; it has moved
/// 11 -> 12 -> 13 historically). App Store Connect compares each framework's
/// BINARY against ITS OWN wrapper plist, so any other value is ITMS-90208
/// whatever the app's deployment target is. macOS is exempt: its Native-Assets
/// wrapper never gets the key at all.
///
/// This runs HERE, on the bytes about to be registered, rather than only in a
/// host test. The previous guard read a directory the release is packed from,
/// which meant it ran on a maintainer's machine or not at all — the same shape
/// as the bug it was written for, where normalization protected a tarball
/// nobody consumes while the shipped bytes went unchecked. Running it in the
/// hook makes CI's iOS build the enforcement point.
void _assertIosMinos(File lib, IOSSdk? sdk) {
  const lcVersionMinIphoneos = 0x25;
  const lcBuildVersion = 0x32;
  final wantPlatform = sdk == IOSSdk.iPhoneSimulator
      ? 7
      : 2; // IOSSIMULATOR/IOS

  final b = ByteData.sublistView(lib.readAsBytesSync());
  if (b.lengthInBytes < 32) {
    throw StateError('flutter_edge_ai_sqlite: ${lib.path} is not a Mach-O.');
  }
  final ncmds = b.getUint32(16, Endian.little);
  var off = 32;
  for (var i = 0; i < ncmds; i++) {
    if (off + 8 > b.lengthInBytes) break;
    final cmd = b.getUint32(off, Endian.little);
    final size = b.getUint32(off + 4, Endian.little);
    if (size == 0) break;
    if (cmd == lcBuildVersion && off + 16 <= b.lengthInBytes) {
      final platform = b.getUint32(off + 8, Endian.little);
      final v = b.getUint32(off + 12, Endian.little);
      final minos = '${v >> 16}.${(v >> 8) & 0xff}';
      if (platform != wantPlatform || minos != '13.0') {
        throw StateError(
          'flutter_edge_ai_sqlite: ${lib.path} declares platform $platform '
          'minos $minos; expected platform $wantPlatform minos 13.0. An iOS '
          'slice with any other value is App Store rejection ITMS-90208. '
          'Re-run native/sqlite_vec/build_local.sh, which normalizes it, and '
          're-release under a new tag.',
        );
      }
      return;
    }
    if (cmd == lcVersionMinIphoneos) {
      throw StateError(
        'flutter_edge_ai_sqlite: ${lib.path} carries the legacy '
        'LC_VERSION_MIN_IPHONEOS instead of LC_BUILD_VERSION. That is what '
        "asg017's upstream tarball ships; build_local.sh re-stamps it. This "
        'binary was not normalized.',
      );
    }
    off += size;
  }
  throw StateError(
    'flutter_edge_ai_sqlite: ${lib.path} has no version load command, so its '
    'minimum OS cannot be checked. Refusing to bundle it.',
  );
}

// ============================================================================
// Entry point
// ============================================================================

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;

    final codeConfig = input.config.code;
    final os = codeConfig.targetOS;

    // Native platforms only — web uses the custom vec0 wasm (dart:ffi is
    // blocked in WASM).
    if (os != OS.macOS &&
        os != OS.linux &&
        os != OS.windows &&
        os != OS.iOS &&
        os != OS.android) {
      return;
    }

    final arch = codeConfig.targetArchitecture;
    final iOSSdk = os == OS.iOS ? codeConfig.iOS.targetSdk : null;
    final dirName = _prebuiltDirName(os, arch, iOSSdk: iOSSdk);
    if (dirName == null) {
      return; // unsupported target — runtime fails with a clear dlopen error
    }

    _invalidateCacheIfStale();

    var libDir = _resolveLibDir(dirName, input.packageRoot, os);
    libDir ??= await _downloadAndExtract(dirName, os);
    if (libDir == null) return; // nothing registered for this target

    // Record the pin whenever a target resolves, not only when it was
    // downloaded. With the write confined to the download path, a local
    // prebuilt left the marker absent, so the NEXT target read `null !=
    // _bundleVersion` and wiped every cached directory — silently, since the
    // "dropped cached X" line is suppressed when there was no previous value.
    // One local prebuilt meant re-downloading every other target on every
    // build.
    _markerFile().parent.createSync(recursive: true);
    _markerFile().writeAsStringSync(_bundleVersion);

    final srcUri = libDir.uri.resolve(_bundledFileName(os));
    if (os == OS.iOS) _assertIosMinos(File.fromUri(srcUri), iOSSdk);

    // APPLE-ONLY staging (Xcode "Cycle inside Flutter Assemble"): copy the
    // dylib into the hook's outputDirectory so the registered output asset
    // does not live inside the directory we also declare as an input.
    // Windows/Linux register straight from the resolved dir. Mirrors the
    // litertlm hook, including the reason staging stops at Apple.
    Uri stage(Uri uri) {
      if (os != OS.macOS && os != OS.iOS) return uri;
      final src = File.fromUri(uri);
      final destUri = input.outputDirectory.resolve(uri.pathSegments.last);
      final dest = File.fromUri(destUri);
      // Compare CONTENT, not length: the staged directory is named after the
      // build CONFIG alone, so it is reused across an upgrade and across a
      // local rebuild, and a size-only guard keeps the previous binary
      // whenever the replacement happens to be the same size.
      if (!dest.existsSync() || !_sameBytes(src, dest)) {
        dest.parent.createSync(recursive: true);
        src.copySync(destUri.toFilePath());
      }
      return destUri;
    }

    output.assets.code.add(
      CodeAsset(
        package: _packageName,
        name: _assetName,
        linkMode: DynamicLoadingBundled(),
        file: stage(srcUri),
      ),
    );
    // The FILE, not its directory: a directory dependency is hashed as the
    // sorted list of child NAMES only, so it cannot see a library change.
    output.dependencies.add(srcUri);
    // …and the branch that did NOT win, because otherwise this only notices a
    // rewrite of the file already in use — not a change in WHICH file wins.
    // If the cache resolved and the maintainer then runs build_local.sh, no
    // recorded hash moves, the hook is skipped, and the fresh local library is
    // ignored until `flutter clean`. That is this hook's own bug class on the
    // other branch of the same `if`.
    //
    // Watched whether or not it exists yet; a missing one through its nearest
    // existing ancestor (see [watchableAncestor]).
    output.dependencies.add(
      watchableAncestor(_localPrebuiltDir(dirName, input.packageRoot)).uri,
    );
  });
}

/// Byte-for-byte comparison of two existing files.
///
/// `stage()` compares CONTENT rather than `lengthSync()`. The staged directory
/// is named after the build CONFIG alone — no package version, no package root
/// — so the same path is reused across an upgrade and across a local native
/// rebuild. A size-only guard therefore keeps the previous binary whenever the
/// replacement happens to be the same size, which is exactly what re-stamping
/// a Mach-O load command produces.
///
/// Byte-identical in `flutter_edge_ai_litertlm` and `flutter_edge_ai_onnx`; the
/// packages publish independently and cannot share it.
bool _sameBytes(File a, File b) {
  if (a.lengthSync() != b.lengthSync()) return false;
  final x = a.readAsBytesSync();
  final y = b.readAsBytesSync();
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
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
