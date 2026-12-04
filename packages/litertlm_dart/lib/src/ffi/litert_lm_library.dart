// Opens libLiteRtLm — the one loader shared by the LLM client's isolate helper
// (`litert_lm_client.dart`) and the EmbeddingGemma 2 pass, which runs in core's
// embedding worker isolate (R5 §4.11).
//
// Package-private. `LiteRtLmFfiClient._ensureBindings` keeps its own open,
// because the LLM path needs more than the handle: the RTLD_GLOBAL preloads on
// Linux and Windows (WebGPU accelerator, samplers) and the strict
// default-scope load on Android. Neither caller here needs those: they resolve
// every symbol through the returned handle. That holds for the embedding pass
// on the NPU too: the Qualcomm dispatch LiteRT loads from the dispatch
// directory has no undefined LiteRt* symbols (NEEDED: libc, libm, libdl,
// liblog on Android; the C/C++ runtime on Linux), so it needs no global scope.

import 'dart:ffi';
import 'dart:io';

import '../runtime/gpu_artisan.dart';
import 'litert_default_scope.dart';
import 'litert_lm_runtime_check.dart';
import 'macos_load_error.dart';
import 'native_asset_dir.dart';
import 'windows_std_handles.dart';

/// Which LiteRT-LM library an engine runs on. Native handles are addresses
/// into one library's heap and types: every call on an engine, its
/// conversations and sessions goes to the library that created it, so each
/// spawned isolate that calls in is told which one to open.
enum LiteRtLmLibrary {
  /// This package's build of LiteRT-LM (libLiteRtLm).
  own,

  /// Google's prebuilt LiteRT-LM C API library, for GPU_ARTISAN bundles
  /// (runtime/gpu_artisan.dart), bundled only by the `gpu_artisan` define.
  gpuArtisan,
}

/// Opens the LiteRT-LM shared library for the current platform: this
/// package's own build, or Google's for [LiteRtLmLibrary.gpuArtisan]
/// ([openGpuArtisanLibrary]).
///
/// Top-level so it can be called from a spawned isolate, which cannot capture
/// `this` or any other non-const closure state.
///
/// On Android it goes through [openLiteRtLmPreferringDefaultScope] (#447:
/// whichever caller opens the library FIRST decides whether its exports are
/// reachable through `dlsym(RTLD_DEFAULT)`, which the LLM path's stream-ABI
/// probe needs; the embedding pass can be that first caller). Best effort: an
/// embeddings-only app must not fail over a condition it does not depend on.
///
/// Throws [UnsupportedError] on an Android ABI LiteRT-LM ships nothing for,
/// whatever `DynamicLibrary.open` throws when the library is not in the app
/// (on macOS with a message that names the cause, [openMacOSLiteRtLm]), and
/// [StateError] when the library under that name is another package's
/// LiteRT-LM ([checkOwnLiteRtLmBuild]).
DynamicLibrary openLiteRtLmLibrary([
  LiteRtLmLibrary library = LiteRtLmLibrary.own,
]) {
  if (library == LiteRtLmLibrary.gpuArtisan) return openGpuArtisanLibrary();
  if (Platform.isIOS) {
    const path = '@executable_path/Frameworks/LiteRtLm.framework/LiteRtLm';
    return requireOwnLiteRtLmBuild(DynamicLibrary.open(path), path);
  }
  if (Platform.isMacOS) {
    // In a plain Dart program, the code asset (macos_load_error.dart).
    return requireOwnLiteRtLmBuild(
      openMacOSLiteRtLm(),
      macOSLiteRtLmOpenedPath(),
    );
  }
  if (Platform.isAndroid) {
    // LiteRT-LM ships android_arm64 only. Without this guard an x86_64
    // emulator's failure would name libStreamProxy, the first library the
    // scope helper opens, instead of the ABI (mirrors litert_lm_client.dart).
    if (Abi.current() != Abi.androidArm64) {
      throw UnsupportedError(
        'LiteRT-LM requires an arm64-v8a Android device (got '
        '${Abi.current()}); it ships no other Android ABI.',
      );
    }
    const path = 'libLiteRtLm.so';
    return requireOwnLiteRtLmBuild(
      openLiteRtLmPreferringDefaultScope(path),
      path,
    );
  }
  // A plain Dart program has no bundle to look the library up in: there it
  // is opened by its absolute path in the code assets' directory
  // (native_asset_dir.dart).
  final assetDir = liteRtLmOutsideFlutter ? requireNativeAssetDir() : null;
  if (Platform.isLinux) {
    // RUNPATH $ORIGIN: its NEEDED libLiteRt.so resolves from the bundle's
    // lib/ (in a plain Dart program, from the code assets' directory).
    final path = assetDir == null
        ? 'libLiteRtLm.so'
        : nativeAssetPath(assetDir, 'libLiteRtLm.so');
    return requireOwnLiteRtLmBuild(DynamicLibrary.open(path), path);
  }
  if (Platform.isWindows) {
    // Through the std-handle realignment: the embedding pass can be the first
    // to load this static-CRT DLL (windows_std_handles.dart). In a plain Dart
    // program its imports resolve from its own directory only when it is
    // loaded with LOAD_WITH_ALTERED_SEARCH_PATH first, after what the GPU
    // needs (preloadWindowsGpuAssets).
    if (assetDir == null) {
      const path = 'LiteRtLm.dll';
      return requireOwnLiteRtLmBuild(openBundledWindowsLibrary(path), path);
    }
    preloadWindowsGpuAssets(assetDir);
    final path = nativeAssetPath(assetDir, 'LiteRtLm.dll');
    loadWindowsAssetWithItsDirectory(path);
    return requireOwnLiteRtLmBuild(openBundledWindowsLibrary(path), path);
  }
  throw UnsupportedError(
    'LiteRT-LM is not available on ${Platform.operatingSystem}',
  );
}

/// Where Google's GPU_ARTISAN library is opened from on this platform: by its
/// bare name in an app (Native Assets put it beside libLiteRtLm, or in a
/// framework of its own on macOS), by its path among the code assets in a
/// plain Dart program. Null where it is not bundled.
String? gpuArtisanLibraryPath({String? assetDir}) {
  if (!gpuArtisanAbis.contains('${Abi.current()}')) return null;
  // Its own framework, by the full path iOS dyld 4 resolves, as LiteRtLm.
  if (Platform.isIOS) {
    return '@executable_path/Frameworks/$gpuArtisanLibName.framework/'
        '$gpuArtisanLibName';
  }
  final file = codeAssetFileName(gpuArtisanLibName);
  if (assetDir != null) return nativeAssetPath(assetDir, file);
  if (Platform.isMacOS) {
    return '$gpuArtisanLibName.framework/$gpuArtisanLibName';
  }
  return file;
}

/// Opens Google's prebuilt LiteRT-LM library, which runs GPU_ARTISAN bundles,
/// and checks its C API version ([requireGpuArtisanBuild]).
///
/// Throws [UnsupportedError] on a target it is not bundled for (Android
/// x86_64 among them; iOS is bundled, device and simulator), and
/// [ArgumentError] naming the `gpu_artisan` define when it does not load: an
/// app built without the define has none.
///
/// Called by the FFI client after its own libraries are open
/// (`_openNativeLibraries`): on Windows the GPU's shader compiler and Dawn
/// are then loaded already, and on Linux this package's RTLD_GLOBAL chain;
/// Google's `.so` binds its own symbols first (DT_SYMBOLIC), and the two
/// libraries ran side by side, in either order and concurrently, on macOS,
/// Linux and Windows (2026-12-04).
DynamicLibrary openGpuArtisanLibrary() {
  final abi = '${Abi.current()}';
  final assetDir = liteRtLmOutsideFlutter ? requireNativeAssetDir() : null;
  final artisanPath = gpuArtisanLibraryPath(assetDir: assetDir);
  if (artisanPath == null) {
    throw UnsupportedError(gpuArtisanLibraryMissing(abi: abi));
  }
  final DynamicLibrary library;
  try {
    if (Platform.isWindows && assetDir != null) {
      loadWindowsAssetWithItsDirectory(artisanPath);
    }
    library = Platform.isWindows
        ? openBundledWindowsLibrary(artisanPath)
        : DynamicLibrary.open(artisanPath);
  } on ArgumentError catch (e) {
    throw ArgumentError(
      gpuArtisanLibraryMissing(
        abi: abi,
        path: artisanPath,
        loaderError: '${e.message}',
      ),
    );
  }
  return requireGpuArtisanBuild(library, artisanPath);
}
