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
late HookDefines _defines;

// ============================================================================
// Native bundles
// ============================================================================

/// One unit of "fetch a tarball per platform from a GitHub Release, verify
/// SHA256, extract, register the dylibs as CodeAssets". Currently there are
/// two: LiteRT-LM (inference + embedding via LiteRT C API) and qdrant-edge
/// (vector store FFI shim).
///
/// New bundles can be added by appending to [_bundles] without modifying the
/// per-platform/cache/download/extract machinery below.
class _NativeBundle {
  /// Filesystem namespace under [_cacheBaseDir]. Must be unique across bundles
  /// (e.g. `litertlm`, `qdrant_edge`).
  final String namespace;

  /// Release tag suffix; full tag is built as either `native-vX` (LiteRT) or
  /// `qdrant-edge-vX` (qdrant) — see [releaseTagPrefix].
  final String version;

  /// Prefix of the GitHub Release tag: full tag = `$releaseTagPrefix$version`.
  /// LiteRT uses `native-v`, qdrant uses `qdrant-edge-v`.
  final String releaseTagPrefix;

  /// Prefix of each platform archive: full name = `$archivePrefix-$dirName.tar.gz`.
  /// LiteRT: `litertlm`, qdrant: `qdrant-edge`.
  final String archivePrefix;

  /// SHA256 of each archive, keyed by full archive filename
  /// (e.g. `litertlm-linux_x86_64.tar.gz`).
  final Map<String, String> checksums;

  /// Name of the main shared library to register as a CodeAsset (e.g.
  /// `LiteRtLm`, `vec0`). Platform-appropriate extension is added
  /// via [_dylibFileName].
  final String mainLibName;

  /// Companion libraries to register alongside [mainLibName], each where
  /// the archive carries it. May be empty (qdrant has none). LiteRT: the
  /// Linux/Windows runtime, WebGPU accelerator and Dawn.
  final List<String> companions;

  /// Additional libraries to register on Windows only (no `lib` prefix).
  /// LiteRT: lib-prefixed copies for PE imports + DXC runtime + Intel NPU
  /// dispatch. qdrant: none.
  final List<String> windowsExtraLibs;

  /// Android-only libraries this bundle owns (no `lib` prefix, `.so` suffix
  /// added automatically). LiteRT: the Qualcomm NPU stack. Registered by the
  /// opt-in flag, never by presence (see _registerQualcommNpu); the list
  /// itself also drives the flat-cache cleanup.
  final List<String> androidExtraLibs;

  /// Linux-only libraries this bundle owns (only the arm64 tarball carries
  /// them). LiteRT: the Qualcomm dispatch and our `libcdsprpc.so` shim.
  /// Registered by the opt-in flag, never by presence (see
  /// _registerQualcommNpuLinux); the list also drives the flat-cache cleanup.
  final List<String> linuxExtraLibs;

  /// When `true`, per-platform subdirectories live directly under
  /// [_cacheBaseDir] (`<cacheBase>/macos_arm64/...`). When `false`, they live
  /// under a per-bundle namespace (`<cacheBase>/<namespace>/macos_arm64/...`).
  ///
  /// LiteRT uses flat=true: one directory per release tag
  /// ([cacheRoot]). Any new bundle must use flat=false to avoid colliding
  /// with LiteRT files.
  final bool useFlatLayout;

  const _NativeBundle({
    required this.namespace,
    required this.version,
    required this.releaseTagPrefix,
    required this.archivePrefix,
    required this.checksums,
    required this.mainLibName,
    this.companions = const [],
    this.windowsExtraLibs = const [],
    this.androidExtraLibs = const [],
    this.linuxExtraLibs = const [],
    this.useFlatLayout = false,
  });

  String get releaseTag => '$releaseTagPrefix$version';
  String get releaseBase =>
      'https://github.com/DenisovAV/flutter_edge_ai/releases/download/$releaseTag';

  /// Directory containing this bundle's per-platform subdirectories:
  /// `<cacheBase>/<releaseTag>/` for the flat layout (libLiteRtLm), the
  /// `<cacheBase>/<namespace>/` subdir for a namespaced bundle; `<cacheBase>`
  /// is `…/litertlm_dart/native`.
  Directory cacheRoot() => useFlatLayout
      ? Directory('${_cacheBaseDir().path}/$releaseTag')
      : Directory('${_cacheBaseDir().path}/$namespace');

  String archiveName(String dirName) => '$archivePrefix-$dirName.tar.gz';
}

/// LiteRT-LM native library version and release info.
///
/// 0.17.1 / 0.17.1-a — upstream v0.17.1 (`5e58e9a0`), provider from upstream
/// main `4453b286` (the tag's was pre-ComputeMask); -a added libandroid.so to
/// the two Android GPU accelerators' NEEDED (Mali crash, #545).
///
/// 0.17.0 — built from LiteRT-LM `e9fd8c53` (v0.17.0) with LiteRT `9fe5be45`.
/// All 7 platforms rebuilt; the zlib mirror patch is gone (the v0.17.0
/// WORKSPACE lists the mirrors itself).
/// The GPU samplers' `Create` gained a leading `runtime_c_api` argument —
/// upstream refreshed the prebuilt samplers with it, so nothing to patch here.
/// The 4 `tbb*_debug.dll` files 0.16.0 still carried are dropped on purpose
/// (#437: release TBB only).
///
/// 0.16.0 — built from LiteRT-LM `924e79c9` with LiteRT `0ff28117`. There is no
/// native-v0.15.0; the jump is 0.14.0 → 0.16.0. All 7 platforms rebuilt.
///
/// Fixes the Android OpenCL per-turn leak (#348/#402, upstream #2699). Upstream
/// changed `LiteRtLmStreamCallback` from 4 args to a 2-arg opaque chunk with no
/// compat path — libStreamProxy resolves the shape at runtime.
///
/// Windows GPU works again: our build had been passing
/// `--define=litert_link_capi_so=true`, a name upstream deleted. Bazel accepts
/// unknown defines silently, so the LiteRt runtime linked statically and
/// conflicted with the separately shipped WebGPU accelerator once Dawn was split
/// out. Corrected to `litert_runtime_link_mode=dynamic` +
/// `resolve_symbols_in_exec=false` (both documented as mandatory for GPU).
///
/// Both NPU dispatch stacks are now BUILT FROM THE PIN, not carried forward —
/// carrying them is what broke NPU on both platforms. Intel ships a version
/// matched OpenVino (2026.3.0.dev20260622); Qualcomm ships a dispatch rebuilt
/// from the derived LiteRT ref together with the 10 QNN runtime libs refreshed
/// from the same QAIRT 2.44.0.260225 (the stale pair failed with
/// `Qnn System library version 1.8.0 is mismatched`, minimum 1.11.0).
///
/// Apple: `-Wl,-headerpad_max_install_names` (Native Assets re-runs
/// install_name_tool on every pub get), macOS `-mmacosx-version-min=11.0` —
/// libStreamProxy.dylib had been inheriting the build host and shipped minos
/// 26.0 since native-v0.14.0. iOS vtool minos 13.0 (#245).
/// Android: `-Wl,-z,max-page-size=16384` (Google Play 16KB).
final _litertlmBundle = _NativeBundle(
  namespace: 'litertlm',
  version: liteRtLmNativeVersion,
  releaseTagPrefix: 'native-v',
  archivePrefix: 'litertlm',
  mainLibName: 'LiteRtLm',
  // One directory per release tag (`<cacheBase>/native-v<version>/<platform>`),
  // so two tags never share files. Up to litertlm_dart 0.19.1+4 the hook also
  // mirrored the macOS companions and their stager into the old flat
  // `flutter_gemma/native/macos_arm64` for the Podfile block apps pasted;
  // from native-v0.20.0 there is no macOS companion, and nothing is put
  // there.
  useFlatLayout: true,
  // 0.21.0: LiteRT-LM v0.21.0 (a38b9962; LiteRT e12b78b3, ML Drift 22c0ba79,
  // TensorFlow 2b1a2b68, XNNPACK 3d9b1d60, QAIRT 2.53.0.261127, OpenVINO
  // 2026.5.0-23836; C API 1.2), all seven base archives and both NVIDIA
  // archives rebuilt. Dropped patch_c_api.sh sections 17, 25, 26 and 28
  // (upstream covers them); extended StreamProxy with ModelSync bridge
  // exports and MediaTek dispatch compat shim with an optional trailing
  // BasicV1 slot. Section 38's label updates to 22c0ba79.e12b78b3.a38b9962
  // (android 300ab99891ff, others 2a00b8178f0e), so GPU caches rebuild once.
  // Linux and Windows: CI run 50504709533; NVIDIA: run 50504709303; Apple
  // and Android locally.
  //
  // 0.21.0-dev.20261214: a pre-release from LiteRT-LM main d5077e4e (the
  // 0.21.0-nightly.20261214 tree; LiteRT 5d111371, ML Drift 22c0ba79,
  // TensorFlow 2b1a2b68; C API 1.2 unchanged), all seven archives and both
  // NVIDIA archives rebuilt. Sections 18 and 29 are deleted (anchors only:
  // upstream f36e1303; upstream deleted the FST provider), sections 31 and 40
  // are dropped (40: LiteRT 4fb4ac63ce).
  // The Qualcomm dispatch is built against QAIRT 2.53.0.261127, LiteRT's pin,
  // on Android (the hook fetches Maven qnn-runtime 2.53.0) and Linux arm64.
  // Linux and Windows: CI run 49516148570; NVIDIA: run 49504936030; Apple
  // and Android locally.
  //
  // 0.21.0-dev.20261211: a pre-release from LiteRT-LM main 9fb36391 (the
  // 0.21.0-nightly.20261211 tree; LiteRT a5d835ce, ML Drift e818dd26 and C
  // API 1.2 unchanged), all seven archives to be rebuilt. Adds section 42
  // (main's CPU conversation switch, #920); section 18 became upstream's
  // (f36e1303). The NVIDIA archives keep the -a bytes (same LiteRT pin).
  //
  // 0.21.0-dev.20261205-a: the seven archives of 0.21.0-dev.20261205,
  // byte-identical, plus two new assets, litertlm-nvidia-linux_x86_64.tar.gz
  // and litertlm-nvidia-windows_x86_64.tar.gz: LiteRT's NVIDIA TensorRT-RTX
  // dispatch and compiler plugin (LiteRtNvidiaDispatch, LiteRtNvidiaCompiler;
  // Apache-2.0), built from the LiteRT a5d835ce pin in the LiteRT-LM 20a7fbbf
  // tree (CI run 47759249449), fetched only with nvidia_npu and pinned in
  // nvidia_runtime.dart (nvidiaLiteRtArchives), as GPU_ARTISAN's library is.
  // NVIDIA's own runtime is in no asset: the app's build fetches it from
  // NVIDIA's PyPI wheels.
  //
  // 0.21.0-dev.20261205: a pre-release from LiteRT-LM main 20a7fbbf (the
  // 0.21.0-nightly.20261205 tree; LiteRT a5d835ce, ML Drift e818dd26, C API
  // 1.2), all seven archives rebuilt (Linux and Windows: CI run 47759251553;
  // Apple and Android locally). Upstream turns rewinding off on every
  // backend, so section 16 checkpoints with SaveContext/RestoreContext;
  // section 41 initializes ML Drift's WeightsDescription (EmbeddingGemma 2 on
  // M5 Metal failed at random); the macOS archive adds our Apple Core AI
  // dispatch (experimental). Intel NPU on OpenVINO 2026.5.0 (release); the
  // Qualcomm dispatch on QAIRT 2.52.0.261104 for Android (the Maven runtime)
  // and 2.52.1.261105 for Linux arm64.
  // 0.20.2-a changes the Android archive and nothing else: patch_c_api.sh
  // section 43, a backport of ml-drift 937dc5fd (Adreno wave memory,
  // Apache-2.0). At our ML Drift pin Adreno never got "ucl_wave_memory", so
  // prefill FCs compiled as ConvGeneric instead of ConvWaveMemory (Gemma 4
  // E4B, 2,392-token prefill on an Adreno 840: 14.5 s vs 2.8 s). On Adreno
  // 6xx-8xx with OpenCL compiler 37+ they now use the sub-group constant-load
  // path. libLiteRtLm.so changes and its GPU cache label with it (caches
  // rebuild once); the other four Android files and the six other archives
  // are byte-identical to 0.20.2.
  //
  // 0.20.2: LiteRT-LM v0.20.2 (5a1cfa11) on v0.20.1's pins (LiteRT
  // 28e1e805, ML Drift 1b18771f), with 0.20.1-b's patch set (section 42
  // included; 0.20.1-b was never published). Upstream patches ML Drift's
  // Metal binding limits, Split's fan-out (max(8, min(image, buffer)) - 4 per
  // kernel) and Concat's inputs (#4886): Metal graphs change (Split 32 -> 27,
  // Concat 28 -> 27), OpenCL only for a Split of more than ~122 outputs (never
  // Mali), WebGPU for wide Splits; with the new LiteRT-LM ref, section 38's
  // label changes on every platform (other 3aa6448e5100, android
  // d489adde7160), so upgraded apps rebuild their GPU caches once. Sections
  // 30 and 36 are upstream's now. Linux and Windows: CI run 48376074283;
  // Apple and Android: local builds (NDK r29). libLiteRtLm changes
  // everywhere, and the WebGPU accelerator on Linux and Windows; every other
  // file is byte-identical to 0.20.1-b's (the dispatches rebuilt from the
  // pins), except the Windows DLLs CI relinked (LiteRt, LiteRtDispatch,
  // StreamProxy: same size; link stamps, PDB GUID and MSVC
  // anonymous-namespace RTTI names, no code difference).
  //
  // 0.20.1-b: libLiteRtLm rebuilt on all seven archives with section 42 (a
  // CPU conversation switch hands the live KV cache / state over instead of
  // deep-copying it, #920); Linux and Windows: CI run 48117128622; Apple and
  // Android: local builds (Xcode 27.2, NDK r29, Bazel 7.6.1). Every other
  // file is byte-identical to 0.20.1-a's, the Qualcomm dispatches included,
  // except the Windows DLLs CI relinked (link stamps only). Section 38's
  // label is unchanged: no GPU cache is rebuilt.
  //
  // 0.20.1-a: the 0.20.1 pins rebuilt, all seven archives (Linux and
  // Windows: CI run 47650007986; Apple and Android: local builds of
  // 33e2f67c5). Section 39: FULLY_CONNECTED with int8 or int4 weights
  // reshapes its output as the float branches do (every int8 speech model
  // failed on the GPU). Section 40: a float32 runtime input and a constant of
  // another rank or layout broadcast through one frame (Matcha's decoder gave
  // wrong values on the GPU). Android: the exported LiteRtCreateCompiledModel
  // retries with a lower OpenCL work-group limit as litert_lm_engine_create
  // does (a GPU speech model on Adreno 610 failed at create), and kernels such
  // as flash_sdpa keep a lower limit of their own. Section 38's label covers
  // 39 and 40 (other 57ede5e94929, android cab59d96b39b), so upgraded apps
  // rebuild their GPU caches once.
  //
  // 0.20.1: LiteRT-LM v0.20.1 (12e5b654, LiteRT 28e1e805 = v2.4.1, ML Drift
  // 1b18771f), C API 1.1, all seven archives rebuilt (Linux and Windows: CI
  // run 47339557664; Apple and Android: local builds of the same commit).
  // ML Drift goes back to an older commit than 0.20.0's, so section 37
  // carries the fixes in between; section 35 lets a cached GPU program
  // restore on large models (#906); section 38 puts a label computed from
  // the build's pins and code-generating patches into the GPU program-cache
  // key and the weight-cache identifier, so caches written by another build
  // are rebuilt once instead of being misread. Intel NPU on OpenVINO
  // 2026.5.0 rc1; the Qualcomm dispatch, Android and Linux arm64, on QAIRT
  // 2.52.0.261104.
  //
  // 0.20.0-a changes the Android archive and nothing else: patch_c_api.sh
  // section 34. An OpenCL kernel whose work group exceeds what the driver
  // allows for the compiled kernel (Adreno lowers CL_KERNEL_WORK_GROUP_SIZE
  // by register use) failed at the first decode with "Invalid work group
  // size" (Gemma 4 E2B FP32 on Adreno 830, any precision on Adreno 610); it
  // now fails at engine create, and litert_lm_engine_create creates the
  // engine again with a lower OpenCL work-group limit. libLiteRtLm.so
  // changes; the other four Android files and the six other archives are
  // byte-identical to 0.20.0. Like 0.20.0, it has no SwiftPM companion zips:
  // there is no macOS companion from 0.20.0 (the notes on the 0.18 and 0.19
  // tags below describe those releases).
  //
  // 0.20.0: LiteRT-LM v0.20.0 (95df4c2a, LiteRT bf49eb62), C API 1.1, built
  // from branch feat/litertlm-0.20 at c603c38b5 (Linux and Windows: CI run
  // 45767868141; Apple and Android: local builds of the same commit). Tool
  // calls are constrained with LLGuidance (patch_c_api.sh sections 29 and 31),
  // so no archive carries Google's prebuilt constraint provider; Apple links
  // the Metal accelerator into libLiteRtLm (no accelerator framework);
  // libLiteRt and the WebGPU accelerator are built from LiteRT's source on
  // Linux and Windows, /MT on Windows, with LiteRT #11120 re-applied
  // (patches/litert_intel_webgpu_no_dp4a.patch). Android's Qualcomm dispatch
  // is built against QAIRT 2.52.0, Linux arm64's against 2.51.1.
  //
  // 0.19.1-c changes the Android archive and nothing else: it adds
  // libLiteRtDispatch_MediaTek.so, our adapter (mediatek_dispatch_compat.c)
  // that gives Google's legacy MediaTek dispatch the versioned dispatch ABI
  // LiteRT dcb657e8 loads; the hook bundles it, beside Google's build from
  // the AAR, only behind mediatek_npu. The other five Android files and the
  // six other archives are byte-identical to 0.19.1-b.
  //
  // 0.19.1-b changes the Windows archive and nothing else: patch_c_api.sh
  // section 27 backports LiteRT-LM 3db1cfd0ab, which aliases multi-signature
  // NPU KV caches on OpenVINO custom tensor buffers (Intel's GlobalGraph-v3
  // bundles failed with "Unsupported tensor buffer type for cross-platform
  // aliasing: 100"). LiteRtLm.dll changes; LiteRtDispatch.dll and
  // StreamProxy.dll differ in link stamps only (CI run 43348456089); the
  // other 20 Windows files and the six other archives are byte-identical to
  // 0.19.1-a.
  //
  // 0.19.1-a: LiteRT-LM v0.19.1 (7a03724c; LiteRT dcb657e8 unchanged)
  // rebuilt on all seven targets with patch_c_api.sh section 26: with
  // thinking on, the first decode step of a turn with tools copies the Gemma
  // tool constraint's bitmap by its data pointer and the vocabulary size. On
  // Windows the prebuilt provider is libc++ and LiteRtLm.dll MSVC, and reading
  // its vector's end() threw std::length_error and aborted the process. The
  // Windows Intel dispatch also reads OpenVINO GlobalGraph container v3
  // (LiteRT PR #10843, patches/litert_intel_globalgraph_v3.patch), which
  // Intel's public Gemma 4 12B for Panther Lake carries. Against 0.19.0-a only
  // libLiteRtLm, Windows LiteRtDispatch.dll and (link stamps) StreamProxy.dll
  // change; CI run 43188320482 built Linux and Windows.
  //
  // 0.19.0-a: LiteRT-LM v0.19.0 (771b06e1, LiteRT dcb657e8), C API 1.0 and
  // patch_c_api.sh sections 17-25; StreamProxy exports stream_proxy_create_v1
  // only. Android no longer ships the separate OpenCL accelerator and sampler,
  // Linux and Windows no TopK WebGPU sampler (both linked or dropped, see
  // verify_tarball_manifest.sh).
  // 0.18.0-h changes the Windows archive and nothing else: both copies of
  // libLiteRtWebGpuAccelerator.dll are Google's prebuilt from LiteRT-LM
  // 5f973f57, which contains LiteRT #11120 — on an Intel GPU it turns off the
  // dp4a int8 FC/conv path, whose output was corrupt on D3D12, so Gemma 4 12B
  // returned no text for a prompt under 512 tokens (LiteRT-LM #4083). The
  // accelerator imports nothing from libLiteRt.dll, and its Dawn imports
  // resolve against the shipped webgpu_dawn.dll, byte-identical at both refs.
  // Measured on Panther Lake (Arc B390): the 12B's prefill takes about 45%
  // longer (7271 tokens: 21.4-22.7 s -> 31.3-32.2 s), its decode 3-4% less
  // time; E2B and EmbeddingGemma 2 unchanged. The other 23 Windows files and
  // the six other archives are byte-identical to 0.18.0-g.
  // That release also carried the two macOS SwiftPM companion zips (then in
  // macos/flutter_edge_ai_litertlm/Package.swift), packaged for its tag from
  // the same macOS archive.
  //
  // 0.18.0-g changes the Windows archive and nothing else: the Intel NPU
  // stack moves from OpenVINO 2026.3.1 to 2026.4.1 (LiteRT 991d15588a,
  // patches/litert_openvino_2026_4_1.patch) — Intel's Gemma 4 12B for Panther
  // Lake carries blob metadata 2.7, which the 2026.3 NPU plugin refuses — and
  // openvino_intel_npu_vm_runtime.dll joins it. LiteRtDispatch.dll, LiteRtLm.dll,
  // StreamProxy.dll, OpenVINO and TBB are CI run 39573062034's, the bytes run
  // on Lunar Lake and Panther Lake; the other twelve Windows files and the six
  // other archives are byte-identical to 0.18.0-f.
  //
  // 0.18.0-f rebuilds libLiteRtLm and StreamProxy on all seven targets and
  // adds the Google Tensor dispatch to the Android archive:
  // stream_proxy_create2 takes the chunk accessors from Dart (#453, #668);
  // a stopped conversation turn can be rewound in place (patch_c_api.sh §16,
  // litert_lm_conversation_rewind_cancelled_turn, #682); Windows loads an AOT
  // NPU bundle's sections from memory instead of handing Google's prebuilt
  // libLiteRt.dll a C runtime descriptor it cannot read, which ended the
  // process with 0xC0000409 (§15, LiteRT-LM #4023, #679; upstream since
  // v0.20.0, a48771d2, so §15 is gone); and
  // libLiteRtDispatch_GoogleTensor.so, built from LiteRT's
  // litert/vendors/google_tensor/dispatch at the pin, bundled only behind
  // google_tensor_npu (#670, #686). Windows LiteRtDispatch.dll is rebuilt from
  // the pin; every other file, Android's Qualcomm dispatch included, is
  // byte-identical to 0.18.0-e.
  //
  // 0.18.0-e rebuilds libLiteRtLm on all seven targets: on Linux and Windows
  // EmbeddingGemma 2's external weights are addressed by the bundle's path
  // inside each model flatbuffer instead of a C++ map handed to Google's
  // prebuilt libc++ libLiteRt — the libstdc++/MSVC STL mismatch failed the
  // create on Linux and was an access violation on Windows (patch_c_api.sh
  // §13; Apple and Android compile it out); and embedding responses report
  // their input and truncated lengths (§14,
  // litert_lm_embedding_response_get_input_length / _get_truncated_length).
  // Every other file is byte-identical to 0.18.0-d: Windows LiteRtDispatch.dll
  // is carried from it byte for byte, and CI's StreamProxy.dll differs only in
  // its link stamps.
  //
  // 0.18.0-d rebuilds the two Linux libLiteRtLm.so and nothing else: the
  // Gemma data processors wrap the prebuilt constraint provider instead of
  // reinterpret_cast-ing it (patch_c_api.sh §12, #551) — on Linux it speaks
  // Google's libc++ ABI and every native tool call aborted on its first
  // constrained token. The other files and five archives are byte-identical
  // to 0.18.0-c.
  //
  // 0.18.0-c adds two files to the linux_arm64 archive and changes nothing
  // else: our Qualcomm dispatch (built in CI from the LiteRT pin against the
  // QAIRT 2.50 headers) and the libcdsprpc.so shim the QNN Stubs need, for
  // Linux arm64 NPU behind `qualcomm_npu` (_registerQualcommNpuLinux). The
  // seven files already there and the other six archives are byte-identical
  // to 0.18.0-b.
  //
  // 0.18.0-b rebuilds libLiteRtLm.dylib in the three Apple archives and nothing
  // else: in an app with flutter_litert, LiteRT's gpu_registry tried the
  // generic libLiteRtGpuAccelerator first and, when that dlopen failed, bound
  // flutter_litert's accelerator through RTLD_DEFAULT — a crash in
  // LiteRtCreateCompiledModel. Apple now tries only our framework and never
  // the default lookup (patches/litert_gpu_registry_apple.patch). Exports,
  // dependencies and minos match 0.18.0-a; the other four archives are
  // byte-identical to it.
  //
  // 0.18.0-a rebuilds the two Linux libLiteRtLm.so and nothing else: upstream
  // sets the Qualcomm NPU options (HTP burst) on Android only, so a Linux
  // Qualcomm board ran HTP in its default mode (patch_c_api.sh §11). Exports,
  // NEEDED and GLIBC versions match 0.18.0; the other five archives are
  // byte-identical to it.
  //
  // 0.18.0 is upstream v0.18.0 (b2f686e2) with LiteRT 26895c9f, QAIRT 2.50.0
  // and OpenVINO 2026.3.1; Apple and Android built locally, Linux and Windows
  // in CI. The tag's own prebuilt companions are used again — its constraint
  // provider has the ComputeMask ABI; both build scripts and both workflows
  // assert that before compiling.
  //
  // Android carries no QNN runtime any more: Qualcomm licenses it for
  // redistribution inside an application only, so an app opts in with
  // `qualcomm_npu: true` and this hook fetches it from Maven (see
  // _registerQualcommNpu). The dispatch stays, built against the same QAIRT
  // release the hook pins. Android also drops the three Dawn-dependent GPU
  // libraries, which could never load (no libwebgpu_dawn.so on Android).
  //
  // Apple ships upstream's Metal accelerator as LiteRtLmMetalAccelerator:
  // flutter_litert embeds a framework under the upstream name, and an app
  // bundle holds one per name (patch_c_api.sh §10).
  //
  // verify_tarball_manifest.sh gates what must and must not ship. These sums
  // must equal both the bytes GitHub serves and the `checksums_litertlm.txt`
  // published on the release — a stale txt sent a user down the wrong path
  // while debugging a mismatch (#316).
  checksums: {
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
  },
  // Up to native-v0.19.1 also Google's prebuilt GemmaModelConstraintProvider
  // (every platform) and, on Apple, the Metal accelerator as
  // LiteRtLmMetalAccelerator. From native-v0.20.0 the tool-call constraints
  // are built with LLGuidance and libLiteRtLm links
  // the Metal accelerator in (0.20 migration decision D1), so no archive
  // carries either, and the macOS companions' framework staging (#247, #689)
  // is gone with them: on macOS and iOS only LiteRtLm and StreamProxy ship.
  companions: [
    'LiteRtWebGpuAccelerator', // Linux/Windows GPU (WebGPU → Vulkan/DX12)
    'LiteRt', // Linux/Windows core runtime
    'webgpu_dawn', // Linux/Windows Dawn WebGPU (split to a shared lib in v0.14.0)
  ],
  // Windows: LiteRtLm.dll references companion DLLs by their original
  // Google filenames with "lib" prefix (libLiteRt.dll etc.) via PE imports.
  // Native Assets uses no prefix on Windows (LiteRt.dll), so we ship both
  // names from the CI artifact — register the lib-prefixed copies here
  // so the PE loader can resolve imports at LoadLibrary time. Plus the
  // DirectXShaderCompiler runtime (WebGPU/DX12) and the Intel NPU
  // dispatch (LiteRtDispatch.dll + OpenVino + TBB).
  windowsExtraLibs: [
    'libLiteRt',
    'libLiteRtWebGpuAccelerator',
    // No lib-prefixed Dawn from native-v0.20.0: the accelerator built from
    // LiteRT's source imports webgpu_dawn.dll by that one name (a companion).
    // DXC runtime
    'dxil',
    'dxcompiler',
    // Intel NPU stack (NpuStack.intel), in every Windows x64 build. ONE SET
    // WITH THE WINDOWS WORKFLOW'S `$ovWanted`: see intelNpuLibs.
    ...intelNpuLibs,
  ],
  // Android NPU: Qualcomm dispatch bridge + QNN HTP runtime + per-SoC Stubs.
  //
  // Registered only for apps that set `qualcomm_npu: true` (see
  // _registerQualcommNpu): the dispatch from this bundle, the QNN runtime from
  // Qualcomm's own Maven artifact. Since native-v0.18.0 the tarball carries
  // the dispatch only. The ten QNN names stay in this list so the flat-cache
  // cleanup still removes copies an older tarball left behind.
  //
  // sm8550=V73, sm8650=V75, sm8750=V79, sm8850=V81.
  // Stub libs are the CPU-side bridge; Skel libs run on Hexagon DSP via FastRPC.
  androidExtraLibs: qualcommNpuLibs,
  // Linux arm64 NPU: the Qualcomm dispatch (built from the LiteRT pin, like
  // Android's) and our libcdsprpc.so shim. The QNN runtime comes from
  // Qualcomm's QAIRT SDK zip at build time — see _registerQualcommNpuLinux.
  linuxExtraLibs: [qualcommDispatchLib, cdsprpcShimLib],
);

final _bundles = [_litertlmBundle];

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

/// Platform-appropriate base directory for all native caches. Per-bundle
/// subdirectories live underneath (e.g. `<cacheBase>/litertlm/macos_arm64/`).
///
/// The LiteRT-LM bundle lives one level down, per release tag
/// ([_NativeBundle.cacheRoot]); the NPU runtimes' caches beside it.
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

// ============================================================================
// Dynamic-library file naming
// ============================================================================

/// Dylib filename for [name] on [os]: `lib<name>.so/dylib` on Unix-like
/// systems, `<name>.dll` on Windows. The lib prefix is applied unconditionally
/// for now — both LiteRT and qdrant use it on every Unix-like target.
String _dylibFileName(OS os, String name) {
  return switch (os) {
    OS.windows => '$name.dll',
    OS.macOS || OS.iOS => 'lib$name.dylib',
    _ => 'lib$name.so',
  };
}

bool _hasMainLib(Directory dir, _NativeBundle bundle, OS os) {
  if (!dir.existsSync()) return false;
  final fileName = _dylibFileName(os, bundle.mainLibName);
  return File('${dir.path}/$fileName').existsSync();
}

/// Package-relative local prebuilt directory for [bundle] on [dirName].
///
/// LiteRT keeps the historical `native/litert_lm/`; new bundles use
/// `native/<namespace>/`.
String _localPrebuiltPath(_NativeBundle bundle, String dirName) =>
    bundle.namespace == 'litertlm'
    ? 'native/litert_lm/prebuilt/$dirName/'
    : 'native/${bundle.namespace}/prebuilt/$dirName/';

/// Try to resolve libs from a directory. Search order:
///   1. local `native/<bundle-namespace>/prebuilt/<dirName>/` inside the
///      package — useful for in-tree development — when it holds every
///      library of [_overrideFiles]; one that exists without them all fails
///      the build.
///   2. cached `<cacheRoot>/<dirName>/` ([_NativeBundle.cacheRoot]) from a
///      previous `_downloadAndExtract`.
Directory? _resolveLibDir(
  _NativeBundle bundle,
  String dirName,
  Uri packageRoot,
  OS os,
) {
  // Local prebuilts use a per-bundle directory layout under `native/`.
  // LiteRT historically uses `native/litert_lm/prebuilt/`. For new bundles
  // we use `native/<namespace>/prebuilt/`.
  final localDir = Directory.fromUri(
    packageRoot.resolve(_localPrebuiltPath(bundle, dirName)),
  );
  if (requireCompleteOverride(
    _packageName,
    localDir,
    _overrideFiles(bundle, os),
  )) {
    return localDir;
  }

  final cacheDir = Directory('${bundle.cacheRoot().path}/$dirName');
  if (_hasMainLib(cacheDir, bundle, os)) return cacheDir;

  return null;
}

/// The libraries a local prebuilt override for [os] must hold: those this
/// hook registers from the directory it resolves, libLiteRtLm and
/// StreamProxy everywhere, the LiteRT runtime, accelerator and Dawn on Linux
/// and Windows, and the Windows extras. The NPU stacks an app opts into are
/// checked where they are registered.
List<String> _overrideFiles(_NativeBundle bundle, OS os) => [
  for (final name in [
    bundle.mainLibName,
    'StreamProxy',
    if (os == OS.linux || os == OS.windows) ...bundle.companions,
    if (os == OS.windows) ...bundle.windowsExtraLibs,
  ])
    _dylibFileName(os, name),
];

// ============================================================================
// Download + verify + extract
// ============================================================================

Future<Directory?> _downloadAndExtract(
  _NativeBundle bundle,
  String dirName,
) async {
  final archiveName = bundle.archiveName(dirName);
  final expectedChecksum = bundle.checksums[archiveName];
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

  final cacheRoot = bundle.cacheRoot();
  final targetDir = Directory('${cacheRoot.path}/$dirName');
  final archiveFile = File('${cacheRoot.path}/$archiveName');

  try {
    if (!cacheRoot.existsSync()) {
      cacheRoot.createSync(recursive: true);
    }

    final url = '${bundle.releaseBase}/$archiveName';
    stderr.writeln(
      'litertlm_dart: Downloading ${bundle.namespace} native libs from $url ...',
    );

    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      if (response.statusCode != 200) {
        throw StateError(
          'litertlm_dart: could not download ${bundle.namespace} native libs '
          'for $dirName — HTTP ${response.statusCode} from $url.\n'
          'This platform HAS a registered checksum, so the archive is expected '
          'to exist. Check network access to github.com, or that release tag '
          '"${bundle.releaseTag}" still carries $archiveName.',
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
        'The archive served by ${bundle.releaseBase} does not match what '
        '${bundle.namespace} ${bundle.version} was pinned to. Re-run to rule '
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
          '${bundle.namespace} — tar exited ${result.exitCode}.\n'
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
    stderr.writeln(
      'litertlm_dart: ${bundle.namespace} libs cached to ${targetDir.path}',
    );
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
      'litertlm_dart: could not fetch ${bundle.namespace} native libs for '
      '$dirName.\n'
      '  $e\n'
      'This platform is supported, so the build cannot continue without them.\n'
      '  - No network / restricted egress? The archives come from '
      'github.com/DenisovAV/flutter_edge_ai/releases (tag ${bundle.releaseTag}), '
      'not from pub.dev, so mirroring pub is not enough.\n'
      '  - Transient (GitHub 5xx or 429)? Re-run; there is no retry here.\n'
      '  - Working on the plugin itself? A complete '
      'native/litert_lm/prebuilt/$dirName/ is used before any download.',
    );
  }
}

// ============================================================================
// Per-bundle processing — register CodeAssets from resolved libDir
// ============================================================================

Future<void> _processBundle({
  required _NativeBundle bundle,
  required BuildInput input,
  required BuildOutputBuilder output,
  required OS os,
  required String dirName,
}) async {
  // Skip the bundle entirely if it has no checksum for this platform.
  // Both bundles use this as the "is this target supported" gate. The skip is
  // non-fatal on purpose, so an app that uses another engine still builds; only
  // Windows ARM64 says so (see `missingArchiveNotice`, #326).
  final archiveName = bundle.archiveName(dirName);
  if (!bundle.checksums.containsKey(archiveName)) {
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

  var libDir = _resolveLibDir(bundle, dirName, input.packageRoot, os);
  libDir ??= await _downloadAndExtract(bundle, dirName);
  // Null now means one thing only: no checksum registered for this platform,
  // i.e. we ship nothing for it on purpose. Every real failure throws.
  if (libDir == null) return;

  final prebuiltDir = libDir.uri;
  final mainFileName = _dylibFileName(os, bundle.mainLibName);
  final mainFileUri = prebuiltDir.resolve(mainFileName);
  if (!File.fromUri(mainFileUri).existsSync()) {
    // We got a directory — from the cache, a local prebuilt, or a verified
    // download — and the one library the bundle exists to deliver is not in
    // it. Returning here registered no CodeAsset and reported success, so a
    // half-populated cache shipped as a working build.
    throw StateError(
      'litertlm_dart: ${bundle.namespace} $dirName resolved to '
      '${prebuiltDir.toFilePath()} but $mainFileName is missing from it.\n'
      'The directory is present but incomplete — most often a cache left over '
      'from an interrupted extract. Delete it, then `flutter clean` and build '
      'again. NOT `flutter pub get`: pub get does not run build hooks, so it '
      'will not repopulate the cache (measured — output.json mtimes unchanged).',
    );
  }

  // Flutter's native-assets pipeline declares every `CodeAsset.file` as a
  // build OUTPUT and every `output.dependencies` entry as a build INPUT (see
  // flutter_tools build_system/targets/native_assets.dart `DartBuild`).
  // Registering a dylib straight from `prebuiltDir` (the global cache, which we
  // also list as a dependency below) makes the output dylib live INSIDE an
  // input directory. Xcode then takes a directoryTreeSignature over that input
  // dir which includes the output dylib, so the macOS "Flutter Assemble" Run
  // Script ends up depending on its own output → "Cycle inside Flutter
  // Assemble" (and "located outside of the allowed root paths" warnings).
  //
  // Fix: copy each dylib into the hook's `outputDirectory` (an allowed root
  // that never overlaps the cache dependency dir) and register the CodeAsset
  // from there. The cache dir stays an input-only dependency for rebuild
  // detection. Copies compare CONTENT, not length — see [_sameBytes].
  //
  // APPLE-ONLY: the "Cycle inside Flutter Assemble" self-loop is an Xcode
  // mechanism (the Run Script's directoryTreeSignature over an input dir that
  // contains the output dylib). Windows (MSBuild) and Linux (Ninja) have no
  // such cycle, so staging there solves nothing — and on Windows it actively
  // breaks the PE loader: it splits the main `LiteRtLm.dll` (staged) away from
  // its dynamically-loaded companion DLLs (samplers / Intel-NPU dispatch /
  // openvino / tbb) that stay in the cache, so a `dlopen` of a companion on
  // cancel/close cannot find it and hangs. So stage ONLY on the Apple
  // toolchain, where the cycle actually occurs; elsewhere register straight
  // from the cache (the layout the loader expects), keeping every file
  // consistent regardless of which list it came from.
  //
  // ---------------------------------------------------------------------
  // The rest of this comment is NOT Apple-specific.
  //
  // Every registered asset passes through `stage()`, which makes it the one
  // place that knows what this hook actually READ — so it records those files
  // as dependencies too.
  //
  // `output.dependencies` already lists `prebuiltDir`, but a DIRECTORY entry is
  // hashed as the sorted list of child NAMES and nothing else
  // (`_hashDirectory` in package:hooks_runner — verified against 1.6.4,
  // Flutter 3.50's: `recursive: false`, no content, no mtime. It is a private symbol
  // in a package nothing here depends on directly, so re-check it after a
  // Flutter SDK bump.) Rebuilding these dylibs in place keeps every name, so
  // the hash is unchanged and the hook is skipped entirely — the new binaries
  // never reach the build, and `stage()` never even runs to notice.
  //
  // Measured, not inferred: the hash this repo's own build recorded for
  // `prebuilt/ios_arm64/` is md5 of the four child names joined by ';',
  // truncated to a little-endian int64 —
  //
  //   "libGemmaModelConstraintProvider.dylib;libLiteRtLm.dylib;"
  //   "libLiteRtMetalAccelerator.dylib;libStreamProxy.dylib"
  //   -> 7433067446362060770
  //
  // (Written as two adjacent literals with the ';' inside the first, so the
  // string is reproducible by copy-paste. A `\` line continuation means
  // nothing in a `//` comment, and the earlier version of this note that used
  // one hashed to a different number than the one it claimed.)
  //
  // That is the entire invalidation signal for four dylibs, and it is why a
  // local `build_ios.sh` used to need `flutter clean` to take effect.
  //
  // Files are content-hashed, so listing them is what closes that. The
  // directory entry stays: it is the only thing that notices a NEW companion
  // appearing, since the lists below are `existsSync`-guarded. Cost is
  // paid on every up-to-date check, not only when the hook runs, and it is
  // well under a second for the 19-file / 154 MB android_arm64 set on a warm
  // cache. No figure is quoted because it is a single-machine measurement and
  // will read as false on a slower host.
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

  final mainStaged = stage(mainFileUri);
  output.assets.code.add(
    CodeAsset(
      package: _packageName,
      name: 'src/native/${bundle.mainLibName}',
      linkMode: DynamicLoadingBundled(),
      file: mainStaged,
    ),
  );

  // StreamProxy companion (LiteRT only — a tiny C lib that copies callback
  // strings to heap). Lives in the same tarball, registered by convention.
  // Other bundles can ignore it by simply not shipping a `StreamProxy.*` file.
  final proxyFileName = _dylibFileName(os, 'StreamProxy');
  final proxyFileUri = prebuiltDir.resolve(proxyFileName);
  if (File.fromUri(proxyFileUri).existsSync()) {
    output.assets.code.add(
      CodeAsset(
        package: _packageName,
        name: 'src/native/StreamProxy',
        linkMode: DynamicLoadingBundled(),
        file: stage(proxyFileUri),
      ),
    );
  }

  // Companion libraries (Linux/Windows runtime, accelerator, Dawn).
  for (final name in bundle.companions) {
    final fileUri = prebuiltDir.resolve(_dylibFileName(os, name));
    if (File.fromUri(fileUri).existsSync()) {
      output.assets.code.add(
        CodeAsset(
          package: _packageName,
          name: 'src/native/$name',
          linkMode: DynamicLoadingBundled(),
          file: stage(fileUri),
        ),
      );
    }
  }

  // Windows-only extras (lib-prefixed companions for PE imports, DXC, NPU).
  if (os == OS.windows) {
    for (final name in bundle.windowsExtraLibs) {
      final fileName = _dylibFileName(os, name);
      final fileUri = prebuiltDir.resolve(fileName);
      if (File.fromUri(fileUri).existsSync()) {
        output.assets.code.add(
          CodeAsset(
            package: _packageName,
            name: 'src/native/$name',
            linkMode: DynamicLoadingBundled(),
            file: stage(fileUri),
          ),
        );
      }
    }
  }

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
    if (define != null &&
        !readBoolUserDefine(
          _defines[define],
          define,
          package: _defines.packageOf(define),
        )) {
      continue;
    }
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
        if (bundle.androidExtraLibs.isEmpty) break;
        await _registerQualcommNpu(
          input: input,
          output: output,
          prebuiltDir: prebuiltDir,
          stage: stage,
        );
      case NpuStack.qualcomm when os == OS.linux:
        if (bundle.linuxExtraLibs.isEmpty) break;
        await _registerQualcommNpuLinux(
          input: input,
          output: output,
          prebuiltDir: prebuiltDir,
          stage: stage,
        );
      case NpuStack.qualcomm:
        throw StateError('NpuStack.qualcomm has no stack for $targetAbi');
      case NpuStack.googleTensor when os == OS.android:
        _registerBundledNpuStack(
          vendor: vendor,
          output: output,
          prebuiltDir: prebuiltDir,
          stage: stage,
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
          stage: stage,
        );
      case NpuStack.mediatek:
        throw StateError('NpuStack.mediatek has no stack for $targetAbi');
      // In every Windows x64 build, through windowsExtraLibs above.
      case NpuStack.intel:
        break;
      // Experimental. In every macOS arm64 build, from the native archive.
      case NpuStack.appleCoreAi when os == OS.macOS:
        _registerAppleCoreAiDispatch(
          output: output,
          prebuiltDir: prebuiltDir,
          localPrebuilt:
              prebuiltDir ==
              Directory.fromUri(
                input.packageRoot.resolve(_localPrebuiltPath(bundle, dirName)),
              ).uri,
          stage: stage,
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
          bundle: bundle,
          targetAbi: targetAbi,
          stage: stage,
        );
      case NpuStack.nvidiaTensorRtRtx:
        throw StateError(
          'NpuStack.nvidiaTensorRtRtx has no stack for $targetAbi',
        );
    }
  }

  // Google's GPU_ARTISAN library, for an app that asked for it: bundled by
  // the flag, never because a cache holds it.
  if (readBoolUserDefine(
    _defines[gpuArtisanUserDefine],
    gpuArtisanUserDefine,
    package: _defines.packageOf(gpuArtisanUserDefine),
  )) {
    await _registerGpuArtisan(
      input: input,
      output: output,
      // The simulator's slice is its own (ios_sim_arm64).
      targetAbi: os == OS.iOS ? dirName : targetAbi,
      stage: stage,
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
    input.packageRoot.resolve(_localPrebuiltPath(bundle, dirName)),
  );
  if (localDir.uri != prebuiltDir) {
    output.dependencies.add(watchableAncestor(localDir).uri);
  }
}

/// Registers the Apple Core AI dispatch (experimental), which every macOS
/// arm64 build carries, from the native archive. The archive of this
/// package's native release must hold it (verify_tarball_manifest.sh
/// REQUIRED, from native-v0.21.0): a release archive without it fails the
/// build rather than ship an `npu` that cannot load. A maintainer's
/// [localPrebuilt] directory built before the dispatch step of
/// build_macos.sh is said on stderr and built without it; an NPU load then
/// fails at load naming the missing file (`checkAppleCoreAiStack`).
void _registerAppleCoreAiDispatch({
  required BuildOutputBuilder output,
  required Uri prebuiltDir,
  required bool localPrebuilt,
  required Uri Function(Uri) stage,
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
    output.assets.code.add(
      CodeAsset(
        package: _packageName,
        name: 'src/native/$name',
        linkMode: DynamicLoadingBundled(),
        file: stage(file),
      ),
    );
  }
}

/// Registers the Android stack of [vendor], for an app that set its opt-in
/// (checked by the caller's vendor loop, from the table), from the native
/// archive. A file missing there is a native release that does not carry the
/// stack yet: the build fails rather than ship a flag that does nothing.
void _registerBundledNpuStack({
  required NpuStack vendor,
  required BuildOutputBuilder output,
  required Uri prebuiltDir,
  required Uri Function(Uri) stage,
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
    output.assets.code.add(
      CodeAsset(
        package: _packageName,
        name: 'src/native/$name',
        linkMode: DynamicLoadingBundled(),
        file: stage(file),
      ),
    );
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
  required Uri Function(Uri) stage,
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
  final dir = await _ensureGpuArtisanRuntime(input, output, targetAbi);
  output.assets.code.add(
    CodeAsset(
      package: _packageName,
      name: 'src/native/$gpuArtisanLibName',
      linkMode: DynamicLoadingBundled(),
      file: stage(dir.uri.resolve(pin.fileName)),
    ),
  );
  stderr.writeln(
    '[$_packageName] $gpuArtisanUserDefine: bundling Google\'s prebuilt '
    'LiteRT-LM $gpuArtisanLiteRtLmVersion C API library for $targetAbi '
    '(Apache-2.0; LICENSE and licenses/ in ${dir.path}).',
  );
}

/// The cache entry holding [abi]'s library ([ensureGpuArtisanCache]), from
/// the app's local zip ([gpuArtisanZipUserDefine], or
/// [gpuArtisanIosZipUserDefine] for iOS) when it names one.
Future<Directory> _ensureGpuArtisanRuntime(
  BuildInput input,
  BuildOutputBuilder output,
  String abi,
) async {
  final define = gpuArtisanLibraries[abi]!.zip == gpuArtisanIosZip
      ? gpuArtisanIosZipUserDefine
      : gpuArtisanZipUserDefine;
  final rawZip = _defines[define];
  if (rawZip != null && rawZip is! String) {
    throw FormatException(
      'hooks.user_defines.${_defines.packageOf(define)}.$define must be a path string',
    );
  }
  final localZip = _defines.path(define);
  if (localZip != null) output.dependencies.add(localZip);
  return ensureGpuArtisanCache(
    abi: abi,
    entryRoot: _npuCacheRoot(input, 'gpu_artisan', abi),
    zipRoot: _npuCacheRoot(input, 'gpu_artisan', 'zip'),
    localZip: localZip == null ? null : File.fromUri(localZip),
  );
}

// ============================================================================
// Opt-in MediaTek NPU dispatch (Android)
// ============================================================================

/// Registers the MediaTek stack, for an app that set `mediatek_npu` (checked
/// by the caller's vendor loop, from the table): our adapter from the native
/// archive, which LiteRT loads, and Google's dispatch behind it, from the
/// `litert-npu-runtime-mediatek` AAR via the cache.
Future<void> _registerMediatekNpu({
  required BuildInput input,
  required BuildOutputBuilder output,
  required Uri prebuiltDir,
  required Uri Function(Uri) stage,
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
  final dir = await _ensureMediatekRuntime(input, output);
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
    output.assets.code.add(
      CodeAsset(
        package: _packageName,
        name: 'src/native/$name',
        linkMode: DynamicLoadingBundled(),
        file: stage(file),
      ),
    );
  }
  // Said once per hook run (the hook is cached, so not on every build).
  stderr.writeln(
    '[$_packageName] $mediatekNpuUserDefine: bundling the MediaTek NPU '
    'dispatch from litert-npu-runtime-mediatek $mediatekRuntimeVersion '
    '(Apache 2.0; LICENSE and THIRD_PARTY_NOTICE.txt in ${dir.path}). It runs '
    "the device's NeuroPilot runtime, under MediaTek's licence.",
  );
}

/// Returns the cache directory holding the MediaTek dispatch, fetching and
/// preparing it first if needed.
Future<Directory> _ensureMediatekRuntime(
  BuildInput input,
  BuildOutputBuilder output,
) async {
  final root = _npuCacheRoot(input, 'mediatek', 'android_arm64');
  final entry = Directory('${root.path}/${mediatekCacheEntryName()}');
  if (isCompleteQnnCache(entry, fileNames: mediatekLibFileNames)) return entry;

  final rawAar = _defines[mediatekNpuAarUserDefine];
  if (rawAar != null && rawAar is! String) {
    throw FormatException(
      'hooks.user_defines.${_defines.packageOf(mediatekNpuAarUserDefine)}.$mediatekNpuAarUserDefine must be a path string',
    );
  }
  final localAar = _defines.path(mediatekNpuAarUserDefine);
  if (localAar != null) {
    output.dependencies.add(localAar);
    final aar = File.fromUri(localAar);
    if (!aar.existsSync()) {
      throw StateError(
        '[$_packageName] $mediatekNpuAarUserDefine points at '
        '${aar.path}, which does not exist.',
      );
    }
    final actual = (await sha256.bind(aar.openRead()).first).toString();
    if (actual != mediatekRuntimeSha256) {
      throw StateError(
        '[$_packageName] ${aar.path} is not '
        'litert-npu-runtime-mediatek-$mediatekRuntimeVersion.aar '
        '(sha256 $actual, expected $mediatekRuntimeSha256).',
      );
    }
    return promoteMediatekCache(root, aar);
  }

  final mirror = _defines[mediatekNpuMavenUrlUserDefine];
  if (mirror != null && mirror is! String) {
    throw FormatException(
      'hooks.user_defines.${_defines.packageOf(mediatekNpuMavenUrlUserDefine)}.$mediatekNpuMavenUrlUserDefine must '
      'be a URL string',
    );
  }
  final url = mediatekRuntimeAarUrl(
    (mirror as String?) ?? mediatekDefaultMavenBase,
  );
  root.createSync(recursive: true);
  final download = root.createTempSync(qnnDownloadTempPrefix);
  try {
    final aar = File(
      '${download.path}/litert-npu-runtime-mediatek-$mediatekRuntimeVersion.aar',
    );
    try {
      await downloadVerified(url, aar, mediatekRuntimeSha256);
    } on Object catch (e) {
      throw StateError(
        '[$_packageName] $mediatekNpuUserDefine is set, but the MediaTek '
        'dispatch could not be fetched: ${redactUserInfoIn('$e', url)}\n'
        'Without network access, download ${redactUserInfo(url)} yourself and '
        'set hooks.user_defines.$_packageName.$mediatekNpuAarUserDefine to its '
        'path.',
      );
    }
    return promoteMediatekCache(root, aar);
  } finally {
    download.deleteSync(recursive: true);
  }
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
  required _NativeBundle bundle,
  required String targetAbi,
  required Uri Function(Uri) stage,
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
          '${liteRtRoot.path}/${nvidiaLiteRtCacheEntryName(bundle.releaseTag, targetAbi, liteRtPin)}',
        ),
        fileNames: liteRtPin.files.keys.toList(),
      )) {
    output.dependencies.add(Directory(sources.localArchives!.path).uri);
  }
  final liteRtDir = await ensureNvidiaLiteRtCache(
    abi: targetAbi,
    entryRoot: liteRtRoot,
    releaseBase: bundle.releaseBase,
    releaseTag: bundle.releaseTag,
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
    output.assets.code.add(
      CodeAsset(
        package: _packageName,
        name: 'src/native/$name',
        linkMode: DynamicLoadingBundled(),
        file: stage(file),
      ),
    );
  }
  // Said once per hook run (the hook is cached, so not on every build): the
  // runtimes are NVIDIA's, and their licences travel with them.
  stderr.writeln(
    '[$_packageName] $nvidiaNpuUserDefine: bundling NVIDIA TensorRT for RTX '
    '$nvidiaTensorRtRtxVersion and the CUDA runtime $nvidiaCudaRuntimeVersion '
    "from NVIDIA's PyPI wheels (NVIDIA's licences; "
    '$nvidiaTensorRtLicenseFile and $nvidiaCudaRuntimeLicenseFile in '
    '${runtimeDir.path}), and LiteRT\'s NVIDIA dispatch and compiler plugin '
    'from ${bundle.releaseTag}. The runtimes may be used only by this '
    'application, on systems with an NVIDIA GPU.',
  );
}

// ============================================================================
// Opt-in Qualcomm NPU stack (Android)
// ============================================================================

/// Registers the Android Qualcomm NPU stack, for an app that set
/// `qualcomm_npu` (checked by the caller's vendor loop, from the table).
Future<void> _registerQualcommNpu({
  required BuildInput input,
  required BuildOutputBuilder output,
  required Uri prebuiltDir,
  required Uri Function(Uri) stage,
}) async {
  void register(String name, Uri file) => output.assets.code.add(
    CodeAsset(
      package: _packageName,
      name: 'src/native/$name',
      linkMode: DynamicLoadingBundled(),
      file: stage(file),
    ),
  );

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
  register(qualcommDispatchLib, dispatch);

  // Qualcomm's, from Qualcomm's Maven artifact via the cache.
  final qnnDir = await _ensureQnnRuntime(input, output);
  for (final name in qnnRuntimeLibs) {
    register(name, qnnDir.uri.resolve(_dylibFileName(OS.android, name)));
  }
  // Said once per hook run (the hook is cached, so not on every build):
  // the libraries are Qualcomm's, and their notices travel with them.
  stderr.writeln(
    '[$_packageName] qualcomm_npu: bundling Qualcomm QNN runtime '
    '$qnnRuntimeVersion (Qualcomm licence; LICENSE.pdf and NOTICE.txt in '
    '${qnnDir.path}).',
  );
}

/// Returns the cache directory holding the prepared QNN runtime, fetching and
/// preparing it first if needed.
Future<Directory> _ensureQnnRuntime(
  BuildInput input,
  BuildOutputBuilder output,
) async {
  final root = _qnnCacheRoot(input);
  final entry = Directory('${root.path}/${qnnCacheEntryName()}');
  if (isCompleteQnnCache(entry, fileNames: qnnLibFileNames)) return entry;

  final rawAar = _defines[qualcommNpuAarUserDefine];
  if (rawAar != null && rawAar is! String) {
    throw FormatException(
      'hooks.user_defines.${_defines.packageOf(qualcommNpuAarUserDefine)}.$qualcommNpuAarUserDefine must be a path string',
    );
  }
  final localAar = _defines.path(qualcommNpuAarUserDefine);
  if (localAar != null) {
    // The app points at an AAR it has (offline builds, mirrors that need
    // credentials). Same checksum as Maven's: this is a source, not a version.
    output.dependencies.add(localAar);
    final aar = File.fromUri(localAar);
    if (!aar.existsSync()) {
      throw StateError(
        '[$_packageName] $qualcommNpuAarUserDefine points at '
        '${aar.path}, which does not exist.',
      );
    }
    final actual = (await sha256.bind(aar.openRead()).first).toString();
    if (actual != qnnRuntimeSha256) {
      throw StateError(
        '[$_packageName] ${aar.path} is not qnn-runtime-$qnnRuntimeVersion.aar '
        '(sha256 $actual, expected $qnnRuntimeSha256).',
      );
    }
    return promoteQnnCache(root, aar);
  }

  final mirror = _defines[qualcommNpuMavenUrlUserDefine];
  if (mirror != null && mirror is! String) {
    throw FormatException(
      'hooks.user_defines.${_defines.packageOf(qualcommNpuMavenUrlUserDefine)}.$qualcommNpuMavenUrlUserDefine must '
      'be a URL string',
    );
  }
  final url = qnnRuntimeAarUrl((mirror as String?) ?? qnnDefaultMavenBase);
  root.createSync(recursive: true);
  // A fresh directory per download, not a pid-named file: two CI containers
  // sharing a mounted cache can have the same pid, and would write one file.
  final download = root.createTempSync(qnnDownloadTempPrefix);
  try {
    final aar = File('${download.path}/qnn-runtime-$qnnRuntimeVersion.aar');
    try {
      await downloadVerified(url, aar, qnnRuntimeSha256);
    } on Object catch (e) {
      throw StateError(
        '[$_packageName] qualcomm_npu is set, but the QNN runtime could not be '
        'fetched: ${redactUserInfoIn('$e', url)}\nWithout network access, '
        'download ${redactUserInfo(url)} yourself and set '
        'hooks.user_defines.$_packageName.$qualcommNpuAarUserDefine to its path.',
      );
    }
    return promoteQnnCache(root, aar);
  } finally {
    // Only the prepared libraries are kept; the 71 MB archive is not.
    download.deleteSync(recursive: true);
  }
}

/// Where the prepared QNN runtime for [target] (`android_arm64`,
/// `linux_arm64`) is cached: beside the native bundles, or — when that is not
/// writable (a container with no HOME, a read-only home) — in the hook's
/// shared output directory for this project.
Directory _qnnCacheRoot(BuildInput input, [String target = 'android_arm64']) =>
    _npuCacheRoot(input, 'qnn', target);

/// Where a vendor's prepared NPU libraries ([name]: `qnn`, `mediatek`,
/// `nvidia`, `gpu_artisan`) for
/// [target] are cached: beside the native bundles, or — when that is not
/// writable — in the hook's shared output directory for this project.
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
  required Uri Function(Uri) stage,
}) async {
  void register(String name, Uri file) => output.assets.code.add(
    CodeAsset(
      package: _packageName,
      name: 'src/native/$name',
      linkMode: DynamicLoadingBundled(),
      file: stage(file),
    ),
  );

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
    register(name, file);
  }

  final qnnDir = await _ensureQairtLinux(input, output);
  for (final name in qairtLinuxLibs) {
    register(name, qnnDir.uri.resolve(_dylibFileName(OS.linux, name)));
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
  final root = _qnnCacheRoot(input, 'linux_arm64');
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
    _defines = HookDefines(
      current: (key) => input.userDefines[key],
      currentPath: input.userDefines.path,
    );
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
    // Web uses MediaPipe JS + wa-sqlite (dart:ffi blocked in WASM).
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

    for (final bundle in _bundles) {
      await _processBundle(
        bundle: bundle,
        input: input,
        output: output,
        os: os,
        dirName: dirName,
      );
    }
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
