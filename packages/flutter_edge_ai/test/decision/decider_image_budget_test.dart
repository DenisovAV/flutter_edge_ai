// An embedding decider compares vectors of one image budget, its model's, so
// an input that sets its own is refused, in the fit and in a decision.

import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_embedder.dart';

void main() {
  final embedder = FakeEmbedder(
    dimension: 2,
    table: {
      'a': [1, 0],
      'b': [0, 1],
    },
    modalities: const {EmbeddingModality.text, EmbeddingModality.image},
  );
  setUp(embedder.calls.clear);

  EmbeddingInput image({int? budget}) => EmbeddingInput(
    text: 'a',
    images: [
      Uint8List.fromList([1]),
    ],
    visionTokensPerImage: budget,
  );

  Future<Decider> create({
    EmbeddingInput? example,
    EmbeddingDeciderCalibration calibration =
        const EmbeddingDeciderCalibration.none(),
  }) => embedder.createDecider(
    embedderId: 'fake',
    options: [
      DeciderOption('a', examples: [EmbeddingInput.text('a'), ?example]),
      DeciderOption('b', examples: [EmbeddingInput.text('b')]),
    ],
    calibration: calibration,
  );

  Matcher refuses(String what) => throwsA(
    isA<ArgumentError>()
        .having((e) => e.name, 'name', 'visionTokensPerImage')
        .having((e) => e.invalidValue, 'invalidValue', 70)
        .having((e) => '${e.message}', 'message', startsWith(what)),
  );

  test('the fit refuses an example and a labelled row with one', () async {
    await expectLater(
      create(example: image(budget: 70)),
      refuses('Option "a", example 1'),
    );
    await expectLater(
      create(
        calibration: EmbeddingDeciderCalibration.fromLabelled([
          (input: EmbeddingInput.text('new'), optionId: 'a'),
          (input: image(budget: 70), optionId: 'a'),
        ]),
      ),
      refuses('Labelled row 1'),
    );
    expect(embedder.calls, isEmpty);
  });

  test('choose and chooseAll refuse an input with one, also without '
      'candidates; the model\'s own budget works', () async {
    final decider = await create(example: image());
    embedder.calls.clear();
    final input = DeciderInput(image(budget: 70));
    await expectLater(decider.choose(input), refuses('The input'));
    await expectLater(
      decider.choose(input, among: const []),
      refuses('The input'),
    );
    await expectLater(
      Decider.chooseAll(input, [decider]),
      refuses('The input'),
    );
    expect(embedder.calls, isEmpty);
    expect((await decider.choose(DeciderInput(image()))).choice, 'a');
  });
}
