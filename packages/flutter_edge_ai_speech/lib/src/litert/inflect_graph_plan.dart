// Which graphs an Inflect-Nano-v2 load compiles, decided before any native
// call, and the rules a fixed-length run is held to (the length of a part,
// the encoder output it accepts), in pure Dart so a VM test can hold them.
//
// The bundle's first pair (inflect_text_encoder_fp16 / inflect_decoder_fp16)
// takes any length; a LiteRT GPU delegate refuses graphs with dynamic shapes
// (#923), so the CPU runs that pair and the GPU runs the static set
// (InflectProfile.staticTextEncoderFiles / staticDecoderFile). An install
// made before the static set existed has only the first pair: it keeps
// running on the CPU, and a GPU request for it is refused, naming the files.

import 'dart:math' as math;

import '../model/tts_model_profile.dart';
import 'fixed_length.dart';

/// The graphs one Inflect load compiles: [InflectCpuGraphs] or
/// [InflectGpuGraphs].
sealed class InflectGraphPlan {
  const InflectGraphPlan();

  /// The decoder file.
  String get decoder;
}

/// The pair that takes any length, on the CPU (or the NPU a caller asked
/// for, as before #923).
final class InflectCpuGraphs extends InflectGraphPlan {
  const InflectCpuGraphs({required this.encoder, required this.decoder});

  /// The text encoder file.
  final String encoder;

  @override
  final String decoder;
}

/// The fixed-length set, on the GPU with the fp32 GPU options; the neural
/// G2P on the CPU.
final class InflectGpuGraphs extends InflectGraphPlan {
  /// Throws [ArgumentError] when [encoders] is empty or has a token count
  /// that is not positive.
  InflectGpuGraphs({
    required Map<int, String> encoders,
    required this.decoder,
    required this.decoderLength,
  }) : encoders = Map.unmodifiable(encoders),
       maxTokenIds = _maxTokenIds(encoders);

  static int _maxTokenIds(Map<int, String> encoders) {
    if (encoders.isEmpty) {
      throw ArgumentError.value(
        encoders,
        'encoders',
        'a GPU Inflect plan needs at least one text encoder',
      );
    }
    if (encoders.keys.any((k) => k <= 0)) {
      throw ArgumentError.value(
        encoders.keys.toList(),
        'encoders',
        'token counts must be positive',
      );
    }
    return encoders.keys.reduce((a, b) => a > b ? a : b);
  }

  /// The text encoder files by the token count each takes (unmodifiable).
  final Map<int, String> encoders;

  @override
  final String decoder;

  /// The decoder's fixed length.
  final FixedLength decoderLength;

  /// The most token ids one encoder run takes.
  final int maxTokenIds;
}

/// The graphs an Inflect load compiles for [gpu] with the bundle files
/// [staged] (the `artifactPaths` keys). The CPU plan does not check [staged]:
/// a missing file fails at its load, named.
///
/// Throws [UnsupportedError] for [gpu] when the bundle lacks any file of the
/// fixed-length set: [inflectGpuNeedsStaticFiles].
InflectGraphPlan planInflectGraphs(
  InflectProfile profile,
  Set<String> staged, {
  required bool gpu,
}) {
  if (!gpu) {
    return InflectCpuGraphs(
      encoder: profile.textEncoderFile,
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
  return InflectGpuGraphs(
    encoders: profile.staticTextEncoderFiles,
    decoder: profile.staticDecoderFile,
    decoderLength: profile.staticDecoderLength,
  );
}

/// The refusal of a GPU load whose bundle lacks the fixed-length files
/// [missing].
String inflectGpuNeedsStaticFiles(List<String> missing) =>
    'Inflect-Nano-v2 runs on the GPU only from its fixed-length graphs, and '
    'this install does not have ${missing.join(', ')}: the GPU delegate '
    'refuses the graphs that take any length (#923). Install the bundle '
    'again with installTts().fromCatalog(LiteRtSpeechModels.inflectNanoV2.'
    'bundle), which has them, or use PreferredBackend.cpu.';

/// The smallest of [lengths] that holds [tokens] token ids. Throws
/// [ArgumentError] when none does.
int inflectEncoderLength(Iterable<int> lengths, int tokens) {
  final fitting = [
    for (final l in lengths)
      if (l >= tokens) l,
  ]..sort();
  if (fitting.isEmpty) {
    throw ArgumentError.value(
      tokens,
      'tokens',
      'more token ids than the GPU text encoder takes '
          '(${lengths.isEmpty ? 0 : lengths.reduce((a, b) => a > b ? a : b)})',
    );
  }
  return fitting.first;
}

/// [clause]'s token ids ([encode]) in parts of at most [limit] ids: the whole
/// clause when it fits (or [limit] is null), else the clause split at the
/// word boundary nearest its middle, each half again until it fits. Throws
/// [ArgumentError] for a single word longer than [limit].
///
/// The GPU text encoder takes at most 512 ids, while a clause (split only at
/// punctuation) may be longer; the CPU's takes any number. Each part is
/// normalized on its own, so a number and its unit split apart read apart.
List<List<int>> inflectEncodeWithin(
  String clause,
  List<int> Function(String text) encode, {
  required int? limit,
}) {
  final ids = encode(clause);
  if (limit == null || ids.length <= limit) return [ids];
  final words = clause.trim().split(RegExp(r'\s+'));
  if (words.length < 2) {
    throw ArgumentError.value(
      ids.length,
      'clause',
      'one word of ${ids.length} token ids, more than the GPU text encoder '
          'takes ($limit); use PreferredBackend.cpu',
    );
  }
  final half = words.length ~/ 2;
  return [
    ...inflectEncodeWithin(words.take(half).join(' '), encode, limit: limit),
    ...inflectEncodeWithin(words.skip(half).join(' '), encode, limit: limit),
  ];
}

/// The largest noise scale `exp(logs_p)` and the largest mean `|m_p|` whose
/// sum `z_p = m_p + noise * exp(logs_p) * 0.667` stays finite in float32 (max
/// 3.4e38) for any noise draw of `InflectTtsCore.synthesize` (below 8.6),
/// with a margin.
const double _maxInflectNoiseScale = 1e36;
const double _maxInflectMean = 1e37;

/// Throws [StateError] naming [graph] and [backend] when the fixed-length
/// encoder's log-durations [logw], log-scales [logsP] or means [mP] are not
/// usable: a phoneme of more than [maxFramesPerPhoneme] frames or of none
/// (its exp() underflows), a part of more than [maxTotalFrames] frames, or a
/// scale or mean that would make `z_p` overflow float32. On the CPU's pair
/// `InflectTtsCore.synthesize` clamps, drops and cuts such output, as before;
/// on the fixed-length set (the GPU's) it comes from the accelerator, and
/// audio built from it would hide that.
void checkInflectEncoderOutput(
  List<double> logw,
  List<double> logsP,
  List<double> mP, {
  required String graph,
  required String backend,
  required int maxFramesPerPhoneme,
  required int maxTotalFrames,
}) {
  Never refuse(String what) => throw StateError(
    '$graph returned $what on the $backend, so its output is not usable; '
    'use PreferredBackend.cpu',
  );
  var total = 0;
  for (var i = 0; i < logw.length; i++) {
    final frames = math.exp(logw[i]);
    // NaN fails the comparison too.
    if (!(frames <= maxFramesPerPhoneme)) {
      refuse(
        'log-duration ${logw[i]} at $i (more than $maxFramesPerPhoneme '
        'frames)',
      );
    }
    if (frames == 0) refuse('log-duration ${logw[i]} at $i (no frame)');
    total += frames.ceil();
    if (total > maxTotalFrames) {
      refuse('durations of more than $maxTotalFrames frames in one part');
    }
  }
  for (var i = 0; i < logsP.length; i++) {
    if (!(math.exp(logsP[i]) <= _maxInflectNoiseScale)) {
      refuse('log-scale ${logsP[i]} at $i (z_p would overflow float32)');
    }
  }
  for (var i = 0; i < mP.length; i++) {
    if (!(mP[i].abs() <= _maxInflectMean)) {
      refuse('mean ${mP[i]} at $i (z_p would overflow float32)');
    }
  }
}
