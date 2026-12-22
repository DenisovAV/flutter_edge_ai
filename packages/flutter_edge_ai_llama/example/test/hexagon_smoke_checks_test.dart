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

  test('a CPU model buffer beyond the token embedding fails', () {
    expect(placementProblems(HexagonPlacement.read(htp), 40), hasLength(1));
  });

  test('a load with no HTP buffer fails', () {
    final placement = HexagonPlacement.read([htp.first]);
    expect(placementProblems(placement, 83.5), hasLength(1));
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
