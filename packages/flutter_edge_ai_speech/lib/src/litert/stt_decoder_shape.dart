// Which of the two seq2seq decoder shapes a speech model's `decode`
// signature has, read from the model itself at load (#949).
//
// Pure: [SttCore.load] reads the signature's input names and the input and
// output shapes through the LiteRT C API and hands them in; tests pass fake
// signatures. No native call is made here.

import 'dart:typed_data';

/// The `decode` signature's shape, read at load.
sealed class SttDecoderShape {
  const SttDecoderShape();
}

/// Ids `[1, N]` and a mask `[1, 1, N, N]` in, logits for every position out:
/// the whole prefix is recomputed each step. The files this package decoded
/// before #949 all have it (the loop feeds exactly these three inputs).
final class SttStatelessDecoder extends SttDecoderShape {
  const SttStatelessDecoder();

  @override
  String toString() => 'stateless';
}

/// One token `[1, 1]`, a step `[1]` and the KV cache in; the logits of that
/// token, the next step and the updated KV cache out: each step processes the
/// new token only. litert-torch exports Whisper this way.
///
/// Every index is the tensor's position in the C API's input or output list,
/// which [classifySttDecoder] maps from the argument numbers. Built only by
/// [classifySttDecoder], so the index lists are permutations of the counts.
final class SttStatefulDecoder extends SttDecoderShape {
  SttStatefulDecoder._({
    required this.inputCount,
    required this.hiddenInput,
    required this.tokenInput,
    required this.stepInput,
    required List<int> kvInputs,
    required this.outputCount,
    required this.logitsOutput,
    required this.stepOutput,
    required List<int> kvOutputs,
    required List<List<int>> kvShapes,
    required List<int> hiddenShape,
    required this.vocabSize,
    required this.cacheLength,
  }) : kvInputs = List.unmodifiable(kvInputs),
       kvOutputs = List.unmodifiable(kvOutputs),
       hiddenShape = List.unmodifiable(hiddenShape),
       kvShapes = List.unmodifiable([
         for (final s in kvShapes) List<int>.unmodifiable(s),
       ]);

  final int inputCount;

  /// `args_0`: the encoder hidden state, of [hiddenShape].
  final int hiddenInput;

  /// `[1, frames, dim]`: the encoder output must have it.
  final List<int> hiddenShape;

  /// `args_1`: the token being fed, `[1, 1]`.
  final int tokenInput;

  /// `args_2`: its position, `[1]`.
  final int stepInput;

  /// `args_3`, `args_4`, …: the KV cache, in argument order (layer 0 K,
  /// layer 0 V, layer 1 K, …).
  final List<int> kvInputs;

  final int outputCount;

  /// `output_0`: the logits of the fed token, `[1, 1, vocab]`.
  final int logitsOutput;

  /// `output_1`: the next step, `[1]`.
  final int stepOutput;

  /// `output_2`, `output_3`, …: the updated KV cache, in the order of
  /// [kvInputs]: `output_{k}` becomes `args_{k + 1}` at the next step.
  final List<int> kvOutputs;

  /// Each KV tensor's shape `[1, heads, cacheLength, headDim]`, in the order
  /// of [kvInputs].
  final List<List<int>> kvShapes;

  final int vocabSize;

  /// Positions the KV cache holds: the prompt and the generated tokens must
  /// fit in it.
  final int cacheLength;

  @override
  String toString() =>
      'stateful (${kvShapes.length} KV tensors, cache $cacheLength)';
}

/// The decoder shape of a `decode` signature whose inputs are [inputNames]
/// (in C API order), with [inputShape] giving input `i`'s shape and
/// [outputShapes] the first `count` output shapes (in C API order).
///
/// Three inputs are the stateless shape, as every file before #949 was; it is
/// not checked further, so those files load exactly as before. Otherwise the
/// signature must be the stateful one, checked tensor by tensor; anything
/// else is a [StateError] naming the inputs, before any audio is decoded.
/// [path] names the file in the error.
///
/// Element types cannot be read through the bound API: the token and step
/// are taken to be int32 and the rest float32, as litert-torch writes them.
/// The KV outputs' names cannot be read either: they are taken to be listed
/// by number like the inputs, and the decode loop checks at its second step
/// that each one is its input's cache ([kvSlotKept]). An export with
/// `stateful_after > 1` has a stateless `decode` (and a stateful `decode_1`
/// this package does not use).
SttDecoderShape classifySttDecoder({
  required String path,
  required List<String> inputNames,
  required List<int> Function(int index) inputShape,
  required List<List<int>> Function(int count) outputShapes,
}) {
  final n = inputNames.length;
  if (n == 3) return const SttStatelessDecoder();

  Never refuse(String why) => throw StateError(
    'STT model "$path": its decode signature (inputs ${inputNames.join(', ')}) '
    'is neither the stateless shape (ids and a mask) nor the stateful one '
    '(a token, a step and the KV cache): $why',
  );

  if (n < 5 || (n - 3).isOdd) {
    refuse(
      'a stateful decode has the hidden state, a token, a step and an even '
      'number of KV tensors, not $n inputs',
    );
  }
  final expected = [for (var k = 0; k < n; k++) 'args_$k'];
  if (!_sameSet(inputNames, expected)) {
    refuse('the inputs are not named args_0 to args_${n - 1}');
  }
  // LiteRT's C API lists litert-torch's export by argument number; the
  // outputs, whose names the bound API cannot read, are taken to follow it.
  if (!_listEquals(inputNames, expected)) {
    refuse(
      'the inputs are not listed in argument order, args_0 to args_${n - 1}',
    );
  }
  List<int> shapeOf(int k) {
    try {
      return inputShape(k);
    } on Object catch (e) {
      refuse('args_$k\'s shape could not be read: $e');
    }
  }

  final hidden = shapeOf(0);
  if (hidden.length != 3 || hidden[0] != 1) {
    refuse('args_0 is $hidden, not an encoder state [1, frames, dim]');
  }
  final token = shapeOf(1);
  if (!_listEquals(token, const [1, 1])) {
    refuse('args_1 is $token, not one token [1, 1]');
  }
  final step = shapeOf(2);
  if (!_listEquals(step, const [1])) {
    refuse('args_2 is $step, not a step [1]');
  }
  final kvShapes = [for (var k = 3; k < n; k++) shapeOf(k)];
  for (final (i, shape) in kvShapes.indexed) {
    if (shape.length != 4 || shape[0] != 1 || shape.any((d) => d < 1)) {
      refuse('args_${i + 3} is $shape, not a KV tensor [1, heads, cache, dim]');
    }
  }
  final cacheLength = kvShapes.first[2];
  if (kvShapes.any((s) => s[2] != cacheLength)) {
    refuse('the KV tensors do not share one cache length');
  }

  final m = n - 1;
  final List<List<int>> outputs;
  try {
    outputs = outputShapes(m);
  } on Object catch (e) {
    refuse('its $m outputs (logits, step, KV) could not be read: $e');
  }
  final logits = outputs[0];
  if (logits.length != 3 || logits[0] != 1 || logits[1] != 1) {
    refuse('output_0 is $logits, not the logits of one token [1, 1, vocab]');
  }
  final nextStep = outputs[1];
  if (!_listEquals(nextStep, const [1])) {
    refuse('output_1 is $nextStep, not the next step [1]');
  }
  for (var j = 2; j < m; j++) {
    final out = outputs[j];
    if (!_listEquals(out, kvShapes[j - 2])) {
      refuse('output_$j is $out, not args_${j + 1}\'s ${kvShapes[j - 2]}');
    }
  }

  return SttStatefulDecoder._(
    inputCount: n,
    hiddenInput: 0,
    tokenInput: 1,
    stepInput: 2,
    kvInputs: [for (var k = 3; k < n; k++) k],
    outputCount: m,
    logitsOutput: 0,
    stepOutput: 1,
    kvOutputs: [for (var j = 2; j < m; j++) j],
    kvShapes: kvShapes,
    hiddenShape: hidden,
    vocabSize: logits[2],
    cacheLength: cacheLength,
  );
}

bool _listEquals(List<Object> a, List<Object> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Whether a KV [output] keeps [input]'s values at cache position [slot] in
/// every head: both are `[1, heads, cache, headDim]` ([shape]). A stateful
/// step writes only its own position, so an output that differs at an
/// earlier one is another tensor's cache: the outputs are not in the inputs'
/// order. Exact: the step copies the other positions unchanged.
bool kvSlotKept(
  Float32List input,
  Float32List output,
  List<int> shape,
  int slot,
) {
  final heads = shape[1];
  final cache = shape[2];
  final dim = shape[3];
  for (var h = 0; h < heads; h++) {
    final base = (h * cache + slot) * dim;
    for (var d = 0; d < dim; d++) {
      if (input[base + d] != output[base + d]) return false;
    }
  }
  return true;
}

bool _sameSet(List<String> a, List<String> b) =>
    a.length == b.length &&
    a.toSet().containsAll(b) &&
    a.toSet().length == a.length;
