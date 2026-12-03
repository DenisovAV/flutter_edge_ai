import 'dart:typed_data';

const tdtDurationCount = 5;

/// Greedy TDT for the Parakeet export's multi-slot and one-slot signatures.
/// The prediction network starts with the blank ID and zero LSTM state.
/// The multi-slot signature processes the prefix from zero state each time.
/// Its final state becomes the one-slot signature's input after the last
/// prefix slot emits. Blank steps reuse logits and leave the prefix and state
/// alone. The greedy steps follow LiteRT-LM's TdtDecoder::Decode in
/// https://github.com/google-ai-edge/LiteRT-LM/blob/main/omni/speech2text/tdt_decoder.cc.
List<int> tdtGreedyDecode<State>({
  required int frameCount,
  required int blankId,
  required int prefixSlots,
  required State initialState,
  required ({Float32List logits, State state}) Function(
    Int32List tokens,
    State state,
  )
  predict,
}) {
  const maxSymbolsPerFrame = 3;
  final tokenClasses = blankId + 1;
  final rowWidth = tokenClasses + tdtDurationCount;
  final result = <int>[];
  var tokens = Int32List(prefixSlots)..[0] = blankId;
  var state = initialState;
  var slot = 0;
  var frame = 0;
  var frameStart = 0;
  var symbols = 0;
  ({Float32List logits, State state})? prediction;
  while (frame < frameCount) {
    final step = prediction ??= predict(tokens, state);
    final row = (frame * tokens.length + slot) * rowWidth;
    final token = _argmax(step.logits, row, tokenClasses);
    final duration = _argmax(step.logits, row + tokenClasses, tdtDurationCount);
    if (token == blankId) {
      frame += duration == 0 ? 1 : duration;
    } else {
      if (++symbols > maxSymbolsPerFrame) {
        // Discard this frame's burst. Keep the previously consumed context.
        result.length = frameStart;
        frame++;
      } else {
        result.add(token);
        if (tokens.length == 1) {
          state = step.state;
        } else if (++slot == tokens.length) {
          state = step.state;
          tokens = Int32List(1);
          slot = 0;
        }
        tokens[slot] = token;
        prediction = null;
        if (duration == 0) continue;
        frame += duration;
      }
    }
    frameStart = result.length;
    symbols = 0;
  }
  return result;
}

int _argmax(Float32List logits, int offset, int count) {
  var best = 0;
  for (var i = 1; i < count; i++) {
    if (logits[offset + i] > logits[offset + best]) best = i;
  }
  return best;
}
