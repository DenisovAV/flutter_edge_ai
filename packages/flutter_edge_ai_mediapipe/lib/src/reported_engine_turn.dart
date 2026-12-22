import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';

/// [text] as an [EngineTurn] whose `end` says how the turn ended, for a
/// session that knows when it was stopped or closed.
///
/// - [stopped]: the consumer asked during this turn (`stopGeneration()`); a
///   cancelled subscription is a stop too.
/// - [closed]: the session or its model was closed during this turn, or the
///   stream failed with an error [isCloseError] recognises as the close's.
/// - [isContextLimit]: the input did not fit the context window. The text
///   fails with that error and `end` completes with [TurnEnd.contextLimit],
///   which is the pair core reads to take the turn back.
///
/// An error that a stop or a close causes is not the turn's error: the text
/// ends there, cleanly, with what was generated — whether or not the source
/// ever ends (iOS sends no end after a cancelled generation) — and `end`
/// says why, so core's chat keeps the partial reply (and raises for a close,
/// decision H). Any other error stays on the text; `end` is then not read. A
/// turn that runs to its end reports what [completed] returns, called once
/// the text has ended, so it can read a record the engine writes at the end
/// of the turn. `end` completes after the text has closed.
///
/// `metrics` completes with it: MediaPipe reports no numbers of a turn, so it
/// holds only the time to the first text, clocked from this call, the turn's
/// start: a wait for another session's turn is in it, input added before the
/// turn is not, except on iOS, which processes that input inside the turn.
/// It is null for a turn that failed, was stopped or closed, or wrote no text.
/// `exactEnd` is left out: MediaPipe ends a reply the same way when the model
/// finished it and when the context window cut it.
EngineTurn reportedEngineTurn(
  Stream<String> text, {
  required bool Function() stopped,
  required bool Function() closed,
  bool Function(Object error)? isCloseError,
  bool Function(Object error)? isContextLimit,
  required TurnEnd Function() completed,
}) {
  final end = Completer<TurnEnd>();
  final clock = Stopwatch()..start();
  Duration? firstText;
  var failed = false;

  // A session already closed when the turn starts fails it with its own
  // error; that is not a close during the turn.
  final closedAtStart = closed();
  bool closedNow() => !closedAtStart && closed();
  var closeSeen = false;
  TurnEnd how() => stopped()
      ? TurnEnd.stopped
      : closeSeen || closedNow()
      ? TurnEnd.closed
      : completed();

  StreamSubscription<String>? source;
  late final StreamController<String> out;
  var ending = false;

  /// Closes the text, then completes `end` with [how].
  Future<void> endAs(TurnEnd how) async {
    if (ending) return;
    ending = true;
    try {
      await out.close();
    } finally {
      if (!end.isCompleted) end.complete(how);
    }
  }

  out = StreamController<String>(
    onListen: () {
      source = text.listen(
        (chunk) {
          if (chunk.isNotEmpty) firstText ??= clock.elapsed;
          out.add(chunk);
        },
        onError: (Object error, StackTrace stack) {
          if (isContextLimit?.call(error) ?? false) {
            failed = true;
            out.addError(error, stack);
            unawaited(endAs(TurnEnd.contextLimit));
            return;
          }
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
        if (stop && !end.isCompleted) end.complete(TurnEnd.stopped);
      }
    },
  );
  return EngineTurn(
    text: out.stream,
    end: end.future,
    metrics: end.future.then(
      (how) =>
          failed ||
              firstText == null ||
              how == TurnEnd.stopped ||
              how == TurnEnd.closed
          ? null
          : TurnMetrics(timeToFirstToken: firstText),
    ),
  );
}
