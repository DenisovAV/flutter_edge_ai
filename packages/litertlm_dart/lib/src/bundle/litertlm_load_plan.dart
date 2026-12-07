// Where a `.litertlm` LLM runs, decided from the file before any engine
// exists (owner-approved design, 2026-10-15).
//
// Why the file decides and not the request alone: LiteRT-LM checks the
// requested backends against the bundle only inside `engine_create` and
// `conversation_create`, and the failures it reports there do not say what to
// do. Measured on Developer Device Platform phones (2026-10-15): an
// NPU-compiled Gemma 4 asked for the GPU fails "Failed to create engine",
// then the CPU fallback fails the same way, and the app shows a CPU error the
// user never asked for; the official `…_qualcomm_sm8750` bundle with its
// encoders on the NPU loads, then fails at conversation create, because only
// its text model and `tf_lite_aux` are compiled for the NPU (read from the
// published file: the vision and audio sections carry no `LiteRtStamp`).
//
// The rules:
// - text: a bundle compiled for an NPU runs on the NPU only; otherwise the
//   text model's `backend_constraint`, when it has one, limits the backends
//   tried; without a request the first of GPU, CPU the bundle allows is
//   tried, and the NPU when it allows neither. A generic bundle (compiled for
//   no NPU) is never tried on the NPU, with one exception: where a vendor
//   that compiles it on the device (`NpuStack.compilesGenericBundles`, NVIDIA
//   TensorRT-RTX on Linux x64 and Windows x64) has its stack in the build and
//   passes its device probe ([OnDeviceNpuCompile]);
// - an encoder (vision, audio) the caller left unset runs where its section
//   says: its `backend_constraint` (CPU when it allows CPU), the NPU when it
//   is compiled for one, else the CPU, as before; an encoder asked for a
//   backend its `backend_constraint` excludes, for the NPU it is not compiled
//   for, or compiled for the NPU and asked for anything else, is refused; a
//   bundle without the encoder reports none;
// - an incomplete file, a backend the bundle cannot run on, and a text model,
//   or an encoder that is on, compiled for an NPU this package has no
//   dispatch for are refused before any engine is created. An encoder that is
//   off is not checked: a text-only load does not run it;
// - an encoder that is on and runs on the NPU needs an NPU this device
//   reaches, and a text model tried on the NPU alone: the FFI client prepares
//   the NPU dispatch for an NPU text attempt only, so a GPU or CPU attempt
//   would fail at engine create. Both are refused before any engine. No
//   published bundle compiles an encoder for the NPU next to a generic text
//   model; an all-NPU build compiles both;
// - a GPU_ARTISAN bundle (a `tf_lite_artisan_text_decoder` text model) runs on
//   the GPU only, through Google's prebuilt LiteRT-LM library
//   (runtime/gpu_artisan.dart); every other backend is refused by name.

import 'package:meta/meta.dart' show visibleForTesting;
import '../runtime/types.dart';

import '../runtime/gpu_artisan.dart';
import '../runtime/load_errors.dart';
import '../runtime/npu_stacks.dart';
import 'litertlm_bundle_info.dart';

/// What a `.litertlm` load does.
typedef LiteRtLmLoadPlan = ({
  /// The backends to try for the text model, in order; never empty.
  List<BackendKind> textBackends,

  /// The vision encoder's backend; null when vision is off or the bundle (read)
  /// has no vision encoder.
  BackendKind? visionBackend,

  /// The audio encoder's backend; null when audio is off or the bundle (read)
  /// has no audio encoder.
  BackendKind? audioBackend,

  /// The NPU the text model is compiled for, else the one an encoder that is
  /// on is compiled for; null when none of them is.
  NpuStamp? npuTarget,

  /// The backends of the request's fallback order the file rules out, each
  /// with why (the text model's declared `backend_constraint`, or a bundle
  /// compiled for an NPU), for the notice that the requested backend is not
  /// tried. An NPU left out because this device cannot reach it is not here:
  /// `initializeFfiRuntime` words that reason from the host.
  Map<BackendKind, String> dropped,

  /// Whether the text model runs on LiteRT-LM's GPU artisan executor
  /// ([bundleIsGpuArtisan]): the load goes through Google's prebuilt library.
  bool gpuArtisan,
});

/// What the engine found, before the plan, about running a generic bundle
/// (one compiled for no NPU) on the NPU of this host: whether a vendor of its
/// ABI that compiles such a bundle on the device
/// ([NpuStack.compilesGenericBundles], NVIDIA TensorRT-RTX) has its stack in
/// this build and passed its device probe ([reachable]), and if not, why not
/// ([reason]). Null where no vendor of the host's ABI compiles on the device:
/// a generic bundle is then never tried on the NPU.
typedef OnDeviceNpuCompile = ({bool reachable, String reason});

/// Whether [bundle]'s text model is a [gpuArtisanSectionType] section, which
/// only LiteRT-LM's GPU artisan executor runs (Google's prebuilt library,
/// runtime/gpu_artisan.dart). False for a file that was not read.
bool bundleIsGpuArtisan(BundleInfo? bundle) =>
    bundle?.sectionOf(gpuArtisanSectionType) != null;

/// The text backends a load of [path] tries before it asks whether the NPU
/// can be reached, and the backends of the request the file rules out (see
/// [LiteRtLmLoadPlan]). [planLiteRtLmLoad] starts from it; the engine asks it
/// first, so that it looks for the app's NPU stack only when the NPU is one of
/// the backends.
///
/// [onDeviceCompile] is what the host says about compiling a generic bundle
/// for its NPU (see [OnDeviceNpuCompile]); null keeps a generic bundle off the
/// NPU.
///
/// Throws [LiteRtLmBundleException] as [planLiteRtLmLoad] does.
({List<BackendKind> backends, Map<BackendKind, String> dropped})
liteRtLmTextCandidates({
  required String path,
  required BundleInfo? bundle,
  required BackendKind? preferredBackend,
  required bool backendFallback,
  required String abi,
  OnDeviceNpuCompile? onDeviceCompile,
}) {
  if (bundle != null && !bundle.isComplete) {
    throw LiteRtLmBundleException(
      LiteRtLmBundleProblem.incomplete,
      '$path is ${bundle.fileLength} bytes, and its sections end at '
      '${bundle.expectedLength}: the download is incomplete. Install it again.',
      path: path,
    );
  }
  // The text model's NPU only: an encoder compiled for one is checked when
  // that encoder is on (`_encoderBackend`).
  final target = _textNpuTarget(bundle);
  if (target != null) _checkNpuVendor(path, target, abi);

  final allowed = _textBackendsAllowed(
    bundle,
    onDeviceCompile: onDeviceCompile?.reachable ?? false,
  );
  final requested = preferredBackend;
  final order = switch (requested) {
    null => [
      ...[BackendKind.gpu, BackendKind.cpu].where(allowed.contains),
    ],
    final backend when !backendFallback => [backend],
    final backend => [
      for (final candidate in _fallbackOrder(backend))
        if (allowed.contains(candidate)) candidate,
    ],
  };
  var textBackends = order.isEmpty && requested == null
      ? [if (allowed.contains(BackendKind.npu)) BackendKind.npu]
      : order;
  if (!backendFallback && textBackends.length > 1) {
    textBackends = [textBackends.first];
  }
  if (textBackends.isEmpty ||
      (requested != null && !allowed.contains(requested) && !backendFallback)) {
    throw LiteRtLmBundleException(
      LiteRtLmBundleProblem.wrongBackend,
      _wrongTextBackend(path, bundle!, requested, onDeviceCompile),
      path: path,
    );
  }
  return (
    backends: textBackends,
    dropped: {
      if (requested != null && backendFallback)
        for (final candidate in _fallbackOrder(requested))
          if (!allowed.contains(candidate))
            candidate: _textRulesOut(path, bundle!, candidate, onDeviceCompile),
    },
  );
}

/// Whether an encoder the load turns on runs on the NPU of a [bundle] that
/// was read, by the rule [planLiteRtLmLoad] applies (the request, else
/// [_encoderDefault]). The engine asks it with [liteRtLmTextCandidates], so
/// that it looks for the app's NPU stack also when only an encoder needs the
/// NPU. A request the plan then refuses may count: the plan throws before the
/// stack's answer is used. A file that could not be read keeps the old rules.
bool liteRtLmEncoderOnNpu({
  required BundleInfo? bundle,
  required bool supportImage,
  required bool supportAudio,
  BackendKind? preferredVisionBackend,
  BackendKind? preferredAudioBackend,
}) {
  if (bundle == null) return false;
  bool onNpu(BundleSection? encoder, BackendKind? requested) =>
      encoder != null &&
      (requested ?? _encoderDefault(encoder)) == BackendKind.npu;
  return (supportImage &&
          onNpu(bundle.visionEncoder, preferredVisionBackend)) ||
      (supportAudio && onNpu(bundle.audioEncoder, preferredAudioBackend));
}

/// The NPU a load of [bundle] runs on when it runs on one: the text model's
/// (its own stamp, else `tf_lite_aux`'s), else that of an encoder the load
/// turns on. Null for a bundle compiled for no NPU, and for one that was not
/// read. The engine asks it before the plan, to look up that vendor's stack.
///
/// Every section the load turns on that is compiled for an NPU this package
/// has no dispatch for on [abi] is refused for its vendor first: the NPU
/// question has no answer for a vendor this host does not run, and its reason
/// would name the wrong stack. Sections compiled for two different NPUs are
/// refused next ([LiteRtLmBundleProblem.unsupportedNpu]): one load runs one
/// vendor's dispatch.
NpuStamp? liteRtLmLoadNpuTarget({
  required String path,
  required BundleInfo? bundle,
  required bool supportImage,
  required bool supportAudio,
  required String abi,
}) {
  final textTarget = _textNpuTarget(bundle);
  final active = <(String?, NpuStamp)>[
    if (textTarget != null) (null, textTarget),
    if (supportImage && bundle?.visionEncoder?.npuTarget != null)
      ('vision', bundle!.visionEncoder!.npuTarget!),
    if (supportAudio && bundle?.audioEncoder?.npuTarget != null)
      ('audio', bundle!.audioEncoder!.npuTarget!),
  ];
  for (final (kind, target) in active) {
    _checkNpuVendor(path, target, abi, encoder: kind);
  }
  if (active.isEmpty) return null;
  final first = active.first.$2;
  final targets = {for (final (_, target) in active) target};
  if (targets.length > 1) {
    throw LiteRtLmBundleException(
      LiteRtLmBundleProblem.unsupportedNpu,
      '$path has sections the load turns on compiled for different NPUs '
      '(${targets.join(', ')}); litertlm_dart runs one NPU\'s '
      'dispatch per load. Load it ${_withoutEncoders(['vision', 'audio'])} to run '
      'the text model alone, or install a bundle compiled for one NPU '
      'throughout.',
      path: path,
    );
  }
  return first;
}

/// Decides a load of [path] from what the file says ([bundle]; null when it
/// could not be read, which keeps the rules that need no file) and what the
/// caller asked for.
///
/// [npuAvailable] is asked only when the NPU is one of the backends to try,
/// or an encoder that is on runs there, because on Android it opens a vendor
/// library; [npuUnavailableReason] says why it is false. [abi] is
/// `Abi.current()` as a string. [onDeviceCompile] says whether a generic
/// bundle may be tried on the NPU here ([OnDeviceNpuCompile]); for such a
/// load [npuAvailable] must answer for the vendor that compiles it.
///
/// Throws [LiteRtLmBundleException] for a file that cannot run as asked
/// (among them an encoder that is on and runs on the NPU while the text model
/// is not tried on the NPU alone), and [NpuDispatchUnavailableException] (the
/// adapter reports it as one NPU attempt of a `BackendInitException`) when the NPU is the only
/// backend to try, or an encoder that is on runs only there, and this device
/// cannot reach it — both before any engine exists.
LiteRtLmLoadPlan planLiteRtLmLoad({
  required String path,
  required BundleInfo? bundle,
  required BackendKind? preferredBackend,
  required bool backendFallback,
  required bool supportImage,
  required bool supportAudio,
  BackendKind? preferredVisionBackend,
  BackendKind? preferredAudioBackend,
  required bool Function() npuAvailable,
  required String Function() npuUnavailableReason,
  required String abi,
  OnDeviceNpuCompile? onDeviceCompile,
}) {
  final candidates = liteRtLmTextCandidates(
    path: path,
    bundle: bundle,
    preferredBackend: preferredBackend,
    backendFallback: backendFallback,
    abi: abi,
    onDeviceCompile: onDeviceCompile,
  );
  final loadNpuTarget = liteRtLmLoadNpuTarget(
    path: path,
    bundle: bundle,
    supportImage: supportImage,
    supportAudio: supportAudio,
    abi: abi,
  );
  final target = _textNpuTarget(bundle);
  var textBackends = candidates.backends;
  // Asked once per load: on Android it opens a vendor library.
  bool? reachable;
  bool npuReachable() => reachable ??= npuAvailable();

  if (textBackends.contains(BackendKind.npu) && !npuReachable()) {
    final rest = [
      for (final backend in textBackends)
        if (backend != BackendKind.npu) backend,
    ];
    if (rest.isEmpty) {
      final reason = npuUnavailableReason();
      final needs = bundle != null && bundle.isCompiledForNpu
          ? '$path is compiled for the '
                '${target == null ? 'NPU' : '$target NPU'} and runs only there, '
                'and $reason'
          : reason;
      throw NpuDispatchUnavailableException(needs);
    }
    // A generic bundle with a fallback: the NPU is dropped and the rest is
    // tried; the caller says so (initializeFfiRuntime's notice).
    textBackends = rest;
  }

  final visionBackend = supportImage
      ? _encoderBackend(
          path,
          'vision',
          bundle,
          bundle?.visionEncoder,
          preferredVisionBackend,
          abi,
        )
      : null;
  final audioBackend = supportAudio
      ? _encoderBackend(
          path,
          'audio',
          bundle,
          bundle?.audioEncoder,
          preferredAudioBackend,
          abi,
        )
      : null;
  // An encoder on the NPU gets the NPU dispatch only through an NPU text
  // attempt (`LiteRtLmFfiClient.initialize`), so it needs a reachable NPU and
  // a text model tried there alone. A file that could not be read keeps the
  // old rules.
  for (final (kind, backend, encoder) in [
    ('vision', visionBackend, bundle?.visionEncoder),
    ('audio', audioBackend, bundle?.audioEncoder),
  ]) {
    if (backend != BackendKind.npu || encoder == null) continue;
    final runs = encoder.npuTarget == null
        ? "$path's $kind encoder runs only on the NPU"
        : "$path's $kind encoder is compiled for the ${encoder.npuTarget} NPU "
              'and runs only there';
    if (!npuReachable()) {
      throw NpuDispatchUnavailableException(
        '$runs, and ${npuUnavailableReason()}',
      );
    }
    if (textBackends.any((text) => text != BackendKind.npu)) {
      throw LiteRtLmBundleException(
        LiteRtLmBundleProblem.unsupportedNpu,
        '$runs, and its text model would be tried on '
        '${textBackends.map((text) => text.name).join(', then ')}, not '
        'on the NPU alone. litertlm_dart runs an encoder on the NPU '
        'only together with a text model on the NPU (a bundle compiled for the '
        'NPU throughout). Load it ${_withoutEncoders([kind])} to run the text '
        'model alone, '
        'or install the generic bundle of this model.',
        path: path,
      );
    }
  }
  return (
    textBackends: textBackends,
    visionBackend: visionBackend,
    audioBackend: audioBackend,
    npuTarget: loadNpuTarget,
    dropped: candidates.dropped,
    gpuArtisan: bundleIsGpuArtisan(bundle),
  );
}

/// The backends tried for a [requested] backend when falling back.
List<BackendKind> _fallbackOrder(BackendKind requested) => switch (requested) {
  BackendKind.npu => const [BackendKind.npu, BackendKind.gpu, BackendKind.cpu],
  BackendKind.gpu => const [BackendKind.gpu, BackendKind.cpu],
  BackendKind.cpu => const [BackendKind.cpu],
};

/// The backends the text model can run on: the NPU only for a bundle compiled
/// for one, else its `backend_constraint`, else the GPU and the CPU.
///
/// Not the NPU for a bundle compiled for none, whatever its
/// `backend_constraint` says. Without a `tf_lite_aux` section LiteRT-LM takes
/// its on-device compiler-plugin path for `npu`
/// (`llm_litert_compiled_model_executor_factory.cc`), no stack but NVIDIA's
/// ships a compiler plugin, and LiteRT then falls through to the CPU while the engine
/// reports `npu`. Measured 2026-10-18 on a DDP Galaxy S24 (SM8650) with the
/// generic Gemma 3 1B: `activeBackend == npu`, "No compiler plugin found", no
/// dispatch or QNN library mapped, the CPU's text at 28 tokens/s against 41 on
/// an explicit CPU. A vendor whose stack ships a LiteRT compiler plugin makes
/// that path real: NVIDIA TensorRT-RTX's stack does
/// ([NpuStack.compilesGenericBundles]), so with [onDeviceCompile] (its stack
/// bundled and its device probe passed, [OnDeviceNpuCompile]) a generic
/// bundle may also run on the NPU, unless its `backend_constraint` names
/// neither the GPU nor the NPU (NVIDIA's engine is a GPU). Google's
/// `litert-npu-runtime-mediatek` AAR carries a plugin too; the hook takes
/// only its dispatch (`mediatekNpuLibs`). A file that could not be read keeps
/// every backend.
Set<BackendKind> _textBackendsAllowed(
  BundleInfo? bundle, {
  bool onDeviceCompile = false,
}) {
  if (bundle == null) return BackendKind.values.toSet();
  if (bundleIsGpuArtisan(bundle)) return const {BackendKind.gpu};
  if (bundle.isCompiledForNpu) return {BackendKind.npu};
  final declared = _backends(bundle.textModel?.backendConstraint);
  final generic = declared.isEmpty
      ? const {BackendKind.gpu, BackendKind.cpu}
      : declared.difference(const {BackendKind.npu});
  final npuCompiles =
      onDeviceCompile &&
      (declared.isEmpty ||
          declared.contains(BackendKind.gpu) ||
          declared.contains(BackendKind.npu));
  return npuCompiles ? {...generic, BackendKind.npu} : generic;
}

/// [_textBackendsAllowed], for the catalog test that checks the generated
/// catalog against it.
@visibleForTesting
Set<BackendKind> textBackendsAllowedForTesting(
  BundleInfo? bundle, {
  bool onDeviceCompile = false,
}) => _textBackendsAllowed(bundle, onDeviceCompile: onDeviceCompile);

/// Why a text model is compiled for no NPU
/// ([BundleInfo.isCompiledForNpu]).
const _noNpuGraph =
    'its text model carries no LiteRtStamp and there is no tf_lite_aux';

/// What LiteRT does with such a text model on `npu` ([_textBackendsAllowed]).
const _npuRunsItOnTheCpu =
    'LiteRT would try to compile it on the device with a compiler plugin, '
    'which no NPU stack this load can use ships (only NVIDIA TensorRT-RTX '
    'compiles on the device: Linux x64 and Windows x64, with nvidia_npu), '
    'and run it on the CPU';

/// Why such a text model cannot run on the NPU of a host whose vendor would
/// compile it on the device ([onDeviceCompile] not reachable).
String _onDeviceCompileRefused(OnDeviceNpuCompile onDeviceCompile) {
  final vendors = npuSentenceList([
    for (final vendor in NpuStack.values)
      if (vendor.compilesGenericBundles) vendor.label,
  ]);
  return 'only $vendors compiles it for the NPU on the device here, and '
      '${onDeviceCompile.reason}';
}

/// The NPU the text model is compiled for: its own stamp, else the
/// `tf_lite_aux` section's — the two sections that make it NPU-only
/// ([BundleInfo.isCompiledForNpu]). An encoder's stamp is not the
/// text model's: a text-only load does not run that encoder.
NpuStamp? _textNpuTarget(BundleInfo? bundle) =>
    bundle?.textModel?.npuTarget ?? bundle?.sectionOf('tf_lite_aux')?.npuTarget;

/// The backends a `backend_constraint` names that this package knows.
Set<BackendKind> _backends(List<String>? constraint) =>
    declaredBackendKinds(constraint);

/// The backends a `backend_constraint` names that this runtime knows; names
/// it does not know are dropped, as the load plan drops them.
Set<BackendKind> declaredBackendKinds(List<String>? constraint) => {
  for (final name in constraint ?? const <String>[])
    for (final backend in BackendKind.values)
      if (backend.name == name) backend,
};

/// The refusal of a text model that cannot run on [requested] — or, for a
/// file that declares only the NPU it is not compiled for, on anything.
String _wrongTextBackend(
  String path,
  BundleInfo bundle,
  BackendKind? requested,
  OnDeviceNpuCompile? onDeviceCompile,
) {
  if (bundleIsGpuArtisan(bundle)) {
    // Set: with none asked, it runs on the GPU.
    final asked = requested!;
    return '${_textRulesOut(path, bundle, asked, onDeviceCompile)}. Load it '
        '${_loadOn([BackendKind.gpu])}.';
  }
  if (bundle.isCompiledForNpu) {
    // Set: with none asked, a bundle compiled for an NPU runs there.
    final asked = requested!;
    return '${_textRulesOut(path, bundle, asked, onDeviceCompile)}, not on '
        '${asked.name}. Load it ${_loadOn([BackendKind.npu])}; to run on the '
        '${asked.name}, install the generic bundle of this model.';
  }
  final runs = [
    BackendKind.gpu,
    BackendKind.cpu,
  ].where(_textBackendsAllowed(bundle).contains).toList();
  final reachable = onDeviceCompile?.reachable ?? false;
  if (runs.isEmpty) {
    final declared = bundle.textModel!.backendConstraint!.join(', ');
    return '$path declares that its text model runs on $declared '
        '(backend_constraint) but is not compiled for an NPU ($_noNpuGraph), '
        'so no backend here can run it: on the NPU $_npuRunsItOnTheCpu. '
        "Install the bundle compiled for this device's NPU.";
  }
  final options = _loadOn(runs);
  // Set: with none asked, the text model runs on [runs].
  final asked = requested!;
  if (_noNpuGraphRulesOut(bundle, asked, onDeviceCompile: reachable)) {
    // Where a vendor compiles it on the device, its opt-in is the other way.
    final compileHint = onDeviceCompile == null
        ? ''
        : ', or ${npuSentenceList([for (final vendor in NpuStack.values)
            if (vendor.compilesGenericBundles) '${switch (npuUserDefine(vendor)) {
                final define? => 'build the app with $define: true',
                null => 'bundle',
              }} for ${vendor.label}'])}';
    return '${_textRulesOut(path, bundle, asked, onDeviceCompile)}. Load it '
        "$options; to run on the NPU, install the bundle compiled for this "
        "device's NPU$compileHint.";
  }
  return '${_textRulesOut(path, bundle, asked, onDeviceCompile)}, not on '
      '${asked.name}. Load it $options.';
}

/// Where to load a model that runs on [backends] (the NPU, or the GPU and/or
/// the CPU), in `EngineConfig.backend`'s terms. A package built on this one
/// adds its own words.
String _loadOn(List<BackendKind> backends) {
  String upper(BackendKind b) => b.name.toUpperCase();
  final where = backends.map((b) => 'the ${upper(b)}').join(' or ');
  final runtime = backends.map((b) => 'Backend.${b.name}()').join(' or ');
  return 'on $where ($runtime)';
}

/// Whether [backend] is ruled out for [bundle]'s text model because it is
/// compiled for no NPU, and not by its own `backend_constraint`: the NPU, when
/// the file declares nothing or declares the NPU too.
bool _noNpuGraphRulesOut(
  BundleInfo bundle,
  BackendKind backend, {
  bool onDeviceCompile = false,
}) {
  if (bundle.isCompiledForNpu || backend != BackendKind.npu) return false;
  if (onDeviceCompile) return false;
  final declared = _backends(bundle.textModel?.backendConstraint);
  return declared.isEmpty || declared.contains(BackendKind.npu);
}

/// Why the file rules [backend] out for its text model: it is compiled for an
/// NPU; it is compiled for none ([_noNpuGraphRulesOut]); else it declares the
/// backends it runs on ([_textBackendsAllowed]).
String _textRulesOut(
  String path,
  BundleInfo bundle,
  BackendKind backend,
  OnDeviceNpuCompile? onDeviceCompile,
) {
  if (bundleIsGpuArtisan(bundle)) {
    return '$path is a GPU_ARTISAN build (its text model is a '
        '$gpuArtisanSectionType section), which runs only on LiteRT-LM\'s GPU '
        'artisan executor: on the GPU, not on ${backend.name}';
  }
  if (bundle.isCompiledForNpu) {
    final target = _textNpuTarget(bundle);
    return '$path is compiled for the ${target == null ? 'NPU' : '$target NPU'} '
        'and runs only there';
  }
  if (_noNpuGraphRulesOut(
    bundle,
    backend,
    onDeviceCompile: onDeviceCompile?.reachable ?? false,
  )) {
    return switch (onDeviceCompile) {
      // A vendor here compiles it on the device, and cannot run.
      final refused? =>
        '$path is not compiled for an NPU ($_noNpuGraph): '
            '${_onDeviceCompileRefused(refused)}',
      null =>
        '$path is not compiled for an NPU ($_noNpuGraph), so it cannot run '
            'on one: $_npuRunsItOnTheCpu',
    };
  }
  final declared = bundle.textModel!.backendConstraint!.join(', ');
  return '$path declares that its text model runs on $declared '
      '(backend_constraint)';
}

/// The backend of an encoder (`kind` vision or audio) whose section in
/// [bundle] is [encoder], for a [requested] backend. Null for a bundle that
/// was read and has no such encoder: nothing runs it. A file that could not
/// be read keeps the rules that need no file: the request, else the CPU.
///
/// Called only for an encoder that is on, so only then is an encoder compiled
/// for an NPU checked against [abi].
BackendKind? _encoderBackend(
  String path,
  String kind,
  BundleInfo? bundle,
  BundleSection? encoder,
  BackendKind? requested,
  String abi,
) {
  if (encoder == null) {
    return bundle != null ? null : requested ?? BackendKind.cpu;
  }
  final compiledFor = encoder.npuTarget;
  if (compiledFor != null) {
    _checkNpuVendor(path, compiledFor, abi, encoder: kind);
  }
  if (requested != null) {
    // LiteRT-LM checks the requested backend against the section's
    // `backend_constraint` at engine_create ("Audio backend constraint
    // mismatch"), the failure every text backend would then report.
    final declared = _backends(encoder.backendConstraint);
    if (declared.isNotEmpty && !declared.contains(requested)) {
      throw LiteRtLmBundleException(
        LiteRtLmBundleProblem.wrongBackend,
        "$path's $kind encoder declares that it runs on "
        '${encoder.backendConstraint!.join(', ')} (backend_constraint), not '
        'on ${requested.name}. Omit the $kind backend to run it on '
        '${_encoderDefault(encoder).name}, or ask for one of those.',
        path: path,
      );
    }
    if (requested == BackendKind.npu && compiledFor == null) {
      throw LiteRtLmBundleException(
        LiteRtLmBundleProblem.wrongBackend,
        "$path's $kind encoder is not compiled for an NPU (its section "
        'carries no LiteRtStamp), so it cannot run on the NPU: LiteRT-LM would '
        'fail at conversation create. Omit the $kind backend to run it on '
        '${_encoderDefault(encoder).name}.',
        path: path,
      );
    }
    if (requested != BackendKind.npu && compiledFor != null) {
      throw LiteRtLmBundleException(
        LiteRtLmBundleProblem.wrongBackend,
        "$path's $kind encoder is compiled for the $compiledFor NPU and runs "
        'only there, not on ${requested.name}. Omit the $kind backend to run it '
        'on the NPU.',
        path: path,
      );
    }
    return requested;
  }
  return _encoderDefault(encoder);
}

/// Where an encoder runs when the caller does not say: its declared
/// `backend_constraint` (the CPU when that allows it, as before), the NPU it
/// is compiled for, else the CPU.
/// Where an encoder runs when the caller does not say (see [_encoderDefault]).
BackendKind encoderDefaultBackend(BundleSection encoder) =>
    _encoderDefault(encoder);

BackendKind _encoderDefault(BundleSection encoder) {
  final declared = _backends(encoder.backendConstraint);
  if (declared.isNotEmpty && !declared.contains(BackendKind.cpu)) {
    return [BackendKind.gpu, BackendKind.npu].firstWhere(declared.contains);
  }
  if (declared.isEmpty && encoder.npuTarget != null) {
    return BackendKind.npu;
  }
  return BackendKind.cpu;
}

/// Refuses a [target] NPU this package has no dispatch for on [abi]
/// ([NpuStack.abis]). [encoder] is the kind (vision, audio) of the encoder
/// compiled for it, null for the text model.
void _checkNpuVendor(
  String path,
  NpuStamp target,
  String abi, {
  String? encoder,
}) {
  final vendor = npuVendorOf(target);
  if (vendor != null && vendor.abis.contains(abi)) return;
  final what = encoder == null ? path : "$path's $encoder encoder";
  // An encoder that is off is not run: the load works without it.
  final instead = switch (encoder) {
    null => 'install',
    'vision' => 'load it ${_withoutEncoders(['vision'])}, or install',
    _ => 'load it ${_withoutEncoders(['audio'])}, or install',
  };
  throw LiteRtLmBundleException(
    LiteRtLmBundleProblem.unsupportedNpu,
    vendor == null
        ? '$what is compiled for the $target NPU. litertlm_dart '
              'runs ${npuSentenceList(NpuStack.values.map((v) => v.label))} '
              'NPU bundles only; $instead the generic bundle of this model to '
              'run it on the GPU or the CPU.'
        : '$what is compiled for the $target NPU, which runs on '
              '${npuSentenceList(vendor.abis)} only, and this is $abi; $instead '
              'the generic bundle of this model to run it here.',
    path: path,
  );
}

/// "without" the [encoders] (`vision`, `audio`): `EngineConfig.visionBackend`
/// and `audioBackend` null. A package built on this one adds its own words.
String _withoutEncoders(List<String> encoders) {
  final runtime = [for (final e in encoders) '${e}Backend: null'].join(', ');
  final what = encoders.length == 1
      ? 'its ${encoders.single} encoder'
      : 'its encoders';
  return 'without $what ($runtime)';
}
