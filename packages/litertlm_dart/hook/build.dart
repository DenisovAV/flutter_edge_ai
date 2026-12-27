import 'dart:io';
import 'dart:typed_data';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
// The hook's helpers live in lib/src/hook/, not hook/src/: pub.dev accepts
// only hook/build.dart under hook/ ("Hook files are experimental").
import 'package:litertlm_dart/src/hook/download.dart';
import 'package:litertlm_dart/src/hook/gpu_artisan_runtime.dart';
import 'package:litertlm_dart/src/hook/legacy_user_defines.dart';
import 'package:litertlm_dart/src/hook/macos_companions.dart';
import 'package:litertlm_dart/src/hook/macos_stager_stub.dart';
import 'package:litertlm_dart/src/hook/mediatek_runtime.dart';
import 'package:litertlm_dart/src/hook/nvidia_runtime.dart';
import 'package:litertlm_dart/src/hook/qairt_linux.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart';
import 'package:litertlm_dart/src/hook/unsupported_target.dart';
import 'package:litertlm_dart/src/runtime/gpu_artisan.dart';
import 'package:litertlm_dart/src/runtime/native_release.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:hooks/hooks.dart';

const _packageName = 'litertlm_dart';

/// This build's defines: `hooks.user_defines.litertlm_dart` (a define left
/// under the old key fails the build, legacy_user_defines.dart).
late HookInputUserDefines _defines;

/// Whether the boolean define [define] is on ([readBoolUserDefine]).
bool _flag(String define) => readBoolUserDefine(_defines[define], define);

/// [define]'s value as a path, resolved against the pubspec that set it; a
/// value that is not a string fails the build.
Uri? _pathDefine(String define) {
  final raw = _defines[define];
  if (raw != null && raw is! String) {
    throw FormatException(
      'hooks.user_defines.$_packageName.$define must be a path string',
    );
  }
  return _defines.path(define);
}

// ============================================================================
// The native release
// ============================================================================

// LiteRT-LM and its companions, from this package's native release
// ([liteRtLmNativeReleaseTag]; what each release carries is in its GitHub
// release notes), one archive per platform directory:
// `litertlm-<dirName>.tar.gz`.

const _releaseBase =
    'https://github.com/DenisovAV/flutter_edge_ai/releases/download/$liteRtLmNativeReleaseTag';

/// The sums of the assets GitHub serves, equal to the release's
/// `checksums_litertlm.txt`. What each archive must and must not carry is
/// gated by native/litert_lm/verify_tarball_manifest.sh.
const _checksums = {
  'litertlm-linux_x86_64.tar.gz':
      '91680ad7c7f795b4315ba974fe1143f7784364559ea7ca64599e882281f5135d',
  'litertlm-linux_arm64.tar.gz':
      '51cd2060b536adec744a04e33b52fdbead09806db9699a9521308f2b0beb0e19',
  'litertlm-windows_x86_64.tar.gz':
      '9c43703f0a2c6d85717c70488ba69917aa1c11eacea476fb438d779554e0e30b',
  'litertlm-macos_arm64.tar.gz':
      '82450363fb74b90a059e26d5c55057cbcad08699ddc9a1d7a946369dbd50e1fb',
  'litertlm-ios_arm64.tar.gz':
      '7946657e140cc07496c36320e9442b9d764abf3b8bcfdec78063fa80c3ca58ae',
  'litertlm-ios_sim_arm64.tar.gz':
      'c191b68530f60629a8c2c3ad306bfa16b21fdd5fa03cbf51d5c1f37e023b7838',
  'litertlm-android_arm64.tar.gz':
      'f18931335a7ccb45f4e4a39de1e9b49f8b8c4c5ecea06244a61bfb395d9256eb',
};

String _archiveName(String dirName) => 'litertlm-$dirName.tar.gz';

/// The main library, registered with StreamProxy on every platform.
const _mainLibName = 'LiteRtLm';

/// Registered beside [_mainLibName] where the archive carries them (Linux and
/// Windows). macOS and iOS carry none: the Metal accelerator is inside
/// libLiteRtLm.
const _companions = [
  'LiteRtWebGpuAccelerator', // Linux/Windows GPU (WebGPU → Vulkan/DX12)
  'LiteRt', // Linux/Windows core runtime
  'webgpu_dawn', // Linux/Windows Dawn WebGPU
];

/// Windows only. LiteRtLm.dll imports its companions under their original
/// names with a `lib` prefix, which Native Assets does not use on Windows, so
/// both names are registered. Plus the DirectX shader compiler (WebGPU on
/// D3D12) and the Intel NPU stack.
const _windowsExtraLibs = [
  'libLiteRt',
  'libLiteRtWebGpuAccelerator',
  'dxil',
  'dxcompiler',
  // One set with the Windows workflow's `$ovWanted`: see intelNpuLibs.
  ...intelNpuLibs,
];

// ============================================================================
// Per-platform name resolution
// ============================================================================

/// Resolve prebuilt directory name for the given OS + architecture.
/// iOS distinguishes device vs simulator via IOSSdk.
String? _prebuiltDirName(OS os, Architecture arch, {IOSSdk? iOSSdk}) {
  if (os == OS.iOS) {
    // Only arm64 is supported. On Apple Silicon Macs, Flutter still invokes
    // the hook for x86_64 simulator slices; returning null skips them so
    // Native Assets's lipo step doesn't try to merge two arm64-only inputs
    // and fail with "same architectures and can't be in the same fat file".
    if (arch != Architecture.arm64) return null;
    if (iOSSdk == IOSSdk.iPhoneSimulator) {
      return 'ios_sim_arm64';
    }
    return 'ios_arm64';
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

// ============================================================================
// Cache layout
// ============================================================================

/// Platform-appropriate base directory for all native caches: the release's
/// archives one level down, per release tag ([_cacheRoot]); the NPU runtimes'
/// caches beside it.
Directory _cacheBaseDir() => Directory(_cacheBasePath('litertlm_dart'));

/// `<the OS's per-user cache>/<name>/native`.
String _cacheBasePath(String name) {
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
  if (Platform.isWindows) {
    final localAppData =
        Platform.environment['LOCALAPPDATA'] ?? '$home\\AppData\\Local';
    return '$localAppData\\$name\\native';
  }
  if (Platform.isMacOS) return '$home/Library/Caches/$name/native';
  return '$home/.cache/$name/native';
}

/// The per-platform directories of the native release: one directory per
/// release tag, so two tags never share files.
Directory _cacheRoot() =>
    Directory('${_cacheBaseDir().path}/$liteRtLmNativeReleaseTag');

// ============================================================================
// Dynamic-library file naming
// ============================================================================

/// Dylib filename for [name] on [os]: `lib<name>.so/dylib` on Unix-like
/// systems, `<name>.dll` on Windows. Every Unix-like target takes
/// the lib prefix.
String _dylibFileName(OS os, String name) {
  return switch (os) {
    OS.windows => '$name.dll',
    OS.macOS || OS.iOS => 'lib$name.dylib',
    _ => 'lib$name.so',
  };
}

/// Package-relative local prebuilt directory for [dirName].
String _localPrebuiltPath(String dirName) =>
    'native/litert_lm/prebuilt/$dirName/';

/// Try to resolve libs from a directory. Search order:
///   1. local `native/litert_lm/prebuilt/<dirName>/` inside the package —
///      useful for in-tree development — when it holds every library of
///      [_overrideFiles]; one that exists without them all fails the build.
///   2. cached `<cacheRoot>/<dirName>/` ([_cacheRoot]) from a previous
///      `_downloadAndExtract`, when it holds the main library.
Directory? _resolveLibDir(String dirName, Uri packageRoot, OS os) {
  final localDir = Directory.fromUri(
    packageRoot.resolve(_localPrebuiltPath(dirName)),
  );
  if (requireCompleteOverride(_packageName, localDir, _overrideFiles(os))) {
    return localDir;
  }

  final cacheDir = Directory('${_cacheRoot().path}/$dirName');
  if (File(
    '${cacheDir.path}/${_dylibFileName(os, _mainLibName)}',
  ).existsSync()) {
    return cacheDir;
  }

  return null;
}

/// The libraries a local prebuilt override for [os] must hold: those this
/// hook registers from the directory it resolves, libLiteRtLm and
/// StreamProxy everywhere, the LiteRT runtime, accelerator and Dawn on Linux
/// and Windows, and the Windows extras. The NPU stacks an app opts into are
/// checked where they are registered.
List<String> _overrideFiles(OS os) => [
  for (final name in [
    _mainLibName,
    'StreamProxy',
    if (os == OS.linux || os == OS.windows) ..._companions,
    if (os == OS.windows) ..._windowsExtraLibs,
  ])
    _dylibFileName(os, name),
];

// ============================================================================
// Download + verify + extract
// ============================================================================

// Not downloadVerified (download.dart): its retries, timeouts and error texts
// differ from the ones this download has always given.
Future<Directory?> _downloadAndExtract(String dirName) async {
  final archiveName = _archiveName(dirName);
  final expectedChecksum = _checksums[archiveName];
  if (expectedChecksum == null) {
    // No checksum registered — the ONLY legitimate reason this function
    // returns null. Mirrors LiteRT-LM's behaviour for targets we ship nothing
    // for (android_x86_64). The build proceeds without this CodeAsset and the
    // runtime fails at first use with a clear "no such file" dlopen error.
    //
    // Every other failure below THROWS. A registered checksum is a promise
    // that this platform is supported, so failing to produce the library is a
    // broken build, not a skip — and a hook that returns null there completes
    // successfully, ships an app with no native library, and surfaces as an
    // opaque dlopen crash on the user's device (#316's shape).
    return null;
  }

  final cacheRoot = _cacheRoot();
  final targetDir = Directory('${cacheRoot.path}/$dirName');
  final archiveFile = File('${cacheRoot.path}/$archiveName');

  try {
    if (!cacheRoot.existsSync()) {
      cacheRoot.createSync(recursive: true);
    }

    final url = '$_releaseBase/$archiveName';
    stderr.writeln(
      'litertlm_dart: Downloading litertlm native libs from $url ...',
    );

    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode != 200) {
        throw StateError(
          'litertlm_dart: could not download litertlm native libs '
          'for $dirName — HTTP ${response.statusCode} from $url.\n'
          'This platform HAS a registered checksum, so the archive is expected '
          'to exist. Check network access to github.com, or that release tag '
          '"$liteRtLmNativeReleaseTag" still carries $archiveName.',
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
      // GitHub served are not the bytes this plugin version was built against
      // — a re-uploaded tag (#316), a corrupted transfer, or a MITM. Shipping
      // an app without the library, or with the wrong one, are both worse than
      // failing here.
      throw StateError(
        'litertlm_dart: CHECKSUM MISMATCH for $archiveName.\n'
        '  expected $expectedChecksum\n'
        '  actual   $actualChecksum\n'
        'The archive served by $_releaseBase does not match what '
        'litertlm $liteRtLmNativeVersion was pinned to. Re-run to rule '
        'out a corrupt transfer; if it persists, the release asset was '
        'replaced after publication and the pin can no longer be satisfied — '
        'do NOT work around it by clearing the checksum.',
      );
    }
    stderr.writeln('litertlm_dart: Checksum verified ($archiveName)');

    // Extract into a sibling temp dir on the SAME filesystem (under cacheRoot),
    // then atomically rename into place. A torn/interrupted extract leaves only
    // the temp dir (cleaned in finally), never a half-populated targetDir.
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
          'litertlm_dart: could not extract $archiveName for '
          'litertlm — tar exited ${result.exitCode}.\n'
          '${result.stderr}\n'
          'The download and its checksum both passed, so this is local: '
          'disk space or permissions. (A MISSING tar cannot reach this branch '
          'at all — Process.run raises ProcessException instead of returning a '
          'non-zero code — so do not read this as "tar not installed".)',
        );
      }
      if (targetDir.existsSync()) targetDir.deleteSync(recursive: true);
      tmpDir.renameSync(targetDir.path); // atomic on same FS
    } finally {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    }
    archiveFile.deleteSync();
    stderr.writeln('litertlm_dart: litertlm libs cached to ${targetDir.path}');
    return targetDir;
  } on StateError {
    // Already carries a crafted message — clean up and let it through.
    if (archiveFile.existsSync()) archiveFile.deleteSync();
    rethrow;
  } catch (e) {
    // Everything else, and this is the COMMON path: no network, DNS failure,
    // a proxy or firewall refusing github.com, TLS interception, a 429. Those
    // used to `return null` and now would surface as a bare SocketException
    // with a 17-frame stack and no guidance — the four crafted messages above
    // all cover rarer cases than this one.
    if (archiveFile.existsSync()) archiveFile.deleteSync();
    throw StateError(
      'litertlm_dart: could not fetch litertlm native libs for '
      '$dirName.\n'
      '  $e\n'
      'This platform is supported, so the build cannot continue without them.\n'
      '  - No network / restricted egress? The archives come from '
      'github.com/DenisovAV/flutter_edge_ai/releases (tag $liteRtLmNativeReleaseTag), '
      'not from pub.dev, so mirroring pub is not enough.\n'
      '  - Transient (GitHub 5xx or 429)? Re-run; there is no retry here.\n'
      '  - Working on the plugin itself? A complete '
      'native/litert_lm/prebuilt/$dirName/ is used before any download.',
    );
  }
}

// ============================================================================
// Register CodeAssets from the resolved libDir
// ============================================================================

/// Registers [file], staged ([_registerNativeLibs]' `stage`), as the code
/// asset [name] (`src/native/<library>`).
typedef _Register = void Function({required String name, required Uri file});

Future<void> _registerNativeLibs({
  required BuildInput input,
  required BuildOutputBuilder output,
  required OS os,
  required String dirName,
}) async {
  // Skip entirely if there is no checksum for this platform. The skip is
  // non-fatal on purpose, so an app that uses another engine still builds; only
  // Windows ARM64 says so (see `missingArchiveNotice`, #326).
  final archiveName = _archiveName(dirName);
  if (!_checksums.containsKey(archiveName)) {
    final notice = missingArchiveNotice(
      packageName: _packageName,
      dirName: dirName,
      archiveName: archiveName,
    );
    if (notice != null) stderr.writeln(notice);
    return;
  }

  // One directory per release tag, so no other version shares it, and an
  // extract lands by an atomic rename: a directory there is complete.

  var libDir = _resolveLibDir(dirName, input.packageRoot, os);
  libDir ??= await _downloadAndExtract(dirName);
  // Null now means one thing only: no checksum registered for this platform,
  // i.e. we ship nothing for it on purpose. Every real failure throws.
  if (libDir == null) return;

  final prebuiltDir = libDir.uri;
  final mainFileName = _dylibFileName(os, _mainLibName);
  final mainFileUri = prebuiltDir.resolve(mainFileName);
  if (!File.fromUri(mainFileUri).existsSync()) {
    // We got a directory — from the cache, a local prebuilt, or a verified
    // download — and the one library the release exists to deliver is not in
    // it. Returning here registered no CodeAsset and reported success, so a
    // half-populated cache shipped as a working build.
    throw StateError(
      'litertlm_dart: litertlm $dirName resolved to '
      '${prebuiltDir.toFilePath()} but $mainFileName is missing from it.\n'
      'The directory is present but incomplete — most often a cache left over '
      'from an interrupted extract. Delete it, then `flutter clean` and build '
      'again. NOT `flutter pub get`: pub get does not run build hooks, so it '
      'will not repopulate the cache (measured — output.json mtimes unchanged).',
    );
  }

  // Apple only: each dylib is copied into the hook's `outputDirectory` and
  // registered from there. Flutter lists a `CodeAsset.file` as a build output
  // and every dependency as an input, so an asset inside the cache directory,
  // itself a dependency, makes Xcode report "Cycle inside Flutter Assemble".
  // Elsewhere assets are registered from the cache: Windows finds the companion
  // DLLs beside the main one, and a staged copy would split them.
  //
  // On every platform `stage()` also records the files it read as dependencies.
  // hooks_runner hashes a directory as the sorted list of its child names, so a
  // library rebuilt in place changes only a file entry; the directory entry
  // notices a new companion.
  final consumed = <Uri>[];

  Uri stage(Uri srcUri) {
    consumed.add(srcUri);
    if (os != OS.macOS && os != OS.iOS) return srcUri;
    final src = File.fromUri(srcUri);
    final destUri = input.outputDirectory.resolve(srcUri.pathSegments.last);
    final dest = File.fromUri(destUri);
    if (!dest.existsSync() || !_sameBytes(src, dest)) {
      dest.parent.createSync(recursive: true);
      src.copySync(destUri.toFilePath());
    }
    return destUri;
  }

  void register({required String name, required Uri file}) =>
      output.assets.code.add(
        CodeAsset(
          package: _packageName,
          name: name,
          linkMode: DynamicLoadingBundled(),
          file: stage(file),
        ),
      );

  /// Registers [name] from the release directory when it is there.
  void registerIfPresent(String name) {
    final file = prebuiltDir.resolve(_dylibFileName(os, name));
    if (File.fromUri(file).existsSync()) {
      register(name: 'src/native/$name', file: file);
    }
  }

  register(name: 'src/native/$_mainLibName', file: mainFileUri);

  // StreamProxy companion — a tiny C lib that copies callback strings to
  // heap. Lives in the same tarball, registered by convention.
  final proxyFileUri = prebuiltDir.resolve(_dylibFileName(os, 'StreamProxy'));
  if (File.fromUri(proxyFileUri).existsSync()) {
    register(name: 'src/native/StreamProxy', file: proxyFileUri);
  }

  // Companion libraries (Linux/Windows runtime, accelerator, Dawn).
  _companions.forEach(registerIfPresent);

  // Windows-only extras (lib-prefixed companions for PE imports, DXC, NPU).
  if (os == OS.windows) _windowsExtraLibs.forEach(registerIfPresent);

  // The NPU stack of each vendor of this target (NpuStack.abis), the same
  // table the runtime chooses a vendor from. The ABI string is Abi.current()'s
  // spelling, which code_assets' OS and Architecture names share.
  //
  // A vendor whose stack ships on request (npuUserDefine) is bundled when the
  // app set the flag, never because the files are there: an older flat cache
  // or a maintainer's prebuilt can hold them, and registering them on presence
  // would put the vendor's libraries into an app that did not ask for them —
  // and make NativeAssetsManifest.json, which the runtime gate reads, claim a
  // stack the developer never enabled.
  final targetAbi = '${os.name}_${input.config.code.targetArchitecture.name}';
  for (final vendor in NpuStack.values) {
    if (!vendor.abis.any((abi) => abi.startsWith('${os.name}_'))) continue;
    final define = npuUserDefine(vendor);
    if (define != null && !_flag(define)) continue;
    if (!vendor.abis.contains(targetAbi)) {
      // Set by an app that also builds this OS where the vendor has an NPU
      // (Linux x64 next to Linux arm64): said, instead of failing the build.
      if (define != null) {
        stderr.writeln(
          '[$_packageName] $define: no ${vendor.label} NPU on $targetAbi; '
          'nothing to bundle there.',
        );
      }
      continue;
    }
    switch (vendor) {
      case NpuStack.qualcomm when os == OS.android:
        await _registerQualcommNpu(
          input: input,
          output: output,
          prebuiltDir: prebuiltDir,
          register: register,
        );
      case NpuStack.qualcomm when os == OS.linux:
        await _registerQualcommNpuLinux(
          input: input,
          output: output,
          prebuiltDir: prebuiltDir,
          register: register,
        );
      case NpuStack.qualcomm:
        throw StateError('NpuStack.qualcomm has no stack for $targetAbi');
      case NpuStack.googleTensor when os == OS.android:
        _registerBundledNpuStack(
          vendor: vendor,
          prebuiltDir: prebuiltDir,
          register: register,
        );
      case NpuStack.googleTensor:
        throw StateError('NpuStack.googleTensor has no stack for $targetAbi');
      // Our adapter from the native bundle, Google's dispatch from its AAR
      // (see mediatek_runtime.dart for why).
      case NpuStack.mediatek when os == OS.android:
        await _registerMediatekNpu(
          input: input,
          output: output,
          prebuiltDir: prebuiltDir,
          register: register,
        );
      case NpuStack.mediatek:
        throw StateError('NpuStack.mediatek has no stack for $targetAbi');
      // In every Windows x64 build, through _windowsExtraLibs above.
      case NpuStack.intel:
        break;
      // Experimental. In every macOS arm64 build, from the native archive.
      case NpuStack.appleCoreAi when os == OS.macOS:
        _registerAppleCoreAiDispatch(
          prebuiltDir: prebuiltDir,
          localPrebuilt:
              prebuiltDir ==
              Directory.fromUri(
                input.packageRoot.resolve(_localPrebuiltPath(dirName)),
              ).uri,
          register: register,
        );
      case NpuStack.appleCoreAi:
        throw StateError('NpuStack.appleCoreAi has no stack for $targetAbi');
      // Opt-in: LiteRT's dispatch and compiler plugin from the release's
      // litertlm-nvidia-<target>.tar.gz, NVIDIA's runtimes from NVIDIA's
      // PyPI wheels (see nvidia_runtime.dart for why).
      case NpuStack.nvidiaTensorRtRtx when os == OS.linux || os == OS.windows:
        await _registerNvidiaNpu(
          input: input,
          output: output,
          targetAbi: targetAbi,
          register: register,
        );
      case NpuStack.nvidiaTensorRtRtx:
        throw StateError(
          'NpuStack.nvidiaTensorRtRtx has no stack for $targetAbi',
        );
    }
  }

  // Google's GPU_ARTISAN library, for an app that asked for it: bundled by
  // the flag, never because a cache holds it.
  if (_flag(gpuArtisanUserDefine)) {
    await _registerGpuArtisan(
      input: input,
      output: output,
      // The simulator's slice is its own (ios_sim_arm64).
      targetAbi: os == OS.iOS ? dirName : targetAbi,
      register: register,
    );
  }

  output.dependencies.add(prebuiltDir);
  output.dependencies.addAll(consumed);
  // And the branch that did NOT win. The entries above describe the directory
  // that resolved and the files read from it, which notices a rewrite of a file
  // already in use — but not a change in WHICH directory wins. If the cache
  // resolved and the maintainer then runs build_*.sh, no recorded hash moves,
  // the hook is skipped, and the fresh local build is ignored until
  // `flutter clean`. Watched whether or not it exists yet; a missing one
  // through its nearest existing ancestor (see [watchableAncestor]).
  final localDir = Directory.fromUri(
    input.packageRoot.resolve(_localPrebuiltPath(dirName)),
  );
  if (localDir.uri != prebuiltDir) {
    output.dependencies.add(watchableAncestor(localDir).uri);
  }
}

/// Registers the Apple Core AI dispatch (experimental), which every macOS arm64
/// build carries. A release archive without it fails the build rather than ship
/// an `npu` that cannot load. A maintainer's [localPrebuilt] directory without
/// it is said on stderr and built without it; an NPU load then fails naming the
/// missing file (`checkAppleCoreAiStack`).
void _registerAppleCoreAiDispatch({
  required Uri prebuiltDir,
  required bool localPrebuilt,
  required _Register register,
}) {
  for (final name in npuStackLibs(NpuStack.appleCoreAi, 'macos')) {
    final fileName = _dylibFileName(OS.macOS, name);
    final file = prebuiltDir.resolve(fileName);
    if (!File.fromUri(file).existsSync()) {
      if (localPrebuilt) {
        stderr.writeln(
          '[$_packageName] $fileName is not in the local prebuilt '
          '${prebuiltDir.toFilePath()}; building without Apple Core AI. '
          'native/litert_lm/build_macos.sh builds it.',
        );
        continue;
      }
      throw StateError(
        '[$_packageName] $fileName is not in ${prebuiltDir.toFilePath()}: '
        'the macOS arm64 native archive of $liteRtLmNativeReleaseTag carries '
        "it (Apple Core AI's dispatch). A local prebuilt/macos_arm64/ from "
        'before it: run native/litert_lm/build_macos.sh again, or remove the '
        'directory to use the release archive.',
      );
    }
    register(name: 'src/native/$name', file: file);
  }
}

/// Registers the Android stack of [vendor], for an app that set its opt-in
/// (checked by the caller's vendor loop, from the table), from the native
/// archive. A file missing there is a native release that does not carry the
/// stack yet: the build fails rather than ship a flag that does nothing.
void _registerBundledNpuStack({
  required NpuStack vendor,
  required Uri prebuiltDir,
  required _Register register,
}) {
  if (!npuDispatchInNativeTarball(vendor)) {
    throw StateError(
      '${vendor.label}: its dispatch is not in the native bundle',
    );
  }
  for (final name in npuStackLibs(vendor, 'android')) {
    final fileName = _dylibFileName(OS.android, name);
    final file = prebuiltDir.resolve(fileName);
    if (!File.fromUri(file).existsSync()) {
      throw StateError(
        '[$_packageName] ${npuUserDefine(vendor)}: $fileName is not in this '
        "release's Android native bundle; ${vendor.label} needs a "
        '$_packageName release whose native bundle carries it. Remove '
        '${npuUserDefine(vendor)} until then.',
      );
    }
    register(name: 'src/native/$name', file: file);
  }
}

// ============================================================================
// Opt-in GPU_ARTISAN library (Google's prebuilt LiteRT-LM C API)
// ============================================================================

/// Registers Google's prebuilt LiteRT-LM library for [targetAbi], for an app
/// that set `gpu_artisan`, from the release zip via the cache
/// (gpu_artisan_runtime.dart). A target the zip has no library for is said,
/// not failed: an app that also builds iOS keeps building there.
Future<void> _registerGpuArtisan({
  required BuildInput input,
  required BuildOutputBuilder output,
  required String targetAbi,
  required _Register register,
}) async {
  final pin = gpuArtisanLibraries[targetAbi];
  if (pin == null) {
    stderr.writeln(
      '[$_packageName] $gpuArtisanUserDefine: Google\'s GPU_ARTISAN library is '
      'bundled on ${gpuArtisanLibraries.keys.join(', ')} only; nothing to '
      'bundle for $targetAbi.',
    );
    return;
  }
  // From the app's local zip (gpuArtisanZipUserDefine, or
  // gpuArtisanIosZipUserDefine for iOS) when it names one.
  final localZip = _pathDefine(
    pin.zip == gpuArtisanIosZip
        ? gpuArtisanIosZipUserDefine
        : gpuArtisanZipUserDefine,
  );
  if (localZip != null) output.dependencies.add(localZip);
  final dir = await ensureGpuArtisanCache(
    abi: targetAbi,
    entryRoot: _npuCacheRoot(input, 'gpu_artisan', targetAbi),
    zipRoot: _npuCacheRoot(input, 'gpu_artisan', 'zip'),
    localZip: localZip == null ? null : File.fromUri(localZip),
  );
  register(
    name: 'src/native/$gpuArtisanLibName',
    file: dir.uri.resolve(pin.fileName),
  );
  stderr.writeln(
    '[$_packageName] $gpuArtisanUserDefine: bundling Google\'s prebuilt '
    'LiteRT-LM $gpuArtisanLiteRtLmVersion C API library for $targetAbi '
    '(Apache-2.0; LICENSE and licenses/ in ${dir.path}).',
  );
}

// ============================================================================
// Opt-in Android NPU runtimes from a Maven AAR (Qualcomm, MediaTek)
// ============================================================================

/// Returns the cache entry [entryName] under [root] holding an Android NPU
/// runtime prepared ([promote]) from a Maven AAR ([aarFileName], pinned by
/// [aarSha256]), preparing it first if needed: from the app's own copy
/// ([aarDefine]: offline builds, mirrors that need credentials; same checksum
/// as Maven's, it is a source, not a version), else fetched from the Maven
/// repository at [mavenUrlDefine] or [defaultMavenBase]. [what], enabled by
/// [enableDefine], names the runtime in a failed fetch.
Future<Directory> _ensureAarRuntime({
  required BuildOutputBuilder output,
  required Directory root,
  required String entryName,
  required List<String> fileNames,
  required String aarFileName,
  required String aarSha256,
  required String aarDefine,
  required String mavenUrlDefine,
  required String defaultMavenBase,
  required Uri Function(String mavenBase) aarUrl,
  required String enableDefine,
  required String what,
  required Directory Function(Directory root, File aar) promote,
}) async {
  final entry = Directory('${root.path}/$entryName');
  if (isCompleteQnnCache(entry, fileNames: fileNames)) return entry;

  final localAar = _pathDefine(aarDefine);
  if (localAar != null) {
    output.dependencies.add(localAar);
    final aar = File.fromUri(localAar);
    if (!aar.existsSync()) {
      throw StateError(
        '[$_packageName] $aarDefine points at ${aar.path}, which does not '
        'exist.',
      );
    }
    final actual = (await sha256.bind(aar.openRead()).first).toString();
    if (actual != aarSha256) {
      throw StateError(
        '[$_packageName] ${aar.path} is not $aarFileName '
        '(sha256 $actual, expected $aarSha256).',
      );
    }
    return promote(root, aar);
  }

  final mirror = _defines[mavenUrlDefine];
  if (mirror != null && mirror is! String) {
    throw FormatException(
      'hooks.user_defines.$_packageName.$mavenUrlDefine must be a URL string',
    );
  }
  final url = aarUrl((mirror as String?) ?? defaultMavenBase);
  root.createSync(recursive: true);
  // A fresh directory per download, not a pid-named file: two CI containers
  // sharing a mounted cache can have the same pid, and would write one file.
  final download = root.createTempSync(qnnDownloadTempPrefix);
  try {
    final aar = File('${download.path}/$aarFileName');
    try {
      await downloadVerified(url, aar, aarSha256);
    } on Object catch (e) {
      throw StateError(
        '[$_packageName] $enableDefine is set, but $what could not be '
        'fetched: ${redactUserInfoIn('$e', url)}\n'
        'Without network access, download ${redactUserInfo(url)} yourself and '
        'set hooks.user_defines.$_packageName.$aarDefine to its path.',
      );
    }
    return promote(root, aar);
  } finally {
    // Only the prepared libraries are kept, not the archive.
    download.deleteSync(recursive: true);
  }
}

/// Registers the MediaTek stack, for an app that set `mediatek_npu` (checked
/// by the caller's vendor loop, from the table): our adapter from the native
/// archive, which LiteRT loads, and Google's dispatch behind it, from the
/// `litert-npu-runtime-mediatek` AAR via the cache.
Future<void> _registerMediatekNpu({
  required BuildInput input,
  required BuildOutputBuilder output,
  required Uri prebuiltDir,
  required _Register register,
}) async {
  final adapter = prebuiltDir.resolve(
    _dylibFileName(OS.android, mediatekDispatchLib),
  );
  if (!File.fromUri(adapter).existsSync()) {
    throw StateError(
      '[$_packageName] $mediatekNpuUserDefine: '
      '${_dylibFileName(OS.android, mediatekDispatchLib)} is not in this '
      "release's Android native bundle; MediaTek needs a $_packageName "
      'release whose native bundle carries it. Remove $mediatekNpuUserDefine '
      'until then.',
    );
  }
  final dir = await _ensureAarRuntime(
    output: output,
    root: _npuCacheRoot(input, 'mediatek', 'android_arm64'),
    entryName: mediatekCacheEntryName(),
    fileNames: mediatekLibFileNames,
    aarFileName: 'litert-npu-runtime-mediatek-$mediatekRuntimeVersion.aar',
    aarSha256: mediatekRuntimeSha256,
    aarDefine: mediatekNpuAarUserDefine,
    mavenUrlDefine: mediatekNpuMavenUrlUserDefine,
    defaultMavenBase: mediatekDefaultMavenBase,
    aarUrl: mediatekRuntimeAarUrl,
    enableDefine: mediatekNpuUserDefine,
    what: 'the MediaTek dispatch',
    promote: promoteMediatekCache,
  );
  final files = {
    mediatekDispatchLib: adapter,
    mediatekLegacyDispatchLib: dir.uri.resolve(
      _dylibFileName(OS.android, mediatekLegacyDispatchLib),
    ),
  };
  if (files.length != mediatekNpuLibs.length ||
      !mediatekNpuLibs.every(files.containsKey)) {
    throw StateError(
      'MediaTek: the hook registers ${files.keys}, the stack is '
      '$mediatekNpuLibs',
    );
  }
  for (final MapEntry(key: name, value: file) in files.entries) {
    register(name: 'src/native/$name', file: file);
  }
  // Said once per hook run (the hook is cached, so not on every build).
  stderr.writeln(
    '[$_packageName] $mediatekNpuUserDefine: bundling the MediaTek NPU '
    'dispatch from litert-npu-runtime-mediatek $mediatekRuntimeVersion '
    '(Apache 2.0; LICENSE and THIRD_PARTY_NOTICE.txt in ${dir.path}). It runs '
    "the device's NeuroPilot runtime, under MediaTek's licence.",
  );
}

// ============================================================================
// Opt-in NVIDIA TensorRT-RTX stack (Linux x64, Windows x64)
// ============================================================================

/// Registers the NVIDIA TensorRT-RTX stack, for an app that set `nvidia_npu`
/// (checked by the caller's vendor loop, from the table, which also says on
/// the other ABIs of the OS that there is nothing to bundle), as
/// GPU_ARTISAN's library is: LiteRT's dispatch and compiler plugin from the
/// native release's `litertlm-nvidia-<target>.tar.gz`, NVIDIA's TensorRT for
/// RTX and CUDA runtimes from NVIDIA's PyPI wheels, both via the cache and
/// sha256-pinned (nvidia_runtime.dart), under the names the runtime loads
/// them by.
Future<void> _registerNvidiaNpu({
  required BuildInput input,
  required BuildOutputBuilder output,
  required String targetAbi,
  required _Register register,
}) async {
  final sources = nvidiaSources(
    wheels: _defines[nvidiaNpuWheelsUserDefine],
    wheelsPath: _defines.path(nvidiaNpuWheelsUserDefine),
    archives: _defines[nvidiaNpuArchivesUserDefine],
    archivesPath: _defines.path(nvidiaNpuArchivesUserDefine),
    mirror: _defines[nvidiaNpuPypiUrlUserDefine],
  );
  if (sources.notice != null) stderr.writeln(sources.notice);

  final liteRtRoot = _npuCacheRoot(input, 'nvidia_litert', targetAbi);
  final liteRtPin = nvidiaLiteRtArchives[targetAbi];
  if (sources.localArchives != null &&
      liteRtPin != null &&
      !isCompleteQnnCache(
        Directory(
          '${liteRtRoot.path}/${nvidiaLiteRtCacheEntryName(liteRtLmNativeReleaseTag, targetAbi, liteRtPin)}',
        ),
        fileNames: liteRtPin.files.keys.toList(),
      )) {
    output.dependencies.add(Directory(sources.localArchives!.path).uri);
  }
  final liteRtDir = await ensureNvidiaLiteRtCache(
    abi: targetAbi,
    entryRoot: liteRtRoot,
    releaseBase: _releaseBase,
    releaseTag: liteRtLmNativeReleaseTag,
    localArchives: sources.localArchives,
  );
  final runtimeRoot = _npuCacheRoot(input, 'nvidia', targetAbi);
  final runtimePin = nvidiaRuntimePins[targetAbi];
  if (sources.localWheels != null &&
      runtimePin != null &&
      !isCompleteQnnCache(
        Directory(
          '${runtimeRoot.path}/${nvidiaCacheEntryName(targetAbi, runtimePin)}',
        ),
        fileNames: [
          for (final lib in runtimePin.keys)
            nvidiaRuntimeFileOf(targetAbi, lib),
        ],
      )) {
    output.dependencies.add(Directory(sources.localWheels!.path).uri);
  }
  final runtimeDir = await ensureNvidiaRuntimeCache(
    abi: targetAbi,
    entryRoot: runtimeRoot,
    localWheels: sources.localWheels,
    filesBase: sources.filesBase,
  );
  final files = nvidiaStackFiles(
    abi: targetAbi,
    liteRtDir: liteRtDir,
    runtimeDir: runtimeDir,
  );
  for (final MapEntry(key: name, value: file) in files.entries) {
    register(name: 'src/native/$name', file: file);
  }
  // Said once per hook run (the hook is cached, so not on every build): the
  // runtimes are NVIDIA's, and their licences travel with them.
  stderr.writeln(
    '[$_packageName] $nvidiaNpuUserDefine: bundling NVIDIA TensorRT for RTX '
    '$nvidiaTensorRtRtxVersion and the CUDA runtime $nvidiaCudaRuntimeVersion '
    "from NVIDIA's PyPI wheels (NVIDIA's licences; "
    '$nvidiaTensorRtLicenseFile and $nvidiaCudaRuntimeLicenseFile in '
    '${runtimeDir.path}), and LiteRT\'s NVIDIA dispatch and compiler plugin '
    'from $liteRtLmNativeReleaseTag. The runtimes may be used only by this '
    'application, on systems with an NVIDIA GPU.',
  );
}

// ============================================================================
// Opt-in Qualcomm NPU stack (Android, Linux arm64)
// ============================================================================

/// Registers the Android Qualcomm NPU stack, for an app that set
/// `qualcomm_npu` (checked by the caller's vendor loop, from the table).
Future<void> _registerQualcommNpu({
  required BuildInput input,
  required BuildOutputBuilder output,
  required Uri prebuiltDir,
  required _Register register,
}) async {
  // Ours, from the native bundle. Enabled and missing is a broken bundle, not
  // a reason to ship the QNN runtime without the library that loads it.
  final dispatch = prebuiltDir.resolve(
    _dylibFileName(OS.android, qualcommDispatchLib),
  );
  if (!File.fromUri(dispatch).existsSync()) {
    throw StateError(
      '[$_packageName] qualcomm_npu is set, but '
      '${dispatch.toFilePath()} is missing from the native bundle.',
    );
  }
  register(name: 'src/native/$qualcommDispatchLib', file: dispatch);

  // Qualcomm's, from Qualcomm's Maven artifact via the cache.
  final qnnDir = await _ensureAarRuntime(
    output: output,
    root: _npuCacheRoot(input, 'qnn', 'android_arm64'),
    entryName: qnnCacheEntryName(),
    fileNames: qnnLibFileNames,
    aarFileName: 'qnn-runtime-$qnnRuntimeVersion.aar',
    aarSha256: qnnRuntimeSha256,
    aarDefine: qualcommNpuAarUserDefine,
    mavenUrlDefine: qualcommNpuMavenUrlUserDefine,
    defaultMavenBase: qnnDefaultMavenBase,
    aarUrl: qnnRuntimeAarUrl,
    enableDefine: qualcommNpuUserDefine,
    what: 'the QNN runtime',
    promote: promoteQnnCache,
  );
  for (final name in qnnRuntimeLibs) {
    register(
      name: 'src/native/$name',
      file: qnnDir.uri.resolve(_dylibFileName(OS.android, name)),
    );
  }
  // Said once per hook run (the hook is cached, so not on every build):
  // the libraries are Qualcomm's, and their notices travel with them.
  stderr.writeln(
    '[$_packageName] qualcomm_npu: bundling Qualcomm QNN runtime '
    '$qnnRuntimeVersion (Qualcomm licence; LICENSE.pdf and NOTICE.txt in '
    '${qnnDir.path}).',
  );
}

/// Where a vendor's prepared NPU libraries ([name]: `qnn`, `mediatek`,
/// `nvidia`, `gpu_artisan`) for [target] (`android_arm64`, `linux_arm64`, …)
/// are cached: beside the native bundles, or — when that is not writable (a
/// container with no HOME, a read-only home) — in the hook's shared output
/// directory for this project.
Directory _npuCacheRoot(BuildInput input, String name, String target) {
  final preferred = Directory(
    '${_cacheBaseDir().path}${Platform.pathSeparator}$name'
    '${Platform.pathSeparator}$target',
  );
  try {
    preferred.createSync(recursive: true);
    final probe = File(
      '${preferred.path}${Platform.pathSeparator}.write-probe-$pid',
    );
    probe
      ..writeAsStringSync('')
      ..deleteSync();
    return preferred;
  } on FileSystemException {
    return Directory.fromUri(
      input.outputDirectoryShared.resolve('$name/$target/'),
    );
  }
}

/// Registers the Linux arm64 Qualcomm NPU stack, for an app that set
/// `qualcomm_npu` (checked by the caller's vendor loop, from the table, which
/// also says on linux_x64 that there is nothing to bundle): our dispatch and
/// libcdsprpc.so shim from the native bundle, Qualcomm's QNN runtime from the
/// QAIRT SDK zip via the cache.
Future<void> _registerQualcommNpuLinux({
  required BuildInput input,
  required BuildOutputBuilder output,
  required Uri prebuiltDir,
  required _Register register,
}) async {
  // Ours, from the native bundle. Enabled and missing is a bundle older than
  // the Linux stack, not a reason to ship QNN without what loads it.
  for (final name in const [qualcommDispatchLib, cdsprpcShimLib]) {
    final file = prebuiltDir.resolve(_dylibFileName(OS.linux, name));
    if (!File.fromUri(file).existsSync()) {
      throw StateError(
        '[$_packageName] qualcomm_npu is set, but ${file.toFilePath()} is '
        'missing from the native bundle.',
      );
    }
    register(name: 'src/native/$name', file: file);
  }

  final qnnDir = await _ensureQairtLinux(input, output);
  for (final name in qairtLinuxLibs) {
    register(
      name: 'src/native/$name',
      file: qnnDir.uri.resolve(_dylibFileName(OS.linux, name)),
    );
  }
  stderr.writeln(
    '[$_packageName] qualcomm_npu: bundling Qualcomm QNN runtime from QAIRT '
    '$qairtBuild (Qualcomm licence; LICENSE.pdf and QNN_NOTICE.txt in '
    '${qnnDir.path}).',
  );
}

/// Returns the cache directory holding the QNN runtime for Linux arm64,
/// reading it out of the QAIRT SDK zip first if needed.
Future<Directory> _ensureQairtLinux(
  BuildInput input,
  BuildOutputBuilder output,
) async {
  final root = _npuCacheRoot(input, 'qnn', 'linux_arm64');
  final entry = Directory('${root.path}/${qairtCacheEntryName()}');
  if (isCompleteQnnCache(entry, fileNames: qairtLinuxFileNames)) return entry;

  final localZip = _defines.path(qualcommNpuQairtZipUserDefine);
  final ({Map<String, Uint8List> libraries, Map<String, Uint8List> notices})
  files;
  if (localZip != null) {
    // Offline and air-gapped builds: the same pinned bytes, read from a copy.
    output.dependencies.add(localZip);
    final zip = File.fromUri(localZip);
    if (!zip.existsSync()) {
      throw StateError(
        '[$_packageName] $qualcommNpuQairtZipUserDefine points at '
        '${zip.path}, which does not exist.',
      );
    }
    files = qairtFilesFromZip(zip);
  } else {
    try {
      // Outside the cache lock: a slow network must not hold up another
      // build that only needs to read a complete entry.
      files = await fetchQairtFiles(
        httpRangeReader(qairtZipUrl, expectedLength: qairtZipLength),
      );
    } on Object catch (e) {
      throw StateError(
        '[$_packageName] qualcomm_npu is set, but the QNN runtime could not be '
        'read from $qairtZipUrl: $e\nWithout network access, download that '
        'zip yourself and set '
        'hooks.user_defines.$_packageName.$qualcommNpuQairtZipUserDefine to '
        'its path.',
      );
    }
  }
  return writeQnnCacheEntry(
    root,
    qairtCacheEntryName(),
    qairtLinuxFileNames,
    () => files.libraries,
    () => files.notices,
  );
}
// ============================================================================
// Entry point
// ============================================================================

/// The obsolete `macos_companions` define's warning, said once per run.
final _macOSCompanionsNotice = ObsoleteMacOSCompanionsNotice();

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;

    final pubspec = workspacePubspecFor(input.outputDirectoryShared);
    if (pubspec != null) output.dependencies.add(pubspec.uri);
    if (pubspec != null) {
      final refusal = legacyUserDefinesRefusal(
        userDefinesIn(pubspec.readAsStringSync(), legacyUserDefinesPackage),
        pubspec.path,
      );
      if (refusal != null) throw StateError(refusal);
    }
    _defines = input.userDefines;
    // Renamed to nvidia_npu: failed, never ignored (nvidia_runtime.dart).
    final renamed = nvidiaRenamedUserDefineRefusal(
      _defines[nvidiaRenamedUserDefine],
    );
    if (renamed != null) throw StateError(renamed);

    final codeConfig = input.config.code;
    final os = codeConfig.targetOS;
    // Obsolete since 0.20.0: said on a macOS target, once, never refused.
    final obsolete = _macOSCompanionsNotice.take(
      input.userDefines[macOSCompanionsDefine],
      macOSTarget: os == OS.macOS,
    );
    if (obsolete != null) stderr.writeln(obsolete);

    // Supported platforms: desktop + iOS + Android.
    // The web has no native assets (dart:ffi does not exist there).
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
    if (dirName == null) return; // Unsupported arch (e.g. arm32), skip.

    if (os == OS.macOS) _replaceMacOSStager(input, output);

    await _registerNativeLibs(
      input: input,
      output: output,
      os: os,
      dirName: dirName,
    );
  });
}

/// Puts the no-op stub where the Podfile block apps pasted runs the macOS
/// companion stager (macos_stager_stub.dart), replacing a stager of an
/// earlier release, so the block neither fails nor stages old companions.
///
/// The block names the arm64 directory whatever the target architecture. A
/// stub that cannot be created where there was none is said, never a failed
/// build: the stub is for apps that still carry the block. A stager of an
/// earlier release that cannot be replaced fails the build
/// (writeMacOSStagerStub's StateError): left there, it would put that
/// release's companions into the app.
void _replaceMacOSStager(BuildInput input, BuildOutputBuilder output) {
  final file = File(
    '${_cacheBasePath('flutter_gemma')}/macos_arm64/$macOSStagerFileName',
  );
  final pubspec = File.fromUri(input.packageRoot.resolve('pubspec.yaml'));
  final version =
      RegExp(
        r'^version:\s*(\S+)',
        multiLine: true,
      ).firstMatch(pubspec.readAsStringSync())?.group(1) ??
      'unknown';
  final MacOSStagerStubOutcome outcome;
  try {
    outcome = writeMacOSStagerStub(file, version);
  } on FileSystemException catch (e) {
    stderr.writeln(
      '[$_packageName] could not write the no-op macOS stager to '
      '${file.path}: $e',
    );
    return;
  }
  switch (outcome) {
    case MacOSStagerStubOutcome.written || MacOSStagerStubOutcome.current:
      // An older plugin's hook on this machine may write its stager back.
      output.dependencies.add(file.uri);
    case MacOSStagerStubOutcome.notOurs:
      stderr.writeln(
        '[$_packageName] ${file.path} is not a stager of ours; left as it is.',
      );
    case MacOSStagerStubOutcome.unreadable:
      stderr.writeln(
        '[$_packageName] ${file.path} could not be read, so whether it is '
        "litertlm_dart's old macOS stager is unknown; left as it is. If it "
        'is, delete it.',
      );
  }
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
/// Byte-identical in `flutter_edge_ai_sqlite` and `flutter_edge_ai_onnx`; the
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
