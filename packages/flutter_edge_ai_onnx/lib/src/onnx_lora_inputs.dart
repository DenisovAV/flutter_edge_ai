// The LoRA inputs of an ORT-GenAI model that have no default value (#944;
// decided 2026-12-09: a base for LoRA adapters must carry a zero default for
// every LoRA input, and one that does not is refused at load).
//
// ONNX Runtime treats a graph input with an initializer of the same name as
// optional (the initializer is its default) and one without as required
// (`graph.cc`, `graph_inputs_excluding_initializers_`). ORT-GenAI loads a
// base whose LoRA inputs are required without a word and fails only at its
// first run without an adapter ("Missing Input: …lora_A…"), and neither API
// lists a model's inputs without creating a second session. So the decoder
// graph is read here (`onnxGraphNames`), as `readLiteRtLmMainLoraInputCount`
// reads a `.litertlm`'s LoRA inputs: statically, names only.
// src-only, not barrel-exported; native only.
import 'dart:convert';
import 'dart:io';

import 'onnx_graph_reader.dart';

/// The adapter inputs (names containing `lora_`, `dora_` or `hada_`) of the
/// decoder graph(s) named in [modelDir]'s `genai_config.json` that have no
/// initializer of the same name — the inputs a run without an adapter cannot
/// feed. Every pipeline stage is read; an `.ort` file (any case) is not. A
/// config that names no decoder file, or a file that is not there, adds
/// nothing: ORT-GenAI reports those at load.
///
/// Throws [StateError] naming the file when a graph cannot be read.
List<String> onnxLoraInputsWithoutDefault(String modelDir) {
  final missing = <String>[];
  for (final name in _decoderFiles(modelDir)) {
    // An ORT-format decoder (FlatBuffers) is left to ORT-GenAI: this reads
    // ONNX protobuf only. ONNX Runtime picks that format by the `.ort`
    // suffix alone, and loads any other name as ONNX.
    if (name.toLowerCase().endsWith('.ort')) continue;
    final path = '$modelDir/$name';
    if (!File(path).existsSync()) continue;
    final ({List<String> inputs, Set<String> initializers, int bytesRead})
    graph;
    try {
      graph = onnxGraphNames(path);
    } on FormatException catch (e) {
      throw StateError(
        'ONNX model $path: its graph could not be read to check its LoRA '
        'inputs (${e.message}). Is it a complete ONNX model file?',
      );
    }
    for (final input in graph.inputs) {
      if (_adapterInput.hasMatch(input) &&
          !graph.initializers.contains(input)) {
        missing.add(input);
      }
    }
  }
  return missing;
}

/// The inputs an adapter feeds, by name: LoRA (`lora_A`/`lora_B`), and
/// Olive's DoRA (`dora_A`/`dora_B`/`dora_M`) and LoHa (`hada_w1_a`, …).
final _adapterInput = RegExp('lora_|dora_|hada_');

/// The refusal of a model whose adapter inputs [missing] have no default
/// value, naming the first.
String loraDefaultsRefusal(String modelDir, List<String> missing) {
  final rest = missing.length - 1;
  final more = rest > 0
      ? ' (and $rest more adapter input${rest == 1 ? '' : 's'} without one)'
      : '';
  return 'The ONNX model $modelDir cannot be loaded: the adapter input '
      '${missing.first} has no default value$more. A base for adapters must '
      'carry a zero default value for every adapter input, so that it also '
      "runs without one (Olive's ExtractAdapters, behind `olive "
      'generate-adapter`, writes them for float LoRA inputs, not for DoRA '
      'magnitude or quantized scale and zero-point inputs; see the '
      'flutter_edge_ai_onnx README, LoRA adapters).';
}

/// The decoder `filename`s of [modelDir]'s `genai_config.json`: the
/// decoder's own, and each pipeline stage's.
List<String> _decoderFiles(String modelDir) {
  final Object? config;
  try {
    config = jsonDecode(File('$modelDir/genai_config.json').readAsStringSync());
  } on Object {
    return const [];
  }
  final decoder = switch (config) {
    {'model': {'decoder': final Map decoder}} => decoder,
    _ => null,
  };
  if (decoder == null) return const [];
  return [
    if (decoder['filename'] case final String name) name,
    if (decoder['pipeline'] case final List stages)
      for (final stage in stages)
        if (stage is Map)
          for (final value in stage.values)
            if (value case {'filename': final String name}) name,
  ];
}
