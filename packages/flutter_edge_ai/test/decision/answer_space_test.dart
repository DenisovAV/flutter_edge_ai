// The internal answer-space rules of a Noul and a Score question, shared by
// the decision role, the litetune section parser and DeciderAnswer.
import 'package:flutter_edge_ai/src/decision/answer_space.dart';
import 'package:flutter_test/flutter_test.dart';

AnswerSpaceOption _o(String id, [String? description]) =>
    (id: id, description: description);

void main() {
  group('isNoulOptions', () {
    test('takes no, yes in that order, with or without texts', () {
      expect(isNoulOptions([_o('no'), _o('yes')]), isTrue);
      expect(isNoulOptions([_o('no', 'n'), _o('yes', 'y')]), isTrue);
    });
    for (final (why, options) in [
      ('yes before no', [_o('yes'), _o('no')]),
      ('one option', [_o('no')]),
      ('a third option', [_o('no'), _o('yes'), _o('maybe')]),
      ('empty', <AnswerSpaceOption>[]),
      ('other ids', [_o('0'), _o('1')]),
    ]) {
      test('refuses $why', () {
        expect(isNoulOptions(options), isFalse);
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
    for (final (why, options, fault, index) in [
      (
        'a skipped level',
        [_o('0', 'a'), _o('2', 'c')],
        ScoreLevelsFault.wrongId,
        1,
      ),
      (
        'levels from 1',
        [_o('1', 'a'), _o('2', 'c')],
        ScoreLevelsFault.wrongId,
        0,
      ),
      (
        'levels out of order',
        [_o('1', 'b'), _o('0', 'a')],
        ScoreLevelsFault.wrongId,
        0,
      ),
      (
        'non-numeric ids',
        [_o('a', 'a'), _o('b', 'b')],
        ScoreLevelsFault.wrongId,
        0,
      ),
      (
        'a missing text',
        [_o('0', 'a'), _o('1')],
        ScoreLevelsFault.missingText,
        1,
      ),
      (
        'an empty text',
        [_o('0', 'a'), _o('1', '')],
        ScoreLevelsFault.missingText,
        1,
      ),
      // The ids and texts are read before the count: one level without its
      // text is a text fault, one level with it is too few.
      ('one level without a text', [_o('0')], ScoreLevelsFault.missingText, 0),
      ('one level', [_o('0', 'a')], ScoreLevelsFault.tooFewLevels, 1),
      ('none', <AnswerSpaceOption>[], ScoreLevelsFault.tooFewLevels, 0),
    ]) {
      test('refuses $why, at its index', () {
        expect(scoreLevelsFault(options), (fault: fault, index: index));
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

  group('scoreLegendDifference', () {
    const expected = {'0': 'a', '1': 'b'};
    test('is null for the same legend, in any map order', () {
      expect(scoreLegendDifference({'0': 'a', '1': 'b'}, expected), isNull);
      expect(scoreLegendDifference({'1': 'b', '0': 'a'}, expected), isNull);
    });
    for (final (why, got, says) in [
      ('no legend', null, 'no legend'),
      ('another count', {'0': 'a'}, '1 levels, the request has 2'),
      ('an extra level', {'0': 'a', '1': 'b', '2': 'c'}, '3 levels'),
      ('a missing level', {'0': 'a', '2': 'c'}, 'no level "1"'),
      ('another text', {'0': 'a', '1': 'B'}, 'level "1" is "B"'),
    ]) {
      test('names $why', () {
        expect(scoreLegendDifference(got, expected), contains(says));
      });
    }
  });
}
