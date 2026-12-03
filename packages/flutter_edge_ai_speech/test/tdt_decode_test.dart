import 'dart:typed_data';

import 'package:flutter_edge_ai_speech/src/litert/tdt_decode.dart';
import 'package:flutter_test/flutter_test.dart';

const _blank = 4;
const _width = _blank + 1 + 5;

Float32List _logits(
  int frames,
  int slots,
  List<({int frame, int slot, int token, int duration})> picks,
) {
  final logits = Float32List(frames * slots * _width);
  for (var row = 0; row < frames * slots; row++) {
    logits[row * _width + _blank] = 1;
  }
  for (final pick in picks) {
    final row = (pick.frame * slots + pick.slot) * _width;
    logits[row + pick.token] = 2;
    logits[row + _blank + 1 + pick.duration] = 3;
  }
  return logits;
}

void main() {
  test('blank reuses logits and only emissions advance prediction state', () {
    const frames = 10;
    var calls = 0;
    final tokens = tdtGreedyDecode(
      frameCount: frames,
      blankId: _blank,
      prefixSlots: 4,
      initialState: 0,
      predict: (prefix, state) {
        final (
          expectedPrefix,
          expectedState,
          frame,
          slot,
          token,
          duration,
        ) = switch (calls++) {
          0 => ([_blank, 0, 0, 0], 0, 1, 0, 0, 0),
          1 => ([_blank, 0, 0, 0], 0, 1, 1, 1, 2),
          2 => ([_blank, 0, 1, 0], 0, 3, 2, 2, 1),
          3 => ([_blank, 0, 1, 2], 0, 4, 3, 3, 1),
          4 => ([3], 4, 7, 0, 3, 1),
          5 => ([3], 5, 8, 0, _blank, 2),
          _ => throw StateError('Unexpected prediction'),
        };
        expect(prefix, expectedPrefix);
        expect(state, expectedState);
        return (
          logits: _logits(frames, prefix.length, [
            (frame: frame, slot: slot, token: token, duration: duration),
          ]),
          state: calls,
        );
      },
    );
    expect(tokens, [0, 1, 2, 3, 3]);
    expect(calls, 6);
  });

  test('rolls back a burst and advances with the previous prediction', () {
    var calls = 0;
    final tokens = tdtGreedyDecode(
      frameCount: 3,
      blankId: _blank,
      prefixSlots: 4,
      initialState: 0,
      predict: (prefix, state) {
        final slot = calls++;
        return (
          logits: _logits(3, prefix.length, [
            (frame: 0, slot: slot, token: 1, duration: 0),
            if (slot == 3) (frame: 1, slot: slot, token: 2, duration: 2),
          ]),
          state: calls,
        );
      },
    );
    expect(tokens, [2]);
    expect(calls, 4);
  });
}
