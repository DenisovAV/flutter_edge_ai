// How a sequence of any length reaches a graph compiled for one fixed length.
//
// LiteRT's GPU delegates compile a graph for the shapes it has at load and do
// not take dynamic tensors, so a speech graph that should run on the GPU is
// exported with a fixed length on its sequence axis. The speech cores feed it
// through [FixedLength]: the sequence is padded up to the length, or, when it
// is longer than one run allows, run in chunks with real neighbouring steps
// as context on each side whose outputs are dropped. A graph exported with a
// dynamic length takes its input as is and has no [FixedLength].
//
// One exception runs its own chunks: Qwen3's codec decode
// (qwen3_tts_core.dart) carries left context only, from the codes already
// decoded, and lays its buffer out codebook-major, neither of which this type
// models.
//
// Pure Dart (no FFI): the text frontends use it too.

import 'dart:typed_data';

/// A graph input axis of a fixed [length] (in steps), and how a sequence of a
/// different length is fed to it.
///
/// A step is one row of `width` values laid out contiguously (row-major
/// `[steps, width]`): one sample of audio (`width` 1), one token id, or one
/// latent frame (`width` 128).
final class FixedLength {
  const FixedLength(
    this.length, {
    this.context = 0,
    this.outputPerStep = 1,
    this.padValue = 0.0,
  }) : assert(length > 0),
       assert(context >= 0),
       assert(outputPerStep > 0),
       assert(length > 2 * context);

  /// Steps the graph takes on its sequence axis, [context] included.
  final int length;

  /// Steps of real neighbouring input on each side of a chunk in
  /// [runChunked]; their outputs are dropped.
  final int context;

  /// Output values a run produces per input step, read by [runChunked].
  final int outputPerStep;

  /// The value padding steps are filled with.
  final double padValue;

  /// Steps of new input each [runChunked] run reports.
  int get chunk {
    _validate();
    return length - 2 * context;
  }

  /// Throws [StateError] unless [length] > 0, [context] >= 0,
  /// [outputPerStep] > 0 and a chunk keeps at least one step: the asserts
  /// check a const instance at compile time, this one in release builds too.
  void _validate() {
    if (length <= 0 ||
        context < 0 ||
        outputPerStep <= 0 ||
        length - 2 * context <= 0) {
      throw StateError(
        'FixedLength($length, context: $context, outputPerStep: '
        '$outputPerStep) is not a usable fixed length',
      );
    }
  }

  /// [data] (`[steps, width]` row-major) padded with [padValue] to [length]
  /// steps. A longer sequence throws, unless [trim] keeps its first [length]
  /// steps. When [data] already has [length] steps it is returned itself, not
  /// a copy: a caller that writes into the result writes into [data].
  Float32List pad(Float32List data, {int width = 1, bool trim = false}) {
    _validate();
    final steps = _steps(data.length, width);
    if (steps == length) return data;
    if (steps > length && !trim) {
      throw ArgumentError.value(
        steps,
        'steps',
        'longer than the graph\'s fixed length $length',
      );
    }
    final out = Float32List(length * width);
    final kept = steps < length ? steps : length;
    out.setRange(0, kept * width, data);
    if (padValue != 0) out.fillRange(kept * width, out.length, padValue);
    return out;
  }

  /// Integer [data] (`[steps, width]` row-major) padded with [padValue]
  /// (which must be a whole number) to [length] steps; a longer sequence
  /// throws.
  Int32List padInts(List<int> data, {int width = 1}) {
    _validate();
    final fill = padValue.toInt();
    if (fill != padValue) {
      throw StateError('padValue $padValue is not a whole number');
    }
    final steps = _steps(data.length, width);
    if (steps > length) {
      throw ArgumentError.value(
        steps,
        'steps',
        'longer than the graph\'s fixed length $length',
      );
    }
    final out = Int32List(length * width)..setRange(0, data.length, data);
    if (fill != 0) out.fillRange(data.length, out.length, fill);
    return out;
  }

  /// The `[length]` mask of a sequence of [validSteps] steps: 1.0 for each
  /// step of input, 0.0 for each step of padding.
  Float32List mask(int validSteps) {
    _validate();
    if (validSteps < 0 || validSteps > length) {
      throw ArgumentError.value(
        validSteps,
        'validSteps',
        'must be within 0..$length',
      );
    }
    return Float32List(length)..fillRange(0, validSteps, 1.0);
  }

  /// Runs a graph over [data] (`[steps, width]` row-major) of any number of
  /// steps, [chunk] steps at a time.
  ///
  /// Each run gets [length] steps: [context] steps before the chunk, the
  /// chunk, [context] steps after it, taken from [data] where it has them and
  /// filled with [padValue] (mask 0.0) where it does not. [run] returns the
  /// graph's output for those steps, [outputPerStep] values per step; the
  /// outputs of the chunk's own steps are kept, in order, and the context's
  /// dropped. The result has `steps * outputPerStep` values.
  Float32List runChunked(
    Float32List data, {
    required int width,
    required Float32List Function(Float32List input, Float32List mask) run,
  }) {
    final steps = _steps(data.length, width);
    final step = chunk;
    final out = Float32List(steps * outputPerStep);
    for (var start = 0; start < steps; start += step) {
      final input = Float32List(length * width);
      if (padValue != 0) input.fillRange(0, input.length, padValue);
      final mask = Float32List(length);
      for (var s = 0; s < length; s++) {
        final source = start - context + s;
        if (source < 0 || source >= steps) continue;
        input.setRange(s * width, (s + 1) * width, data, source * width);
        mask[s] = 1.0;
      }
      final result = run(input, mask);
      if (result.length != length * outputPerStep) {
        throw StateError(
          'a fixed-length run returned ${result.length} values, expected '
          '${length * outputPerStep} ($length steps x $outputPerStep)',
        );
      }
      final kept = steps - start < step ? steps - start : step;
      out.setRange(
        start * outputPerStep,
        (start + kept) * outputPerStep,
        result,
        context * outputPerStep,
      );
    }
    return out;
  }

  static int _steps(int values, int width) {
    if (width <= 0 || values % width != 0) {
      throw ArgumentError.value(
        values,
        'data.length',
        'is not a whole number of rows of width $width',
      );
    }
    return values ~/ width;
  }
}
