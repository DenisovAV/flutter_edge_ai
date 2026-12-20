import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_mediapipe/src/reported_engine_turn.dart';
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

  group('metrics', () {
    test('only the time to the first text, with the time the messages took; '
        'the rest is null, and so is exactEnd', () async {
      final t = reportedEngineTurn(
        source.stream,
        stopped: () => stopped,
        closed: () => closed,
        inputTime: const Duration(seconds: 10),
        completed: () => completed,
      );
      final text = t.text.toList();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      source
        ..add('')
        ..add('o');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      source.add('k');
      unawaited(source.close());
      expect(await text, ['', 'o', 'k']);
      final metrics = (await t.metrics)!;
      final first = metrics.timeToFirstToken!;
      expect(first, greaterThanOrEqualTo(const Duration(milliseconds: 10040)));
      expect(first, lessThan(const Duration(milliseconds: 10400)));
      expect(metrics.inputTokens, isNull);
      expect(metrics.outputTokens, isNull);
      expect(metrics.tokensPerSecond, isNull);
      expect(t.exactEnd, isNull);
    });

    test('an empty chunk is not the first text', () async {
      final t = turn();
      final text = t.text.toList();
      source.add('');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      source.add('ok');
      unawaited(source.close());
      await text;
      expect(
        (await t.metrics)!.timeToFirstToken,
        greaterThanOrEqualTo(const Duration(milliseconds: 60)),
      );
    });

    test('null for a turn without text', () async {
      final t = turn();
      final text = t.text.toList();
      await source.close();
      await text;
      expect(await t.metrics, isNull);
    });

    for (final (how, act) in <(String, void Function())>[
      ('stopped', () => stopped = true),
      ('closed', () => closed = true),
    ]) {
      test('null for a $how turn', () async {
        final t = turn();
        final text = t.text.toList();
        source.add('Par');
        await pumpEventQueue();
        act();
        await source.close();
        await text;
        expect(await t.metrics, isNull);
      });
    }

    test('null for a cancelled subscription', () async {
      final t = turn();
      final sub = t.text.listen(null);
      source.add('Par');
      await pumpEventQueue();
      await sub.cancel();
      expect(await t.metrics, isNull);
    });

    test('null for a failed turn', () async {
      final t = turn();
      final errors = <Object>[];
      // Stays subscribed after the error, as core's chat does.
      t.text.listen(null, onError: errors.add);
      source
        ..add('Par')
        ..addError(StateError('decode failed'));
      unawaited(source.close());
      expect(await t.metrics, isNull);
      expect(errors, [isStateError]);
    });

    test('null for a context limit', () async {
      final t = reportedEngineTurn(
        source.stream,
        stopped: () => stopped,
        closed: () => closed,
        isContextLimit: (e) => e is ContextLimitException,
        completed: () => completed,
      );
      final failed = expectLater(
        t.text.drain<void>(),
        throwsA(isA<ContextLimitException>()),
      );
      source
        ..add('Par')
        ..addError(const ContextLimitException('full'));
      await failed;
      expect(await t.metrics, isNull);
    });
  });
}
