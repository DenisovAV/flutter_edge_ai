import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/reported_engine_turn.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late StreamController<String> source;
  late bool stopped;
  late bool closed;
  late TurnEnd completed;

  setUp(() {
    source = StreamController<String>();
    stopped = false;
    closed = false;
    completed = TurnEnd.endOfSequence;
  });

  EngineTurn turn({bool Function(Object)? isCloseError}) => reportedEngineTurn(
    source.stream,
    stopped: () => stopped,
    closed: () => closed,
    isCloseError: isCloseError,
    completed: () => (end: completed, exactEnd: null, metrics: null),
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
    expect(await t.exactEnd, TurnEnd.stopped);
    expect(await t.metrics, isNull);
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
    expect(await t.exactEnd, TurnEnd.closed);
  });

  test('any other error is the turn\'s', () async {
    final t = turn();
    final text = t.text.toList();
    source.addError(StateError('decode failed'));
    await expectLater(text, throwsStateError);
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
    expect(await t.exactEnd, TurnEnd.stopped);
  });

  test('a failed turn reports what the engine says, whether its consumer '
      'leaves on the error or stops it after', () async {
    const refused = ContextLimitException('full');
    for (final (name, consume)
        in <(String, Future<Object?> Function(EngineTurn))>[
          ('join', (t) => t.text.join()),
          ('toList', (t) => t.text.toList()),
          (
            'await for',
            (t) async {
              await for (final _ in t.text) {}
              return null;
            },
          ),
          (
            'a stop after the error',
            (t) async {
              final failed = Completer<Object?>();
              t.text.listen(
                null,
                onError: (Object e, StackTrace s) {
                  stopped = true;
                  closed = true;
                  unawaited(source.close());
                  failed.completeError(e, s);
                },
              );
              return failed.future;
            },
          ),
        ]) {
      source = StreamController<String>();
      stopped = closed = false;
      final t = reportedEngineTurn(
        source.stream,
        stopped: () => stopped,
        closed: () => closed,
        completed: () => (
          end: TurnEnd.contextLimit,
          exactEnd: TurnEnd.contextLimit,
          metrics: null,
        ),
      );
      final text = consume(t);
      source.addError(refused);
      await expectLater(text, throwsA(same(refused)), reason: name);
      expect(await t.exactEnd, TurnEnd.contextLimit, reason: name);
      expect(await t.end, TurnEnd.contextLimit, reason: name);
    }
  });

  test('what a completed turn reports is read when its text ends, not when '
      'it starts', () async {
    final t = turn();
    final text = t.text.toList();
    source.add('ok');
    // The engine's record of how the turn ended exists only now.
    completed = TurnEnd.outputLimit;
    await source.close();
    expect(await text, ['ok']);
    expect(await t.end, TurnEnd.outputLimit);
    expect(await t.exactEnd, isNull, reason: 'a guess is not exact');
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
}
