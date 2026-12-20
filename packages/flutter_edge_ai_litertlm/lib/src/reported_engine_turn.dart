import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_edge_ai/engine.dart';
import 'package:litertlm_dart/internal.dart'
    show NativeBenchmark, NativeBenchmarkTurn, NativeLastTurnEnd;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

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
/// As the session SPI requires (core 2.6.0 design §3), `end`, `exactEnd` and
/// `metrics` never complete with an error and complete after the text is
/// done, whether the text ended normally or with an error, and also when the
/// consumer cancels it.
/// When neither a stop nor a close ended the turn, they are what [completed]
/// returns, called once the text has ended, so it can read a record the
/// engine writes at the end of the turn: after an error too, also when the
/// consumer leaves because of it (LiteRT-LM: a turn native ended
/// `context_full` fails with `ContextLimitException`, and its end is
/// [TurnEnd.contextLimit]).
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

/// What a LiteRT-LM turn that ran to its end reports when no turn-end record
/// says how: a placeholder. The web runtime (`@litert-lm/core`) has no
/// such record, and natively it is missing only on a libLiteRtLm without
/// `patch_c_api.sh` section 23, which the release gate refuses. Without it a
/// natural end cannot be told from `maxOutputTokens`, nor a full context in
/// decode from either, so a session with a cap reports [TurnEnd.outputLimit]
/// (the safe side) and one without [TurnEnd.endOfSequence]. An engine whose
/// ends are guessed keeps `StructuredOutputSupport.none`.
TurnEnd liteRtLmPlaceholderCompletedEnd(int? maxOutputTokens) =>
    maxOutputTokens == null ? TurnEnd.endOfSequence : TurnEnd.outputLimit;

/// How a turn whose text ran to its end ended, when LiteRT-LM says it for
/// certain, else null. The conversation's turn-end record
/// ([NativeLastTurnEnd]: native's §23, and on the web a full context window)
/// decides: the end of the reply is [TurnEnd.endOfSequence],
/// `max_output_tokens` [TurnEnd.outputLimit], a decode that filled the
/// context window, or an input that did not fit, [TurnEnd.contextLimit].
/// Without one (the web, GPU_ARTISAN) it is the reply's [finishReason]:
/// `max_tokens` is the context window, and `stop` the end of the reply only
/// in a session without a cap, since LiteRT-LM reports a reply cut at
/// [maxOutputTokens] as `stop` too.
TurnEnd? liteRtLmExactTurnEnd(
  NativeLastTurnEnd? end, {
  required String? finishReason,
  required int? maxOutputTokens,
}) => switch (end) {
  NativeLastTurnEnd.completed => TurnEnd.endOfSequence,
  NativeLastTurnEnd.outputLimit => TurnEnd.outputLimit,
  NativeLastTurnEnd.contextLimit ||
  NativeLastTurnEnd.contextFull => TurnEnd.contextLimit,
  NativeLastTurnEnd.none ||
  NativeLastTurnEnd.cancelled ||
  NativeLastTurnEnd.failed ||
  NativeLastTurnEnd.running ||
  NativeLastTurnEnd.refused ||
  null => switch (finishReason) {
    'max_tokens' => TurnEnd.contextLimit,
    'stop' when maxOutputTokens == null => TurnEnd.endOfSequence,
    _ => null,
  },
};

/// The report of a turn whose text ran to its end: [liteRtLmExactTurnEnd], or
/// [liteRtLmPlaceholderCompletedEnd]'s guess, and [metrics].
TurnReport liteRtLmTurnReport(
  NativeLastTurnEnd? end, {
  required String? finishReason,
  required int? maxOutputTokens,
  TurnMetrics? metrics,
}) {
  final exact = liteRtLmExactTurnEnd(
    end,
    finishReason: finishReason,
    maxOutputTokens: maxOutputTokens,
  );
  return (
    end: exact ?? liteRtLmPlaceholderCompletedEnd(maxOutputTokens),
    exactEnd: exact,
    metrics: metrics,
  );
}

/// The last turn's numbers: [timeToFirstToken] as the session measured it,
/// the rest from [benchmark], LiteRT-LM's record of a conversation turn by
/// turn.
///
/// [prefillsBefore] is that record's prefills before the send, where LiteRT-LM
/// takes a thought out of the context: it then prefills the answer again
/// without it, in the background, as the record's last. So no input tokens
/// for a reply that [carriedThought], or when the turn added anything but one
/// prefill: an empty thought is never streamed, and a message after a stop
/// puts the stopped exchange back first.
TurnMetrics? liteRtLmTurnMetrics(
  NativeBenchmark? benchmark, {
  required Duration? timeToFirstToken,
  required bool carriedThought,
  required List<NativeBenchmarkTurn>? prefillsBefore,
}) {
  final prefill = benchmark?.prefill.lastOrNull;
  final decode = benchmark?.decode.lastOrNull;
  if (prefill == null && decode == null && timeToFirstToken == null) {
    return null;
  }
  return TurnMetrics(
    inputTokens:
        prefillsBefore == null ||
            !carriedThought &&
                liteRtLmAddedOnePrefill(prefillsBefore, benchmark?.prefill)
        ? prefill?.tokens
        : null,
    outputTokens: decode?.tokens,
    timeToFirstToken: timeToFirstToken,
    tokensPerSecond: _speed(decode?.tokensPerSecond),
  );
}

/// Whether [after] is [before] and one more prefill. A record that does not
/// start with [before] is a rebuilt conversation's, all of it new.
bool liteRtLmAddedOnePrefill(
  List<NativeBenchmarkTurn> before,
  List<NativeBenchmarkTurn>? after,
) {
  if (after == null) return false;
  final kept =
      after.length >= before.length &&
      listEquals(after.sublist(0, before.length), before);
  return after.length - (kept ? before.length : 0) == 1;
}

/// A web turn's numbers: [timeToFirstToken] as the session measured it, and
/// in [stats], what the runtime attaches to the end of a reply, the decode
/// steps, one token each, and their time.
TurnMetrics? liteRtLmTurnMetricsOfStats(
  lm.ExecutorStats? stats, {
  required Duration? timeToFirstToken,
}) {
  final steps = stats?.metrics['plain_steps'];
  if (steps == null && timeToFirstToken == null) return null;
  final micros = stats?.latenciesInMicroseconds['plain_step_time'];
  return TurnMetrics(
    outputTokens: steps?.round(),
    timeToFirstToken: timeToFirstToken,
    tokensPerSecond: steps == null || micros == null
        ? null
        : _speed(steps * 1e6 / micros),
  );
}

/// [value], or null for a speed nothing was measured for (0 or not finite).
double? _speed(double? value) =>
    value != null && value.isFinite && value > 0 ? value : null;
