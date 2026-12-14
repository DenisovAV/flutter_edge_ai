// The answer space of a Noul and a Score question, one set of rules for the
// decision role's `createDecider`, the litetune section parser and
// `DeciderAnswer`'s legend check. Internal: not exported. The checks take
// option lists, not a question type: the caller knows its type, and
// decider.dart (which owns `DeciderQuestionType`) imports this file.

/// An option as the checks see it.
typedef AnswerSpaceOption = ({String id, String? description});

/// What is wrong with a Score question's levels.
enum ScoreLevelsFault {
  /// A level whose id is not its position (`"0"`, `"1"`, … in order).
  wrongId,

  /// A level without a text.
  missingText,

  /// Fewer than two levels.
  tooFewLevels,
}

/// Whether [options] are exactly `no`, `yes` in that order.
bool isNoulOptions(List<AnswerSpaceOption> options) =>
    options.length == 2 && options[0].id == 'no' && options[1].id == 'yes';

/// The first fault of [options] as a Score question's levels, with the index
/// it was found at (the level count for [ScoreLevelsFault.tooFewLevels]): the
/// id and text of each level first, then the count.
({ScoreLevelsFault fault, int index})? scoreLevelsFault(
  List<AnswerSpaceOption> options,
) {
  for (var i = 0; i < options.length; i++) {
    if (options[i].id != '$i') {
      return (fault: ScoreLevelsFault.wrongId, index: i);
    }
    if ((options[i].description ?? '').isEmpty) {
      return (fault: ScoreLevelsFault.missingText, index: i);
    }
  }
  return options.length < 2
      ? (fault: ScoreLevelsFault.tooFewLevels, index: options.length)
      : null;
}

/// The level ids of [count] levels: `'0'` … `'count − 1'`.
List<String> scoreLevelIds(int count) => [for (var i = 0; i < count; i++) '$i'];

/// Whether [legend] has a non-empty text for each of [count] levels and
/// nothing else.
bool scoreLegendMatchesLevels(Map<String, String>? legend, int count) {
  if (legend == null || legend.length != count) return false;
  return scoreLevelIds(count)
      .every((level) => (legend[level] ?? '').isNotEmpty);
}

/// The legend of Score [options] that passed [scoreLevelsFault]:
/// `{id: description}`.
Map<String, String> scoreLegendOf(List<AnswerSpaceOption> options) => {
  for (final o in options) o.id: o.description!,
};

/// How [got] differs from the [expected] legend (exact text, by level id),
/// or null when they are equal.
String? scoreLegendDifference(
  Map<String, String>? got,
  Map<String, String> expected,
) {
  if (got == null) return 'it has no legend';
  if (got.length != expected.length) {
    return 'it has ${got.length} levels, the request has ${expected.length}';
  }
  for (final MapEntry(:key, :value) in expected.entries) {
    final text = got[key];
    if (text == null) return 'it has no level "$key"';
    if (text != value) {
      return 'level "$key" is "$text", the request\'s is "$value"';
    }
  }
  return null;
}
