import 'package:flutter_test/flutter_test.dart';

import '../integration_test/hexagon_smoke_checks.dart';

void main() {
  const htp = [
    'load_tensors:   CPU_Mapped model buffer size =    83.50 MiB',
    'load_tensors:         HTP0 model buffer size =   301.25 MiB',
  ];

  test('a load on HTP0 with only the token embedding on the CPU passes', () {
    final placement = HexagonPlacement.read(htp);
    expect(placement.buffers, {'CPU_Mapped': 83.5, 'HTP0': 301.25});
    expect(placementProblems(placement, 83.5), isEmpty);
  });

  test('a tensor moved off HTP0 fails', () {
    final placement = HexagonPlacement.read([
      ...htp,
      'llama_model_load: tensor blk.0.attn_q.weight (q4_K) of type q4_K '
          'cannot be used with preferred buffer type HTP0, using CPU instead',
    ]);
    expect(placementProblems(placement, 83.5), hasLength(1));
  });

  test('the token embedding leaving HTP0-HOST (debug level) is not a move', () {
    final placement = HexagonPlacement.read([
      ...htp,
      "done_getting_tensors: tensor 'token_embd.weight' (q6_K) (and 0 others) "
          'cannot be used with preferred buffer type HTP0-HOST, using CPU instead',
    ]);
    expect(placement.moved, isEmpty);
    expect(placementProblems(placement, 83.5), isEmpty);
  });

  test('a CPU model buffer beyond the token embedding fails', () {
    expect(placementProblems(HexagonPlacement.read(htp), 40), hasLength(1));
  });

  test('a load with no HTP buffer fails', () {
    final placement = HexagonPlacement.read([htp.first]);
    expect(placementProblems(placement, 83.5), hasLength(1));
  });

  test('profile-op lines count only with cycles above zero', () {
    expect(
      profiledDspOps([
        'ggml-hex: HTP0 profile-op MUL_MAT: q4_K x f32 -> f32|usec 41 cycles 32718 start 0 mhz 798.0',
        'ggml-hex: HTP0 profile-op ADD: f32 x f32 -> f32|usec 0 cycles 0 start 0 mhz 798.0',
        'ggml-hex: HTP0 profile-op OPBATCH|----|n-ops 12|HTP0|----|----|usec 120 cycles 95000 start 1 mhz 798.0',
        'load_tensors: HTP0 model buffer size = 301.25 MiB',
      ]),
      hasLength(2),
    );
    expect(profiledDspOps(['other']), isEmpty);
  });

  test('a log without model buffers fails', () {
    expect(placementProblems(HexagonPlacement.read(['other']), 83.5), [
      'llama.cpp reported no model buffer: native logging is off.',
    ]);
  });

  test('only the closed-during-generation error is accepted', () {
    expect(
      isClosedDuringGeneration(
        StateError('The model/session closed during generation.'),
      ),
      isTrue,
    );
    expect(
      isClosedDuringGeneration(
        StateError('Shared runtime recovery failed; reload the model.'),
      ),
      isFalse,
    );
    expect(
      isClosedDuringGeneration(
        UnsupportedError('The model/session closed during generation.'),
      ),
      isFalse,
    );
  });
}
