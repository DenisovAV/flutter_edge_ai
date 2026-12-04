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

/// Why a GPU_ARTISAN bundle cannot load: Google's library is not bundled on
/// [abi], or it did not load from [path] ([loaderError]: what the loader
/// said), which in an app is what a build without [gpuArtisanUserDefine]
/// gives.
String gpuArtisanLibraryMissing({
  required String abi,
  String? path,
  String? loaderError,
}) {
  const head =
      'This model is a GPU_ARTISAN build (its text model is a '
      '$gpuArtisanSectionType section): it runs only on LiteRT-LM\'s GPU '
      'artisan executor, which is not in LiteRT-LM\'s open source and so not '
      'in litertlm_dart\'s own library.';
  if (!gpuArtisanAbis.contains(abi)) {
    return '$head Google\'s prebuilt LiteRT-LM library that runs it is '
        'bundled on ${gpuArtisanAbis.join(', ')} only, and this is $abi.';
  }
  final where = path == null
      ? ''
      : ' It could not be loaded from $path'
            '${loaderError == null ? '' : ': $loaderError'}.';
  return '$head It runs through Google\'s prebuilt LiteRT-LM '
      '$gpuArtisanLiteRtLmVersion library, which an app bundles by setting '
      '`hooks: user_defines: litertlm_dart: $gpuArtisanUserDefine: true` in '
      'its pubspec.yaml (the workspace root pubspec for a workspace member) '
      'and building again.$where';
}
