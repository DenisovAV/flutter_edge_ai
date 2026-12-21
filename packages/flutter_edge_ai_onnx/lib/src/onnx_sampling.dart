import 'package:flutter_edge_ai/engine.dart';

/// [sampling] with a top-k added when it asks for sampling without one
/// ([SamplingParams.needsSamplingTopK]) and the model's `genai_config.json`
/// holds `top_k` at 1, as ORT-GenAI's model builder writes it
/// (microsoft/Phi-3-mini-4k-instruct-onnx ships `"top_k": 1`). ORT-GenAI
/// decodes greedily while top_k is 1, so the temperature would do nothing.
/// The top-k added is the one [SamplingParams.resolve] picks.
SamplingParams withSamplingTopK(
  SamplingParams sampling, {
  required ModelType modelType,
  int? configTopK,
}) {
  if (!sampling.needsSamplingTopK || configTopK == null || configTopK > 1) {
    return sampling;
  }
  return SamplingParams(
    temperature: sampling.temperature,
    topK: SamplingParams.resolve(sampling, modelType: modelType).topK,
    topP: sampling.topP,
    randomSeed: sampling.randomSeed,
  );
}

/// The generation search options for the sampling and the repetition penalty
/// the caller set, named as ORT-GenAI and Transformers.js name them.
///
/// Empty when the caller set nothing, so the model's own `genai_config.json`
/// (or `generation_config.json` on web) decides. A set temperature, top-k or
/// top-p also switches sampling on, since both runtimes ignore them while
/// `do_sample` is false, which is the ORT-GenAI default. `temperature: 0` and
/// `topK: 1` mean greedy decoding: ORT-GenAI divides by the temperature when
/// it samples, so 0 is never sent. The penalty applies to greedy decoding too.
Map<String, Object> onnxSearchOptions(
  SamplingParams sampling, {
  double? repetitionPenalty,
}) {
  final samples =
      sampling.temperature != null ||
      sampling.topK != null ||
      sampling.topP != null;
  final greedy = sampling.isGreedy;
  return {
    if (samples) 'do_sample': !greedy,
    if (samples && !greedy) ...{
      'temperature': ?sampling.temperature,
      'top_k': ?sampling.topK,
      'top_p': ?sampling.topP,
    },
    'random_seed': ?sampling.randomSeed,
    'repetition_penalty': ?repetitionPenalty,
  };
}

/// Hands each of [searchOptions] to the ORT-GenAI setter for its type: a bool
/// to `OgaGeneratorParamsSetSearchBool` ([setBool]), a number, as a double, to
/// `OgaGeneratorParamsSetSearchNumber` ([setNumber]). Throws an
/// [ArgumentError] for any other value.
void applySearchOptions(
  Map<String, Object> searchOptions, {
  required void Function(String name, bool value) setBool,
  required void Function(String name, double value) setNumber,
}) {
  for (final MapEntry(:key, :value) in searchOptions.entries) {
    switch (value) {
      case final bool b:
        setBool(key, b);
      case final num n:
        setNumber(key, n.toDouble());
      default:
        throw ArgumentError.value(value, key, 'not a bool or a number');
    }
  }
}
