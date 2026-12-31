// Engine.scoreTargets over a fake client: `sessionPerTarget` reaches the
// client, false by default, and a rewind between targets is refused on a
// model with linear attention state. The native run is
// test/api/score_targets_native_test.dart (opt-in).
import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

final class _Client extends LiteRtLmFfiClient {
  final runs = <bool>[];

  @override
  Future<ScoringRun> scoreTargets(
    String prompt,
    List<String> targets, {
    CancelSignal? cancelSignal,
    ScoringStops? stops,
    bool sessionPerTarget = false,
  }) async {
    runs.add(sessionPerTarget);
    return ScoringRun(
      tokenScores: [
        for (final _ in targets) [-1.0],
      ],
      prefillTime: Duration.zero,
      scoreTime: Duration.zero,
    );
  }
}

void main() {
  test('one rewound session by default, a session per target when '
      'asked', () async {
    final client = _Client();
    final engine = engineForTest(client);
    await engine.scoreTargets('p', ['a', 'b']);
    await engine.scoreTargets('p', ['a', 'b'], sessionPerTarget: true);
    expect(client.runs, [false, true]);
  });

  test('a model with linear attention state refuses a rewind between '
      'targets, with the reason, before anything native', () {
    final client = _Client();
    final engine = engineForTest(client, linearAttentionState: true);
    for (final targets in [
      ['a'],
      ['a', 'b'],
    ]) {
      expect(
        () => engine.scoreTargets('p', targets),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('linear attention state'),
              contains('sessionPerTarget: true'),
            ),
          ),
        ),
      );
    }
    expect(client.runs, isEmpty);
  });

  test('a model with linear attention state scores a session per '
      'target', () async {
    final client = _Client();
    final engine = engineForTest(client, linearAttentionState: true);
    final run = await engine.scoreTargets('p', [
      'a',
      'b',
    ], sessionPerTarget: true);
    expect(run.tokenScores, hasLength(2));
    expect(client.runs, [true]);
  });

  test('a model whose state could not be read is refused a rewind, not a '
      'session per target', () async {
    final client = _Client();
    final engine = engineForTest(client, linearAttentionState: null);
    expect(
      () => engine.scoreTargets('p', ['a', 'b']),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('could not be read'),
        ),
      ),
    );
    expect(client.runs, isEmpty);
    await engine.scoreTargets('p', ['a', 'b'], sessionPerTarget: true);
    expect(client.runs, [true]);
  });

  test('a session per target is refused on the NPU too, before anything '
      'native', () {
    final client = _Client();
    final engine = engineForTest(client, backend: const Backend.npu());
    expect(
      () => engine.scoreTargets('p', ['a'], sessionPerTarget: true),
      throwsA(isA<UnsupportedError>()),
    );
    expect(client.runs, isEmpty);
  });
}
