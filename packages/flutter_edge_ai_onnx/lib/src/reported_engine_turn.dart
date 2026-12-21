import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';

/// What a finished turn reports: how it [end]ed, the same when it is known
/// for certain ([exactEnd], null for a guess), and its [metrics].
typedef TurnReport = ({TurnEnd end, TurnEnd? exactEnd, TurnMetrics? metrics});

/// [text] as an [EngineTurn] whose `end` says how the turn ended, for a
/// session that knows when it was stopped or closed.
///
/// - [stopped]: the consumer asked during this turn (`stopGeneration()`); a
///   cancelled subscription is a stop too.
/// - [closed]: the session or its model was closed during this turn, or the
///   stream failed with an error [isCloseError] recognises as the close's.
///
/// An error that a stop or a close causes is not the turn's error: the text
/// ends there, cleanly, with what was generated — whether or not the source
/// ever ends (iOS sends no end after a cancelled generation) — and `end`
/// says why, so core's chat keeps the partial reply (and raises for a close,
/// decision H). Any other error stays on the text.
///
/// `end`, `exactEnd` and `metrics` complete after the text has closed, never
/// with an error. A stopped and a closed turn have an exact end and no
/// metrics; any other turn, a failed one too, reports what [completed]
/// returns, called once the text has ended.
EngineTurn reportedEngineTurn(
  Stream<String> text, {
  required bool Function() stopped,
  required bool Function() closed,
  bool Function(Object error)? isCloseError,
  required TurnReport Function() completed,
}) {
  final report = Completer<TurnReport>();
  TurnReport exactly(TurnEnd end) => (end: end, exactEnd: end, metrics: null);

  // A session already closed when the turn starts fails it with its own
  // error; that is not a close during the turn.
  final closedAtStart = closed();
  bool closedNow() => !closedAtStart && closed();
  var closeSeen = false;
  var failed = false;
  TurnReport how() => failed
      ? completed()
      : stopped()
      ? exactly(TurnEnd.stopped)
      : closeSeen || closedNow()
      ? exactly(TurnEnd.closed)
      : completed();

  StreamSubscription<String>? source;
  late final StreamController<String> out;
  var ending = false;

  /// Closes the text, then completes the report with [how].
  Future<void> endAs(TurnReport how) async {
    if (ending) return;
    ending = true;
    try {
      await out.close();
    } finally {
      if (!report.isCompleted) report.complete(how);
    }
  }

  out = StreamController<String>(
    onListen: () {
      source = text.listen(
        out.add,
        onError: (Object error, StackTrace stack) {
          if (isCloseError?.call(error) ?? false) {
            closeSeen = true;
          } else if (!stopped() && !closedNow()) {
            failed = true;
            out.addError(error, stack);
            return;
          }
          // The stop's or the close's own error ends the turn here.
          unawaited(source?.cancel());
          unawaited(endAs(how()));
        },
        onDone: () => unawaited(endAs(how())),
      );
    },
    onPause: () => source?.pause(),
    onResume: () => source?.resume(),
    // Also runs once the text has delivered its done; only a cancel before
    // that is the consumer's stop.
    onCancel: () async {
      final stop = !ending;
      try {
        await source?.cancel();
      } finally {
        if (stop && !report.isCompleted) {
          // A consumer that leaves because of the error did not stop it.
          report.complete(failed ? completed() : exactly(TurnEnd.stopped));
        }
      }
    },
  );
  return EngineTurn(
    text: out.stream,
    end: report.future.then((r) => r.end),
    exactEnd: report.future.then((r) => r.exactEnd),
    metrics: report.future.then((r) => r.metrics),
  );
}
