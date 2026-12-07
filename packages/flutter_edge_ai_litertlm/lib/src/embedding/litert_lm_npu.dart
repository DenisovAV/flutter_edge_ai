// Where an EmbeddingGemma 2 `.litertlm` bundle runs: the generic bundle on
// CPU, or on the GPU when asked for where that is measured
// ([liteRtLmEmbeddingGpuAbis]), a per-SoC bundle on that SoC's NPU — decided in
// `LiteRtEmbeddingBackend.describe()`, on the caller's isolate, before any
// worker or engine exists.
//
// The rule (owner-approved design, 2026-10-12) is that nothing switches
// backend on its own: vectors from the NPU bundle and the CPU bundle live in
// different spaces, so a request that cannot be served as asked is refused
// with an `EmbeddingLoadException` that names what to do instead.
// - generic bundle + npu → refused, naming the per-SoC bundles;
// - per-SoC bundle without npu → refused (it runs nowhere else);
// - per-SoC bundle + npu → runs where this package ships the vendor's
//   dispatch: a Qualcomm bundle on Qualcomm Android arm64 and Qualcomm Linux
//   arm64, with the app's opt-in Qualcomm NPU stack (`qualcomm_npu`, the flag
//   the LLM path uses) and a device whose FastRPC the stack can reach; an
//   Intel bundle (Google's `…_Intel_PTL`, Panther Lake) on Windows x64, with
//   the Intel stack every Windows build carries beside the executable — added
//   in 1.13.2 without a run on Intel NPU hardware; a Google Tensor bundle
//   (`…_Google_Tensor_G5|G6`) on Android arm64, with the app's opt-in Tensor
//   dispatch (`google_tensor_npu`) on a device LiteRT runs the Tensor NPU on
//   (Android 16 or later, not a BP2A build) — the G6 270m and 440m run on a
//   Pixel 11, G5 not run; anything else is refused, never moved to CPU.
// What the bundle IS comes from its own bytes (`readLiteRtLmNpuTarget`), not
// from its file name.

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_edge_ai/engine.dart';

import '../flutter_npu_platform.dart';
import 'litert_lm_embedding_common.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;

export 'package:litertlm_dart/internal.dart'
    show liteRtLmEmbeddingGpuAbis, liteRtLmEmbeddingGpuRefusedAbis;

/// Where the pass will run a bundle: [backend] `cpu` for a generic bundle
/// (`gpu` when asked for on a [liteRtLmEmbeddingGpuAbis] host), `npu` for a
/// per-SoC one, with its [target] and the [dispatchDir] LiteRT loads the
/// vendor's dispatch from.
typedef LiteRtLmEmbeddingPlacement = ({
  PreferredBackend backend,
  NpuStamp? target,
  String? dispatchDir,
});

/// The host [placeLiteRtLmEmbedder] asks when it is given none —
/// `LiteRtEmbeddingBackend.describe()` passes none. Replaced only by tests,
/// which describe on a host with no NPU.
@visibleForTesting
LiteRtLmNpuHost liteRtLmNpuHost = flutterNpuHost;

/// Where each build has run, per platform and backend: the model registry's
/// page, generated from its recorded runs. A list in an error message goes
/// stale with the next run; the page does not.
const liteRtLmRegistryUrl = 'https://flutteredge.ai/docs/registry';

/// Why `preferredBackend: gpu` is refused for [file] on a
/// [liteRtLmEmbeddingGpuRefusedAbis] host, and what to do instead.
String liteRtLmEmbeddingGpuRefusal(String file) =>
    'EmbeddingGemma 2 on the GPU is not supported on this platform with this '
    "release's native libraries: LiteRT-LM's GPU accelerator ends the process "
    'at the first GPU load of $file. Load it with preferredBackend: cpu (or '
    'leave preferredBackend unset) here. Where each build runs: '
    '$liteRtLmRegistryUrl';

/// Whether this host is one of [liteRtLmEmbeddingGpuAbis], asked of the same
/// host [placeLiteRtLmEmbedder] places on, so the two never disagree.
bool liteRtLmEmbeddingGpuHost() =>
    liteRtLmEmbeddingGpuAbis.contains(liteRtLmNpuHost.abi);

/// This host's ABI and the EmbeddingGemma 2 bundles measured on its GPU
/// ([liteRtLmEmbeddingGpuMeasured]), asked of the same host
/// [placeLiteRtLmEmbedder] places on.
({String abi, Set<LiteRtLmEg2Bundle> bundles})
liteRtLmEmbeddingGpuBundlesHere() {
  final abi = liteRtLmNpuHost.abi;
  return (abi: abi, bundles: liteRtLmEmbeddingGpuMeasured[abi] ?? const {});
}

/// Whether this host is one of [liteRtLmEmbeddingGpuRefusedAbis].
bool liteRtLmEmbeddingGpuRefusedHost() =>
    liteRtLmEmbeddingGpuRefusedAbis.contains(liteRtLmNpuHost.abi);

/// Decides where [file] runs for a [requested] backend, or refuses with an
/// [EmbeddingLoadException] (engine `LiteRT-LM`). [target] is what the bundle
/// was compiled for (`readLiteRtLmNpuTarget`): null for the generic bundle.
///
/// The host is asked only for a per-SoC bundle with `npu` requested, in the
/// order of the cheapest answer first: the platform, the vendor, the build's
/// stack, the device, then the dispatch directory (Android extracts the
/// libraries out of the APK there). Where EmbeddingGemma 2 runs on an NPU is
/// [NpuStack.abis]: Qualcomm on Android arm64 and Linux arm64, Google Tensor
/// and MediaTek on Android arm64, Intel on Windows x64; which builds have run
/// where is [liteRtLmRegistryUrl].
Future<LiteRtLmEmbeddingPlacement> placeLiteRtLmEmbedder({
  required String file,
  required NpuStamp? target,
  required PreferredBackend? requested,
  LiteRtLmNpuHost? host,
}) async {
  host ??= liteRtLmNpuHost;
  if (target == null) {
    if (requested == PreferredBackend.npu) {
      _refuse(liteRtLmGenericOnNpuRefusal(file));
    }
    if (requested == PreferredBackend.gpu &&
        liteRtLmEmbeddingGpuRefusedAbis.contains(host.abi)) {
      _refuse(liteRtLmEmbeddingGpuRefusal(file));
    }
    final gpu =
        requested == PreferredBackend.gpu &&
        liteRtLmEmbeddingGpuAbis.contains(host.abi);
    return (
      backend: gpu ? PreferredBackend.gpu : PreferredBackend.cpu,
      target: null,
      dispatchDir: null,
    );
  }
  if (requested != PreferredBackend.npu) {
    _refuse(liteRtLmNpuBundleWithoutNpuRefusal(file, target));
  }
  final hostVendors = NpuStack.forAbi(host.abi).where(_eg2Measured).toList();
  if (hostVendors.isEmpty) {
    _refuse(
      '$file is compiled for the $target NPU. flutter_edge_ai_litertlm runs '
      'EmbeddingGemma 2 on the NPU ${liteRtLmEmbeddingNpuHosts()}, and this '
      'is ${host.operatingSystem} (${host.abi}). Install the generic '
      'EmbeddingGemma 2 bundle to embed here on CPU.',
    );
  }
  final vendor = npuVendorOf(target);
  if (vendor == null) {
    _refuse(
      '$file is compiled for a ${target.vendor} NPU (${target.soc}). '
      'flutter_edge_ai_litertlm runs EmbeddingGemma 2 NPU bundles on '
      '${npuSentenceList(NpuStack.values.where(_eg2Measured).map((v) => v.label))} '
      'NPUs only. Install the generic EmbeddingGemma 2 bundle to embed on CPU.',
    );
  }
  if (!_eg2Measured(vendor)) {
    _refuse(
      '$file is compiled for the $target NPU. EmbeddingGemma 2 on the '
      '${vendor.label} NPU has not been run (no bundle is published for it), '
      'so flutter_edge_ai_litertlm refuses it rather than run it unmeasured. '
      'Install the generic EmbeddingGemma 2 bundle to embed on CPU.',
    );
  }
  if (!hostVendors.contains(vendor)) {
    _refuse(
      '$file is compiled for the $target NPU, and on ${host.operatingSystem} '
      '(${host.abi}) flutter_edge_ai_litertlm runs '
      '${npuSentenceList(hostVendors.map((v) => v.label))} '
      'NPU bundles only; '
      '${vendor.label} ones run on ${npuSentenceList(vendor.abis)}. Install the '
      'generic EmbeddingGemma 2 bundle to embed here on CPU.',
    );
  }
  // The rule the LLM engine follows too: the build's stack, then the device.
  // Intel's device answer is a yes without a probe (Windows has none), so a PC
  // without an Intel NPU is told apart by the pass's probe embed at load.
  if (await chooseNpuVendor(target: target, host: host) case NpuRefused(
    :final reason,
  )) {
    _refuse('$file needs the $target NPU, and $reason.');
  }
  final String dispatchDir;
  try {
    dispatchDir = await host.prepareDispatchDir(vendor);
  } on NpuDispatchUnavailableException catch (e) {
    throw EmbeddingLoadException(
      '$file needs the $target NPU, and its ${vendor.label} libraries could not '
      'be prepared: ${e.message}',
      engine: liteRtLmEngineTag,
      cause: e,
    );
  }
  return (
    backend: PreferredBackend.npu,
    target: target,
    dispatchDir: dispatchDir,
  );
}

/// The generic bundle asked to run on the NPU.
String liteRtLmGenericOnNpuRefusal(String file) =>
    '$file is the generic EmbeddingGemma 2 bundle: it has no NPU graph and '
    'runs on CPU only. To embed on the NPU, install the bundle compiled for '
    "this device's SoC (litert-community publishes "
    '${npuSentenceList(NpuStack.values.map(_bundleNames).nonNulls)} '
    'beside it; which have run on which device: $liteRtLmRegistryUrl) and load '
    'it with PreferredBackend.npu. To run this bundle, omit preferredBackend.';

/// Whether EmbeddingGemma 2 has run on [vendor]'s NPU. Apple Core AI and NVIDIA
/// TensorRT-RTX (LLMs only, litertlm_dart 0.21.0-dev) have no EmbeddingGemma 2
/// run and no published bundle, so they are refused as an unmeasured GPU host
/// is ([liteRtLmEmbeddingGpuMeasured]).
bool _eg2Measured(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm ||
  NpuStack.googleTensor ||
  NpuStack.mediatek ||
  NpuStack.intel => true,
  NpuStack.appleCoreAi || NpuStack.nvidiaTensorRtRtx => false,
};

/// The file names litert-community gives [vendor]'s EmbeddingGemma 2 bundles;
/// null for a vendor it publishes none for (Apple Core AI, NVIDIA
/// TensorRT-RTX).
String? _bundleNames(NpuStack vendor) => switch (vendor) {
  NpuStack.qualcomm => '`<model>_Qualcomm_<SoC>.litertlm`',
  NpuStack.googleTensor => '`<model>_Google_Tensor_G5|G6.litertlm`',
  NpuStack.mediatek => '`<model>_MediaTek_<SoC>.litertlm`',
  NpuStack.intel => '`<model>_Intel_PTL.litertlm`',
  NpuStack.appleCoreAi || NpuStack.nvidiaTensorRtRtx => null,
};

/// A per-SoC bundle asked to run anywhere but the NPU.
String liteRtLmNpuBundleWithoutNpuRefusal(String file, NpuStamp target) =>
    '$file is compiled for the $target NPU and runs only there: load it with '
    'getActiveEmbedder(preferredBackend: PreferredBackend.npu) on a '
    '${target.soc} device, or install the generic EmbeddingGemma 2 bundle to '
    'embed on CPU. Its vectors are not the CPU bundle\'s, so an index built '
    'with it has its own profile id.';

Never _refuse(String message) =>
    throw EmbeddingLoadException(message, engine: liteRtLmEngineTag);
