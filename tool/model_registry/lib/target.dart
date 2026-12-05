/// A variant's build target, `target:` in a model's YAML:
///
/// - `generic` (the default; may be omitted): a build for the CPU and the GPU
///   through litertlm_dart's own library;
/// - `{gpu: {runtime: artisan}}`: a build whose text model only LiteRT-LM's
///   GPU artisan executor runs (Google's prebuilt library, the GPU only);
///   `runtime` names the GPU runtime, `artisan` the only one so far;
/// - `{npu: {vendor, soc}}`: a build compiled for one NPU.
///
/// The loader turns it into the keys the rest of the tool reads: `npu` (the
/// `{vendor, soc}` map) and `gpu_artisan` (`true`). A model YAML that writes
/// either key itself is refused, so the YAML has one way to say it.
library;

/// The GPU runtimes a `target: {gpu: {runtime}}` may name.
const gpuRuntimes = {'artisan'};

/// The `target:` value of a generic build.
const targetGeneric = 'generic';

/// Moves [variant]'s `target` into the internal keys, reporting each problem
/// to [error] as (path below [where], message). Leaves no `target` key.
void normalizeTarget(
  Map<String, Object?> variant,
  String where,
  void Function(String path, String message) error,
) {
  for (final internal in ['npu', 'gpu_artisan']) {
    if (variant.containsKey(internal)) {
      error(
        '$where.$internal',
        'not a variant key; write `target: ${internal == 'npu' ? '{npu: {vendor, soc}}' : '{gpu: {runtime: artisan}}'}`',
      );
      variant.remove(internal);
    }
  }
  if (!variant.containsKey('target')) return;
  final target = variant.remove('target');
  switch (target) {
    case targetGeneric:
      return;
    case {'gpu': final Map gpu} when target.length == 1:
      final runtime = gpu['runtime'];
      if (gpu.length != 1 || !gpuRuntimes.contains(runtime)) {
        error(
          '$where.target.gpu',
          'needs exactly `runtime`, one of ${gpuRuntimes.join(', ')}; '
              'got $gpu',
        );
        return;
      }
      variant['gpu_artisan'] = true;
    case {'npu': final Map npu} when target.length == 1:
      variant['npu'] = {for (final e in npu.entries) '${e.key}': e.value};
    default:
      error(
        '$where.target',
        '"$targetGeneric", {gpu: {runtime: artisan}} or {npu: {vendor, soc}}, '
            'not $target',
      );
  }
}

/// The `target` value [variant] (already normalized) was written with, as
/// models.json carries it.
Object targetOf(Map<String, Object?> variant) {
  if (variant['gpu_artisan'] == true) {
    return {
      'gpu': {'runtime': 'artisan'},
    };
  }
  if (variant['npu'] case final Map npu) return {'npu': npu};
  return targetGeneric;
}

/// The `litertlm_dart` user_define an app must set to run [variant], or null
/// for a target that needs none (generic, the Intel NPU: its stack ships in
/// the Windows archive).
String? userDefineOf(Map<String, Object?> variant) {
  if (variant['gpu_artisan'] == true) return 'gpu_artisan';
  final npu = variant['npu'];
  if (npu is! Map) return null;
  return switch (npu['vendor']) {
    'qualcomm' => 'qualcomm_npu',
    'google-tensor' => 'google_tensor_npu',
    'mediatek' => 'mediatek_npu',
    _ => null,
  };
}

/// The line the site prints for a variant that needs [define]; with [code]
/// the define is in backticks (markdown), without it plain (a Dart comment).
String needsUserDefine(String define, {bool code = true}) {
  final tick = code ? '`' : '';
  return 'Needs ${tick}hooks: user_defines: litertlm_dart: $define: true$tick';
}

/// The text model section only GPU_ARTISAN runs.
const gpuArtisanSection = 'tf_lite_artisan_text_decoder';
