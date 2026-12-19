// Apple Core AI as an NPU vendor (NpuStack.appleCoreAi, experimental): the
// device probe, where the build put the dispatch, and the directory LiteRT
// loads it from.
//
// The dispatch, libLiteRtDispatch_AppleCoreAI.dylib, ships in every macOS
// arm64 build. LiteRT finds a dispatch by scanning its dispatch directory for
// a regular file named `libLiteRtDispatch*.so|.dylib`
// (FindLiteRtDispatchSharedLibs, litert/core/dynamic_loading.cc at a5d835ce;
// a symlink counts, std::filesystem follows it). A plain Dart program has the
// file under that name among its code assets. A Flutter macOS app has it as
// `Contents/Frameworks/LiteRtDispatch_AppleCoreAI.framework/
// LiteRtDispatch_AppleCoreAI`, a name the scan never matches, so the app gets
// a directory of its own holding one symlink to it under LiteRT's name.
//
// Package-private.

import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:meta/meta.dart' show visibleForTesting;

import '../runtime/load_errors.dart' show NpuDispatchUnavailableException;
import '../runtime/npu_platform.dart';
import '../runtime/npu_stacks.dart';
import 'native_asset_dir.dart'
    show liteRtLmOutsideFlutter, requireNativeAssetDir;
import 'npu_stack_manifest.dart';

/// The file LiteRT loads the Core AI dispatch from.
const appleCoreAiDispatchFileName = 'libLiteRtDispatch_AppleCoreAI.dylib';

/// The first macOS major version with Core AI.
const appleCoreAiMinMacOS = 27;

/// Where Core AI's framework is on a Mac that has it.
const appleCoreAiFramework = '/System/Library/Frameworks/CoreAI.framework';

/// Why a Mac whose ABI is [abi] (`Abi.current()` spelling), whose
/// `Platform.operatingSystemVersion` is [osVersion] and on which
/// [appleCoreAiFramework] [coreAiPresent] cannot run the Core AI dispatch, or
/// null when it can.
///
/// The dispatch is built for arm64 with a minimum of macOS 27.0, and it
/// weak-links Core AI: on an older macOS or without the framework it would
/// not load, or load and fail at the first call. Asked before anything is
/// loaded, so the refusal says which.
@visibleForTesting
String? appleCoreAiDeviceRefusal({
  required String abi,
  required String osVersion,
  required bool coreAiPresent,
}) {
  if (abi != 'macos_arm64') {
    return 'Apple Core AI runs on Apple silicon (macos_arm64) only, and this is '
        '$abi';
  }
  final major = int.tryParse(
    RegExp(r'(\d+)(?:\.\d+)*').firstMatch(osVersion)?.group(1) ?? '',
  );
  if (major == null) {
    return 'the macOS version could not be read ("$osVersion"); Apple Core AI '
        'needs macOS $appleCoreAiMinMacOS or later';
  }
  if (major < appleCoreAiMinMacOS) {
    return 'this is macOS $major; Apple Core AI needs macOS '
        '$appleCoreAiMinMacOS or later';
  }
  if (!coreAiPresent) {
    return 'this macOS has no Core AI ($appleCoreAiFramework is missing)';
  }
  return null;
}

/// [appleCoreAiDeviceRefusal] for this process.
String? appleCoreAiHostRefusal() => appleCoreAiDeviceRefusal(
  abi: '${Abi.current()}',
  osVersion: Platform.operatingSystemVersion,
  coreAiPresent: Directory(appleCoreAiFramework).existsSync(),
);

/// The Core AI dispatch binary in this build: among a plain Dart program's
/// code assets, or in a Flutter app's `Contents/Frameworks/`, the parent of
/// [platform]'s [NpuPlatform.executableDir] (`Contents/MacOS`).
String appleCoreAiDispatchBinary(NpuPlatform platform) => liteRtLmOutsideFlutter
    ? '${requireNativeAssetDir()}/$appleCoreAiDispatchFileName'
    : appAppleCoreAiDispatchBinary(platform.executableDir);

/// [appleCoreAiDispatchBinary] in a Flutter macOS app whose executable is in
/// [executableDir]: Native Assets puts a code asset into
/// `Contents/Frameworks/<name>.framework/<name>`.
@visibleForTesting
String appAppleCoreAiDispatchBinary(String executableDir) =>
    '${Directory(executableDir).parent.path}/Frameworks/'
    '$appleCoreAiDispatchLib.framework/$appleCoreAiDispatchLib';

/// Whether this build carries the Core AI dispatch at [binary]
/// ([appleCoreAiDispatchBinary]). File presence, as for Intel's: the stack is
/// not opt-in, and [binary] is the file the dispatch directory will name.
NpuStackCheck checkAppleCoreAiStack(String binary) => File(binary).existsSync()
    ? const NpuStackCheck.bundled()
    : NpuStackCheck.missing(
        'the Apple Core AI dispatch is not in this build ($binary is '
        'missing). Every macOS arm64 build with litertlm_dart carries it from '
        'a native release that ships it; '
        '${npuNotBundledReason(NpuStack.appleCoreAi)}',
      );

/// The `dispatch_lib_dir` for Core AI: the code assets' directory in a plain
/// Dart program (it holds [appleCoreAiDispatchFileName] and no other
/// dispatch), else [stageDir] (by default [appleCoreAiStageDir]: under the
/// user's temp directory, which is inside the container of a sandboxed app,
/// one directory per app binary, so that two apps never share one) holding
/// one symlink,
/// [appleCoreAiDispatchFileName], to the app's framework binary. Throws
/// [NpuDispatchUnavailableException] when the binary is missing or the link
/// cannot be made.
String prepareAppleCoreAiDispatchDir(NpuPlatform platform, {String? stageDir}) {
  final binary = appleCoreAiDispatchBinary(platform);
  if (!File(binary).existsSync()) {
    throw NpuDispatchUnavailableException(
      checkAppleCoreAiStack(binary).reason!,
    );
  }
  if (liteRtLmOutsideFlutter) return File(binary).parent.path;
  return stageDispatchLink(
    stageDir ?? appleCoreAiStageDir(Directory.systemTemp.path, binary),
    linkName: appleCoreAiDispatchFileName,
    target: binary,
  );
}

/// The default Core AI stage directory under [tempDir] for the dispatch at
/// [target]: `litertlm_dart_npu/apple_coreai-<FNV-1a 32 of target's path>`.
/// macOS's temp directory is per user; the key keeps two unsandboxed apps of
/// one user apart, since [stageDispatchLink] clears its directory.
String appleCoreAiStageDir(String tempDir, String target) {
  var hash = 0x811c9dc5;
  for (final unit in target.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
  }
  return '$tempDir/litertlm_dart_npu/apple_coreai-'
      '${hash.toRadixString(16).padLeft(8, '0')}';
}

/// Makes [dir] hold exactly one entry, a symlink [linkName] to [target],
/// and returns [dir]. A link already pointing at [target] is kept; anything
/// else in [dir] is removed first, so that LiteRT's scan, which loads the
/// first match, finds this one only.
@visibleForTesting
String stageDispatchLink(
  String dir, {
  required String linkName,
  required String target,
  @visibleForTesting void Function()? beforeCreate,
}) {
  try {
    final directory = Directory(dir)..createSync(recursive: true);
    final linkPath = '$dir/$linkName';
    for (final entry in directory.listSync(followLinks: false)) {
      if (entry.path == linkPath &&
          entry is Link &&
          entry.targetSync() == target) {
        continue;
      }
      entry.deleteSync(recursive: true);
    }
    final link = Link(linkPath);
    if (!link.existsSync()) {
      beforeCreate?.call();
      createDispatchLink(link, target);
    }
    return dir;
  } on FileSystemException catch (e) {
    throw NpuDispatchUnavailableException(
      'the Apple Core AI dispatch directory $dir could not be prepared: $e',
    );
  }
}

/// Creates [link] to [target]. Another stager (an isolate or a process of the
/// same app) that made the same link between this one's check and its create
/// is success (EEXIST on a link that already points at [target]); anything
/// else rethrows.
void createDispatchLink(Link link, String target) {
  try {
    link.createSync(target);
  } on FileSystemException {
    try {
      if (link.targetSync() == target) return;
    } on FileSystemException {
      // Not a link: the first error stands.
    }
    rethrow;
  }
}
