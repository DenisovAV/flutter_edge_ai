// The answer space of a Noul and a Score question, one set of rules for the
// decision role's `createDecider`, the litetune section parser and
// `DeciderAnswer`'s legend check. Internal: not exported. It takes no
// question type, since decider.dart imports it.

/// An option as the checks see it.
typedef AnswerSpaceOption = ({String id, String? description});

/// What is wrong with an answer space.
enum AnswerSpaceFault {
  /// A Noul question's options are not exactly `no`, `yes`.
  noulOptions,

  /// A Score question's options are not the levels `"0"`, `"1"`, … in order,
  /// each with a text.
  scoreLevels,

  /// A Score question with fewer than two levels.
  scoreTooFewLevels,
}

/// [AnswerSpaceFault.noulOptions] unless [options] are `no`, `yes` in that
/// order.
AnswerSpaceFault? noulOptionsFault(List<AnswerSpaceOption> options) =>
    options.length == 2 && options[0].id == 'no' && options[1].id == 'yes'
    ? null
    : AnswerSpaceFault.noulOptions;

/// A fault of [options] as a Score question's levels: the id and text of
/// each first, then the count.
AnswerSpaceFault? scoreLevelsFault(List<AnswerSpaceOption> options) {
  for (var i = 0; i < options.length; i++) {
    if (options[i].id != '$i' || (options[i].description ?? '').isEmpty) {
      return AnswerSpaceFault.scoreLevels;
    }
  }
  return options.length < 2 ? AnswerSpaceFault.scoreTooFewLevels : null;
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
