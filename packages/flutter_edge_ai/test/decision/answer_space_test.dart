// The internal answer-space rules of a Noul and a Score question, shared by
// the decision role, the litetune section parser and DeciderAnswer.
import 'package:flutter_edge_ai/src/decision/answer_space.dart';
import 'package:flutter_test/flutter_test.dart';

AnswerSpaceOption _o(String id, [String? description]) =>
    (id: id, description: description);

void main() {
  group('noulOptionsFault', () {
    test('takes no, yes in that order, with or without texts', () {
      expect(noulOptionsFault([_o('no'), _o('yes')]), isNull);
      expect(noulOptionsFault([_o('no', 'n'), _o('yes', 'y')]), isNull);
    });
    for (final (why, options) in [
      ('yes before no', [_o('yes'), _o('no')]),
      ('one option', [_o('no')]),
      ('a third option', [_o('no'), _o('yes'), _o('maybe')]),
      ('empty', <AnswerSpaceOption>[]),
      ('other ids', [_o('0'), _o('1')]),
    ]) {
      test('refuses $why', () {
        expect(noulOptionsFault(options), AnswerSpaceFault.noulOptions);
      });
    }
  });

  group('scoreLevelsFault', () {
    test(
      'takes the levels 0 … K-1, lowest first, K >= 2, each with a text',
      () {
        expect(scoreLevelsFault([_o('0', 'a'), _o('1', 'b')]), isNull);
        expect(
          scoreLevelsFault([_o('0', 'a'), _o('1', 'b'), _o('2', 'c')]),
          isNull,
        );
      },
    );
    for (final (why, options, fault) in [
      (
        'a skipped level',
        [_o('0', 'a'), _o('2', 'c')],
        AnswerSpaceFault.scoreLevels,
      ),
      (
        'levels from 1',
        [_o('1', 'a'), _o('2', 'c')],
        AnswerSpaceFault.scoreLevels,
      ),
      (
        'levels out of order',
        [_o('1', 'b'), _o('0', 'a')],
        AnswerSpaceFault.scoreLevels,
      ),
      (
        'non-numeric ids',
        [_o('a', 'a'), _o('b', 'b')],
        AnswerSpaceFault.scoreLevels,
      ),
      ('a missing text', [_o('0', 'a'), _o('1')], AnswerSpaceFault.scoreLevels),
      (
        'an empty text',
        [_o('0', 'a'), _o('1', '')],
        AnswerSpaceFault.scoreLevels,
      ),
      // The ids and texts are read before the count: one level without its
      // text is a levels fault, one level with it is too few.
      ('one level without a text', [_o('0')], AnswerSpaceFault.scoreLevels),
      ('one level', [_o('0', 'a')], AnswerSpaceFault.scoreTooFewLevels),
      ('none', <AnswerSpaceOption>[], AnswerSpaceFault.scoreTooFewLevels),
    ]) {
      test('refuses $why', () {
        expect(scoreLevelsFault(options), fault);
      });
    }
  });

  test('scoreLevelIds counts from 0', () {
    expect(scoreLevelIds(0), isEmpty);
    expect(scoreLevelIds(3), ['0', '1', '2']);
  });

  group('scoreLegendMatchesLevels', () {
    test('takes exactly the levels, each with a text, in any map order', () {
      expect(scoreLegendMatchesLevels({'0': 'a', '1': 'b'}, 2), isTrue);
      expect(scoreLegendMatchesLevels({'1': 'b', '0': 'a'}, 2), isTrue);
    });
    for (final (why, legend, count) in [
      ('null', null, 2),
      ('another count', {'0': 'a', '1': 'b'}, 3),
      ('a missing level', {'0': 'a', '2': 'c'}, 2),
      ('an extra key', {'0': 'a', '1': 'b', '2': 'c'}, 2),
      ('an empty text', {'0': 'a', '1': ''}, 2),
    ]) {
      test('refuses $why', () {
        expect(scoreLegendMatchesLevels(legend, count), isFalse);
      });
    }
    test('a text of spaces is a text, as in DeciderAnswer', () {
      expect(scoreLegendMatchesLevels({'0': ' ', '1': 'b'}, 2), isTrue);
    });
  });

  test('scoreLegendOf maps each level to its text', () {
    expect(scoreLegendOf([_o('0', 'a'), _o('1', 'b')]), {'0': 'a', '1': 'b'});
  });
}
