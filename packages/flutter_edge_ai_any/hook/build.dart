// Native Assets hook for flutter_edge_ai_any.
//
// Registers libany_shim (native/any_shim: a Go c-shared library over
// any-sync-sdk and any-store) as the CodeAsset the @Native bindings in
// lib/src/ffi/any_shim_bindings.dart resolve by asset id.
//
// The libraries come from a versioned GitHub Release (`native-any-v<X>`),
// checked against the SHA256 pinned below before they are extracted: the
// shape flutter_edge_ai_sqlite uses for sqlite-vec, whose hook this one is
// adapted from (its comments explain the cache marker, the Apple-only
// stage() and the dependency on the local prebuilt directory; they apply
// here unchanged).
//
// A local build wins when present (`native/any_shim/prebuilt/<target>/`, the
// output of `native/any_shim/build.sh <target>`). That is the maintainer
// path: a build can be tested before it is released. The prebuilt
// directory is gitignored and .pubignored.
import 'dart:io';
import 'dart:typed_data';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';

const _packageName = 'flutter_edge_ai_any';

/// The asset id of the bindings' @DefaultAsset, minus `package:<name>/`.
const _assetName = 'src/ffi/any_shim_bindings.dart';

/// The libany_shim release these bytes are (`shimVersion` in
/// native/any_shim/shim.go). It follows the any-sync-sdk version the shim is
/// built on: the first build on an SDK version carries it bare (`0.8.3` on
/// any-sync-sdk v0.8.3), every later build on it adds a letter (`0.8.3-a`,
/// `0.8.3-b`), also for an ABI change; the any-store version is in go.mod
/// and in `any_shim_version()`. Different bytes under a tag a published
/// package pins are never uploaded.
const _bundleVersion = '0.8.3';

const _releaseTag = 'native-any-v$_bundleVersion';
const _markerFileName = '.flutter_edge_ai_any_shim_version';
const _releaseBase =
    'https://github.com/DenisovAV/flutter_edge_ai/releases/download/$_releaseTag';

/// SHA256 of each published archive (`checksums_any_shim.txt` on the
/// release carries the same). A registered checksum promises the platform:
/// a missing or mismatching archive then fails the build.
const Map<String, String> _checksums = {
  'any-shim-android_arm64.tar.gz':
      'd08b9d548c08fcbc2c192770c007831d31c4070632bad123d6427ad9a58a6909',
  'any-shim-ios_arm64.tar.gz':
      '33007866740979938007fa477070ea4cba1026cce06d8e4c32bb8462aea58e19',
  'any-shim-ios_sim_arm64.tar.gz':
      'a6a59ab6ec7fe166bf73758b289a72ba09a9f04c22513320ebdcdf8cc92afb0a',
  'any-shim-linux_arm64.tar.gz':
      'ddf8d83247f4b4acaad485c5feceb6b4669d5e672d808a66a7eb37e5093b2b9b',
  'any-shim-linux_x86_64.tar.gz':
      '22694e6043fbdedd1b16bcd16b24be063c347334704921308032a72765d8bedd',
  'any-shim-macos_arm64.tar.gz':
      '0963452479fed47a9335433c971049335a134c594c594b2a5e3929540f891095',
  'any-shim-windows_x86_64.tar.gz':
      '483759c9023beda5c2d9560587777050005e579c5df65397969d3f4f201018d1',
};

String _archiveName(String dirName) => 'any-shim-$dirName.tar.gz';

/// The version marker this hook keeps in its download cache and what it
/// holds. Public for the hook's tests, which seed a cache.
const cacheMarker = (fileName: _markerFileName, version: _bundleVersion);

/// The sha256 the archive for [dirName] is pinned to, `null` for a target
/// with no archive. Public for the hook's tests, which seed a cache.
String? pinnedArchiveSha256(String dirName) =>
    _checksums[_archiveName(dirName)];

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

/// The library's file name inside each archive (native/any_shim/build.sh).
String _bundledFileName(OS os) => switch (os) {
  OS.windows => 'any_shim.dll',
  OS.macOS || OS.iOS => 'libany_shim.dylib',
  _ => 'libany_shim.so',
};

// ============================================================================
// Cache
// ============================================================================

/// Cache root for downloaded archives: `<base>/any_shim`.
///
/// NAMESPACED but not versioned, matching `onnx_genai/` and `qdrant_edge/`
/// already on disk. Staleness is handled by [_markerFile] plus an explicit
/// wipe, which is this repo's convention and what
/// `hostNativeLibraryCandidates(cacheNamespace:)` — the shared locator the
/// host-side tests use — knows how to find. Putting the version in the path
/// instead works, but only the hook would know the layout: the locator would
/// look under `any_shim/<target>/` and find nothing.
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
  return Directory('${base.path}${Platform.pathSeparator}any_shim');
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
      // victim then failed with "archive extracted but the library is not in it",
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
        'flutter_edge_ai_any: dropped cached libany_shim $cached '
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

/// Local prebuilt first (the maintainer path — `build.sh` output is
/// testable before it is released), then the download cache.
Directory _localPrebuiltDir(String dirName, Uri packageRoot) =>
    Directory.fromUri(
      packageRoot.resolve('native/any_shim/prebuilt/$dirName/'),
    );

Directory? _resolveLibDir(String dirName, Uri packageRoot, OS os) {
  final localDir = _localPrebuiltDir(dirName, packageRoot);
  if (requireCompleteOverride(_packageName, localDir, [_bundledFileName(os)])) {
    return localDir;
  }

  final cacheDir = Directory('${_cacheRoot().path}/$dirName');
  if (_hasLib(cacheDir, os)) {
    if (cacheMatchesPin(cacheDir, _checksums[_archiveName(dirName)])) {
      return cacheDir;
    }
    // Extracted from another archive than the one pinned now: a rebuild
    // under the same version (the version marker alone cannot tell), or a
    // hook that did not record digests yet. Fetched again; not deleted here:
    // two hook runs (one per target) may both find it stale, and the
    // download's temp-and-rename replaces it without either deleting what
    // the other just returned.
    stderr.writeln(
      'flutter_edge_ai_any: cached libany_shim for $dirName is not from the '
      'pinned archive; downloading it again',
    );
  }

  return null;
}

/// The file in a cached target directory that names the sha256 of the
/// archive it was extracted from.
const archiveDigestFileName = '.archive_sha256';

/// Whether [dir] was extracted from the archive whose sha256 is
/// [expectedSha]: the version marker covers the whole cache, this covers
/// the bytes, so a rebuild published under the same version is not served
/// from an older extraction. No pin, no digest file or another digest:
/// false.
bool cacheMatchesPin(Directory dir, String? expectedSha) {
  if (expectedSha == null) return false;
  final f = File('${dir.path}${Platform.pathSeparator}$archiveDigestFileName');
  return f.existsSync() && f.readAsStringSync().trim() == expectedSha;
}

/// Moves a verified extraction [tmpDir] into [targetDir]. A target another
/// hook run already filled from the pinned archive is kept as it is: that
/// run may have returned it, and deleting it would pull the file from under
/// its build.
void placeExtraction(
  Directory tmpDir,
  Directory targetDir,
  String expectedSha,
  bool Function(Directory) hasLib,
) {
  bool verified() =>
      hasLib(targetDir) && cacheMatchesPin(targetDir, expectedSha);
  if (verified()) return;
  if (targetDir.existsSync()) {
    try {
      targetDir.deleteSync(recursive: true);
    } on PathNotFoundException {
      // Another hook run replaced it first.
    }
  }
  try {
    tmpDir.renameSync(targetDir.path);
  } on FileSystemException {
    // Another run put its (identical, checksum-verified) extraction in
    // place between the delete and the rename: use that one.
    if (!verified()) rethrow;
  }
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
    stderr.writeln(
      'flutter_edge_ai_any: no libany_shim for $dirName — $_releaseTag pins '
      'no archive for it and there is no local build. Build one with '
      'native/any_shim/build.sh $dirName.',
    );
    return null;
  }

  final cacheRoot = _cacheRoot();
  final targetDir = Directory('${cacheRoot.path}/$dirName');
  // Per process: two builds (two worktrees, two apps) that download one
  // target at once must not write into one file.
  final archiveFile = File('${cacheRoot.path}/.$archiveName.$pid');

  if (!cacheRoot.existsSync()) cacheRoot.createSync(recursive: true);
  // One download per target at a time across processes (two worktrees,
  // two apps): the second waits, then finds the first one's extraction.
  final lock = File(
    '${cacheRoot.path}/.$dirName.lock',
  ).openSync(mode: FileMode.append);
  try {
    lock.lockSync(FileLock.blockingExclusive);
    if (_hasLib(targetDir, os) &&
        cacheMatchesPin(targetDir, expectedChecksum)) {
      return targetDir;
    }

    final url = '$_releaseBase/$archiveName';
    stderr.writeln(
      'flutter_edge_ai_any: downloading libany_shim $_bundleVersion '
      'for $dirName from $url ...',
    );

    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode != 200) {
        throw StateError(
          'flutter_edge_ai_any: could not download libany_shim for '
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
        'flutter_edge_ai_any: CHECKSUM MISMATCH for $archiveName.\n'
        '  expected $expectedChecksum\n'
        '  actual   $actualChecksum\n'
        'The archive served by $_releaseBase does not match what libany_shim '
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
          'flutter_edge_ai_any: failed to extract $archiveName '
          '(tar exit ${result.exitCode}): ${result.stderr}',
        );
      }
      if (!_hasLib(tmpDir, os)) {
        throw StateError(
          'flutter_edge_ai_any: $archiveName extracted but '
          '${_bundledFileName(os)} is not in it. The archive on $_releaseTag '
          'is not the one this hook expects.',
        );
      }
      File(
        '${tmpDir.path}${Platform.pathSeparator}$archiveDigestFileName',
      ).writeAsStringSync(actualChecksum);
      placeExtraction(
        tmpDir,
        targetDir,
        expectedChecksum,
        (d) => _hasLib(d, os),
      );
    } finally {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    }

    archiveFile.deleteSync();
    // The marker is written by the caller, once a target has resolved by
    // EITHER path — see the note there.
    stderr.writeln(
      'flutter_edge_ai_any: libany_shim $dirName ready (checksum verified)',
    );
    return targetDir;
  } on StateError {
    rethrow;
  } catch (e) {
    throw StateError(
      'flutter_edge_ai_any: could not prepare libany_shim for $dirName: $e',
    );
  } finally {
    // A failed download leaves no archive behind (each run names its own).
    if (archiveFile.existsSync()) archiveFile.deleteSync();
    lock.closeSync(); // releases the lock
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
    throw StateError('flutter_edge_ai_any: ${lib.path} is not a Mach-O.');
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
          'flutter_edge_ai_any: ${lib.path} declares platform $platform '
          'minos $minos; expected platform $wantPlatform minos 13.0. An iOS '
          'slice with any other value is App Store rejection ITMS-90208. '
          'Rebuild it with native/any_shim/build.sh, which stamps 13.0, and '
          're-release under a new tag.',
        );
      }
      return;
    }
    if (cmd == lcVersionMinIphoneos) {
      throw StateError(
        'flutter_edge_ai_any: ${lib.path} carries the legacy '
        'LC_VERSION_MIN_IPHONEOS instead of LC_BUILD_VERSION; '
        'native/any_shim/build.sh does not produce that. This binary was not '
        'built by it.',
      );
    }
    off += size;
  }
  throw StateError(
    'flutter_edge_ai_any: ${lib.path} has no version load command, so its '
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

    // Native platforms only: there is no web build of any-sync.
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
      // E.g. armeabi-v7a, which Flutter builds for Android by default.
      stderr.writeln(
        'flutter_edge_ai_any: no libany_shim for ${os.name} ${arch.name}; '
        'this app will fail at the first any-sync call on such a device.',
      );
      return;
    }

    // Watch the local prebuilt directory on every path, the empty one too:
    // a hook output with no dependency is never rebuilt, so a library built
    // with build.sh after a run that found none would be ignored until
    // `flutter clean`.
    output.dependencies.add(
      watchableAncestor(_localPrebuiltDir(dirName, input.packageRoot)).uri,
    );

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
    // A change in WHICH file wins is seen through the local prebuilt
    // directory, a dependency since before the lookup.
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
