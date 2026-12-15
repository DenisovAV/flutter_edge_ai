// Which vendor's NPU a load runs on ([chooseNpuVendor]) and what this process
// can tell about each vendor ([NpuStack]): whether this build carries its
// stack, whether the device reaches it (the vendor's probe, in
// backend_preference.dart), and the directory LiteRT loads its dispatch from.
// The LLM engine (litert_lm_engine.dart) and the EmbeddingGemma 2 placement
// (litert_lm_npu.dart) both choose here, through one host interface, so the two
// cannot disagree about a vendor.

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../bundle/litertlm_bundle_info.dart'
    show BundleInfo, NpuStamp, npuVendorOf;
import '../runtime/load_errors.dart' show NpuDispatchUnavailableException;
import '../runtime/npu_stacks.dart';
import 'apple_coreai_npu.dart';
import 'backend_preference.dart'
    show npuNoVendorReason, npuUnreachable, platformNpuProbes;
import 'intel_weight_banks.dart';
import 'native_asset_dir.dart'
    show liteRtLmOutsideFlutter, requireNativeAssetDir;
import '../runtime/runtime_log.dart';
import 'npu_stack_manifest.dart';
import 'nvidia_npu.dart' show prepareNvidiaDispatchDir;
import '../runtime/npu_platform.dart';

export '../runtime/npu_platform.dart';

/// What choosing an NPU vendor asks of the host. The real one is
/// [LiteRtLmPlatformNpuHost]; tests pass a fake, because every answer here is
/// a property of a device a test host is not.
abstract interface class LiteRtLmNpuHost {
  /// `Platform.operatingSystem`.
  String get operatingSystem;

  /// `Abi.current()`, as its `toString()` (`android_arm64`, `linux_arm64`, …).
  String get abi;

  /// Whether this build carries [vendor]'s NPU stack where LiteRT will load
  /// it ([npuStackOf]): the opt-in Qualcomm stack in NativeAssetsManifest.json,
  /// Intel's dispatch where the build put the native libraries.
  Future<NpuStackCheck> stack(NpuStack vendor);

  /// Why this device cannot run [vendor]'s stack, or null when it can
  /// ([npuUnreachable]: for Qualcomm on Android, FastRPC opens; on Linux, a
  /// compute DSP the user may open, and libcdsprpc.so.1; Windows has no
  /// probe). Asked only for a vendor of [abi].
  String? unreachable(NpuStack vendor);

  /// The `dispatch_lib_dir` for LiteRT ([prepareNpuDispatchDir]). Throws
  /// [NpuDispatchUnavailableException] when the stack cannot be prepared.
  Future<String> prepareDispatchDir(NpuStack vendor);
}

/// The directory of [executable] — by default `Platform.resolvedExecutable`,
/// the running app.
String executableDirOf([String? executable]) =>
    File(executable ?? Platform.resolvedExecutable).parent.path;

/// The directory a build put this package's native libraries in on [os],
/// where LiteRT loads an NPU dispatch and the dispatch its stack from: in a
/// plain Dart program the code assets' directory (native_asset_dir.dart),
/// which is not the executable's (`dart run` runs the SDK's); in a Flutter
/// app [appNativeLibraryDirOf] of [platform]'s [NpuPlatform.executableDir],
/// which only an app reads.
String nativeLibraryDirOf(String os, NpuPlatform platform) =>
    liteRtLmOutsideFlutter
    ? requireNativeAssetDir()
    : appNativeLibraryDirOf(os, platform.executableDir);

/// Where a Flutter app's build put the native libraries: the bundle's `lib/`
/// beside [executableDir] on Linux, [executableDir] itself on Windows.
@visibleForTesting
String appNativeLibraryDirOf(String os, String executableDir) => switch (os) {
  'linux' => '$executableDir/lib',
  _ => executableDir,
};

/// The host this process runs on, with what only the app's platform layer
/// can answer coming from [platform].
/// [host], for a load the caller gave a prepared [dispatchDir]: the Intel
/// stack is checked in that directory, not beside the executable, and the
/// directory is the one a dispatch loads from. Null [dispatchDir]: [host].
LiteRtLmNpuHost npuHostWithDispatchDir(
  LiteRtLmNpuHost host,
  String? dispatchDir,
) => dispatchDir == null ? host : _PreparedDirNpuHost(host, dispatchDir);

final class _PreparedDirNpuHost implements LiteRtLmNpuHost {
  _PreparedDirNpuHost(this._host, this._dir);

  final LiteRtLmNpuHost _host;
  final String _dir;

  @override
  String get operatingSystem => _host.operatingSystem;

  @override
  String get abi => _host.abi;

  /// The stacks that are not opt-in are checked by their dispatch's file in
  /// the directory given; an opt-in one by the build's manifest, as without
  /// a directory.
  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async {
    final dispatch = switch (vendor) {
      NpuStack.intel => intelNpuDispatchLib,
      NpuStack.appleCoreAi => appleCoreAiDispatchFileName,
      NpuStack.qualcomm ||
      NpuStack.googleTensor ||
      NpuStack.mediatek ||
      NpuStack.nvidiaTensorRtRtx => null,
    };
    if (dispatch == null) return _host.stack(vendor);
    return File('$_dir${Platform.pathSeparator}$dispatch').existsSync()
        ? const NpuStackCheck.bundled()
        : NpuStackCheck.missing(
            '$dispatch is not in the dispatch directory passed as '
            'Backend.npu(dispatchDir: $_dir)',
          );
  }

  @override
  String? unreachable(NpuStack vendor) => _host.unreachable(vendor);

  /// [_dir], under the same one-vendor guard as a prepared directory
  /// ([claimNpuVendorWhile]). NVIDIA is refused: its runtimes are loaded by
  /// full path and its dispatch staged by this package, which a directory
  /// the caller prepared skips.
  @override
  Future<String> prepareDispatchDir(NpuStack vendor) {
    if (vendor == NpuStack.nvidiaTensorRtRtx) {
      throw NpuDispatchUnavailableException(
        'Backend.npu(dispatchDir:) is not supported for ${vendor.label}: '
        'its runtimes are loaded and its dispatch staged by litertlm_dart. '
        'Pass Backend.npu() without a directory',
      );
    }
    return claimNpuVendorWhile(vendor, () async => _dir);
  }
}

final class LiteRtLmPlatformNpuHost implements LiteRtLmNpuHost {
  const LiteRtLmPlatformNpuHost(this.platform);

  /// The manifest, the Android dispatch directory and the executable's
  /// directory.
  final NpuPlatform platform;

  @override
  String get operatingSystem => Platform.operatingSystem;

  @override
  String get abi => '${Abi.current()}';

  @override
  Future<NpuStackCheck> stack(NpuStack vendor) => npuStackOf(vendor, platform);

  @override
  String? unreachable(NpuStack vendor) =>
      npuUnreachable(vendor, operatingSystem, platformNpuProbes);

  /// [prepareNpuDispatchDir], refusing NVIDIA after another vendor's
  /// dispatch directory was prepared in this isolate, and another vendor
  /// after NVIDIA's ([npuOtherVendorRefusal]).
  @override
  Future<String> prepareDispatchDir(NpuStack vendor) => claimNpuVendorWhile(
    vendor,
    () => prepareNpuDispatchDir(vendor, platform),
  );
}

/// The vendor whose dispatch directory was prepared first in this isolate
/// (or is being prepared: [claimNpuVendorWhile] holds it from before its
/// await), how many preparations are in flight, and whether one succeeded.
NpuStack? _claimedNpuVendor;
int _pendingNpuClaims = 0;
bool _npuClaimCommitted = false;

/// Runs [prepare] for [vendor] under the one-vendor guard
/// ([npuOtherVendorRefusal]): the vendor is claimed before [prepare] starts,
/// so two loads of different vendors cannot both pass the check across the
/// await. A claim whose every preparation failed is released (LiteRT never
/// loaded that dispatch); one that succeeded stays for the isolate.
@visibleForTesting
Future<String> claimNpuVendorWhile(
  NpuStack vendor,
  Future<String> Function() prepare,
) async {
  if (npuOtherVendorRefusal(_claimedNpuVendor, vendor) case final reason?) {
    throw NpuDispatchUnavailableException(reason);
  }
  if (npuForeignDispatchRefusal(
        vendor,
        Platform.operatingSystem,
        debugNpuDispatchLoaded ?? npuDispatchLoadedInProcess,
      )
      case final reason?) {
    throw NpuDispatchUnavailableException(reason);
  }
  _claimedNpuVendor ??= vendor;
  _pendingNpuClaims++;
  try {
    final dir = await prepare();
    _npuClaimCommitted = true;
    return dir;
  } finally {
    _pendingNpuClaims--;
    if (!_npuClaimCommitted && _pendingNpuClaims == 0) {
      _claimedNpuVendor = null;
    }
  }
}

/// Forgets the claimed vendor, for tests only.
@visibleForTesting
void debugResetNpuVendorClaim() {
  _claimedNpuVendor = null;
  _pendingNpuClaims = 0;
  _npuClaimCommitted = false;
}

/// Why [vendor]'s dispatch cannot be prepared in a process that prepared
/// [first]'s, or null when it can.
///
/// LiteRT's dispatch is process-wide: the first NPU load that initializes it
/// keeps its vendor, and a later load of another vendor's dispatch only logs
/// "ignoring different requested library" and runs on the first. On Windows
/// x64 that would put an Intel bundle on NVIDIA's dispatch or the reverse, so
/// a load that would mix NVIDIA with another vendor is refused instead. Kept
/// per isolate, which is where loads prepare their dispatch (the caller's);
/// a prepared vendor whose engine then failed to create still counts, though
/// LiteRT would not have kept it. The vendors that predate NVIDIA keep
/// LiteRT's behaviour.
@visibleForTesting
String? npuOtherVendorRefusal(NpuStack? first, NpuStack vendor) {
  if (first == null || first == vendor) return null;
  if (first != NpuStack.nvidiaTensorRtRtx &&
      vendor != NpuStack.nvidiaTensorRtRtx) {
    return null;
  }
  return 'this process already prepared the ${first.label} NPU dispatch, and '
      "LiteRT's NPU dispatch is process-wide: one process uses one NPU vendor. "
      'Run the ${vendor.label} load in a new process';
}

/// The dispatch file names whose presence in the process rules out
/// [vendor]'s on [operatingSystem]: the other side of the NVIDIA / other
/// vendor split ([npuOtherVendorRefusal]), by the name each is loaded under
/// (on Linux NVIDIA's staged link resolves to the bundled file, so both
/// names count). Empty where no such pair exists.
@visibleForTesting
List<String> npuForeignDispatchNames(NpuStack vendor, String operatingSystem) =>
    switch ((vendor == NpuStack.nvidiaTensorRtRtx, operatingSystem)) {
      (true, 'windows') => const [intelNpuDispatchLib],
      (true, 'linux') => [androidLibFileName(qualcommDispatchLib)],
      (false, 'windows') => [
        'lib$nvidiaStagedDispatchName.dll',
        '$nvidiaDispatchLib.dll',
      ],
      (false, 'linux') => [
        androidLibFileName(nvidiaStagedDispatchName),
        androidLibFileName(nvidiaDispatchLib),
      ],
      _ => const [],
    };

/// Why [vendor]'s dispatch cannot be prepared because another vendor's is
/// already loaded in this process ([isLoaded] asks the process, not this
/// isolate: another isolate, or another copy of this package, may have
/// loaded it), or null.
///
/// What it does not catch: two isolates that claim different vendors at the
/// same moment can both pass before either dispatch is loaded (the
/// per-isolate claim, [claimNpuVendorWhile], serialises one isolate only),
/// and a dispatch LiteRT has unloaded is no longer visible, though LiteRT's
/// process-wide choice of vendor may outlive it.
@visibleForTesting
String? npuForeignDispatchRefusal(
  NpuStack vendor,
  String operatingSystem,
  bool Function(String fileName) isLoaded,
) {
  for (final name in npuForeignDispatchNames(vendor, operatingSystem)) {
    if (isLoaded(name)) {
      return 'this process already loaded $name, another vendor\'s NPU '
          "dispatch, and LiteRT's NPU dispatch is process-wide: one process "
          'uses one NPU vendor. Run the ${vendor.label} load in a new process';
    }
  }
  return null;
}

/// Replaces [npuDispatchLoadedInProcess] in tests.
@visibleForTesting
bool Function(String fileName)? debugNpuDispatchLoaded;

/// Whether a library named [fileName] is loaded in this process: on Windows
/// `GetModuleHandleW` (a loaded module of that base name); on Linux a mapping
/// of a file of that name in `/proc/self/maps` (LiteRT loads the dispatch by
/// full path, and ours has no SONAME, so `dlopen(name, RTLD_NOLOAD)` by bare
/// name would not find it); false elsewhere or when the process cannot be
/// asked.
bool npuDispatchLoadedInProcess(String fileName) {
  try {
    if (Platform.isWindows) {
      final getModuleHandle = DynamicLibrary.open('kernel32.dll')
          .lookupFunction<
            Pointer<Void> Function(Pointer<Utf16>),
            Pointer<Void> Function(Pointer<Utf16>)
          >('GetModuleHandleW');
      return using(
        (arena) =>
            getModuleHandle(fileName.toNativeUtf16(allocator: arena)) !=
            nullptr,
      );
    }
    if (Platform.isLinux) {
      return npuMapsHoldFile(
        File('/proc/self/maps').readAsStringSync(),
        fileName,
      );
    }
  } on Object {
    return false;
  }
  return false;
}

/// Whether [maps] (the text of `/proc/<pid>/maps`) maps a file named
/// [fileName].
@visibleForTesting
bool npuMapsHoldFile(String maps, String fileName) {
  for (final line in maps.split('\n')) {
    final slash = line.lastIndexOf('/');
    if (slash >= 0 && line.substring(slash + 1).trim() == fileName) {
      return true;
    }
  }
  return false;
}

/// Which vendor's NPU a load runs on ([NpuChosen]), or why none
/// ([NpuRefused]).
sealed class NpuChoice {
  const NpuChoice();
}

/// The load runs on [vendor]'s NPU.
final class NpuChosen extends NpuChoice {
  const NpuChosen(this.vendor);
  final NpuStack vendor;
}

/// No NPU this host reaches can run the load; [reason] says why, worded for
/// the person who has to fix it.
final class NpuRefused extends NpuChoice {
  const NpuRefused(this.reason);
  final String reason;
}

/// The one rule for which vendor's NPU a load runs on, for the LLM engine and
/// the EmbeddingGemma 2 placement alike.
///
/// The candidates are the vendors of the host's ABI ([NpuStack.forAbi]): for a
/// bundle compiled for an NPU ([target], its `LiteRtStamp`), only that vendor;
/// for a [genericBundle] (one that was read and is compiled for no NPU), only
/// the vendors that compile a generic bundle on the device
/// ([NpuStack.compilesGenericBundles]: NVIDIA TensorRT-RTX), since on any
/// other LiteRT would run it on the CPU and report the NPU; otherwise (a file
/// that could not be read) each that runs such a file
/// ([NpuStack.runsUnreadBundles]: not Apple Core AI), in [NpuStack]
/// declaration order. The caller refuses a
/// stamped vendor this package or this host has no dispatch for before it
/// asks, so that the refusal names the vendor rather than this host's stack.
/// For each candidate the build is asked before the device: an app that did not
/// bundle an opt-in stack must not even dlopen that vendor's library. A stack
/// the manifest cannot vouch for (no binding in a background isolate) goes on
/// to the probe: preparing its dispatch directory checks the libraries before
/// anything is loaded. The first candidate whose stack is there and whose
/// device answers is chosen.
Future<NpuChoice> chooseNpuVendor({
  required NpuStamp? target,
  required LiteRtLmNpuHost host,
  bool genericBundle = false,
}) async {
  final compiledFor = target == null ? null : npuVendorOf(target);
  final generic = target == null && genericBundle;
  final candidates = [
    for (final vendor in NpuStack.forAbi(host.abi))
      if (target != null
          ? vendor == compiledFor
          : generic
          ? vendor.compilesGenericBundles
          : vendor.runsUnreadBundles)
        vendor,
  ];
  if (candidates.isEmpty) {
    final stampOnly = [
      for (final vendor in NpuStack.forAbi(host.abi))
        if (!vendor.runsUnreadBundles) vendor.label,
    ];
    return NpuRefused(
      target != null
          // The host may run another vendor: this one is what is missing.
          ? 'no ${compiledFor?.label ?? target.vendor} NPU dispatch stack '
                'ships for ${host.abi}'
          : generic
          ? npuNoGenericCompilerReason(host.abi)
          : stampOnly.isNotEmpty
          ? 'the NPU of ${host.abi} (${npuSentenceList(stampOnly)}) runs only '
                'bundles compiled for it, and this file could not be read to '
                'tell'
          : npuNoVendorReason(host.abi),
    );
  }
  final reasons = <String>[];
  for (final vendor in candidates) {
    final stack = await host.stack(vendor);
    if (!stack.known) {
      runtimeLog(
        '[NPU] ${stack.reason}; trying the ${vendor.label} NPU, the platform '
        'side checks the libraries',
      );
    } else if (!stack.bundled) {
      reasons.add(stack.reason!);
      continue;
    }
    final unreachable = host.unreachable(vendor);
    if (unreachable == null) return NpuChosen(vendor);
    reasons.add(unreachable);
  }
  return NpuRefused(reasons.join('; '));
}

/// Why a generic bundle (compiled for no NPU) cannot run on an NPU on [abi]:
/// no vendor there compiles one on the device
/// ([NpuStack.compilesGenericBundles]).
String npuNoGenericCompilerReason(String abi) {
  final where = {
    for (final vendor in NpuStack.values)
      if (vendor.compilesGenericBundles) ...vendor.abis,
  };
  return 'no NPU stack for $abi compiles a bundle on the device (only '
      '${npuSentenceList([for (final vendor in NpuStack.values)
        if (vendor.compilesGenericBundles) vendor.label])} does, on ${npuSentenceList(where.toList()..sort())})';
}

/// What an NPU attempt hands LiteRT-LM: the `dispatch_lib_dir` its vendor
/// prepared, what to set `use_hw_masking_for_npu` to ([npuHwMasking]; null
/// leaves LiteRT-LM's resolution: the bundle's NPU executor metadata, else
/// off), and whether the load's weight banks are to be claimed
/// ([npuStagesWeightBanks]), and the other three NPU executor flags
/// ([npuExecutorFlagsFor]; null leaves LiteRT-LM's resolution).
typedef NpuDispatch = ({
  String dir,
  bool? useHwMasking,
  bool stagesWeightBanks,
  ({bool neonGreedySampling, bool hwCacheUpdate, bool hwPle})? executorFlags,
});

/// The NPU executor flags other than the mask, as every NPU load had them up
/// to LiteRT-LM v0.19.1, where all four flags defaulted to on. v0.20.0
/// (upstream fd79fb15) resolves an unset flag from the bundle's NPU executor
/// metadata, else off, which would change the decode path of every NPU bundle
/// we know; so they are set explicitly until the new defaults are measured per
/// vendor (0.20 migration decision D5).
const ({bool neonGreedySampling, bool hwCacheUpdate, bool hwPle})
npuExecutorFlags = (neonGreedySampling: true, hwCacheUpdate: true, hwPle: true);

/// The NPU executor flags an LLM load on [vendor] sets: [npuExecutorFlags]
/// for the vendors that ran with them up to v0.19.1 (Qualcomm, Google Tensor,
/// MediaTek, Intel); null for Apple Core AI and NVIDIA TensorRT-RTX, which
/// never ran with them, so LiteRT-LM's own resolution applies (the bundle's
/// NPU executor metadata, else off; the one Core AI run, 2026-12-07, set
/// nothing).
({bool neonGreedySampling, bool hwCacheUpdate, bool hwPle})?
npuExecutorFlagsFor(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm ||
  NpuStack.googleTensor ||
  NpuStack.mediatek ||
  NpuStack.intel => npuExecutorFlags,
  NpuStack.appleCoreAi || NpuStack.nvidiaTensorRtRtx => null,
};

/// What an LLM engine on [vendor]'s NPU sets `use_hw_masking_for_npu` to for
/// the bundle at [path] ([bundle]: null when the file could not be read).
///
/// Qualcomm, Tensor and MediaTek: on, explicitly — the value they ran with up
/// to LiteRT-LM v0.19.1, where it was the default; v0.20.0 resolves an unset
/// flag to the bundle's metadata, else off, so it is set until the new default
/// is measured per vendor (see [npuExecutorFlags], decision D5).
///
/// Intel: off (false), because with it on LiteRT sets up the kWH HW mask
/// method, which Intel preview NPUs (LunarLake/PantherLake) did not fully
/// support → CFG check failure 0xc0000409 (per Matt Kreileder's Intel NPU
/// pipeline instructions). Up to LiteRT-LM v0.19.1 the flag defaulted to on,
/// so off had to be set; from v0.20.0 (fd79fb15) off is LiteRT-LM's own
/// default (an unset flag resolves to the bundle's NPU executor metadata,
/// else off). It stays explicit, so that no bundle's metadata turns the kWH
/// method back on. On, explicitly, for a bundle whose `tf_lite_aux` section
/// is one of [intelBrokenNpuMaskAux] (Intel's public Gemma 4 26B A4B
/// for Panther Lake), whose NPU-compiled mask graphs are wrong: the masks are
/// then computed by the runtime. Every other Intel bundle, including the
/// Panther Lake ones whose mask graphs are compiled for the NPU and right
/// (Intel's 12Bs, Google's E2B `_intel_PTL`), stays off.
///
/// Only an aux section stamped for the Panther Lake NPU, of a listed length,
/// is hashed ([sha256OfRange], off the calling isolate by default); a hash
/// that cannot be read is logged and counts as unlisted.
///
/// Apple Core AI and NVIDIA TensorRT-RTX: null, LiteRT-LM's own resolution
/// (the bundle's NPU executor metadata, else off). The one Core AI run
/// (2026-12-07, LiteRT-LM 0.21 nightly through its Python API) set nothing;
/// NVIDIA's generic bundles take LiteRT-LM's compiled-model executor, which
/// does not read the flag.
Future<bool?> npuHwMasking(
  NpuStack vendor,
  BundleInfo? bundle, {
  required String path,
  List<BrokenNpuMaskAux> broken = intelBrokenNpuMaskAux,
  Future<String> Function(String path, int begin, int end) sha256OfRange =
      sha256OfFileRange,
}) async => switch (vendor) {
  NpuStack.qualcomm => true,
  NpuStack.googleTensor => true,
  NpuStack.mediatek => true,
  NpuStack.intel => await _intelBrokenNpuMasks(
    bundle,
    path: path,
    broken: broken,
    sha256OfRange: sha256OfRange,
  ),
  NpuStack.appleCoreAi => null,
  NpuStack.nvidiaTensorRtRtx => null,
};

Future<bool> _intelBrokenNpuMasks(
  BundleInfo? bundle, {
  required String path,
  required List<BrokenNpuMaskAux> broken,
  required Future<String> Function(String path, int begin, int end)
  sha256OfRange,
}) async {
  final aux = bundle?.sectionOf('tf_lite_aux');
  final stamp = aux?.npuTarget;
  if (aux == null ||
      stamp == null ||
      !stamp.isIntel ||
      stamp.soc.toUpperCase() != 'PTL' ||
      !broken.any((b) => b.length == aux.length)) {
    return false;
  }
  final String digest;
  try {
    digest = await sha256OfRange(path, aux.begin, aux.end);
  } on FileSystemException catch (e) {
    // Printed in release builds too: a listed bundle that goes unrecognised
    // runs its broken masks and degrades past ~2,048 tokens.
    // ignore: avoid_print
    print(
      '[litertlm_dart] NPU: could not hash the tf_lite_aux '
      'section of $path ($e); use_hw_masking_for_npu stays false',
    );
    return false;
  }
  for (final b in broken) {
    if (b.length == aux.length && b.sha256 == digest) {
      runtimeLog('[LiteRtLmEngine] NPU: ${b.file}: ${b.issue}');
      return true;
    }
  }
  return false;
}

/// A `tf_lite_aux` section known to carry broken NPU-compiled attention-mask
/// graphs, by its length and the sha256 of its bytes.
typedef BrokenNpuMaskAux = ({
  int length,
  String sha256,
  String file,
  String issue,
});

/// The `tf_lite_aux` sections whose NPU-compiled mask graphs are wrong, so
/// [npuHwMasking] has the runtime compute the masks for them.
///
/// Hugging Face `litert-community/gemma-4-26B-A4B-it-litert-lm`,
/// `gemma4-26B-A4B-it-Intel_PTL_NPU.litertlm` (whole file sha256
/// `fc61159b…6c93`, created 2026-10-30): its aux mask graphs
/// (`prefill_mask_1024`, `decode_mask`) are compiled to NPU DISPATCH_OPs in
/// FP16, which holds the sliding-window positions exactly only up to 2,048.
/// Measured 2026-11-13 on a Panther Lake PC (native-v0.19.1-b): text identical
/// to a build with CPU masks up to position ~2,048 and wrong after it; with
/// `use_hw_masking_for_npu=true` the same file was exact at 4,919 tokens and
/// engine create did not crash. The aux sections of Intel's public and
/// private Gemma 4 12B, Intel's private 26B and Google's Gemma 4 E2B
/// `_intel_PTL` hash otherwise and run right without it.
const List<BrokenNpuMaskAux> intelBrokenNpuMaskAux = [
  (
    length: 5806310,
    sha256: '17accf36c4da07fcdf50abdcc43bd00f6b05d9f2eaee95fa18aaf73e67ebfe28',
    file: 'gemma4-26B-A4B-it-Intel_PTL_NPU.litertlm',
    issue:
        'its tf_lite_aux attention masks are compiled for the NPU in FP16 and '
        'are wrong past ~2,048 tokens; the runtime computes them instead '
        '(use_hw_masking_for_npu=true)',
  ),
];

List<BrokenNpuMaskAux> _brokenNpuMaskAuxInUse = intelBrokenNpuMaskAux;

/// The list the engine's loads check: [intelBrokenNpuMaskAux], unless a test
/// replaced it ([debugIntelBrokenNpuMaskAux]).
List<BrokenNpuMaskAux> get brokenNpuMaskAuxInUse => _brokenNpuMaskAuxInUse;

/// Replaces [brokenNpuMaskAuxInUse]; null restores [intelBrokenNpuMaskAux].
@visibleForTesting
set debugIntelBrokenNpuMaskAux(List<BrokenNpuMaskAux>? list) =>
    _brokenNpuMaskAuxInUse = list ?? intelBrokenNpuMaskAux;

/// The sha256 of bytes `[begin, end)` of the file at [path], read and hashed
/// on a spawned isolate (a 5.8 MB section is milliseconds, but not on the UI
/// isolate). Throws [FileSystemException] when the file cannot be read or ends
/// before [end].
Future<String> sha256OfFileRange(String path, int begin, int end) =>
    Isolate.run(() {
      final file = File(path).openSync();
      try {
        file.setPositionSync(begin);
        // readIntoSync may return fewer bytes than asked before the end of
        // the file (network and virtual file systems), so read until the
        // range is consumed; only an empty read is the end of the file.
        final bytes = Uint8List(end - begin);
        var read = 0;
        while (read < bytes.length) {
          final n = file.readIntoSync(bytes, read);
          if (n == 0) {
            throw FileSystemException('the file ends before byte $end', path);
          }
          read += n;
        }
        return sha256.convert(bytes).toString();
      } finally {
        file.closeSync();
      }
    });

/// Whether a load on [vendor]'s NPU writes weight banks to the temp directory
/// that its process must claim (intel_weight_banks.dart). Intel: the Windows
/// dispatch copies a bundle's shared weight pool there during the create.
bool npuStagesWeightBanks(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm => false,
  NpuStack.googleTensor => false,
  NpuStack.mediatek => false,
  NpuStack.intel => true,
  NpuStack.appleCoreAi => false,
  NpuStack.nvidiaTensorRtRtx => false,
};

/// Whether this build carries [vendor]'s NPU stack where LiteRT will load it:
/// for Qualcomm, what NativeAssetsManifest.json says the build bundled
/// ([checkNpuStackInManifest], read through [platform] and cached per
/// vendor); for Intel, whether its dispatch is where the build put the
/// native libraries ([checkIntelNpuStack], [nativeLibraryDirOf]) — the
/// directory LiteRT is pointed at, and a stack that answers
/// [NpuStackCheck.unknown] there would go unchecked: Intel's
/// [prepareNpuDispatchDir] checks nothing (it only sweeps stale weight
/// banks).
Future<NpuStackCheck> npuStackOf(NpuStack vendor, NpuPlatform platform) async =>
    switch (vendor) {
      NpuStack.qualcomm => await _checkManifest(vendor, platform),
      NpuStack.googleTensor => await _checkManifest(vendor, platform),
      NpuStack.mediatek => await _checkManifest(vendor, platform),
      NpuStack.intel => checkIntelNpuStack(
        nativeLibraryDirOf('windows', platform),
      ),
      NpuStack.appleCoreAi => checkAppleCoreAiStack(
        appleCoreAiDispatchBinary(platform),
      ),
      NpuStack.nvidiaTensorRtRtx => await _checkManifest(vendor, platform),
    };

Future<NpuStackCheck> _checkManifest(NpuStack vendor, NpuPlatform platform) =>
    checkNpuStackInManifest(
      vendor,
      read: platform.readNativeAssetsManifest,
      cache: true,
    );

/// The `dispatch_lib_dir` to hand LiteRT for [vendor] on this host: the
/// prepared Qualcomm libraries on Android ([prepareAndroidNpuDispatchDir]) and
/// on Linux ([prepareLinuxNpuDispatchDir]), [nativeLibraryDirOf] for Intel,
/// after deleting the weight banks of Intel loads whose process is
/// gone. [platform] answers what only the app's platform layer can.
/// Throws [NpuDispatchUnavailableException] when the stack cannot be prepared.
///
/// [operatingSystem] is `Platform.operatingSystem` unless a test names one:
/// that getter has no override seam, so the Windows arm is otherwise
/// unreachable from a test run on another host.
Future<String> prepareNpuDispatchDir(
  NpuStack vendor,
  NpuPlatform platform, {
  String? operatingSystem,
}) async => switch (vendor) {
  NpuStack.qualcomm => switch (operatingSystem ?? Platform.operatingSystem) {
    'android' => await prepareAndroidNpuDispatchDir(
      npuStackLibs(vendor, 'android'),
      vendor,
      platform,
    ),
    'linux' => prepareLinuxNpuDispatchDir(
      nativeLibraryDirOf('linux', platform),
    ),
    final os => throw StateError(
      'NpuStack.qualcomm has no dispatch directory on $os',
    ),
  },
  NpuStack.googleTensor => switch (operatingSystem ??
      Platform.operatingSystem) {
    'android' => await prepareAndroidNpuDispatchDir(
      npuStackLibs(vendor, 'android'),
      vendor,
      platform,
    ),
    final os => throw StateError(
      'NpuStack.googleTensor has no dispatch directory on $os',
    ),
  },
  NpuStack.mediatek => switch (operatingSystem ?? Platform.operatingSystem) {
    'android' => await prepareAndroidNpuDispatchDir(
      npuStackLibs(vendor, 'android'),
      vendor,
      platform,
    ),
    final os => throw StateError(
      'NpuStack.mediatek has no dispatch directory on $os',
    ),
  },
  NpuStack.intel => switch (operatingSystem ?? Platform.operatingSystem) {
    'windows' => await _prepareIntelDispatchDir(
      nativeLibraryDirOf('windows', platform),
    ),
    final os => throw StateError(
      'NpuStack.intel has no dispatch directory on $os',
    ),
  },
  NpuStack.appleCoreAi => switch (operatingSystem ?? Platform.operatingSystem) {
    'macos' => prepareAppleCoreAiDispatchDir(platform),
    final os => throw StateError(
      'NpuStack.appleCoreAi has no dispatch directory on $os',
    ),
  },
  NpuStack.nvidiaTensorRtRtx => switch (operatingSystem ??
      Platform.operatingSystem) {
    final os && ('linux' || 'windows') => prepareNvidiaDispatchDir(
      nativeLibraryDirOf(os, platform),
      operatingSystem: os,
    ),
    final os => throw StateError(
      'NpuStack.nvidiaTensorRtRtx has no dispatch directory on $os',
    ),
  },
};

/// Returns the directory to hand LiteRT as `dispatch_lib_dir` on Android for
/// one vendor's stack, [libs] (CodeAsset names) — for the LLM engine and the
/// EmbeddingGemma 2 embedding pass alike (the pass asks from
/// `LiteRtEmbeddingBackend.describe()`, on the caller's isolate: this goes
/// through a platform channel, which core's worker cannot reach).
///
/// LiteRT scans it for every libLiteRtDispatch*.so and loads the first it
/// finds, so the directory must hold this vendor's dispatch and no other's.
/// What else must be there is the vendor's rule: Qualcomm's dispatch loads
/// libQnnHtp/libQnnSystem from it and puts it on ADSP_LIBRARY_PATH for the
/// Skels, so the whole QNN stack must exist there as files. The core plugin
/// returns a directory holding exactly [libs] — nativeLibraryDir when the
/// installer extracted them and it holds no other dispatch or compiler plugin,
/// else a copy taken from the base APK or its config split (a Play install).
/// A core from before that rule returns nativeLibraryDir whatever else it
/// holds, so adding a second Android vendor needs a core with that rule. This
/// package does not depend on core, and flutter_edge_ai_litertlm takes every
/// litertlm_dart 0.20.x, so a new adapter with a raised core floor would not
/// reach apps on a published one: such a change cannot ship as a 0.20.x
/// release. The list comes
/// from here because the build decides it; [platform] asks the core plugin
/// (`FlutterNpuPlatform.prepareAndroidDispatchDir`).
Future<String> prepareAndroidNpuDispatchDir(
  List<String> libs,
  NpuStack vendor,
  NpuPlatform platform,
) async {
  final dir = await platform.prepareAndroidDispatchDir([
    for (final n in libs) androidLibFileName(n),
  ], vendor);
  if (dir == null) {
    throw const NpuDispatchUnavailableException(
      'prepareNpuDispatchDir returned no directory',
    );
  }
  return dir;
}

/// Returns the directory to hand LiteRT as `dispatch_lib_dir` on Linux arm64,
/// after loading what QNN cannot find on its own. Shared with the
/// EmbeddingGemma 2 pass; the libraries it loads are process-wide, so loading
/// them from the caller's isolate serves the embedding worker too.
///
/// Native Assets puts the whole stack in the bundle's `lib/`. From there the
/// dispatch loads libQnnHtp and libQnnSystem by full path, and prepends the
/// directory to `ADSP_LIBRARY_PATH` so FastRPC finds the Skels (fastrpc appends
/// the system DSP paths itself). One step it cannot do: libQnnHtp opens its
/// Hexagon Stub by bare name and has no RPATH, so glibc searches
/// LD_LIBRARY_PATH and the system — never the app — and LD_LIBRARY_PATH cannot
/// change after the process started. A library already loaded under that
/// SONAME is matched first, so the Stubs are loaded here by full path, after
/// the libcdsprpc.so shim they NEED. [libDir] is where the build put them
/// ([nativeLibraryDirOf]).
String prepareLinuxNpuDispatchDir(String libDir) {
  final missing = [
    for (final n in qualcommNpuLibsLinux)
      if (!File('$libDir/${androidLibFileName(n)}').existsSync())
        androidLibFileName(n),
  ];
  if (missing.isNotEmpty) {
    throw NpuDispatchUnavailableException(
      'the Qualcomm NPU stack is not in $libDir (missing ${missing.join(', ')}); '
      'build the app with hooks.user_defines.litertlm_dart.'
      '$qualcommNpuUserDefine: true',
    );
  }
  for (final n in [
    cdsprpcShimLib,
    for (final lib in qairtLinuxLibs)
      if (lib.endsWith('Stub')) lib,
  ]) {
    final path = '$libDir/${androidLibFileName(n)}';
    try {
      DynamicLibrary.open(path);
    } on Object catch (e) {
      throw NpuDispatchUnavailableException('$path did not load: $e');
    }
  }
  return libDir;
}

/// [libDir], the Intel NPU's dispatch directory ([nativeLibraryDirOf]), after
/// deleting the weight banks earlier processes left behind
/// ([sweepStaleIntelWeightBanks]): before this load stages its own, so on a
/// disk the last ones filled, the next one fits. On another isolate: it lists
/// the temp directory and can delete gigabytes.
Future<String> _prepareIntelDispatchDir(String libDir) async {
  if (Platform.isWindows) {
    await Isolate.run(
      () => sweepStaleIntelWeightBanks(
        keep: Platform.environment['LITERT_OV_WEIGHTS_PATH'],
      ),
    );
  }
  return libDir;
}

/// The library LiteRT loads from the dispatch directory for an Intel NPU: our
/// OpenVINO dispatch, which the Windows x64 native archive carries with
/// OpenVINO and TBB (hook/build.dart, `windowsExtraLibs`). Not opt-in, so it
/// is in every Windows x64 build.
const intelNpuDispatchLib = 'LiteRtDispatch.dll';

/// Whether [dir] holds [intelNpuDispatchLib].
///
/// File presence, unlike [checkNpuStackInManifest]: [dir] is the
/// directory LiteRT is pointed at, so the question is what it will find
/// there. Only the dispatch is checked — which of the OpenVINO and TBB
/// libraries a precompiled EmbeddingGemma 2 graph needs has not been
/// established on Intel NPU hardware, and a stack that cannot serve the bundle
/// still fails the pass's probe embed at load.
NpuStackCheck checkIntelNpuStack(String dir) =>
    File('$dir${Platform.pathSeparator}$intelNpuDispatchLib').existsSync()
    ? const NpuStackCheck.bundled()
    : NpuStackCheck.missing(
        liteRtLmOutsideFlutter
            ? "$intelNpuDispatchLib is not among this program's code assets "
                  '($dir). Every Windows x64 build with litertlm_dart puts '
                  'the Intel NPU stack there: run the program with dart run '
                  'or dart test, or ship the whole dart build cli bundle'
            : '$intelNpuDispatchLib is not beside the executable ($dir). Every '
                  'Windows x64 build with litertlm_dart puts the Intel NPU '
                  'stack there; ship all the DLLs the build put next to the '
                  'executable with the app',
      );
