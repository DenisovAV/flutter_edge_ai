// K5, K7, S3 (install storage v2, PR 10; design 12.1): the decider types the
// decision role's engines answer with.
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('K5: ScoreKind.values is exactly [cosine, logprob, probability], and '
      'DeciderMethod has crossEncoder', () {
    expect(ScoreKind.values, [
      ScoreKind.cosine,
      ScoreKind.logprob,
      ScoreKind.probability,
    ]);
    expect(ScoreKind.probability.name, 'probability');
    expect(DeciderMethod.crossEncoder.name, 'crossEncoder');
  });

  test('K7: the two exceptions are DeciderExceptions with their fields', () {
    const tooLong = DeciderInputTooLongException(
      'too long',
      maxInputTokens: 256,
      actualTokens: 300,
      optionId: 'billing',
    );
    expect(tooLong, isA<DeciderException>());
    expect(
      (tooLong.maxInputTokens, tooLong.actualTokens, tooLong.optionId),
      (256, 300, 'billing'),
    );
    final cause = StateError('worker died');
    final engine = DeciderEngineException('engine failed', cause: cause);
    expect(engine, isA<DeciderException>());
    expect(engine.cause, same(cause));
  });

  group('S3: DeciderAnswer.predictionSet', () {
    DeciderAnswer answer(List<String>? predictionSet) => DeciderAnswer(
      choice: 'a',
      ranked: const [
        RankedOption(id: 'a', score: 0.7, probability: 0.7),
        RankedOption(id: 'b', score: 0.2, probability: 0.2),
        RankedOption(id: 'c', score: 0.1, probability: 0.1),
      ],
      scoreKind: ScoreKind.probability,
      margin: 0.5,
      provenance: const DeciderProvenance(
        method: DeciderMethod.crossEncoder,
        calibration: 'supplied',
        encodeTime: Duration.zero,
        scoreTime: Duration.zero,
      ),
      probabilities: const {'a': 0.7, 'b': 0.2, 'c': 0.1},
      predictionSet: predictionSet,
    );

    test('an ordered subset of the ranked options is kept, unmodifiable', () {
      final set = answer(['a', 'b']).predictionSet!;
      expect(set, ['a', 'b']);
      expect(() => set.add('c'), throwsUnsupportedError);
      expect(answer(null).predictionSet, isNull);
    });

    test('an option past topK, which ranked leaves out, may follow the '
        'ranked ones', () {
      expect(answer(['a', 'b', 'c', 'z']).predictionSet, ['a', 'b', 'c', 'z']);
    });

    for (final (why, set) in [
      ('an unranked id before a ranked one', ['z', 'a']),
      ('out of the ranked order', ['b', 'a']),
      ('an id twice', ['a', 'a']),
      ('an unranked id twice', ['a', 'z', 'z']),
    ]) {
      test('$why is an ArgumentError', () {
        expect(() => answer(set), throwsArgumentError);
      });
    }
  });
}
