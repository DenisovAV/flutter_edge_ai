// Core's backend fallback (engine SPI): `initializeWithBackendFallback` tries
// an engine's backends in order, says each step in a release-visible line and
// throws `BackendInitException` with every attempt; the engine supplies what
// is its own (which failures skip, which are fatal, the wording of a skip).
import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Runs [body] with `edgeAiLog` muted; what it printed reached `print`
/// itself, the one channel a release build keeps.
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
      Object Function(PreferredBackend, Object, StackTrace)? fatalError,
      bool Function(Object)? isAttemptFailure,
      String Function(PreferredBackend)? wireName,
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
        shutdownClient: (client) {
          events.add('shutdown#${client.index}');
          client.isShutdown = true;
        },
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
        'init#1 gpu',
        'shutdown#1',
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
      StackTrace? thrown;
      StackTrace? last;
      try {
        await run(const [PreferredBackend.cpu], [], (_, _) async {
          try {
            throw Exception('cpu');
          } catch (e, st) {
            last = st;
            rethrow;
          }
        });
      } catch (_, st) {
        thrown = st;
      }
      expect('$thrown', '$last');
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
      await expectLater(
        run(
          const [PreferredBackend.gpu, PreferredBackend.cpu],
          events,
          (_, _) async => throw fatal,
          isFatal: (e) => identical(e, fatal),
        ),
        throwsA(same(fatal)),
      );
      expect(events, ['init#0 gpu', 'shutdown#0']);

      await expectLater(
        run(
          const [PreferredBackend.gpu, PreferredBackend.cpu],
          [],
          (_, _) async => throw fatal,
          isFatal: (e) => identical(e, fatal),
          fatalError: (backend, error, st) => StateError('mapped $backend'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('gpu'),
          ),
        ),
      );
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
      expect(events, ['init#0 npu', 'shutdown#0', 'init#1 cpu']);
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

    test('no backends is a StateError', () async {
      await expectLater(run(const [], [], (_, _) async {}), throwsStateError);
    });
  });
}
