// AnySyncLifecycle: a failed suspend or resume is reported through
// onFailure; a retryable resume failure is retried while the app is in the
// foreground (debugLifecycleRetryBase, doubling to 60 s), until paused or
// stop(); previousInstanceFailed is reported and not retried.
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_edge_ai_any/flutter_edge_ai_any.dart';
import 'package:flutter_edge_ai_any/lifecycle.dart';
import 'package:flutter_edge_ai_any/src/lifecycle_report.dart';
import 'package:flutter_edge_ai_any/src/native/any_status.dart';
import 'package:flutter_edge_ai_any/src/native/any_native.dart'
    show debugLifecycleRetryBase;
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

Future<void> until(bool Function() f, {int ms = 8000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late World w;
  final failures = <(AnySyncLifecycleOperation, Object)>[];
  final at = <DateTime>[];
  setUp(() {
    w = World();
    failures.clear();
    at.clear();
    debugLifecycleRetryBase = const Duration(milliseconds: 100);
  });
  tearDown(() async {
    debugLifecycleRetryBase = const Duration(seconds: 1);
    await w.dispose();
  });

  /// A suspended account and an observer that never suspends on its own;
  /// a reopen that finds the previous instance still closing fails after
  /// [wait].
  Future<(AnySyncAccount, AnySyncLifecycle)> suspended({
    Duration wait = const Duration(milliseconds: 20),
  }) async {
    final a = await w.open('a', previousInstanceWait: wait);
    await a.suspend();
    final l = AnySyncLifecycle(
      a,
      androidDelay: const Duration(hours: 1),
      onFailure: (op, e, st) {
        failures.add((op, e));
        at.add(DateTime.now());
      },
    );
    addTearDown(l.stop);
    return (a, l);
  }

  test('a retryable resume failure is retried in the foreground until it '
      'succeeds, each failure reported', () async {
    final (_, l) = await suspended();
    w.device('a').closing = true; // BUSY: a previous owner still closing
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => failures.length >= 4);
    // The delay doubles: 100, 200, 400 ms, plus each attempt's own time
    // (its busy retries, about 250 ms here).
    final first = at[1].difference(at[0]), third = at[3].difference(at[2]);
    expect(third, greaterThan(first * 1.4));
    expect(
      failures.every((f) => f.$1 == AnySyncLifecycleOperation.resume),
      isTrue,
    );
    expect(
      failures.first.$2,
      isA<AnySyncBusyException>().having((e) => e.retryable, 'retryable', true),
    );
    w.device('a').closing = false;
    await until(() => w.device('a').isOpen);
  });

  test('paused cancels the retry', () async {
    final (_, l) = await suspended();
    w.device('a').closing = true;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => failures.isNotEmpty);
    l.didChangeAppLifecycleState(AppLifecycleState.paused);
    final n = failures.length;
    w.device('a').closing = false;
    await Future<void>.delayed(const Duration(milliseconds: 800));
    // At most the attempt already running when paused arrived.
    expect(failures.length, lessThanOrEqualTo(n + 1));
    expect(w.device('a').isOpen, isFalse);
  });

  test('stop() cancels the retry', () async {
    final (_, l) = await suspended();
    w.device('a').closing = true;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => failures.isNotEmpty);
    l.stop();
    final n = failures.length;
    w.device('a').closing = false;
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(failures.length, lessThanOrEqualTo(n + 1));
    expect(w.device('a').isOpen, isFalse);
  });

  test('previousInstanceFailed is reported once, not retried', () async {
    final (_, l) = await suspended();
    w.device('a').poisoned = true;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => failures.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(failures, hasLength(1));
    expect(
      failures.single.$2,
      isA<AnySyncBusyException>().having(
        (e) => e.reason,
        'reason',
        AnySyncBusyReason.previousInstanceFailed,
      ),
    );
    expect(w.device('a').isOpen, isFalse);
  });

  test('a failed suspend is reported, not retried', () async {
    final a = await w.open('a');
    final l = AnySyncLifecycle(
      a,
      androidDelay: Duration.zero,
      onFailure: (op, e, st) {
        failures.add((op, e));
        at.add(DateTime.now());
      },
    );
    addTearDown(l.stop);
    w.runtimeOf('a').sdkImpl.failClose = true;
    l.didChangeAppLifecycleState(AppLifecycleState.paused);
    await until(() => failures.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(failures, hasLength(1));
    expect(failures.single.$1, AnySyncLifecycleOperation.suspend);
    expect(failures.single.$2, isA<AnySyncException>());
  });

  test('a throwing onFailure is reported and the retries go on', () async {
    final a = await w.open(
      'a',
      previousInstanceWait: const Duration(milliseconds: 20),
    );
    await a.suspend();
    final reported = <FlutterErrorDetails>[];
    final old = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = old);
    var calls = 0;
    final l = AnySyncLifecycle(
      a,
      androidDelay: const Duration(hours: 1),
      onFailure: (op, e, st) {
        calls++;
        throw StateError('app callback broke');
      },
    );
    addTearDown(l.stop);
    w.device('a').closing = true;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => calls >= 3);
    expect(reported, hasLength(greaterThanOrEqualTo(3)));
    expect(reported.map((d) => d.exception), everyElement(isA<StateError>()));
    w.device('a').closing = false;
    await until(() => w.device('a').isOpen);
  });

  test('without onFailure a failure reaches FlutterError.onError', () async {
    final a = await w.open('a');
    final reported = <FlutterErrorDetails>[];
    final old = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = old);
    final l = AnySyncLifecycle(a, androidDelay: Duration.zero);
    addTearDown(l.stop);
    w.runtimeOf('a').sdkImpl.failClose = true;
    l.didChangeAppLifecycleState(AppLifecycleState.paused);
    await until(() => reported.isNotEmpty);
    expect(reported.single.exception, isA<AnySyncException>());
    expect(reported.single.library, 'flutter_edge_ai_any');
  });

  test(
    'without onFailure a retry run is reported once, with its stack',
    () async {
      final (a, _) = await suspended();
      final reported = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = reported.add;
      addTearDown(() => FlutterError.onError = old);
      final l = AnySyncLifecycle(a, androidDelay: const Duration(hours: 1));
      addTearDown(l.stop);
      w.device('a').closing = true;
      l.didChangeAppLifecycleState(AppLifecycleState.resumed);
      // Several retries run (100, 200, 400 ms ...), one report.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(reported, hasLength(1));
      expect(reported.single.stack, isNotNull);
      w.device('a').closing = false;
      await until(() => w.device('a').isOpen);
    },
  );

  test('onFailure gets the stack; a throwing one is reported with the '
      'original failure', () async {
    final a = await w.open('a');
    final reported = <FlutterErrorDetails>[];
    final old = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = old);
    StackTrace? seen;
    final l = AnySyncLifecycle(
      a,
      androidDelay: Duration.zero,
      onFailure: (op, e, st) {
        seen = st;
        throw StateError('app callback broke');
      },
    );
    addTearDown(l.stop);
    w.runtimeOf('a').sdkImpl.failClose = true;
    l.didChangeAppLifecycleState(AppLifecycleState.paused);
    await until(() => reported.isNotEmpty);
    expect(seen, isNot(StackTrace.empty));
    final info = reported.single.informationCollector!();
    expect(info.join('\n'), contains('AnySyncException'));
    expect(info.whereType<DiagnosticsStackTrace>(), isNotEmpty);
  });

  test('without onFailure a run that ends in a failure not retried reports '
      'that one too', () async {
    final (a, _) = await suspended();
    final reported = <FlutterErrorDetails>[];
    final old = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = old);
    final l = AnySyncLifecycle(a, androidDelay: const Duration(hours: 1));
    addTearDown(l.stop);
    w.device('a').closing = true;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    w.device('a').closing = false;
    w.device('a').poisoned = true; // the next attempt: not retryable
    await until(() => reported.length >= 2, ms: 8000);
    expect(
      reported.last.exception,
      isA<AnySyncBusyException>().having(
        (e) => e.reason,
        'reason',
        AnySyncBusyReason.previousInstanceFailed,
      ),
    );
  });

  test(
    'without onFailure a failure from an abandoned run is not reported',
    () async {
      final (a, _) = await suspended();
      final reported = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = reported.add;
      addTearDown(() => FlutterError.onError = old);
      final l = AnySyncLifecycle(a, androidDelay: const Duration(hours: 1));
      addTearDown(l.stop);
      w.device('a').closing = true;
      l.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await until(() => reported.isNotEmpty);
      // Leave the foreground while a retry is in flight: its open has
      // started (openStarts moved) and is still busy-waiting.
      final starts = w.net.openStarts;
      await until(() => w.net.openStarts > starts);
      l.didChangeAppLifecycleState(AppLifecycleState.paused);
      // That attempt is still closing-busy, so it fails after the pause:
      // a failure of an abandoned run that already reported, not reported.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(reported, hasLength(1));
      w.device('a').closing = false;
    },
  );

  test(
    'without onFailure a run reports again when the reason changes',
    () async {
      final (a, _) = await suspended();
      final reported = <FlutterErrorDetails>[];
      final old = FlutterError.onError;
      FlutterError.onError = reported.add;
      addTearDown(() => FlutterError.onError = old);
      final l = AnySyncLifecycle(a, androidDelay: const Duration(hours: 1));
      addTearDown(l.stop);
      w.device('a').closing = true;
      l.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await until(() => reported.isNotEmpty);
      w.device('a').busyMessage = 'locked by another process';
      await until(() => reported.length >= 2);
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(reported, hasLength(2));
      expect(
        reported.last.exception,
        isA<AnySyncBusyException>().having(
          (e) => e.reason,
          'reason',
          AnySyncBusyReason.lockedByAnotherProcess,
        ),
      );
      w.device('a').closing = false;
      await until(() => w.device('a').isOpen);
    },
  );

  test('a failure of an abandoned run schedules nothing: the new run backs '
      'off from its own first failure', () async {
    debugLifecycleRetryBase = const Duration(milliseconds: 800);
    // Each attempt fails at the first busy poll past the 300 ms wait, about
    // 500 ms after it starts (the polls are 250 ms apart): long after the
    // pause.
    const wait = Duration(milliseconds: 300);
    final (_, l) = await suspended(wait: wait);
    w.device('a').closing = true;
    final starts = w.net.openStarts;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => w.net.openStarts > starts);
    l.didChangeAppLifecycleState(AppLifecycleState.paused);
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    // The abandoned attempt, the new run's first, and its first retry.
    await until(() => at.length >= 3);
    w.device('a').closing = false;
    // Its retry waits the base (800 ms) and fails about 500 ms later, a
    // gap of about 1.3 s; had the abandoned failure counted, it would wait
    // twice the base, and an attempt never fails before its wait: at least
    // 2 x 800 + 300 ms.
    final gap = at[2].difference(at[1]);
    expect(gap, lessThan(debugLifecycleRetryBase * 2 + wait));
  });

  test('without onFailure an abandoned run that reported nothing reports '
      'its first failure', () async {
    // The first attempt fails after 500 ms, long after the pause below,
    // whatever the load: its failure always lands on the abandoned path.
    final (a, _) = await suspended(wait: const Duration(milliseconds: 500));
    final reported = <FlutterErrorDetails>[];
    var paused = false;
    var reportedAfterPause = false;
    final old = FlutterError.onError;
    FlutterError.onError = (d) {
      reportedAfterPause = paused;
      reported.add(d);
    };
    addTearDown(() => FlutterError.onError = old);
    final l = AnySyncLifecycle(a, androidDelay: const Duration(hours: 1));
    addTearDown(l.stop);
    w.device('a').closing = true;
    final starts = w.net.openStarts;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    // Paused while the run's very first attempt is still in flight.
    await until(() => w.net.openStarts > starts);
    l.didChangeAppLifecycleState(AppLifecycleState.paused);
    paused = true;
    await until(() => reported.isNotEmpty);
    expect(reportedAfterPause, isTrue, reason: 'the abandoned path ran');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(reported, hasLength(1));
    w.device('a').closing = false;
  });

  test('a change of cause behind the same exception type is a new kind', () {
    String kindOf(Object e) => lifecycleFailureKind(e);
    AnySyncException shim(int status, String op) => AnySyncException(
      'x',
      retryable: true,
      cause: AnyShimException(op, status, 'm'),
    );
    expect(
      kindOf(shim(AnyShimStatus.io.code, 'a')),
      isNot(kindOf(shim(AnyShimStatus.timeout.code, 'a'))),
    );
    expect(
      kindOf(shim(AnyShimStatus.io.code, 'a')),
      kindOf(shim(AnyShimStatus.io.code, 'b')),
    );
  });

  test('without onFailure a new run reports its first failure even of the '
      'kind the previous run reported', () async {
    final (a, _) = await suspended();
    final reported = <FlutterErrorDetails>[];
    final old = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = old);
    final l = AnySyncLifecycle(a, androidDelay: const Duration(hours: 1));
    addTearDown(l.stop);
    w.device('a').closing = true;
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => reported.isNotEmpty);
    l.didChangeAppLifecycleState(AppLifecycleState.paused);
    // Let any attempt still in flight from the first run end.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(reported, hasLength(1));
    l.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await until(() => reported.length >= 2);
    expect(reported, hasLength(2));
    w.device('a').closing = false;
    await until(() => w.device('a').isOpen);
  });
}
