import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/reported_engine_turn.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late StreamController<String> source;
  late bool stopped;
  late bool closed;
  late TurnReport completed;

  setUp(() {
    source = StreamController<String>();
    stopped = false;
    closed = false;
    completed = (
      end: TurnEnd.endOfSequence,
      exactEnd: TurnEnd.endOfSequence,
      metrics: const TurnMetrics(outputTokens: 3),
    );
  });

  EngineTurn turn({bool Function(Object)? isCloseError}) => reportedEngineTurn(
    source.stream,
    stopped: () => stopped,
    closed: () => closed,
    isCloseError: isCloseError,
    completed: () => completed,
  );

  test('a stop\'s own error ends the text cleanly although the source never '
      'ends, and end is stopped', () async {
    final t = turn();
    final text = t.text.toList();
    source.add('Par');
    await pumpEventQueue();
    stopped = true;
    source.addError(StateError('cancelled'));
    expect(await text.timeout(const Duration(seconds: 5)), ['Par']);
    expect(await t.end, TurnEnd.stopped);
    expect(source.hasListener, isFalse, reason: 'the source is let go');
  });

  test('a close\'s own error ends the turn as closed', () async {
    final t = turn(isCloseError: (e) => e is UnsupportedError);
    final text = t.text.toList();
    source
      ..add('Par')
      ..addError(UnsupportedError('closed'));
    expect(await text, ['Par']);
    expect(await t.end, TurnEnd.closed);
  });

  test('any other error is the turn\'s', () async {
    final t = turn();
    final text = t.text.toList();
    source.addError(StateError('decode failed'));
    await expectLater(text, throwsStateError);
    // toList cancels on the error: not a stop.
    expect(await t.exactEnd, completed.exactEnd);
    expect(await t.metrics, same(completed.metrics));
  });

  test(
    'a session already closed at the start fails with its own error',
    () async {
      closed = true;
      final t = turn();
      final text = t.text.toList();
      source.addError(StateError('Session is closed'));
      await expectLater(text, throwsStateError);
    },
  );

  test('a cancelled subscription is a stop', () async {
    final t = turn();
    final sub = t.text.listen(null);
    source.add('Par');
    await pumpEventQueue();
    await sub.cancel();
    expect(await t.end, TurnEnd.stopped);
  });

  test('end completes after the text has closed', () async {
    final t = turn();
    final order = <String>[];
    final done = Completer<void>();
    t.text.listen(
      null,
      onDone: () {
        order.add('text done');
        done.complete();
      },
    );
    unawaited(t.end!.then((_) => order.add('end')));
    await source.close();
    await done.future;
    await t.end;
    await pumpEventQueue();
    expect(order, ['text done', 'end']);
    expect(await t.end, TurnEnd.endOfSequence);
  });

  test('the report is read when the text is over', () async {
    final t = turn();
    final text = t.text.toList();
    const metrics = TurnMetrics(outputTokens: 4);
    completed = (end: TurnEnd.outputLimit, exactEnd: null, metrics: metrics);
    await source.close();
    await text;
    expect(await t.end, TurnEnd.outputLimit);
    expect(await t.exactEnd, isNull);
    expect(await t.metrics, same(metrics));
  });

  test(
    'a failed turn is not a stop or a close for a consumer that stays',
    () async {
      final t = turn();
      final done = Completer<void>();
      t.text.listen(null, onError: (_) {}, onDone: done.complete);
      source.addError(StateError('decode failed'));
      await pumpEventQueue();
      stopped = closed = true;
      await source.close();
      await done.future;
      expect(await t.exactEnd, completed.exactEnd);
    },
  );

  test('a stop, a cancelled subscription and a close are exact and have no '
      'metrics', () async {
    final stop = turn();
    final text = stop.text.toList();
    stopped = true;
    await source.close();
    await text;

    stopped = false;
    source = StreamController<String>();
    final cancel = turn();
    await cancel.text.listen(null).cancel();

    source = StreamController<String>();
    final close = turn();
    final closing = close.text.toList();
    closed = true;
    await source.close();
    await closing;

    for (final (t, end) in [
      (stop, TurnEnd.stopped),
      (cancel, TurnEnd.stopped),
      (close, TurnEnd.closed),
    ]) {
      expect(await t.end, end);
      expect(await t.exactEnd, end);
      expect(await t.metrics, isNull);
    }
  });
}
