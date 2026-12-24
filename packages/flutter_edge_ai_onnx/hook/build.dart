// Native Assets hook for the ORT-GenAI text-generation arm (hardened plan
// Phase 3, Task 4). Modeled on `flutter_edge_ai_litertlm/hook/build.dart`
// (fetch → sha256 → extract → CodeAsset; marker/self-heal; Apple-only
// `stage()`), but sources from **Microsoft's own GitHub releases** — two
// separate repos, NOT the `native-vX` tag this repo publishes for LiteRT-LM
// — so it does not reuse `_NativeBundle`'s tag-based URL construction.
// Two archives are ours, on this repository's releases: the Android
// ORT-GenAI build (`native/build_genai_android.sh`) and the iOS ONNX Runtime
// (`native/build_ort_ios.sh`). Microsoft's own archives also list this
// repository's `mirror-onnxruntime[-genai]-v<ver>` release with the same
// bytes and pin: github.com/microsoft/onnxruntime and onnxruntime-genai have
// returned 404 since 2026-11-17. The ones that could not be found with their
// pinned bytes were rebuilt from Microsoft's NuGet packages and are
// mirror-only (see `_Archive.urls` and `lib/src/hook/archive_sources.dart`).
//
// **macOS arm64, linux_x64, windows_x64/windows_arm64, android_arm64, ios
// arm64 (v1)** —
// iOS registers two CodeAssets like every other platform, from two archives.
// Microsoft's `onnxruntime-genai-ios-<ver>.zip` links its own ORT statically
// and, since 0.18.0, exports only `Oga*` (microsoft/onnxruntime-genai#2673):
// `OrtGetApiBase` is a local symbol there, so the plain-ORT embedding arm
// cannot use that copy. The second archive is ONNX Runtime itself, built by
// `native/build_ort_ios.sh` from Microsoft's static `onnxruntime-c` pod
// library into one dylib per slice that exports only `_Ort*`; the two copies
// keep their C++ symbols private and do not interpose (both measured on the
// simulator, `OrtGetApiBase` resolving to `onnxruntime.framework`). The genai
// framework does not load ORT dynamically, so there is no co-location
// problem on iOS. Android's two archives are zips
// (ORT's AAR from Maven Central and our ORT-GenAI build, which keeps the AAR
// layout) containing per-ABI `.so` files under `jni/<abi>/` — see
// [_archivesFor]'s doc — and the (host-verifiable) extraction is landed: only
// arm64-v8a is registered (Microsoft's ORT-GenAI AAR ships no armeabi-v7a
// slice, so arm64-only is the only viable device ABI, not just policy).
// `stage()`'s canonical-rename copy applies on macOS/iOS (framework-name
// derivation) AND Linux (Microsoft's tarball ships the versioned `.so.X.Y.Z`,
// not the bare name `_candidateNames` dlopens) — Android is a no-op like
// Windows: both archives' `.so` files already ship under the bare canonical
// name (`libonnxruntime.so`, `libonnxruntime-genai.so`) that `_candidateNames`
// bare-name dlopens on that platform, so CodeAssets register straight from the
// cache dir (matches `flutter_edge_ai_litertlm`'s Android posture, which
// ships 12+ flat CodeAssets with runtime bare-name cross-dlopen, device-
// proven). Windows stays a no-op for a different reason: its `.dll`s already
// ship under the bare canonical name AND active staging is what breaks
// Windows cancel/close (see AGENTS.md's build-native scar).
//
// This hook is the SOLE owner of exactly one `libonnxruntime` (1.32.0) per
// design D1 — the embedding arm's `OrtFfiClient` (`ort_ffi_client.dart`)
// still resolves the dylib directly by platform default name /
// `FLUTTER_GEMMA_ORT_LIBRARY` for now; wiring it onto this CodeAsset is a
// follow-on (it shares the same package, so no cross-package marker
// coordination is needed the way litertlm/embeddings share libLiteRtLm).
import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:flutter_edge_ai_onnx/src/hook/adhoc_signature.dart';
import 'package:flutter_edge_ai_onnx/src/hook/archive_sources.dart';
import 'package:flutter_edge_ai_onnx/src/hook/elf_page_align.dart';
import 'package:flutter_edge_ai_onnx/src/hook/local_prebuilt.dart';
import 'package:hooks/hooks.dart';

const _packageName = 'flutter_edge_ai_onnx';

/// See [_OrtBundle.version].
const _cacheRevision = 1;

/// One archive to fetch, verify, and extract: a GitHub Release tarball for
/// one (library, platform) pair.
class _Archive {
  const _Archive({
    required this.urls,
    required this.sha256,
    required this.extractedLibPath,
    required this.assetName,
    this.thinArch,
  });

  /// Where to download the archive from, tried in order (see
  /// `fetchPinnedArchive`): Microsoft's release URL first, then this
  /// repository's `mirror-onnxruntime[-genai]-v<ver>` release, which holds the
  /// same bytes. github.com/microsoft/onnxruntime and onnxruntime-genai have
  /// returned 404 since 2026-11-17. An archive that could not be found with
  /// its pinned bytes anywhere was rebuilt from Microsoft's NuGet package and
  /// lists the mirror alone, with its own pin. The Android archives are
  /// Maven Central's AAR and our own build on this repository's release.
  final List<String> urls;

  /// Expected SHA256 of the downloaded `.tar.gz`/`.tgz` bytes.
  final String sha256;

  /// Path to the dylib INSIDE the extracted archive root, e.g.
  /// `lib/libonnxruntime.1.32.0.dylib` — deliberately the concrete
  /// versioned file, not a same-named-copy or a `.1.dylib` symlink (the
  /// symlink chain the vendor ships alongside it; other platforms' archives
  /// only have the true binary at the fully-versioned name).
  final String extractedLibPath;

  /// CodeAsset name (package-relative, no extension) — becomes the
  /// framework/binary leaf name Flutter's macOS build wraps this dylib in
  /// (e.g. `onnxruntime` → `onnxruntime.framework/onnxruntime`). Must match
  /// what `GenAiFfiClient`'s worker-side loader opens
  /// (`DynamicLibrary.open('$assetName.framework/$assetName')` — see Task
  /// 4's framework-wrap risk note in `gen_ai_client.dart`).
  final String assetName;

  /// When set, the extracted binary is a fat Mach-O and must be thinned to
  /// this single architecture (via `lipo -thin`) before being staged as a
  /// CodeAsset. Used only for iOS's simulator slice (see `_archivesFor`'s
  /// iOS branch): Microsoft ships `ios-arm64_x86_64-simulator` as one fat
  /// arm64+x86_64 binary, but a CodeAsset needs a single-arch input — Native
  /// Assets's own lipo step merges per-arch outputs ACROSS separate hook
  /// invocations, not within one already-fat input. `lipo` is guaranteed
  /// present: this hook only ever runs on a macOS host when targeting iOS.
  final String? thinArch;

  String get archiveFileName => urls.first.split('/').last;
}

/// Archives for this version pair, keyed by (os, arch[, iOSSdk]). macOS
/// arm64, linux_x64, windows_x64/windows_arm64, android_arm64, and ios arm64 (device +
/// Apple-Silicon simulator) are landed (host-fetchable — the Android zip
/// extraction and the iOS zip extraction are both build-time steps, no
/// device involved to GET the CodeAssets bundled; the device throughput/RAM
/// go/no-go is a separate, later gate on top of this — see
/// `OnnxEngine._isSupportedHost`'s doc). [iOSSdk] distinguishes device vs
/// simulator on iOS (exact `flutter_edge_ai_litertlm` precedent,
/// `_prebuiltDirName`) — unused for every other OS. Returns null for any
/// unsupported (os, arch) — notably Android x86_64 (emulator, out of scope),
/// Android armeabi-v7a (Microsoft's ORT-GenAI AAR ships no such slice), and iOS
/// x86_64 (Intel-Mac simulator; ORT-GenAI's iOS xcframework only ships arm64
/// device + an arm64/x86_64 simulator fat slice, never a bare x86_64-only one,
/// and `dart:ffi`'s `Abi` has no distinct simulator ABI anyway — see
/// `OnnxEngine._isSupportedHost`'s doc).
_OrtBundle? _archivesFor(OS os, Architecture arch, {IOSSdk? iOSSdk}) {
  if (os == OS.iOS) {
    // Only arm64 is supported. On Apple Silicon Macs, Flutter still invokes
    // the hook for x86_64 simulator slices; returning null skips them so
    // Native Assets's lipo step doesn't try to merge two arm64-only inputs
    // and fail with "same architectures and can't be in the same fat file"
    // (exact `flutter_edge_ai_litertlm` precedent).
    if (arch != Architecture.arm64) return null;
    const urls = [
      'https://github.com/microsoft/onnxruntime-genai/releases/download/'
          'v0.20.0/onnxruntime-genai-ios-0.20.0.zip',
      'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
          'mirror-onnxruntime-genai-v0.20.0/onnxruntime-genai-ios-0.20.0.zip',
    ];
    const sha256Hex =
        'dd3c1235e9cecff1606a9d70fb067a9e08b58489671a8e0ba8a78203a23c09a6';
    // ONNX Runtime 1.30.0, the newest `onnxruntime-c` pod archive Microsoft
    // publishes (1.30.1 to 1.32.0 have none), linked by
    // `native/build_ort_ios.sh` into `ios-arm64/` and `ios-arm64-simulator/`
    // (arm64 only, so no thinning). Microsoft compiles it for iOS 15.1.
    const ortUrl =
        'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
        'native-onnxruntime-ios-v1.30.0-a/onnxruntime-ios-1.30.0-a.zip';
    const ortSha256Hex =
        '3a65782cbe675d04a1497dc20415a23e8f7141e0b207fc9a5abd3c150ba7c460';
    if (iOSSdk == IOSSdk.iPhoneSimulator) {
      return const _OrtBundle(
        dirName: 'ios_sim_arm64',
        ort: _Archive(
          urls: [ortUrl],
          sha256: ortSha256Hex,
          extractedLibPath: 'ios-arm64-simulator/libonnxruntime.dylib',
          assetName: 'onnxruntime',
        ),
        genai: _Archive(
          urls: urls,
          sha256: sha256Hex,
          // Microsoft's simulator slice is a fat arm64+x86_64 binary — the
          // Apple-Silicon-only arm64 half is pulled out by `thinArch` below
          // before this file is staged as a CodeAsset.
          extractedLibPath:
              'onnxruntime-genai.xcframework/ios-arm64_x86_64-simulator/'
              'onnxruntime-genai.framework/onnxruntime-genai',
          assetName: 'onnxruntime-genai',
          thinArch: 'arm64',
        ),
      );
    }
    return const _OrtBundle(
      dirName: 'ios_arm64',
      ort: _Archive(
        urls: [ortUrl],
        sha256: ortSha256Hex,
        extractedLibPath: 'ios-arm64/libonnxruntime.dylib',
        assetName: 'onnxruntime',
      ),
      genai: _Archive(
        urls: urls,
        sha256: sha256Hex,
        extractedLibPath:
            'onnxruntime-genai.xcframework/ios-arm64/'
            'onnxruntime-genai.framework/onnxruntime-genai',
        assetName: 'onnxruntime-genai',
      ),
    );
  }
  if (os == OS.macOS && arch == Architecture.arm64) {
    return const _OrtBundle(
      dirName: 'macos_arm64',
      ort: _Archive(
        // Microsoft's onnxruntime-osx-arm64-1.32.0.tgz is gone and was not found anywhere
        // with its pinned bytes: this archive holds the same library from
        // NuGet (see the mirror-onnxruntime-v1.32.0 release notes), with its own pin.
        urls: [
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-v1.32.0/onnxruntime-osx-arm64-1.32.0-nuget.tgz',
        ],
        sha256:
            'ab34b5f3e13de80cef5f6698f03b88a3b67af7653a61ee49e22d20e114ceaa26',
        extractedLibPath:
            'onnxruntime-osx-arm64-1.32.0/lib/libonnxruntime.1.32.0.dylib',
        assetName: 'onnxruntime',
      ),
      genai: _Archive(
        // Microsoft's onnxruntime-genai-0.20.0-osx-arm64.tar.gz is gone and was not found anywhere
        // with its pinned bytes: this archive holds the same library from
        // NuGet (see the mirror-onnxruntime-genai-v0.20.0 release notes), with its own pin.
        urls: [
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-genai-v0.20.0/onnxruntime-genai-0.20.0-osx-arm64-nuget.tar.gz',
        ],
        sha256:
            '730903013948b8947e207184a53965367b64a2b039d2a0dc75208dbdef5efd71',
        extractedLibPath:
            'onnxruntime-genai-0.20.0-osx-arm64/lib/libonnxruntime-genai.dylib',
        assetName: 'onnxruntime-genai',
      ),
    );
  }
  if (os == OS.linux && arch == Architecture.x64) {
    return const _OrtBundle(
      dirName: 'linux_x64',
      ort: _Archive(
        // Microsoft's onnxruntime-linux-x64-1.32.0.tgz is gone and was not found anywhere
        // with its pinned bytes: this archive holds the same library from
        // NuGet (see the mirror-onnxruntime-v1.32.0 release notes), with its own pin.
        urls: [
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-v1.32.0/onnxruntime-linux-x64-1.32.0-nuget.tgz',
        ],
        sha256:
            'fd01d5c6de79befd939995bb745aa76c23d0f43a9941b423a36b83bfe585735a',
        extractedLibPath:
            'onnxruntime-linux-x64-1.32.0/lib/libonnxruntime.so.1.32.0',
        assetName: 'onnxruntime',
      ),
      genai: _Archive(
        // Microsoft's onnxruntime-genai-0.20.0-linux-x64.tar.gz is gone and was not found anywhere
        // with its pinned bytes: this archive holds the same library from
        // NuGet (see the mirror-onnxruntime-genai-v0.20.0 release notes), with its own pin.
        urls: [
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-genai-v0.20.0/onnxruntime-genai-0.20.0-linux-x64-nuget.tar.gz',
        ],
        sha256:
            '8f1a32c69d3af7f4bd933482016094ae60b2f686164131399f4e0461d78e7286',
        extractedLibPath:
            'onnxruntime-genai-0.20.0-linux-x64/lib/libonnxruntime-genai.so',
        assetName: 'onnxruntime-genai',
      ),
    );
  }
  if (os == OS.windows && arch == Architecture.x64) {
    return const _OrtBundle(
      dirName: 'windows_x64',
      ort: _Archive(
        urls: [
          'https://github.com/microsoft/onnxruntime/releases/download/'
              'v1.32.0/onnxruntime-win-x64-1.32.0.zip',
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-v1.32.0/onnxruntime-win-x64-1.32.0.zip',
        ],
        sha256:
            'aaa1d04fcf86bd31e84b90bc0cbde80e632bd0720dcc5d8ba05c4fe45c09d127',
        extractedLibPath: 'onnxruntime-win-x64-1.32.0/lib/onnxruntime.dll',
        assetName: 'onnxruntime',
      ),
      genai: _Archive(
        urls: [
          'https://github.com/microsoft/onnxruntime-genai/releases/download/'
              'v0.20.0/onnxruntime-genai-0.20.0-win-x64.zip',
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-genai-v0.20.0/onnxruntime-genai-0.20.0-win-x64.zip',
        ],
        sha256:
            'e5670877448d1ab4cf6eef2fc14c146b70600d19e7c3f5ce64325148262b04c6',
        extractedLibPath:
            'onnxruntime-genai-0.20.0-win-x64/lib/onnxruntime-genai.dll',
        assetName: 'onnxruntime-genai',
      ),
    );
  }
  if (os == OS.windows && arch == Architecture.arm64) {
    return const _OrtBundle(
      dirName: 'windows_arm64',
      ort: _Archive(
        // Microsoft's onnxruntime-win-arm64-1.32.0.zip is gone and was not found anywhere
        // with its pinned bytes: this archive holds the same library from
        // NuGet (see the mirror-onnxruntime-v1.32.0 release notes), with its own pin.
        urls: [
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-v1.32.0/onnxruntime-win-arm64-1.32.0-nuget.zip',
        ],
        sha256:
            'f237cc81cbe9552deb2495e4bfea636f12d7935634502fcc5397bd48d8838db0',
        extractedLibPath: 'onnxruntime-win-arm64-1.32.0/lib/onnxruntime.dll',
        assetName: 'onnxruntime',
      ),
      genai: _Archive(
        // Microsoft's onnxruntime-genai-0.20.0-win-arm64.zip is gone and was not found anywhere
        // with its pinned bytes: this archive holds the same library from
        // NuGet (see the mirror-onnxruntime-genai-v0.20.0 release notes), with its own pin.
        urls: [
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'mirror-onnxruntime-genai-v0.20.0/onnxruntime-genai-0.20.0-win-arm64-nuget.zip',
        ],
        sha256:
            '3e04830bdc8118b4409d854c8e73530d1423e220155875e764cd67a0baa1be10',
        extractedLibPath:
            'onnxruntime-genai-0.20.0-win-arm64/lib/onnxruntime-genai.dll',
        assetName: 'onnxruntime-genai',
      ),
    );
  }
  if (os == OS.android && arch == Architecture.arm64) {
    return const _OrtBundle(
      dirName: 'android_arm64',
      // ORT's archive is Microsoft's AAR — a zip containing per-ABI .so
      // files under jni/<abi>/, plus AndroidManifest.xml/classes.jar/
      // *4j_jni.so (ORT's Java wrapper) noise this hook has no use for —
      // rather than a flat tarball like every other platform here; the
      // ORT-GenAI zip below keeps only the AAR's jni/arm64-v8a/ library.
      // [_Archive.extractedLibPath] pointing at the single concrete
      // `.so` inside `jni/arm64-v8a/` skips that Java-wrapper noise for
      // free, same mechanism as the macOS/Linux/Windows entries picking one
      // file out of their own archive's larger layout.
      //
      // NOT on the onnxruntime GitHub release (only Maven Central publishes
      // the Android AAR) — verified by checking v1.32.0's release assets.
      ort: _Archive(
        urls: [
          'https://repo1.maven.org/maven2/com/microsoft/onnxruntime/'
              'onnxruntime-android/1.32.0/onnxruntime-android-1.32.0.aar',
        ],
        sha256:
            '8e8dbb412ed4939675a157702f0c1e3621b436a645af7f7244536ac20bfad628',
        extractedLibPath: 'jni/arm64-v8a/libonnxruntime.so',
        assetName: 'onnxruntime',
      ),
      // Microsoft's GenAI AAR is not on Maven Central (probed
      // com.microsoft.onnxruntime[.genai|-genai], all 404) and ships
      // arm64-v8a + x86_64 only (no armeabi-v7a): arm64 is the only viable
      // device ABI, not a policy choice.
      // This is not Microsoft's AAR. Its `libonnxruntime-genai.so` (0.17.0
      // to 0.20.0) lists `libmat.so` (the 1DS telemetry SDK) in DT_NEEDED,
      // and that file is 4 KB-aligned: Google Play rejects it for apps that
      // target API 35+ and a 16 KB-page device cannot load it. This is the
      // same v0.20.0 source built by `native/build_genai_android.sh` with
      // ENABLE_TELEMETRY=OFF, so it needs only liblog/libm/libdl/libc and
      // every PT_LOAD is 16 KB-aligned, and with guidance (llguidance, #859),
      // which the response formats use.
      // The zip keeps the AAR's `jni/arm64-v8a/` layout. The build is not
      // byte-reproducible across machines (the NDK version and the zip entry
      // times change the bytes), so a rebuild has a new sha256: this pin is
      // the zip to be published as this repository's release (#859).
      genai: _Archive(
        urls: [
          'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
              'native-onnx-genai-v0.20.0-b/onnxruntime-genai-android-0.20.0-b.zip',
        ],
        sha256:
            'fd0ddb1cf2c8651b30f92496afd862d239997e55c6ad9a323c99d45343202d77',
        extractedLibPath: 'jni/arm64-v8a/libonnxruntime-genai.so',
        assetName: 'onnxruntime-genai',
      ),
    );
  }
  // ios x86_64 (Intel-Mac simulator; see this function's doc), android
  // x86_64/armeabi-v7a: no entry means the hook silently skips those
  // targets (matches flutter_edge_ai_litertlm's "no checksum registered →
  // skip" convention); GenAiFfiClient's own dlopen then fails loud at first
  // use with a clear "no such file".
  return null;
}

/// The archive(s) that make up one platform's bundle, plus the bundle
/// version tag used for the cache marker. Every platform carries TWO archives
/// (`ort` + `genai`); on iOS the genai framework's own ORT is private, so the
/// embedding arm loads [ort] (see this file's top doc).
class _OrtBundle {
  const _OrtBundle({
    required this.dirName,
    required this.ort,
    required this.genai,
  });

  final String dirName;
  final _Archive ort;
  final _Archive genai;

  /// Cache key and cache subdirectory name, derived from every archive's
  /// pin: a changed pin (a new version, or an archive rebuilt from NuGet)
  /// gets a new directory, and adding a source URL for the same bytes does
  /// not. Bump [_cacheRevision] when the hook changes what it does to the
  /// files after the download (thinning, renaming) with the same pins.
  String get version =>
      'r$_cacheRevision-'
      '${archives.map((archive) => archive.sha256.substring(0, 16)).join('_')}';

  List<_Archive> get archives => [ort, genai];
}

// ============================================================================
// Cache layout (namespaced under this package — no cross-package sharing).
// ============================================================================

Directory _cacheBaseDir() {
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
  if (Platform.isWindows) {
    final localAppData =
        Platform.environment['LOCALAPPDATA'] ?? '$home\\AppData\\Local';
    return Directory('$localAppData\\flutter_gemma\\native\\onnx_genai');
  }
  if (Platform.isMacOS) {
    return Directory('$home/Library/Caches/flutter_gemma/native/onnx_genai');
  }
  return Directory('$home/.cache/flutter_gemma/native/onnx_genai');
}

/// The bundle's cache: one directory per set of pins under
/// `<cache>/<dirName>/`, so builds of different package versions on the same
/// machine never evict each other's verified libraries. (Up to onnx 0.9.2 the
/// libraries sat in `<dirName>/` itself with a `.version` marker; this hook
/// leaves that directory alone for those builds.)
Directory _bundleCacheDir(_OrtBundle bundle) =>
    Directory('${_cacheBaseDir().path}/${bundle.dirName}/${bundle.version}');

File _markerFile(_OrtBundle bundle) =>
    File('${_bundleCacheDir(bundle).path}/.version');

String? _readMarkerVersion(_OrtBundle bundle) {
  final m = _markerFile(bundle);
  if (!m.existsSync()) return null;
  try {
    final decoded = jsonDecode(m.readAsStringSync()) as Map<String, dynamic>;
    final v = decoded['version'];
    return v is String ? v : null;
  } catch (_) {
    return null;
  }
}

void _writeMarker(_OrtBundle bundle) {
  _markerFile(bundle).writeAsStringSync(_markerContents(bundle));
}

String _markerContents(_OrtBundle bundle) =>
    jsonEncode({'version': bundle.version});

/// Local in-tree prebuilt override — `native/onnx_genai/prebuilt/<dirName>/`,
/// e.g. for a developer who already has the spike's downloaded dylibs and
/// wants to iterate on the hook without re-fetching from GitHub. Absent in
/// normal use; falls through to the cache / download path.
///
/// One that exists without every library fails the build
/// ([requireCompleteOverride]).
Directory? _localPrebuiltDir(Uri packageRoot, _OrtBundle bundle) {
  final dir = localPrebuiltCandidate(packageRoot, bundle.dirName);
  return requireCompleteOverride(_packageName, dir, [
        for (final archive in bundle.archives) _stagedFileName(archive),
      ])
      ? dir
      : null;
}

// ============================================================================
// Download + verify + extract
// ============================================================================

Future<bool> _downloadVerifyExtract(_Archive archive, Directory destDir) async {
  // The archive and its temporary extract live in the bundle's own cache
  // directory: two builds (iOS device and simulator fetch the same archive)
  // never share an archive path.
  final cacheRoot = destDir;
  if (!cacheRoot.existsSync()) cacheRoot.createSync(recursive: true);
  final archiveFile = File('${cacheRoot.path}/${archive.archiveFileName}');

  try {
    final fetched = await fetchPinnedArchive(
      sources: [for (final url in archive.urls) Uri.parse(url)],
      sha256Hex: archive.sha256,
      dest: archiveFile,
      fetch: httpArchiveFetch,
      log: (message) => stderr.writeln('flutter_edge_ai_onnx: $message'),
    );
    if (!fetched.ok) {
      stderr.writeln(
        'flutter_edge_ai_onnx: ${archive.archiveFileName}: ${fetched.error}',
      );
      return false;
    }

    final tmpDir = Directory('${cacheRoot.path}/.tmp-extract-$pid');
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    tmpDir.createSync(recursive: true);
    try {
      // Windows archives (ORT/ORT-GenAI's own release layout) are PKZIP, not
      // tar.gz — `-z` unconditionally forces a gzip decompress pass, which
      // fails outright on a real .zip (true of both GNU tar and bsdtar).
      // Android's two archives (ORT's AAR and the ORT-GenAI `.zip`) are
      // ALSO PKZIP (an AAR is just a zip with a fixed internal layout) —
      // same "not gzip" problem.
      final lowerName = archive.archiveFileName.toLowerCase();
      final isZip = lowerName.endsWith('.zip') || lowerName.endsWith('.aar');
      final ProcessResult result;
      if (isZip && !Platform.isWindows) {
        // Portable choice for zip/AAR extraction OFF Windows: macOS's `tar`
        // is bsdtar and CAN read zip via `-xf`, but Linux ships GNU tar,
        // which cannot — this hook runs on both when cross-building for
        // Android, so `unzip` (present on every macOS/Linux dev box and CI
        // image already used to build Android APKs) is used unconditionally
        // instead of tar for zip/AAR content on non-Windows hosts.
        result = await Process.run('unzip', [
          '-o',
          archiveFile.path,
          '-d',
          tmpDir.path,
        ]);
      } else {
        // Every Windows box since 10 (build 17063) ships `tar.exe` as
        // bsdtar, which auto-detects the container format (including zip)
        // from `-xf` alone — this hook only ever needs `.zip`/`.aar`
        // handling ON Windows for the desktop archives (Android is never
        // built from a Windows host in this repo's flow), so bsdtar's
        // availability there is guaranteed, not an assumption about the
        // host. Non-zip archives (macOS/Linux `.tar.gz`/`.tgz`) always use
        // `-xzf` regardless of host OS.
        result = await Process.run('tar', [
          if (isZip) '-xf' else '-xzf',
          archiveFile.path,
          '-C',
          tmpDir.path,
        ]);
      }
      if (result.exitCode != 0) {
        stderr.writeln(
          'flutter_edge_ai_onnx: extract failed for ${archive.archiveFileName}: '
          '${result.stderr}',
        );
        return false;
      }
      final extracted = File('${tmpDir.path}/${archive.extractedLibPath}');
      if (!extracted.existsSync()) {
        stderr.writeln(
          'flutter_edge_ai_onnx: extracted archive is missing the expected '
          'lib at ${archive.extractedLibPath} — archive layout changed?',
        );
        return false;
      }
      if (!destDir.existsSync()) destDir.createSync(recursive: true);
      final destFileName = extracted.uri.pathSegments.last;
      final destPath = '${destDir.path}/$destFileName';
      extracted.copySync(destPath);

      final thinArch = archive.thinArch;
      if (thinArch != null) {
        // iOS's simulator slice ships as a fat arm64+x86_64 Mach-O — pull
        // the single arch this hook targets out to a distinct temp path
        // first (rather than `-output` the same path in place) so a failed
        // lipo run can't leave a half-written file behind.
        final thinnedPath = '$destPath.thin';
        final thinResult = await Process.run('lipo', [
          '-thin',
          thinArch,
          destPath,
          '-output',
          thinnedPath,
        ]);
        if (thinResult.exitCode != 0) {
          stderr.writeln(
            'flutter_edge_ai_onnx: lipo -thin $thinArch failed for $destPath: '
            '${thinResult.stderr}',
          );
          return false;
        }
        final infoResult = await Process.run('lipo', ['-info', thinnedPath]);
        final infoOut = infoResult.stdout.toString().trim();
        if (infoResult.exitCode != 0 || !infoOut.contains(thinArch)) {
          stderr.writeln(
            'flutter_edge_ai_onnx: lipo -info after thinning did not report '
            '"$thinArch" for $thinnedPath: $infoOut',
          );
          return false;
        }
        File(thinnedPath).renameSync(destPath);
        stderr.writeln(
          'flutter_edge_ai_onnx: thinned $destFileName to $thinArch ($infoOut)',
        );
      }
    } finally {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    }
    archiveFile.deleteSync();
    return true;
  } catch (e, st) {
    // Download, network and checksum failures come back as results and are
    // reported above. What is thrown is something else, most likely local
    // (writing the file, a missing `unzip` or `tar`); it is rethrown with its
    // stack rather than reported as a failed download.
    stderr.writeln(
      'flutter_edge_ai_onnx: ${archive.archiveFileName}: a local failure '
      '(writing the file, the disk, a permission, a missing unzip, tar or '
      'lipo), not a network or checksum failure: $e',
    );
    try {
      if (archiveFile.existsSync()) archiveFile.deleteSync();
    } on FileSystemException catch (d) {
      stderr.writeln('flutter_edge_ai_onnx: could not delete the archive: $d');
    }
    Error.throwWithStackTrace(e, st);
  }
}

/// Extracted lib's on-disk filename inside [destDir] for [archive] — the
/// concrete versioned filename copied out of the archive (e.g.
/// `libonnxruntime.1.32.0.dylib`), not the canonical asset name.
File _stagedSourceFile(Directory destDir, _Archive archive) =>
    File('${destDir.uri.toFilePath()}${_stagedFileName(archive)}');

String _stagedFileName(_Archive archive) =>
    archive.extractedLibPath.split('/').last;

/// What a build for [os]/[arch] reads from a local prebuilt override or the
/// download cache: the target's directory name, its cache directory under
/// the cache base (`<dirName>/<version>`), the library file names, and the
/// version marker kept beside them (file name and contents). `null` for a
/// target this hook bundles nothing for. Public for the hook's tests, which
/// seed a cache.
({
  String dirName,
  String cacheSubdirectory,
  List<String> files,
  ({String fileName, String contents}) marker,
})?
targetLibraries(OS os, Architecture arch, {IOSSdk? iOSSdk}) {
  final bundle = _archivesFor(os, arch, iOSSdk: iOSSdk);
  if (bundle == null) return null;
  return (
    dirName: bundle.dirName,
    cacheSubdirectory: '${bundle.dirName}/${bundle.version}',
    files: [for (final archive in bundle.archives) _stagedFileName(archive)],
    marker: (
      fileName: _markerFile(bundle).uri.pathSegments.last,
      contents: _markerContents(bundle),
    ),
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
    final arch = codeConfig.targetArchitecture;
    // iOS distinguishes device vs simulator via IOSSdk — exact
    // flutter_edge_ai_litertlm precedent (`_prebuiltDirName`/`codeConfig.iOS.
    // targetSdk`). `null`/unused on every other OS.
    final iOSSdk = os == OS.iOS ? codeConfig.iOS.targetSdk : null;

    final bundle = _archivesFor(os, arch, iOSSdk: iOSSdk);
    if (bundle == null) return; // unsupported target this phase — see doc.

    // ORT's Android AAR (onnxruntime-android) declares minSdkVersion=24 in its
    // own AndroidManifest.xml, and this package holds apps to it. There is no
    // Gradle module here to force a manifest-merger floor (unlike
    // flutter_local_ai's minSdk-26 module under builtin_ai), so an app with a
    // lower minSdk builds cleanly and only fails at runtime `dlopen` — and only
    // on API 21-23 devices, the hardest kind of bug to catch pre-release. So
    // fail the build here — and actually fail it. This used to write the
    // diagnostic and `return`, which produced a GREEN build that dies at the
    // first dlopen on every device, i.e. exactly the outcome the paragraph
    // above says it exists to prevent.
    if (os == OS.android && codeConfig.android.targetNdkApi < 24) {
      throw StateError(
        'flutter_edge_ai_onnx: ORT / ORT-GenAI require Android minSdk 24 '
        '(this build targets minSdk ${codeConfig.android.targetNdkApi}). '
        "Raise android/app/build.gradle(.kts)'s `minSdk` to 24 or higher "
        'before using OnnxEngine()/OnnxEmbeddingBackend() on Android.',
      );
    }

    final cacheDir = _bundleCacheDir(bundle);
    final localDir = _localPrebuiltDir(input.packageRoot, bundle);
    final storedVersion = _readMarkerVersion(bundle);
    final useCache = localDir == null && storedVersion == bundle.version;

    Directory libDir;
    if (localDir != null) {
      libDir = localDir;
    } else if (useCache && cacheDir.existsSync()) {
      libDir = cacheDir;
    } else {
      // (Re)fetch every archive whose version changed or is missing.
      if (cacheDir.existsSync()) cacheDir.deleteSync(recursive: true);
      for (final archive in bundle.archives) {
        final ok = await _downloadVerifyExtract(archive, cacheDir);
        if (!ok) {
          // NOT a `return`. `_downloadVerifyExtract` answers false for a failed
          // download AND for a checksum mismatch, and returning there produced
          // a build that exits 0 with no ORT / ORT-GenAI CodeAsset — the #316
          // shape, and the opposite of what the rag_sqlite and litertlm hooks
          // do with the same condition. An integrity failure in particular has
          // no benign reading.
          throw StateError(
            'flutter_edge_ai_onnx: could not obtain ${archive.archiveFileName} '
            'for ${bundle.dirName} — see the diagnostics above (no source '
            'served it, a CHECKSUM MISMATCH, or the extraction failed). This '
            'platform is registered as '
            'supported, so a missing library is a broken build, not a skip.',
          );
        }
      }
      _writeMarker(bundle);
      libDir = cacheDir;
    }

    // APPLE-ONLY stage(): copy each dylib into the hook's outputDirectory
    // before registering it as a CodeAsset. Without this, Native Assets
    // would register the CodeAsset straight from the cache dir (which is
    // also listed as a build dependency below) — Xcode's "Flutter Assemble"
    // Run Script then takes a directoryTreeSignature over that input dir,
    // which now contains its own output, producing "Cycle inside Flutter
    // Assemble". Exact same fix as flutter_edge_ai_litertlm's hook; see that
    // file's longer note. Apple-only in this package (macOS + iOS); Linux
    // gets a related-but-different rename below, Windows/Android are no-ops.
    // CRITICAL (confirmed via a real `flutter build macos`): Flutter's macOS/iOS asset-bundling derives each `.framework`'s
    // NAME from the STAGED FILE'S OWN FILENAME, not from the CodeAsset's
    // `name:` field — a naive `stage()` that preserves
    // `libonnxruntime.1.32.0.dylib`'s on-disk name produces
    // `onnxruntime1270.framework/onnxruntime1270` (dots collapsed out of the
    // version suffix), which GenAI's bare-name
    // `dlopen("libonnxruntime.dylib")` and `GenAiFfiClient`'s own
    // `'onnxruntime.framework/onnxruntime'` candidate can never match. On iOS
    // this is a no-op RENAME rather than a version-suffix collapse (the
    // extracted `onnxruntime-genai` leaf is already un-versioned — see
    // `_archivesFor`'s iOS branch — so `destFileName` here is just adding
    // the `lib`/`.dylib` wrapping) but the SAME derivation mechanism applies:
    // Flutter's iOS embedder also names the `.framework` after the staged
    // file. [destFileName] renames the staged copy to the CANONICAL bare
    // name (`libonnxruntime.dylib` / `libonnxruntime-genai.dylib`) so the
    // derived framework is `<name>.framework/<name>` — verified end-to-end
    // on macOS below; codesigning on iOS is Flutter's embed-phase re-sign of
    // every Native-Assets framework with the app identity (same as
    // litertlm's iOS dylibs) — nothing extra needed in this hook.
    //
    // LINUX gets the same treatment for a different reason: Microsoft's own
    // Linux tarballs ship the concrete versioned file
    // (`libonnxruntime.so.1.32.0`), not the bare `libonnxruntime.so` name
    // `GenAiFfiClient`'s `_candidateNames` bare-name dlopen looks for — copy
    // + rename closes that gap, same as the macOS framework-name fix above.
    // WINDOWS stays a no-op: its .dll archives already ship under the bare
    // canonical name (`onnxruntime.dll`), so no rename is needed — and
    // AGENTS.md's build-native scar warns that ACTIVE staging on Windows
    // (splitting companion DLLs) is what hangs cancel/close, so this
    // deliberately does not opt Windows in even though it would be a no-op
    // byte-for-byte copy today.
    // `stage()` sees every archive this hook registers, so it also records what
    // was READ. `output.dependencies` lists `libDir` below, but a DIRECTORY
    // entry is hashed as the sorted list of child NAMES only (`_hashDirectory`
    // in package:hooks_runner — verified against 1.6.4, Flutter 3.50's:
    // `recursive: false`, no content, no mtime; private, so re-check after a
    // Flutter SDK bump), so replacing a library in place leaves the hash
    // identical and the
    // hook is skipped. Files are content-hashed; listing them is what makes a
    // re-fetched or hand-replaced runtime reach the next build. The directory
    // entry stays, to notice an archive appearing or disappearing.
    final consumed = <Uri>[];

    Uri stage(File src, String destFileName) {
      consumed.add(src.uri);
      if (os != OS.macOS && os != OS.iOS && os != OS.linux) return src.uri;
      final destUri = input.outputDirectory.resolve(destFileName);
      final dest = File.fromUri(destUri);
      if (os == OS.macOS) {
        // Signed on a temporary copy, so that a build that changes nothing
        // leaves dest alone and a failed codesign leaves no half-made dest.
        final signed = File('${dest.path}.signing');
        try {
          src.copySync(signed.path);
          replaceSignatureWithAdHoc(
            signed,
            identifier: destFileName.replaceFirst('.dylib', ''),
          );
          if (!dest.existsSync() || !_sameBytes(signed, dest)) {
            signed.renameSync(dest.path);
          }
        } finally {
          if (signed.existsSync()) signed.deleteSync();
        }
        return destUri;
      }
      if (!dest.existsSync() || !_sameBytes(src, dest)) {
        dest.parent.createSync(recursive: true);
        src.copySync(destUri.toFilePath());
      }
      return destUri;
    }

    for (final archive in bundle.archives) {
      final src = _stagedSourceFile(libDir, archive);
      if (!src.existsSync()) {
        // Was a `continue` "to be safe". It is not safe: it drops one library
        // out of a multi-library bundle and reports success, so ORT-GenAI can
        // ship without the ORT it dlopens by bare name.
        throw StateError(
          'flutter_edge_ai_onnx: ${archive.assetName} is missing from '
          '${libDir.path} after resolution. The directory is present but '
          'incomplete — most often a cache left over from an interrupted '
          'extract. Delete it and build again.',
        );
      }
      // Google Play rejects a 4 KB-aligned library for apps that target API
      // 35+ and a 16 KB-page device cannot load one, so an Android library
      // below 16 KB is a broken build, not something to bundle.
      if (os == OS.android) requireAndroidPageAlign(src);
      final canonicalFileName = switch (os) {
        OS.linux || OS.android => 'lib${archive.assetName}.so',
        OS.windows => '${archive.assetName}.dll',
        _ => 'lib${archive.assetName}.dylib',
      };
      output.assets.code.add(
        CodeAsset(
          package: _packageName,
          name: 'src/native/${archive.assetName}',
          linkMode: DynamicLoadingBundled(),
          file: stage(src, canonicalFileName),
        ),
      );
    }
    output.dependencies.add(libDir.uri);
    output.dependencies.addAll(consumed);
    // And the branch that did NOT win, as in the litertlm and sqlite hooks:
    // the override is watched whether or not it exists yet, so one added
    // after the first build runs the hook again.
    final localDependency = localPrebuiltDependency(
      input.packageRoot,
      bundle.dirName,
      libDir.uri,
    );
    if (localDependency != null) output.dependencies.add(localDependency);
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
/// Byte-identical in `flutter_edge_ai_sqlite` and `flutter_edge_ai_litertlm`;
/// the packages publish independently and cannot share it.
bool _sameBytes(File a, File b) {
  if (a.lengthSync() != b.lengthSync()) return false;
  final x = a.readAsBytesSync();
  final y = b.readAsBytesSync();
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
}
