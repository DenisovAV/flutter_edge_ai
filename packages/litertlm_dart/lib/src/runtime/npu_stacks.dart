/// The NPU vendors this package dispatches to and their stacks, named once for
/// the places that must agree on them: the build hook (what gets bundled), the
/// runtime gate (what this build bundled, read back from Flutter's
/// NativeAssetsManifest.json) and the Android channel call that extracts the
/// libraries for LiteRT.
///
/// Pure Dart on purpose, with no imports at all: `hook/build.dart` imports this
/// file and runs on the plain Dart VM, so nothing here may import Flutter, and
/// the web arm reaches it too (through `litertlm_bundle_info.dart`), so nothing
/// here may import dart:io, dart:ffi or dart:isolate either.
library;

/// A vendor whose NPU this package dispatches to.
///
/// A bundle compiled for an NPU names its vendor in the `LiteRtStamp` its
/// compiler wrote (`npuVendorOf(target)`, internal); which vendor a load runs
/// on is decided by `chooseNpuVendor` (lib/src/ffi/npu_vendor_host.dart), for
/// the LLM engine and the EmbeddingGemma 2 placement alike. LiteRT never checks
/// the stamp against the dispatch it loads, so this choice is the only guard.
///
/// The runtime answers that differ per vendor — the build's stack, the device
/// probe (`npuUnreachable`, one member per probe on `NpuProbes`), the dispatch
/// directory, the HW masking setting, the wording — are `switch`es over this
/// enum with no default, so a vendor added here is a compile error at each of
/// them. NOT forced by the compiler, and needed for a new vendor all the same:
/// its native build (`native/litert_lm/build_*.sh`), its files in
/// `verify_tarball_manifest.sh` REQUIRED, its system libraries as
/// `<uses-native-library>` in the core plugin's AndroidManifest.xml (the
/// probe's dlopen fails in the app's namespace without them), the core version
/// floor in this package's pubspec when core's side changes, the docs, the
/// example's catalog enum (`EmbeddingNpuVendor`), and core's `NpuVendor`
/// when the adapter is to name it. A vendor whose stack ships a LiteRT
/// compiler plugin makes a generic bundle's on-device compile real: it sets
/// [compilesGenericBundles], and its plugin belongs in [npuStackLibs]
/// (NVIDIA TensorRT-RTX; the load plan's `_textBackendsAllowed` asks it).
///
/// Declaration order is the order in which a load whose bundle could not be
/// read tries the vendors of its ABI; a device is expected to reach at most
/// one. A generic bundle that was read is tried only on the vendors that
/// compile on the device ([compilesGenericBundles]).
/// LiteRT's dispatch is process-global: the first NPU load that initializes it
/// fixes the vendor and the dispatch directory for every later NPU load in the
/// process (`IsTheApiInitialized`, litert/runtime/dispatch/litert_dispatch.cc;
/// a failed init fixes nothing), so one process uses one NPU vendor (on
/// Windows x64 Intel or NVIDIA, not both). It is per copy of LiteRT: another
/// plugin's `libLiteRt` (flutter_litert) keeps its own.
enum NpuStack {
  /// Qualcomm Hexagon through QNN, in apps that opt in with
  /// [qualcommNpuUserDefine].
  qualcomm(
    'Qualcomm',
    stampVendor: 'qualcomm',
    abis: {'android_arm64', 'linux_arm64'},
  ),

  /// Google Tensor G5/G6 through the Pixel system's LiteRT Edge TPU runtime,
  /// in apps that opt in with [googleTensorNpuUserDefine]. The dispatch bridge
  /// ships in the Android native tarball and is bundled only then; the
  /// runtime stays on the system image.
  googleTensor('Google Tensor', stampVendor: 'google', abis: {'android_arm64'}),

  /// MediaTek APUs (Dimensity) through NeuroPilot, in apps that opt in with
  /// [mediatekNpuUserDefine]. The dispatch is Google's, from its
  /// `litert-npu-runtime-mediatek` AAR, fetched by the build hook; the
  /// NeuroPilot runtime stays on the device (MediaTek's licence lets it reach
  /// users only inside an app).
  mediatek('MediaTek', stampVendor: 'mediatek', abis: {'android_arm64'}),

  /// Intel NPUs (Lunar Lake, Panther Lake) through OpenVINO, in every Windows
  /// x64 build. Google's `…_Intel_PTL` bundles are stamped `IntelOpenVINO` /
  /// `PTL` (read from the published 270m, 440m and 740m, revisions 9be6e8b9,
  /// e301f74d, 24d962e9); a bare `Intel` is not LiteRT's stamp.
  intel('Intel', stampVendor: 'intelopenvino', abis: {'windows_x64'}),

  /// Experimental: Apple's Neural Engine through Core AI (macOS 27 and later
  /// on Apple silicon), in every macOS arm64 build. The dispatch
  /// ([appleCoreAiDispatchLib]) is built from the LiteRT pin
  /// (`litert/vendors/apple_coreai/dispatch`, LiteRT a5d835ce) and ships in
  /// the macOS archive; Core AI itself is the system's framework. macOS only:
  /// LiteRT-LM compiles its NPU backend out on iOS (`disable_npu_backend` in
  /// `build_config/BUILD`).
  ///
  /// Bundles are compiled ahead of time by LiteRT's Core AI compiler and are
  /// stamped `Apple` / `APPLE_SILICON` (read from
  /// `gemma-4-E2B-it_Apple_APPLE_SILICON.litertlm`, Google's
  /// `gemma-4-E2B-it_NPU_Uncompiled.litertlm` compiled with coreai-core
  /// 1.0.0, 2026-12-07). Measured on that bundle on an M5 Pro, macOS 27.0.1:
  /// decode ~2 tokens/s against 10-14 on the CPU, one of two answers with a
  /// wrong token, first load 50 s, 12 s cached; Apple's compiler runs parts of
  /// the decode graph off the Neural Engine without saying so, and Core AI
  /// writes about 1 GB or more per model to `~/Library/Caches/coreai-cache`
  /// whatever cache directory the engine is given. No catalog model.
  appleCoreAi(
    'Apple Core AI',
    stampVendor: 'apple',
    abis: {'macos_arm64'},
    runsUnreadBundles: false,
  ),

  /// NVIDIA RTX GPUs through TensorRT for RTX, in apps that opt in with
  /// [nvidiaNpuUserDefine]. LiteRT runs it as an NPU vendor
  /// (`Backend.npu()`); the device is a GPU. Unlike every other vendor it
  /// compiles a generic bundle on the device ([compilesGenericBundles]):
  /// LiteRT's NVIDIA compiler plugin builds a TensorRT engine for each
  /// selected signature at load, so it needs no bundle compiled for it. A
  /// bundle compiled ahead of time by that plugin would be stamped `NVIDIA` /
  /// `tensorrt-rtx` (`kPluginManufacturer`, `kPluginSocModel` in
  /// `litert/vendors/nvidia/compiler/compiler_plugin.cc` at LiteRT a5d835ce);
  /// none is published.
  nvidiaTensorRtRtx(
    'NVIDIA TensorRT-RTX',
    stampVendor: 'nvidia',
    abis: {'linux_x64', 'windows_x64'},
    compilesGenericBundles: true,
  );

  const NpuStack(
    this.label, {
    required this.stampVendor,
    required this.abis,
    this.compilesGenericBundles = false,
    this.runsUnreadBundles = true,
  });

  /// The vendor's name in messages.
  final String label;

  /// The vendor field of the `LiteRtStamp` LiteRT's compiler writes for this
  /// vendor, in lower case.
  final String stampVendor;

  /// The hosts, in `Abi.current()` spelling, where this package runs this
  /// vendor's NPU bundles: the only answer to where a vendor runs, so a host
  /// whose ABI is not here is never asked about this vendor.
  final Set<String> abis;

  /// Whether this vendor's stack ships a LiteRT compiler plugin that compiles
  /// a generic bundle (one compiled for no NPU) on the device, so that such a
  /// bundle may be tried on `npu` where this vendor's stack is bundled and its
  /// device probe passes. The one exception to the load plan's rule that a
  /// generic bundle is never tried on the NPU (`_textBackendsAllowed` in
  /// `litertlm_load_plan.dart`): only NVIDIA TensorRT-RTX.
  final bool compilesGenericBundles;

  /// Whether a load of a file the bundle reader could not read (no stamp to
  /// go by) may be tried on this vendor, as the vendors before it always
  /// were. Not Apple Core AI, which is experimental and has no compiler
  /// plugin: LiteRT would run such a file on the CPU and report the NPU.
  final bool runsUnreadBundles;

  /// The vendor of a bundle stamped [vendor] (any case), or null when this
  /// package has no dispatch for it.
  static NpuStack? forStamp(String vendor) {
    final lower = vendor.toLowerCase();
    for (final candidate in values) {
      if (candidate.stampVendor == lower) return candidate;
    }
    return null;
  }

  /// The vendors whose NPU bundles run on [abi], in declaration order.
  static List<NpuStack> forAbi(String abi) => [
    for (final vendor in values)
      if (vendor.abis.contains(abi)) vendor,
  ];
}

/// [items] joined for a sentence: `A`, `A and B`, `A, B and C`.
String npuSentenceList(Iterable<String> items) {
  final list = items.toList();
  if (list.length < 2) return list.join();
  return '${list.sublist(0, list.length - 1).join(', ')} and ${list.last}';
}

/// `hooks.user_defines.litertlm_dart.qualcomm_npu: true` in the
/// app's pubspec (the workspace root pubspec for a pub-workspace member)
/// bundles the Qualcomm NPU stack into the app's Android arm64 and Linux arm64
/// builds; the hook picks the source per target. Setting it means accepting
/// Qualcomm's licence for the QNN runtime.
const qualcommNpuUserDefine = 'qualcomm_npu';

/// Optional Maven repository to fetch the QNN runtime from instead of Maven
/// Central (a mirror). The pinned checksum is verified either way.
const qualcommNpuMavenUrlUserDefine = 'qualcomm_npu_maven_url';

/// Optional path to a pre-downloaded `qnn-runtime-<version>.aar`, resolved
/// against the pubspec that declares it — for offline or air-gapped builds and
/// for mirrors that need credentials.
const qualcommNpuAarUserDefine = 'qualcomm_npu_aar';

/// Our Qualcomm dispatch library (built from the LiteRT pin, Apache 2.0). It
/// ships in the native tarball and is bundled only with [qualcommNpuUserDefine].
const qualcommDispatchLib = 'LiteRtDispatch_Qualcomm';

/// The user_define that bundles the Google Tensor dispatch bridge into an
/// Android app. Opt-in, as for Qualcomm: the bridge is built from LiteRT's
/// `litert/vendors/google_tensor`, a directory Google's Tensor SDK terms
/// (`TERMS_OF_USE.md` there) cover besides the sources' own licence headers.
const googleTensorNpuUserDefine = 'google_tensor_npu';

/// Our Google Tensor dispatch bridge, built from the LiteRT pin's
/// `litert/vendors/google_tensor/dispatch`. It ships in the Android native
/// tarball and is bundled only with [googleTensorNpuUserDefine]. It
/// late-binds [googleTensorSystemRuntime] from the Pixel system image, which
/// this package never redistributes.
const googleTensorDispatchLib = 'LiteRtDispatch_GoogleTensor';

/// The Pixel system runtime used by [googleTensorDispatchLib].
const googleTensorSystemRuntime = 'libedgetpu_litert.so';

/// The complete app-bundled Google Tensor stack: the bridge only.
const googleTensorNpuLibs = [googleTensorDispatchLib];

/// The user_define that bundles the MediaTek NPU dispatch into an Android
/// app. Opt-in, as for Qualcomm: Google's dispatch is fetched at build time
/// from its `com.google.ai.edge.litert:litert-npu-runtime-mediatek` AAR, and
/// it drives MediaTek's NeuroPilot runtime on the device, which is under
/// MediaTek's licence.
const mediatekNpuUserDefine = 'mediatek_npu';

/// Optional Maven repository to fetch the MediaTek dispatch AAR from instead
/// of Google Maven (a mirror). The pinned checksum is verified either way.
const mediatekNpuMavenUrlUserDefine = 'mediatek_npu_maven_url';

/// Optional path to a pre-downloaded `litert-npu-runtime-mediatek-<version>.aar`,
/// resolved against the pubspec that declares it — for offline builds and for
/// mirrors that need credentials.
const mediatekNpuAarUserDefine = 'mediatek_npu_aar';

/// The MediaTek dispatch LiteRT loads: our adapter
/// (`native/litert_lm/mediatek_dispatch_compat.c`, in the native tarball since
/// native-v0.19.1-c). LiteRT `f59b79337`, in the LiteRT pin of LiteRT-LM
/// 0.19, loads a dispatch only through `LiteRtDispatchQueryInterface`, which
/// Google's AAR build (2.3.0, 2.3.2) does not export; the adapter exports it
/// and answers with the tables of [mediatekLegacyDispatchLib].
const mediatekDispatchLib = 'LiteRtDispatch_MediaTek';

/// Google's MediaTek dispatch, from the AAR (Apache 2.0, built against
/// MediaTek's NeuroPilot SDK), which the hook fetches for
/// [mediatekNpuUserDefine] and stores under this name, which LiteRT's
/// dispatch scan (any file name holding `libLiteRtDispatch`) never matches:
/// LiteRT loads [mediatekDispatchLib], which opens this one from its own
/// directory.
const mediatekLegacyDispatchLib = 'mtk_litert_dispatch_legacy';

/// The complete app-bundled MediaTek stack: the adapter and Google's dispatch
/// behind it. The AAR's compiler plugin is left out: only bundles compiled
/// ahead of time for a MediaTek SoC run here, never an on-device compile.
const mediatekNpuLibs = [mediatekDispatchLib, mediatekLegacyDispatchLib];

/// The NeuroPilot adapters the MediaTek dispatch opens from the device, in the
/// order it tries them (`neuron_adapter_api.cc` at the LiteRT pin: the mgvi
/// adapter, then one of the three `.mtk.so` chosen by the NeuroPilot
/// version). The device probe asks for any of them. The dispatch also tries
/// `libneuronusdk_adapter.so` and `libneuron_adapter.so` last and keeps the
/// last adapter that opens; those two are not declared, so an app never
/// opens a generic adapter in place of the device's own.
const mediatekNeuronAdapters = [
  'libneuron_adapter_mgvi.so',
  'libneuronusdk_adapter.10.mtk.so',
  'libneuronusdk_adapter.9.mtk.so',
  'libneuronusdk_adapter.mtk.so',
];

/// The device libraries the MediaTek dispatch or NeuroPilot open: the
/// adapters, the utility library the dispatch reads the NeuroPilot version
/// from, and the APU/MVPU set Google's AAR declares (its AndroidManifest.xml
/// at 2.3.0). `libneuronusdk_adapter.10.mtk.so`, which the dispatch asks for
/// on NeuroPilot 10 devices and the AAR does not declare, is among the
/// adapters.
const mediatekAndroidSystemLibs = [
  ...mediatekNeuronAdapters,
  'libneuron_sys_util.mtk.so',
  'libapuwareutils_v2.mtk.so',
  'libapuwareutils.mtk.so',
  'libapuwareapusys_v2.mtk.so',
  'libmvpuop_mtk_nn.mtk.so',
  'libmvpuop_mtk_cv.mtk.so',
  'libmvpu_runtime_pub.mtk.so',
  'libmvpu_engine_pub.mtk.so',
  'libmvpu_pattern_pub.mtk.so',
  'libmvpuop25_mtk_nn.mtk.so',
  'libmvpuop25_mtk_cv.mtk.so',
  'libmvpu_runtime_25_pub.mtk.so',
  'libmvpu_engine_25_pub.mtk.so',
  'libmvpu_pattern_25_pub.mtk.so',
  'libmvpu_config.mtk.so',
  'libmvpup30_mtk_nn.mtk.so',
  'libmvpup30_mtk_cv.mtk.so',
  'libmvpu_runtime_30.mtk.so',
  'libmvpu_engine_30.mtk.so',
  'libmvpu_pattern_30.mtk.so',
  'libmvpuop30_mtk_nn.mtk.so',
];

/// Qualcomm's QNN runtime, taken from `com.qualcomm.qti:qnn-runtime` on Maven
/// Central at build time — never shipped in this package's own release.
///
/// The AAR carries 260 MB (2.53.0); this is the subset the dispatch needs for
/// ahead-of-time compiled models on Hexagon V73/V75/V79/V81 (92.5 MiB as
/// published, the Skels carrying non-loaded sections we leave alone). Left
/// out on purpose: libQnnHtpPrepare (on-device compilation only), the GPU and
/// DSP backends, and the V66/V68/V69 pairs no LiteRT-LM model targets. Also
/// left out: the V85 pair that qnn-runtime 2.52.0 and 2.53.0 add — no SoC in
/// LiteRT's table (`litert/vendors/qualcomm/supported_soc.csv` at `bf49eb62`
/// and `5d111371`) has a v85 runtime library, so no per-SoC bundle can target
/// it.
const qnnRuntimeLibs = [
  'QnnHtp',
  'QnnSystem',
  'QnnHtpV73Stub',
  'QnnHtpV73Skel',
  'QnnHtpV75Stub',
  'QnnHtpV75Skel',
  'QnnHtpV79Stub',
  'QnnHtpV79Skel',
  'QnnHtpV81Stub',
  'QnnHtpV81Skel',
];

/// Every library of the Android Qualcomm NPU stack, as CodeAsset names.
const qualcommNpuLibs = [qualcommDispatchLib, ...qnnRuntimeLibs];

/// Optional path to a pre-downloaded QAIRT SDK zip (`v<qairtBuild>.zip`), for
/// offline Linux arm64 builds. Each library taken from it is checked against
/// the same pinned SHA-256 as a network fetch.
const qualcommNpuQairtZipUserDefine = 'qualcomm_npu_qairt_zip';

/// Our `libcdsprpc.so` (Linux arm64, ours, in the native tarball): an empty
/// library whose only content is `NEEDED libcdsprpc.so.1`.
///
/// Qualcomm's Linux Stubs need the bare name `libcdsprpc.so`, which only a
/// `-dev` package provides; the runtime package installs `libcdsprpc.so.1`.
/// The Stubs carry `RPATH $ORIGIN`, so this one, beside them in the bundle's
/// `lib/`, is what they find, and it hands them the system FastRPC library.
const cdsprpcShimLib = 'cdsprpc';

/// Qualcomm's QNN runtime for Linux arm64, taken at build time from the public
/// QAIRT SDK zip (host libraries from `lib/aarch64-oe-linux-gcc11.2/`, Skels
/// from `lib/hexagon-v*/unsigned/`) — never shipped in this package's release.
///
/// Every Hexagon version the SDK ships a Linux Stub for: V68 (QCS6490), V73
/// (QCS9075), V75 (QCS8275), and V69/V79/V81. libQnnHtpPrepare (on-device
/// compilation) and the DSP-side libQnnHtpV*.so are not needed for the
/// ahead-of-time compiled models LiteRT-LM runs.
const qairtLinuxLibs = [
  'QnnHtp',
  'QnnSystem',
  'QnnHtpV68Stub',
  'QnnHtpV68Skel',
  'QnnHtpV69Stub',
  'QnnHtpV69Skel',
  'QnnHtpV73Stub',
  'QnnHtpV73Skel',
  'QnnHtpV75Stub',
  'QnnHtpV75Skel',
  'QnnHtpV79Stub',
  'QnnHtpV79Skel',
  'QnnHtpV81Stub',
  'QnnHtpV81Skel',
];

/// Every library of the Linux arm64 Qualcomm NPU stack, as CodeAsset names.
const qualcommNpuLibsLinux = [
  qualcommDispatchLib,
  cdsprpcShimLib,
  ...qairtLinuxLibs,
];

/// Intel's NPU stack for Windows x64: our OpenVINO dispatch, the OpenVINO
/// runtime and release TBB (~102 MB; it only enables `PreferredBackend.npu` on
/// LunarLake/PantherLake — a model still loads on CPU/GPU without it). In every
/// Windows x64 build: the hook lists it in `windowsExtraLibs`.
///
/// THIS LIST AND THE WINDOWS WORKFLOW'S `$ovWanted` ARE ONE SET IN TWO PLACES.
/// The tarball is what CI assembles; this is what becomes a CodeAsset and
/// lands next to the app binary. A name present there and absent here
/// extracts to the cache and is never shipped — which is exactly how
/// openvino_intel_npu_compiler(.dll/_loader.dll) went missing at v0.16.0:
/// 78.8 MB of the stack, allow-listed and `throw`-guarded in CI, silently not
/// bundled, so openvino_intel_npu_plugin could not resolve its compiler and
/// backend=npu stayed broken in the release that set out to fix it. Change
/// one, change the other; test/npu_build_consistency_test.dart fails when
/// they differ. Release TBB only: the debug variants were once
/// registered into user apps — 1.8 MB of parallel debug builds beside the
/// release set, the mis-binding hazard the workflow's allow-list exists to
/// avoid.
const intelNpuLibs = [
  intelDispatchLib,
  'openvino',
  'openvino_intel_npu_plugin',
  'openvino_intel_npu_compiler',
  'openvino_intel_npu_compiler_loader',
  'openvino_intel_npu_vm_runtime',
  'openvino_tensorflow_lite_frontend',
  'tbb12',
  'tbbbind_2_5',
  'tbbmalloc',
  'tbbmalloc_proxy',
];

/// Our Intel OpenVINO dispatch (built from the LiteRT pin), `LiteRtDispatch.dll`.
const intelDispatchLib = 'LiteRtDispatch';

/// Our Apple Core AI dispatch, `libLiteRtDispatch_AppleCoreAI.dylib`: built
/// from the LiteRT pin by `native/litert_lm/build_macos.sh`
/// (`//litert/vendors/apple_coreai/dispatch:libLiteRtDispatch_AppleCoreAI_dylib`),
/// exporting `LiteRtDispatchQueryInterface` only, minos 27.0 (it weak-links
/// Core AI). In every macOS arm64 build, as Intel's stack is in every Windows
/// x64 build: an app on macOS 14 to 26 carries it and never loads it.
const appleCoreAiDispatchLib = 'LiteRtDispatch_AppleCoreAI';

/// The complete app-bundled Apple Core AI stack: the dispatch only. Core AI
/// is the system's framework (`/System/Library/Frameworks/CoreAI.framework`).
const appleCoreAiNpuLibs = [appleCoreAiDispatchLib];

/// The user_define that bundles NVIDIA's TensorRT for RTX and CUDA runtimes
/// and LiteRT's NVIDIA dispatch and compiler plugin into a Linux x64 or
/// Windows x64 build. Opt-in, as for Qualcomm: the runtimes are NVIDIA's code
/// under NVIDIA's licences, which let them reach users only inside an
/// application, so the hook fetches them from NVIDIA's PyPI wheels at build
/// time (`lib/src/hook/nvidia_runtime.dart`); and the four libraries add
/// about 390 MB to an app. Setting it means accepting NVIDIA's terms.
const nvidiaNpuUserDefine = 'nvidia_npu';

/// Optional PyPI file host to fetch the NVIDIA wheels from instead of
/// files.pythonhosted.org (a mirror that keeps its `packages/…` paths). The
/// pinned checksums are verified either way.
const nvidiaNpuPypiUrlUserDefine = 'nvidia_npu_pypi_url';

/// Optional path to a directory holding the pre-downloaded NVIDIA wheels
/// under their PyPI names, resolved against the pubspec that declares it —
/// for offline or air-gapped builds and for mirrors that need credentials.
const nvidiaNpuWheelsUserDefine = 'nvidia_npu_wheels';

/// Optional path to a directory holding the pre-downloaded
/// `litertlm-nvidia-<target>.tar.gz` of this package's native release
/// (LiteRT's NVIDIA dispatch and compiler plugin) under its release name, for
/// offline builds. The pinned checksum is verified either way.
const nvidiaNpuArchivesUserDefine = 'nvidia_npu_archives';

/// LiteRT's NVIDIA dispatch, as a CodeAsset name. It is bundled under this
/// name, which LiteRT's dispatch scan (a file name holding `LiteRtDispatch`)
/// never matches, so that it never sits beside Intel's `LiteRtDispatch.dll`
/// where LiteRT would load whichever sorts first. At load it is staged into
/// a directory of its own as [nvidiaStagedDispatchName]
/// (`prepareNvidiaDispatchDir`). Built from the LiteRT pin
/// (`//litert/vendors/nvidia/dispatch:dispatch_api_so`), it ships with the
/// compiler plugin in a separate asset of the native release,
/// `litertlm-nvidia-<target>.tar.gz`, fetched by the hook only with
/// [nvidiaNpuUserDefine]: without NVIDIA's runtimes it cannot load, and the
/// base archives every build downloads stay without its 170 MB.
const nvidiaDispatchLib = 'LiteRtNvidiaDispatch';

/// LiteRT's NVIDIA compiler plugin, as a CodeAsset name, bundled and staged
/// as [nvidiaDispatchLib] is (staged as [nvidiaStagedCompilerPluginName]):
/// LiteRT-LM (7da7cae2) takes the compiler plugin from the dispatch directory
/// when that directory holds NVIDIA's dispatch.
const nvidiaCompilerPluginLib = 'LiteRtNvidiaCompiler';

/// The name LiteRT finds NVIDIA's dispatch under in the staged directory
/// (`lib<name>.so` on Linux, `lib<name>.dll` on Windows: LiteRT-LM's
/// `HasNvidiaDispatchLibrary` checks for exactly those).
const nvidiaStagedDispatchName = 'LiteRtDispatch_Nvidia';

/// The name LiteRT finds NVIDIA's compiler plugin under in the staged
/// directory.
const nvidiaStagedCompilerPluginName = 'LiteRtCompilerPlugin_Nvidia';

/// NVIDIA's TensorRT for RTX runtime, as a CodeAsset name
/// ([nvidiaRuntimeFileName] gives the file).
const nvidiaTensorRtLib = 'tensorrt_rtx';

/// NVIDIA's CUDA runtime, as a CodeAsset name ([nvidiaRuntimeFileName]).
const nvidiaCudaRuntimeLib = 'cudart';

/// Every library of the NVIDIA TensorRT-RTX stack, as CodeAsset names: the
/// same four on Linux x64 and Windows x64.
const nvidiaNpuLibs = [
  nvidiaDispatchLib,
  nvidiaCompilerPluginLib,
  nvidiaTensorRtLib,
  nvidiaCudaRuntimeLib,
];

/// The file [lib] (one of [nvidiaNpuLibs]) is bundled as on [operatingSystem]
/// (`linux` or `windows`). The runtime libraries keep NVIDIA's names, which
/// the dispatch imports them by (`DT_NEEDED` by soname on Linux, the PE
/// import on Windows).
String nvidiaRuntimeFileName(String lib, String operatingSystem) =>
    switch ((lib, operatingSystem)) {
      (nvidiaTensorRtLib, 'linux') => 'libtensorrt_rtx.so.1',
      (nvidiaTensorRtLib, 'windows') => 'tensorrt_rtx_1_7.dll',
      (nvidiaCudaRuntimeLib, 'linux') => 'libcudart.so.12',
      (nvidiaCudaRuntimeLib, 'windows') => 'cudart64_12.dll',
      (_, 'linux') => androidLibFileName(lib),
      (_, 'windows') => '$lib.dll',
      _ => throw ArgumentError.value(
        operatingSystem,
        'operatingSystem',
        'NpuStack.nvidiaTensorRtRtx has no stack here',
      ),
    };

/// The user_define that bundles [vendor]'s stack into an app, or null when
/// every build for the vendor's ABIs carries it.
String? npuUserDefine(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm => qualcommNpuUserDefine,
  NpuStack.googleTensor => googleTensorNpuUserDefine,
  NpuStack.mediatek => mediatekNpuUserDefine,
  NpuStack.intel => null,
  NpuStack.appleCoreAi => null,
  NpuStack.nvidiaTensorRtRtx => nvidiaNpuUserDefine,
};

/// [vendor]'s dispatch library, as a CodeAsset name: what LiteRT finds in the
/// dispatch directory, and — when [npuDispatchInNativeTarball] — what every
/// native tarball of the vendor's ABIs must carry
/// (`verify_tarball_manifest.sh` REQUIRED).
String npuDispatchLib(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm => qualcommDispatchLib,
  NpuStack.googleTensor => googleTensorDispatchLib,
  NpuStack.mediatek => mediatekDispatchLib,
  NpuStack.intel => intelDispatchLib,
  NpuStack.appleCoreAi => appleCoreAiDispatchLib,
  NpuStack.nvidiaTensorRtRtx => nvidiaDispatchLib,
};

/// Whether [vendor]'s dispatch ([npuDispatchLib]) ships in this package's
/// native tarball, rather than being fetched by the build hook from the
/// vendor's own publication or another asset. Qualcomm's, Tensor's, Intel's
/// and Apple Core AI's are built from the LiteRT pin, and MediaTek's is our
/// adapter over Google's AAR build ([mediatekLegacyDispatchLib]), which the
/// hook fetches because building it needs MediaTek's NeuroPilot SDK, which
/// may not be redistributed on its own.
///
/// NVIDIA's is built from the LiteRT pin too (with its compiler plugin,
/// against CUDA 12.9 and the TensorRT-RTX 1.7.1.116 SDK, used at link time
/// only), but ships in a separate asset of the same release,
/// `litertlm-nvidia-<target>.tar.gz`, which the hook fetches only with
/// [nvidiaNpuUserDefine] (`nvidiaLiteRtArchives`): false here, and the
/// release gate forbids it in the base tarballs and requires it in that
/// asset. NVIDIA's runtimes are in neither: the hook fetches them from
/// NVIDIA's PyPI wheels (`lib/src/hook/nvidia_runtime.dart`).
bool npuDispatchInNativeTarball(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm => true,
  NpuStack.googleTensor => true,
  NpuStack.mediatek => true,
  NpuStack.intel => true,
  NpuStack.appleCoreAi => true,
  NpuStack.nvidiaTensorRtRtx => false,
};

/// Every library of [vendor]'s stack on [operatingSystem]
/// (`Platform.operatingSystem` spelling), as CodeAsset names: what
/// NativeAssetsManifest.json lists when the build carries the stack, and what
/// Android hands LiteRT as the dispatch directory.
List<String> npuStackLibs(NpuStack vendor, String operatingSystem) =>
    switch (vendor) {
      NpuStack.qualcomm => switch (operatingSystem) {
        'android' => qualcommNpuLibs,
        'linux' => qualcommNpuLibsLinux,
        _ => throw ArgumentError.value(
          operatingSystem,
          'operatingSystem',
          'NpuStack.qualcomm has no stack here',
        ),
      },
      NpuStack.googleTensor => switch (operatingSystem) {
        'android' => googleTensorNpuLibs,
        _ => throw ArgumentError.value(
          operatingSystem,
          'operatingSystem',
          'NpuStack.googleTensor has no stack here',
        ),
      },
      NpuStack.mediatek => switch (operatingSystem) {
        'android' => mediatekNpuLibs,
        _ => throw ArgumentError.value(
          operatingSystem,
          'operatingSystem',
          'NpuStack.mediatek has no stack here',
        ),
      },
      NpuStack.intel => switch (operatingSystem) {
        'windows' => intelNpuLibs,
        _ => throw ArgumentError.value(
          operatingSystem,
          'operatingSystem',
          'NpuStack.intel has no stack here',
        ),
      },
      NpuStack.appleCoreAi => switch (operatingSystem) {
        'macos' => appleCoreAiNpuLibs,
        _ => throw ArgumentError.value(
          operatingSystem,
          'operatingSystem',
          'NpuStack.appleCoreAi has no stack here',
        ),
      },
      NpuStack.nvidiaTensorRtRtx => switch (operatingSystem) {
        'linux' || 'windows' => nvidiaNpuLibs,
        _ => throw ArgumentError.value(
          operatingSystem,
          'operatingSystem',
          'NpuStack.nvidiaTensorRtRtx has no stack here',
        ),
      },
    };

/// Qualcomm's FastRPC library on Android, from the vendor partition: the
/// device probe opens it, and the stack's Hexagon Stubs load it.
const qualcommAndroidFastRpcLib = 'libcdsprpc.so';

/// The system libraries [vendor]'s NPU stack or its device probe opens on
/// Android, which the core plugin's AndroidManifest.xml must declare as
/// `<uses-native-library>`: without the declaration the dlopen fails in the
/// app's linker namespace — the probe's, or the dispatch's at engine_create.
/// A dispatch that opens a vendor runtime lists all of it (MediaTek's Neuron
/// adapters, Tensor's `libedgetpu_litert.so`), not only what the probe opens.
List<String> npuAndroidSystemLibs(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm => const [qualcommAndroidFastRpcLib],
  NpuStack.googleTensor => const [googleTensorSystemRuntime],
  NpuStack.mediatek => mediatekAndroidSystemLibs,
  NpuStack.intel => const [],
  NpuStack.appleCoreAi => const [],
  NpuStack.nvidiaTensorRtRtx => const [],
};

/// The asset id the build hook registers [name] under — the key Flutter
/// writes into NativeAssetsManifest.json.
String nativeAssetId(String name) => 'package:litertlm_dart/src/native/$name';

/// The file name [name] gets on Android and Linux (`lib<name>.so`).
String androidLibFileName(String name) => 'lib$name.so';

/// Whether EmbeddingGemma 2 has run on [vendor]'s NPU. Apple Core AI: the
/// litert-community `embeddinggemma-2-740m_coreai` bundle (text, vision and
/// audio on the Neural Engine) on an M5 Pro, macOS 27.0.1, this release's
/// native build, 2026-12-15: the first load 80.9 s (Core AI compiles), the next
/// 1.5 s; an image 103-212 ms, an audio clip 38-102 ms; cos to the CPU 740m
/// 0.9996 for text, 0.935-0.995 for images, 0.9975 for audio. NVIDIA TensorRT-RTX (LLMs only, litertlm_dart 0.21.0-dev)
/// has no EmbeddingGemma 2 run and no published bundle, so it is refused as
/// an unmeasured GPU host is.
bool embeddingGemma2NpuMeasured(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm ||
  NpuStack.googleTensor ||
  NpuStack.mediatek ||
  NpuStack.intel ||
  NpuStack.appleCoreAi => true,
  NpuStack.nvidiaTensorRtRtx => false,
};
