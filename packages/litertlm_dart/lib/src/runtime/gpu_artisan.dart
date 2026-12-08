/// LiteRT-LM's GPU_ARTISAN backend, named once for the places that must agree
/// on it: the build hook (what gets bundled), the load plan (which bundles run
/// there) and the FFI client (which library it opens).
///
/// A `.litertlm` whose text model is a `tf_lite_artisan_text_decoder` section
/// (litert-community's `*-gpu.litertlm` builds, Gemma 4 26B A4B among them)
/// runs only on LiteRT-LM's GPU artisan executor, which is not in LiteRT-LM's
/// open source: `LlmGpuArtisanExecutor` lives in Google's internal tree, and
/// `resource_manager` builds the open-source runtime with
/// `LITERT_LM_EXCLUDE_LEGACY_EXECUTORS`. Google ships it in the prebuilt C API
/// library of each LiteRT-LM release (`litert_lm_c_api-<C API version>.zip`).
/// An app that sets [gpuArtisanUserDefine] gets that library at build time,
/// beside this package's own libLiteRtLm, and such a bundle is loaded through
/// it; every other bundle stays on this package's build.
///
/// Pure Dart with no imports: `hook/build.dart` imports this file, and the
/// web arm reaches the load plan too.
library;

/// `hooks.user_defines.litertlm_dart.gpu_artisan: true` in the app's pubspec
/// (the workspace root pubspec for a pub-workspace member) bundles Google's
/// prebuilt LiteRT-LM C API library, which runs GPU_ARTISAN bundles.
const gpuArtisanUserDefine = 'gpu_artisan';

/// Optional path to a pre-downloaded [gpuArtisanZipName], resolved against
/// the pubspec that declares it — for offline builds and for mirrors. Its
/// pinned checksum is verified as for a download.
const gpuArtisanZipUserDefine = 'gpu_artisan_zip';

/// Optional path to a pre-downloaded [gpuArtisanIosZipName], for an iOS
/// build offline; checked against its pinned checksum.
const gpuArtisanIosZipUserDefine = 'gpu_artisan_ios_zip';

/// The release asset holding the iOS library (device and simulator slices).
const gpuArtisanIosZipName = 'CLiteRTLM.xcframework.zip';

/// The LiteRT-LM release Google's library comes from.
const gpuArtisanLiteRtLmVersion = '0.20.1';

/// The release asset holding the C API library of every platform.
const gpuArtisanZipName = 'litert_lm_c_api-1.1.0.zip';

/// Google's library of each target the hook bundles: the release asset it is
/// in, its SHA256 once unzipped as published ([sha256], read from the v0.20.1
/// assets on 2026-12-04), and the SHA256 of the file the hook bundles
/// ([bundledSha256]: the same, except an iOS slice, which the hook relabels
/// to minos 13.0 and edits to keep its weak definitions private). Keyed by
/// the `Abi.current()` spelling, the iOS simulator as `ios_sim_arm64`. The one
/// place the hook verifies every library against.
const Map<String, ({String asset, String sha256, String bundledSha256})>
gpuArtisanPublishedLibraries = {
  'android_arm64': (
    asset: gpuArtisanZipName,
    sha256: '82d1dca88a2564247e9808b6e564223b2a2b2985482660ef1b036d62fb7e8b81',
    bundledSha256:
        '82d1dca88a2564247e9808b6e564223b2a2b2985482660ef1b036d62fb7e8b81',
  ),
  'ios_arm64': (
    asset: gpuArtisanIosZipName,
    sha256: '1cc41c1db0fce887f3d3b7efb4cd32bf8bbf773aa1c052e3ee7b98f9f3dcfa6c',
    bundledSha256:
        'fae56e286f9c2993adbc35d680bdc3f3f7abb9b129b0b9fc214cc9ef68a243da',
  ),
  'ios_sim_arm64': (
    asset: gpuArtisanIosZipName,
    sha256: '8bf2f839c929e7a68c51258c36b34f8f15e6fd3276ca67c1e9fe95b29e8bced4',
    bundledSha256:
        'd8e1e34393cb50c06a99cb651895c459dae40278262d10f2a5fb3dd6ea19ccba',
  ),
  'linux_arm64': (
    asset: gpuArtisanZipName,
    sha256: '57f2c9b38f081a033fc89c6f957c6f87bbc20d7939e39680667e295d6bb68b94',
    bundledSha256:
        '57f2c9b38f081a033fc89c6f957c6f87bbc20d7939e39680667e295d6bb68b94',
  ),
  'linux_x64': (
    asset: gpuArtisanZipName,
    sha256: '1eaa28dce3cb2c7df6d6c779382a7bd82c6ab7d10a7290b1ee674479bdc65268',
    bundledSha256:
        '1eaa28dce3cb2c7df6d6c779382a7bd82c6ab7d10a7290b1ee674479bdc65268',
  ),
  'macos_arm64': (
    asset: gpuArtisanZipName,
    sha256: '46607735b1f0f4955515cb2b73a2dec3e8476e7fa2d9418fa588292209d7ae81',
    bundledSha256:
        '46607735b1f0f4955515cb2b73a2dec3e8476e7fa2d9418fa588292209d7ae81',
  ),
  'windows_x64': (
    asset: gpuArtisanZipName,
    sha256: '1b4ae1fd12da5389e5781090d21e808764987f6ac773b6daf4d4997ba2efced1',
    bundledSha256:
        '1b4ae1fd12da5389e5781090d21e808764987f6ac773b6daf4d4997ba2efced1',
  ),
};

/// The DirectX shader compiler Google's Windows library needs beside it, as
/// Google ships it in the LiteRT-LM 0.20.1 Windows wheel
/// (`litert_lm_api-0.20.1-py3-none-win_amd64.whl`); the C API zip has none.
/// A GPU_ARTISAN app on Windows gets the copies this package's Windows
/// archive bundles, so `verify_tarball_manifest.sh` refuses an archive whose
/// copies differ from these (held equal by a test). native-v0.19.1-c up to
/// native-v0.20.1-b carry exactly these bytes.
const gpuArtisanWindowsShaderCompiler = {
  'dxil.dll':
      '058f2f52a680c38b223a5615b7df969def21f77e577562e5099d971dede992de',
  'dxcompiler.dll':
      'b86a738ece4c05dbe2d9bbb29668a2ccb28a0740773c9b027cdc61e8d07b4d75',
};

/// The code asset name (and file stem) Google's library is bundled under, on
/// every platform: `libLiteRtLmArtisan.so`, `libLiteRtLmArtisan.dylib`,
/// `LiteRtLmArtisan.dll`. Renamed from `liblitert-lm`/`litert-lm.dll` so that
/// macOS makes a framework of a plain name and the loader finds it beside
/// this package's other libraries by one rule.
const gpuArtisanLibName = 'LiteRtLmArtisan';

/// The `model_type` of the text model section only the GPU artisan executor
/// runs.
const gpuArtisanSectionType = 'tf_lite_artisan_text_decoder';

/// The targets (`Abi.current()` spelling) the hook bundles Google's library
/// for: the C API zip's, and iOS from [gpuArtisanIosZipName] (the device and
/// the Apple-silicon simulator both report `ios_arm64`).
const gpuArtisanAbis = [
  'android_arm64',
  'ios_arm64',
  'linux_arm64',
  'linux_x64',
  'macos_arm64',
  'windows_x64',
];

/// Why a tool choice other than auto is refused on a GPU_ARTISAN engine.
const gpuArtisanToolChoiceRefusal =
    'This model runs on LiteRT-LM\'s GPU_ARTISAN backend, through Google\'s '
    'prebuilt LiteRT-LM library, which constrains tool calls with its own '
    'Gemma constraint provider and refuses every tool choice but auto '
    '(FAILED_PRECONDITION, measured with LiteRT-LM 0.20.1). Send the message '
    'without a tool choice, or with ToolChoice.auto().';

/// Why a LoRA adapter is refused on a GPU_ARTISAN engine.
const gpuArtisanLoraRefusal =
    'LoRA is not supported on GPU_ARTISAN: Google\'s prebuilt library does '
    'not carry this package\'s text LoRA support (patch_c_api.sh section 33). '
    'Load a bundle built for the CPU or GPU CompiledModel backends to use a '
    'LoRA adapter.';

const _gpuArtisanHead =
    'This model is a GPU_ARTISAN build (its text model is a '
    '$gpuArtisanSectionType section): it runs only on LiteRT-LM\'s GPU '
    'artisan executor, which is not in LiteRT-LM\'s open source and so not '
    'in litertlm_dart\'s own library.';

/// Why a GPU_ARTISAN bundle cannot load: Google's library is not bundled on
/// [abi], or it is not in the app at [path] ([loaderError]: what the loader
/// said), which is what a build without [gpuArtisanUserDefine] gives. When
/// the file is there ([present]) and still did not load, a library it needs
/// did not: that is said first, not the define.
String gpuArtisanLibraryMissing({
  required String abi,
  String? path,
  String? loaderError,
  bool? present,
}) {
  if (!gpuArtisanAbis.contains(abi)) {
    return '$_gpuArtisanHead Google\'s prebuilt LiteRT-LM library that runs it '
        'is bundled on ${gpuArtisanAbis.join(', ')} only, and this is $abi.';
  }
  final error = loaderError == null ? '' : ': $loaderError';
  if (present == true) {
    return 'Google\'s GPU_ARTISAN library is in the app at $path but did not '
        'load$error. A library it needs did not load: the system GPU '
        'libraries, and on Windows dxil.dll and dxcompiler.dll beside it '
        '(litertlm_dart\'s Windows archive bundles them).';
  }
  final where = path == null ? '' : ' It is not at $path$error.';
  return '$_gpuArtisanHead It runs through Google\'s prebuilt LiteRT-LM '
      '$gpuArtisanLiteRtLmVersion library, which an app bundles by setting '
      '`hooks: user_defines: litertlm_dart: $gpuArtisanUserDefine: true` in '
      'its pubspec.yaml (the workspace root pubspec for a workspace member) '
      'and building again.$where';
}

/// Why litertlm_dart's own library refused a file as a GPU_ARTISAN build:
/// LiteRT-LM read it as one, but this package could not read its header
/// (a container version it does not parse), so the load was not routed to
/// Google's library, whatever [gpuArtisanUserDefine] says.
String gpuArtisanUnreadBundle(String modelPath) =>
    'LiteRT-LM reports $modelPath as a GPU_ARTISAN build ("no available '
    'engine for backend GPU_ARTISAN"), but litertlm_dart could not read the '
    'file\'s header, so it did not know to load it through Google\'s '
    'GPU_ARTISAN library (`$gpuArtisanUserDefine: true`) and used its own, '
    'which has no GPU_ARTISAN engine. A file whose container this release '
    'reads is routed there: re-download it, or use a litertlm_dart release '
    'that reads its container version.';

/// Whether [message], a failed turn's error, is LiteRT-LM saying the context
/// window is full: a decode that filled it (`RESOURCE_EXHAUSTED`) or an input
/// that does not fit what is left (`INVALID_ARGUMENT`). Read only when the
/// library keeps no turn-end record (Google's GPU_ARTISAN library), the
/// texts measured with it on LiteRT-LM 0.20.1 (2026-12-04).
bool isLiteRtLmContextFullMessage(String message) =>
    message.contains(
      'Max number of tokens reached, the context window is '
      'full',
    ) ||
    message.contains(
      'Input token ids are too long. Exceeding the maximum '
      'number of tokens allowed',
    );

var _gpuArtisanLimitsNoted = false;

/// Says once per isolate what an engine on Google's GPU_ARTISAN library
/// cannot report, since it lacks this package's patched calls: printed, as
/// release builds are where it matters.
void noteGpuArtisanLimitsOnce({
  required bool turnEndRecord,
  required bool rewind,
  void Function(String line) out = print,
}) {
  if (_gpuArtisanLimitsNoted || (turnEndRecord && rewind)) return;
  _gpuArtisanLimitsNoted = true;
  out(
    '[litertlm_dart] Google\'s GPU_ARTISAN library keeps no turn-end record '
    'and cannot rewind a turn: how a turn ended is guessed (a reply the '
    'context window cut short reads as a natural end, and a full window is '
    'reported when the next message is refused), and a stopped turn is '
    'rebuilt from the history instead of rewound.',
  );
}
