// runStatefulGreedyDecode over a fake decoder step (#949): no native call.
import 'dart:typed_data';

import 'package:flutter_edge_ai_speech/src/litert/stt_core.dart';
import 'package:flutter_test/flutter_test.dart';

/// Logits over 8 ids whose argmax is [winner].
Float32List row(int winner) => Float32List(8)..[winner] = 1.0;

void main() {
  test('feeds the prompt one token at a time, reading only the last', () {
    final calls = <(int, int, bool)>[];
    final picks = [5, 6, 2];
    var reads = 0;
    final ids = runStatefulGreedyDecode(
      promptIds: const [1, 3, 4],
      maxTokens: 16,
      eosId: 2,
      suppression: null,
      step: (token, position, {required readLogits}) {
        calls.add((token, position, readLogits));
        return readLogits ? row(picks[reads++]) : null;
      },
    );
    expect(ids, [1, 3, 4, 5, 6, 2]);
    // Every token once, at its own position; the EOS is never fed.
    expect(calls, [
      (1, 0, false),
      (3, 1, false),
      (4, 2, true),
      (5, 3, true),
      (6, 4, true),
    ]);
  });

  test('stops at the cap, counting the prompt', () {
    var fed = 0;
    final ids = runStatefulGreedyDecode(
      promptIds: const [1, 3],
      maxTokens: 4,
      eosId: 2,
      suppression: null,
      step: (token, position, {required readLogits}) {
        fed++;
        return readLogits ? row(5) : null;
      },
    );
    expect(ids, [1, 3, 5, 5]);
    expect(fed, 3);
  });

  test('a prompt that does not fit is refused before any step', () {
    var fed = 0;
    expect(
      () => runStatefulGreedyDecode(
        promptIds: const [1, 3, 4, 5],
        maxTokens: 4,
        eosId: 2,
        suppression: null,
        step: (token, position, {required readLogits}) {
          fed++;
          return row(2);
        },
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('4-token prompt does not fit a 4-token decode'),
        ),
      ),
    );
    expect(fed, 0);
  });

  test('a step that returns no logits when asked is an error', () {
    expect(
      () => runStatefulGreedyDecode(
        promptIds: const [1],
        maxTokens: 4,
        eosId: 2,
        suppression: null,
        step: (token, position, {required readLogits}) => null,
      ),
      throwsA(isA<StateError>()),
    );
  });
}
