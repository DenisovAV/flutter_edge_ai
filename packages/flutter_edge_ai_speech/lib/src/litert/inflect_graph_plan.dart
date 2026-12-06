// Which graphs an Inflect-Nano-v2 load compiles, decided before any native
// call so a VM test can hold the rules.
//
// The bundle's first pair (inflect_text_encoder_fp16 / inflect_decoder_fp16)
// takes any length; a LiteRT GPU delegate refuses graphs with dynamic shapes
// (#923), so the CPU runs that pair and the GPU runs the static set
// (InflectProfile.staticTextEncoderFiles / staticDecoderFile). An install
// made before the static set existed has only the first pair: it keeps
// running on the CPU, and a GPU request for it is refused, naming the files.

import '../model/tts_model_profile.dart';
import 'fixed_length.dart';

/// The graphs one Inflect load compiles.
final class InflectGraphPlan {
  const InflectGraphPlan._({
    required this.gpu,
    this.dynamicEncoder,
    this.staticEncoders = const {},
    required this.decoder,
    this.decoderLength,
  });

  /// Whether the graphs run on the GPU: the static set, compiled with the
  /// fp32 GPU options, and the neural G2P on the CPU.
  final bool gpu;

  /// The encoder that takes any token count (CPU); null on the GPU.
  final String? dynamicEncoder;

  /// The fixed-length encoders by their token length (GPU); empty on the CPU.
  final Map<int, String> staticEncoders;

  /// The decoder file.
  final String decoder;

  /// The decoder's fixed length (GPU), or null for the decoder that takes any
  /// number of frames (CPU).
  final FixedLength? decoderLength;
}

/// The graphs an Inflect load compiles for [gpu] with the bundle files
/// [staged] (the `artifactPaths` keys).
///
/// Throws [UnsupportedError] for [gpu] when the bundle lacks any file of the
/// static set: [inflectGpuNeedsStaticFiles].
InflectGraphPlan planInflectGraphs(
  InflectProfile profile,
  Set<String> staged, {
  required bool gpu,
}) {
  if (!gpu) {
    return InflectGraphPlan._(
      gpu: false,
      dynamicEncoder: profile.textEncoderFile,
      decoder: profile.decoderFile,
    );
  }
  final missing = [
    for (final file in [
      ...profile.staticTextEncoderFiles.values,
      profile.staticDecoderFile,
    ])
      if (!staged.contains(file)) file,
  ];
  if (missing.isNotEmpty) {
    throw UnsupportedError(inflectGpuNeedsStaticFiles(missing));
  }
  return InflectGraphPlan._(
    gpu: true,
    staticEncoders: profile.staticTextEncoderFiles,
    decoder: profile.staticDecoderFile,
    decoderLength: profile.staticDecoderLength,
  );
}

/// The refusal of a GPU load whose bundle lacks the static files [missing].
String inflectGpuNeedsStaticFiles(List<String> missing) =>
    'Inflect-Nano-v2 runs on the GPU only from its fixed-length graphs, and '
    'this install does not have ${missing.join(', ')}: the GPU delegate '
    'refuses the graphs that take any length (#923). Install the bundle '
    'again to get them, or use PreferredBackend.cpu.';

/// The smallest of [lengths] that holds [tokens] token ids. Throws
/// [ArgumentError] when none does: a clause longer than the largest
/// fixed-length encoder.
int inflectEncoderLength(Iterable<int> lengths, int tokens) {
  final fitting = [
    for (final l in lengths)
      if (l >= tokens) l,
  ]..sort();
  if (fitting.isEmpty) {
    final largest = lengths.reduce((a, b) => a > b ? a : b);
    throw ArgumentError.value(
      tokens,
      'tokens',
      'a clause of $tokens phoneme ids is longer than the GPU text encoder '
          'takes ($largest); split the text into shorter clauses, or use '
          'PreferredBackend.cpu',
    );
  }
  return fitting.first;
}
