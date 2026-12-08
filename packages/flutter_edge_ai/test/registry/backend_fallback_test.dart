// Core's backend fallback (engine SPI): `initializeWithBackendFallback` tries
// an engine's backends in order, says each step in a release-visible line and
// throws `BackendInitException` with every attempt; the engine supplies what
// is its own (which failures skip, which are fatal, the wording of a skip).
import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Runs [body] and returns what it printed: `print` is the one channel a
/// release build keeps (`edgeAiLog`, muted here, is not).
Future<List<String>> _printed(Future<void> Function() body) async {
  final printed = <String>[];
  final level = edgeAiLogLevel;
  edgeAiLogLevel = EdgeAiLogLevel.none;
  try {
    await runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        print: (_, _, _, line) => printed.add(line),
      ),
    );
  } finally {
    edgeAiLogLevel = level;
  }
  return printed;
}

class _Client {
  _Client(this.events, this.index);

  final List<String> events;
  final int index;
  bool isShutdown = false;
}

void main() {
  _subclassingCompiles();

  group('BackendInitException', () {
    test('requires at least one attempt', () {
      expect(
        () => BackendInitException(attempts: const []),
        throwsArgumentError,
      );
    });

    test('keeps its attempts in order, unmodifiable, and names the last', () {
      final st = StackTrace.current;
      final e = BackendInitException(
        attempts: [
          BackendInitAttemptFailure(
            backend: PreferredBackend.gpu,
            error: 'gpu broke',
            stackTrace: st,
          ),
          BackendInitAttemptFailure(
            backend: PreferredBackend.cpu,
            error: 'cpu broke',
            stackTrace: st,
          ),
        ],
      );
      expect(e.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
      expect(e.lastAttempt.error, 'cpu broke');
      expect(() => e.attempts.add(e.attempts.first), throwsUnsupportedError);
      expect('$e', allOf(contains('gpu broke'), contains('cpu broke')));
      expect('${e.attempts.first}', 'gpu: gpu broke');
    });

    test('one attempt says which backend did not load', () {
      final e = BackendInitException(
        attempts: [
          BackendInitAttemptFailure(
            backend: PreferredBackend.npu,
            error: 'no dispatch',
            stackTrace: StackTrace.empty,
          ),
        ],
      );
      expect('$e', contains('did not load on npu'));
    });
  });

  group('initializeWithBackendFallback', () {
    Future<({_Client client, PreferredBackend activeBackend})> run(
      List<PreferredBackend> backends,
      List<String> events,
      Future<void> Function(_Client client, PreferredBackend backend) init, {
      bool Function(PreferredBackend, Object)? skipAttempt,
      String Function(PreferredBackend, Object, List<PreferredBackend>)?
      skipNotice,
      bool Function(Object)? isFatal,
      Object Function(
        PreferredBackend,
        Object,
        StackTrace,
        List<BackendInitAttemptFailure>,
      )?
      fatalError,
      bool Function(Object)? isAttemptFailure,
      String Function(PreferredBackend)? wireName,
      Iterable<BackendInitAttemptFailure> priorAttempts = const [],
      Set<int> shutdownThrows = const {},
    }) {
      var created = 0;
      return initializeWithBackendFallback<_Client>(
        backends: backends,
        logTag: '[Test]',
        createClient: () => _Client(events, created++),
        initializeClient: (client, backend) {
          events.add('init#${client.index} ${backend.name}');
          return init(client, backend);
        },
        // Asynchronous, as a real engine's close is: `shutdown-done` lands
        // only if the loop awaits it before the next attempt.
        shutdownClient: (client) async {
          events.add('shutdown#${client.index}');
          await Future<void>.delayed(Duration.zero);
          client.isShutdown = true;
          events.add('shutdown-done#${client.index}');
          if (shutdownThrows.contains(client.index)) {
            throw StateError('close#${client.index} broke');
          }
        },
        priorAttempts: priorAttempts,
        skipAttempt: skipAttempt,
        skipNotice: skipNotice,
        isFatal: isFatal,
        fatalError: fatalError,
        isAttemptFailure: isAttemptFailure,
        wireName: wireName,
      );
    }

    test('returns the first backend that initializes, after shutting down '
        'each failed one before the next starts', () async {
      final events = <String>[];
      final result = await run(
        const [
          PreferredBackend.npu,
          PreferredBackend.gpu,
          PreferredBackend.cpu,
        ],
        events,
        (_, backend) async {
          if (backend != PreferredBackend.cpu) throw Exception('$backend');
        },
      );
      expect(result.activeBackend, PreferredBackend.cpu);
      expect(result.client.index, 2);
      expect(result.client.isShutdown, isFalse);
      expect(events, [
        'init#0 npu',
        'shutdown#0',
        'shutdown-done#0',
        'init#1 gpu',
        'shutdown#1',
        'shutdown-done#1',
        'init#2 cpu',
      ]);
    });

    test('every backend failing throws BackendInitException with every '
        'attempt, and prints one line per failure', () async {
      final events = <String>[];
      Object? error;
      final printed = await _printed(() async {
        try {
          await run(
            const [PreferredBackend.gpu, PreferredBackend.cpu],
            events,
            (_, backend) async => throw Exception('${backend.name} failed'),
          );
        } catch (e) {
          error = e;
        }
      });
      final e = error! as BackendInitException;
      expect(e.attempts.map((a) => a.backend), [
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      ]);
      expect('${e.lastAttempt.error}', contains('cpu failed'));
      expect(printed, [
        '[flutter_edge_ai] WARNING: [Test] gpu backend failed, trying the '
            'next candidate: Exception: gpu failed',
        '[flutter_edge_ai] WARNING: [Test] cpu backend failed, no candidates '
            'are left: Exception: cpu failed',
      ]);
    });

    test('throws with the last attempt\'s stack trace', () async {
      final traces = <StackTrace>[];
      StackTrace? thrown;
      try {
        await run(const [PreferredBackend.gpu, PreferredBackend.cpu], [], (
          _,
          backend,
        ) async {
          try {
            throw Exception(backend.name);
          } catch (e, st) {
            traces.add(st);
            rethrow;
          }
        });
      } catch (_, st) {
        thrown = st;
      }
      expect(traces, hasLength(2));
      expect(thrown, same(traces.last));
      expect(thrown, isNot(same(traces.first)));
    });

    test('wireName words the backends', () async {
      final printed = await _printed(() async {
        await expectLater(
          run(
            const [PreferredBackend.gpu],
            [],
            (_, _) async => throw Exception('x'),
            wireName: (b) => 'W-${b.name}',
          ),
          throwsA(isA<BackendInitException>()),
        );
      });
      expect(printed.single, contains('[Test] W-gpu backend failed'));
    });

    test('an error that is not an attempt failure propagates as it is, '
        'without shutting the client down', () async {
      final bug = AssertionError('bug');
      final events = <String>[];
      await expectLater(
        run(const [PreferredBackend.gpu, PreferredBackend.cpu], events, (
          _,
          _,
        ) async {
          throw bug;
        }),
        throwsA(same(bug)),
      );
      expect(events, ['init#0 gpu']);
    });

    test('isAttemptFailure widens what counts as a failed attempt', () async {
      final result = await run(
        const [PreferredBackend.gpu, PreferredBackend.cpu],
        [],
        (_, backend) async {
          if (backend == PreferredBackend.gpu) throw StateError('native');
        },
        isAttemptFailure: (e) => e is Exception || e is StateError,
      );
      expect(result.activeBackend, PreferredBackend.cpu);
    });

    test('a fatal error shuts the client down and is thrown as it is, or as '
        'fatalError makes it', () async {
      final events = <String>[];
      final fatal = Exception('file is broken');
      final fatalPrinted = <String>[];
      fatalPrinted.addAll(
        await _printed(
          () => expectLater(
            run(
              const [PreferredBackend.gpu, PreferredBackend.cpu],
              events,
              (_, _) async => throw fatal,
              isFatal: (e) => identical(e, fatal),
            ),
            throwsA(same(fatal)),
          ),
        ),
      );
      expect(events, ['init#0 gpu', 'shutdown#0', 'shutdown-done#0']);
      expect(fatalPrinted, isEmpty);
    });

    test('a fatal error on a later backend is mapped by fatalError, which '
        'gets the attempts so far, after the client is shut down, with the '
        'failure\'s stack', () async {
      final events = <String>[];
      final fatal = Exception('file is broken');
      StackTrace? fatalTrace;
      List<BackendInitAttemptFailure>? seen;
      StackTrace? thrownTrace;
      Object? thrown;
      try {
        await run(
          const [PreferredBackend.gpu, PreferredBackend.cpu],
          events,
          (_, backend) async {
            if (backend == PreferredBackend.gpu) throw Exception('gpu broke');
            try {
              throw fatal;
            } catch (_, st) {
              fatalTrace = st;
              rethrow;
            }
          },
          isFatal: (e) => identical(e, fatal),
          fatalError: (backend, error, st, soFar) {
            seen = soFar;
            return StateError('mapped ${backend.name}');
          },
        );
      } catch (e, st) {
        thrown = e;
        thrownTrace = st;
      }
      expect('$thrown', contains('mapped cpu'));
      expect(thrownTrace, same(fatalTrace));
      expect(seen!.map((a) => a.backend), [PreferredBackend.gpu]);
      expect(events.last, 'shutdown-done#1');
    });

    test('a skipped attempt is no attempt: the next backend runs, and the '
        'notice is the engine\'s', () async {
      final events = <String>[];
      final printed = await _printed(() async {
        final result = await run(
          const [PreferredBackend.npu, PreferredBackend.cpu],
          events,
          (_, backend) async {
            if (backend == PreferredBackend.npu) throw Exception('no npu');
          },
          skipAttempt: (backend, _) => backend == PreferredBackend.npu,
          skipNotice: (backend, error, rest) =>
              '${backend.name} skipped ($error), next ${rest.map((b) => b.name).join(",")}',
        );
        expect(result.activeBackend, PreferredBackend.cpu);
      });
      expect(printed, [
        '[flutter_edge_ai] WARNING: [Test] npu skipped (Exception: no npu), '
            'next cpu',
      ]);
      expect(events, [
        'init#0 npu',
        'shutdown#0',
        'shutdown-done#0',
        'init#1 cpu',
      ]);
    });

    test('a skip on the last backend is a failed attempt', () async {
      final error = await run(
        const [PreferredBackend.npu],
        [],
        (_, _) async => throw Exception('no npu'),
        skipAttempt: (_, _) => true,
      ).then<Object?>((_) => null, onError: (Object e) => e);
      expect(error, isA<BackendInitException>());
      expect(
        (error! as BackendInitException).attempts.single.backend,
        PreferredBackend.npu,
      );
    });

    test('a skipped backend is not among the attempts when a later one '
        'fails, and prints no failure line', () async {
      Object? error;
      final printed = await _printed(() async {
        try {
          await run(
            const [PreferredBackend.npu, PreferredBackend.cpu],
            [],
            (_, backend) async => throw Exception(backend.name),
            skipAttempt: (backend, _) => backend == PreferredBackend.npu,
          );
        } catch (e) {
          error = e;
        }
      });
      expect((error! as BackendInitException).attempts.map((a) => a.backend), [
        PreferredBackend.cpu,
      ]);
      expect(printed.where((l) => l.contains('npu backend failed')), isEmpty);
      expect(printed.first, contains('npu was requested'));
    });

    test('isAttemptFailure replaces the default', () async {
      final events = <String>[];
      final plain = Exception('not a failure here');
      await expectLater(
        run(
          const [PreferredBackend.gpu, PreferredBackend.cpu],
          events,
          (_, _) async => throw plain,
          isAttemptFailure: (e) => e is StateError,
        ),
        throwsA(same(plain)),
      );
      expect(events, ['init#0 gpu']);
    });

    test('a shutdown that throws is printed and ends the loop, keeping the '
        'attempt\'s own error', () async {
      final events = <String>[];
      Object? error;
      final printed = await _printed(() async {
        try {
          await run(
            const [PreferredBackend.gpu, PreferredBackend.cpu],
            events,
            (_, backend) async => throw Exception('${backend.name} broke'),
            shutdownThrows: {0},
          );
        } catch (e) {
          error = e;
        }
      });
      final e = error! as BackendInitException;
      expect(e.attempts.single.backend, PreferredBackend.gpu);
      expect('${e.attempts.single.error}', contains('gpu broke'));
      expect(events, isNot(contains('init#1 cpu')));
      expect(printed.join('\n'), contains('close#0 broke'));
      expect(printed.join('\n'), contains('no candidates are left'));
    });

    test('a shutdown that throws after a skip ends the loop with the skip '
        'as the attempt', () async {
      final events = <String>[];
      Object? error;
      final printed = await _printed(() async {
        error = await run(
          const [PreferredBackend.npu, PreferredBackend.cpu],
          events,
          (_, _) async => throw Exception('no npu'),
          skipAttempt: (backend, _) => backend == PreferredBackend.npu,
          shutdownThrows: {0},
        ).then<Object?>((_) => null, onError: (Object e) => e);
      });
      expect(
        printed.last,
        contains(
          'npu backend failed, no candidates are left: Exception: no npu',
        ),
      );
      expect(
        (error! as BackendInitException).attempts.single.backend,
        PreferredBackend.npu,
      );
      expect(events, isNot(contains('init#1 cpu')));
    });

    test('a shutdown that throws on a fatal error still throws the fatal '
        'error', () async {
      final fatal = Exception('file is broken');
      await expectLater(
        run(
          const [PreferredBackend.gpu, PreferredBackend.cpu],
          [],
          (_, _) async => throw fatal,
          isFatal: (e) => identical(e, fatal),
          shutdownThrows: {0},
        ),
        throwsA(same(fatal)),
      );
    });

    test('fatalError sees priorAttempts among the attempts so far', () async {
      final prior = BackendInitAttemptFailure(
        backend: PreferredBackend.npu,
        error: UnsupportedError('no npu here'),
        stackTrace: StackTrace.empty,
      );
      final fatal = Exception('file is broken');
      List<BackendInitAttemptFailure>? seen;
      await expectLater(
        run(
          const [PreferredBackend.cpu],
          [],
          (_, _) async => throw fatal,
          isFatal: (e) => identical(e, fatal),
          fatalError: (_, error, _, soFar) {
            seen = soFar;
            return error;
          },
          priorAttempts: [prior],
        ),
        throwsA(same(fatal)),
      );
      expect(seen, [same(prior)]);
    });

    test('priorAttempts come first in the exception', () async {
      final prior = BackendInitAttemptFailure(
        backend: PreferredBackend.npu,
        error: UnsupportedError('no npu here'),
        stackTrace: StackTrace.empty,
      );
      final error = await run(
        const [PreferredBackend.cpu],
        [],
        (_, _) async => throw Exception('cpu broke'),
        priorAttempts: [prior],
      ).then<Object?>((_) => null, onError: (Object e) => e);
      expect((error! as BackendInitException).attempts.map((a) => a.backend), [
        PreferredBackend.npu,
        PreferredBackend.cpu,
      ]);
    });

    test('no backends left after priorAttempts throws them at once, with '
        'the last prior attempt\'s stack', () async {
      final priorTrace = StackTrace.current;
      final prior = BackendInitAttemptFailure(
        backend: PreferredBackend.gpu,
        error: UnsupportedError('no gpu here'),
        stackTrace: priorTrace,
      );
      final events = <String>[];
      Object? error;
      StackTrace? thrownTrace;
      try {
        await run(const [], events, (_, _) async {}, priorAttempts: [prior]);
      } catch (e, st) {
        error = e;
        thrownTrace = st;
      }
      expect((error! as BackendInitException).attempts.single, same(prior));
      expect(thrownTrace, same(priorTrace));
      expect(events, isEmpty);
    });

    test('no backends and no prior attempts is an ArgumentError', () async {
      await expectLater(
        run(const [], [], (_, _) async {}),
        throwsArgumentError,
      );
    });
  });
}

// Code written against litertlm 1.23's classes keeps compiling: both are
// plain classes, so they can be extended and implemented.
class _CustomFailure extends BackendInitAttemptFailure {
  const _CustomFailure()
    : super(
        backend: PreferredBackend.cpu,
        error: 'custom',
        stackTrace: StackTrace.empty,
      );
}

class _FakeInitException implements BackendInitException {
  @override
  List<BackendInitAttemptFailure> get attempts => const [_CustomFailure()];

  @override
  BackendInitAttemptFailure get lastAttempt => attempts.last;
}

void _subclassingCompiles() {
  test('both classes can be extended and implemented', () {
    expect(_FakeInitException().lastAttempt, isA<_CustomFailure>());
  });
}
