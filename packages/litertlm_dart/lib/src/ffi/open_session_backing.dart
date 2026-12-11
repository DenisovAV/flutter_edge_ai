// How an FFI `openSession` session holds its context (core 2.6.0 design §1.1):
// a native conversation of its own, or a virtual one replayed as full messages
// into a shared conversation. Internal to this package; the switch is no API.

import '../runtime/types.dart';

import '../runtime/npu_stacks.dart';

/// How each `openSession` session of a loaded model holds its context.
enum OpenSessionBacking {
  /// One native conversation per session, beside the others on the engine
  /// (LiteRT-LM 0.19 lifts upstream #966). Images and audio are taken, and a
  /// stopped turn is rewound (§16) where the backend can.
  native,

  /// History kept in Dart and replayed as full messages, including media, into
  /// one shared conversation at every switch between sessions.
  virtual,
}

/// The Android GPU families whose drivers this package tells apart, by the
/// device node the driver exposes.
enum AndroidGpuFamily { adreno, mali, powerVr, other }

/// The GPU family of an Android device whose device nodes [exists] reports:
/// `/dev/kgsl-3d0` Adreno, `/dev/mali0` Mali, `/dev/pvr_sync` PowerVR,
/// anything else (and a node the app may not stat, which reads as absent)
/// [AndroidGpuFamily.other].
AndroidGpuFamily androidGpuFamilyFrom(bool Function(String path) exists) {
  if (exists('/dev/kgsl-3d0')) return AndroidGpuFamily.adreno;
  if (exists('/dev/mali0')) return AndroidGpuFamily.mali;
  if (exists('/dev/pvr_sync')) return AndroidGpuFamily.powerVr;
  return AndroidGpuFamily.other;
}

/// The hosts whose CPU ran several live conversations on one engine, each
/// keeping its own history (the `multiconv` probe, 3/3, on native-v0.19.0-a's
/// patch set): macOS arm64 (M5 Pro), Linux x86_64, Linux arm64 and Windows
/// x86_64 (phase 1, "Probes"; Linux x86_64 and Windows again on the T4 VM and
/// intel-ptl, L1 paid runs). The probe did not run on a phone CPU or iOS.
/// patch_c_api.sh section 42 (first built as the unpublished
/// native-v0.20.1-b, first shipped in native-v0.20.2) changes the switch
/// itself: the live state is handed over, not copied. On native-v0.20.1-b
/// (the same section 42) the open-sessions suite (multiconv 3/3) ran on
/// macOS arm64, Windows x86_64 and Linux arm64, and its memory probe on
/// Linux x86_64, Windows x86_64 and Linux arm64. On native-v0.20.2 both ran
/// on Linux x86_64 and Linux arm64 (multiconv 3/3; Qwen3.5 0.8B, 100
/// switches: +1.9 and +10.8 MiB, a switch 2.9 and 2.6 ms), and on a Galaxy
/// S25 Ultra's CPU, where Android CPU sessions stay virtual, the switch
/// between conversations of their own (a singleton and an open session, six
/// greedy turns) gave replies byte-identical to native-v0.20.1-a's.
const liteRtLmConversationsCpuAbis = {
  'macos_arm64',
  'linux_x64',
  'linux_arm64',
  'windows_x64',
};

/// The desktop hosts whose GPU gets native open sessions: Metal on macOS
/// (M5 Pro: three interleaved conversations, images, audio, stops). Android is
/// decided per GPU family ([liteRtLmConversationsAndroidGpus]).
///
/// Linux x86_64 and Windows x86_64 stay virtual (decision 2b, 2026-11-04):
/// the runs there were on one vendor each (a Tesla T4 over Vulkan, Intel Arc
/// B390 and 140V over D3D12), and native conversations are given only to the
/// vendor that ran, once the load can tell which device it got. LiteRT-LM has
/// no API for that: the only report is an INFO log line of Google's prebuilt
/// WebGPU accelerator ("Selected adapter: ..., vendor=..., backend=..."),
/// which this package captures only in debug builds on Linux and never on
/// Windows, so a release build could not decide the same way. Not run: iOS
/// Metal, Linux arm64.
const liteRtLmConversationsGpuAbis = {'macos_arm64'};

/// The Android GPU families that ran them: Adreno 830 (Galaxy S25 Ultra) and
/// Mali-G715 (Pixel 8a), every probe command on Gemma 4 E2B (L1 paid runs,
/// 2026-11-04). A third family failed: on the Pixel 11's PowerVR GPU two
/// greedy conversations diverged, so every other family stays virtual.
const liteRtLmConversationsAndroidGpus = {
  AndroidGpuFamily.adreno,
  AndroidGpuFamily.mali,
};

/// The NPU stacks that ran them, each on the ABI it was run on, with §22
/// (every KV buffer saved at a switch): Qualcomm SM8750 and Google Tensor G6
/// on Android, Intel Panther Lake and Lunar Lake on Windows (npu-0.19 runs N2
/// and N2b; L1 paid runs, `multiconv` and `ctxgroup` at 1104 tokens).
/// Qualcomm on Linux arm64 was not run; MediaTek answers a second message
/// empty even in one conversation ([liteRtLmFreshConversationNpus]).
const liteRtLmConversationsNpus = {
  (NpuStack.qualcomm, 'android_arm64'),
  (NpuStack.googleTensor, 'android_arm64'),
  (NpuStack.intel, 'windows_x64'),
};

/// How the open sessions of a model loaded on [backend] on the host [abi]
/// are backed: [OpenSessionBacking.native] only where that backend ran
/// several live conversations correctly, [OpenSessionBacking.virtual]
/// everywhere else. [npuVendor] is the stack an NPU load runs on;
/// [androidGpu] the GPU family of an Android device, null when not read.
OpenSessionBacking liteRtLmOpenSessionBacking({
  required String abi,
  required BackendKind? backend,
  NpuStack? npuVendor,
  AndroidGpuFamily? androidGpu,
}) {
  final verified = switch (backend) {
    BackendKind.cpu => liteRtLmConversationsCpuAbis.contains(abi),
    BackendKind.gpu =>
      abi == 'android_arm64'
          ? liteRtLmConversationsAndroidGpus.contains(androidGpu)
          : liteRtLmConversationsGpuAbis.contains(abi),
    BackendKind.npu =>
      npuVendor != null && liteRtLmConversationsNpus.contains((npuVendor, abi)),
    null => false,
  };
  return verified ? OpenSessionBacking.native : OpenSessionBacking.virtual;
}

/// The NPU stacks on which a native conversation answers one message only:
/// on MediaTek (MT6989, LiteRT-LM 0.18.1 and 0.19) the second message in a
/// conversation comes back empty (LiteRT-LM #4256; measured on a DDP Galaxy
/// Tab S10+ 2026-11-01, doc/research/mediatek-dispatch-0.19.md). Every turn
/// there runs in a fresh conversation that replays the history as full
/// messages, as a rebuild after a stop does.
const liteRtLmFreshConversationNpus = {NpuStack.mediatek};

/// Whether every turn of a model loaded on [backend] (the NPU stack
/// [npuVendor]) needs a fresh native conversation that replays the history
/// ([liteRtLmFreshConversationNpus]), in `createSession` and `openSession`
/// sessions alike.
bool liteRtLmFreshConversationEachTurn({
  required BackendKind? backend,
  NpuStack? npuVendor,
}) =>
    backend == BackendKind.npu &&
    liteRtLmFreshConversationNpus.contains(npuVendor);

/// The prefill chunk assumed when a bundle's signatures name none: the
/// MediaTek Gemma 3 1B bundles have one `prefill_128` signature.
const liteRtLmDefaultPrefillChunk = 128;

/// The largest prefill chunk the signatures [signatureKeys] of a main model
/// name (`prefill_128` → 128), or [liteRtLmDefaultPrefillChunk] when none
/// does. Read from the keys, not the position tensors: the NPU-compiled
/// MediaTek bundle names no `input_pos` input.
int liteRtLmLargestPrefillChunk(List<String> signatureKeys) {
  final pattern = RegExp(r'^prefill.*_(\d+)$');
  var largest = 0;
  for (final key in signatureKeys) {
    final length = int.tryParse(pattern.firstMatch(key)?.group(1) ?? '');
    if (length != null && length > largest) largest = length;
  }
  return largest > 0 ? largest : liteRtLmDefaultPrefillChunk;
}

/// Says, once per engine, that a turn on an NPU of
/// [liteRtLmFreshConversationNpus] prefilled more than one chunk of [chunk]
/// tokens. The fresh conversation each turn runs in keeps the answer right
/// only while the replayed prompt fits one chunk: on MediaTek (MT6989) every
/// chunk after the first attends to its history wrongly, and the answer then
/// ignores the question (LiteRT-LM #4256, measured 2026-12-11).
final class FreshConversationPromptWarning {
  FreshConversationPromptWarning(this.chunk);

  /// The largest prefill chunk of the bundle ([liteRtLmLargestPrefillChunk]).
  final int chunk;

  bool _warned = false;

  /// Whether the warning was given; no turn needs to be measured after it.
  bool get warned => _warned;

  /// The warning for a turn whose prompt prefilled [promptTokens] tokens, the
  /// first time one is longer than [chunk]; null otherwise.
  String? noteTurn(int promptTokens) {
    if (_warned || promptTokens <= chunk) return null;
    _warned = true;
    return '[litertlm_dart] WARNING: a prompt of $promptTokens tokens ran on '
        'the MediaTek NPU, whose bundle prefills $chunk tokens at a time: '
        'answers to prompts longer than $chunk tokens on this NPU may ignore '
        'the question (LiteRT-LM #4256; every turn replays the whole '
        'conversation). Keep the context shorter, or use the CPU or the GPU. '
        'Shown once per engine.';
  }
}

/// The [FreshConversationPromptWarning] of a model loaded on [backend] (the
/// NPU stack [npuVendor]), its chunk read from the main model's
/// [signatureKeys]; null, with nothing read, where turns do not run in a
/// fresh conversation ([liteRtLmFreshConversationEachTurn]).
Future<FreshConversationPromptWarning?> liteRtLmFreshConversationPromptWarning({
  required BackendKind? backend,
  NpuStack? npuVendor,
  required Future<List<String>> Function() signatureKeys,
}) async =>
    liteRtLmFreshConversationEachTurn(backend: backend, npuVendor: npuVendor)
    ? FreshConversationPromptWarning(
        liteRtLmLargestPrefillChunk(await signatureKeys()),
      )
    : null;

/// Why `Engine.createSession` (and a session's clone) is refused on an engine
/// loaded on [backend] ([npuVendor], [androidGpu] as for
/// [liteRtLmOpenSessionBacking]); null where it is not. A session is a native
/// context beside the engine's others, and two places were measured where
/// several of them break: the PowerVR GPU (Pixel 11: two greedy
/// conversations diverged) and the MediaTek NPU (MT6989: a context answers
/// its second message empty, LiteRT-LM #4256), where a session cannot replay
/// its history as a conversation does.
String? liteRtLmSessionRefusal({
  required BackendKind? backend,
  NpuStack? npuVendor,
  AndroidGpuFamily? androidGpu,
}) {
  if (backend == BackendKind.gpu && androidGpu == AndroidGpuFamily.powerVr) {
    return 'Sessions are refused on the PowerVR GPU: several native contexts '
        'on one engine were measured to diverge there (two greedy '
        'conversations on a Pixel 11). Use a Conversation, which shares one '
        'native context by replay on this GPU.';
  }
  if (backend == BackendKind.npu &&
      liteRtLmFreshConversationNpus.contains(npuVendor)) {
    return 'Sessions are refused on the MediaTek NPU: a native context there '
        'answers its second message empty (LiteRT-LM #4256, measured on '
        'MT6989). Use a Conversation, which replays its history in a fresh '
        'context each turn on this NPU.';
  }
  return null;
}
