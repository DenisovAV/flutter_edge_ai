// How a MediaPipe mobile turn ends, as core's chat reads it: a native start
// that fails is the turn's error (it used to leave the turn waiting), a stop
// keeps the partial reply even when the native cancel arrives as an error
// (iOS), and a close the consumer did not ask for is TurnEnd.closed.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_mediapipe/pigeon.g.dart';
import 'package:flutter_edge_ai_mediapipe/src/mobile/mobile_inference_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mutex/mutex.dart';

const _prefix = 'dev.flutter.pigeon.flutter_gemma_mediapipe.PlatformService.';

final _messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// Answers the pigeon call [method]: [error] as a platform error, else void.
void _answer(String method, {PlatformException? error, void Function()? then}) {
  const codec = PlatformService.pigeonChannelCodec;
  _messenger.setMockMessageHandler('$_prefix$method', (message) async {
    then?.call();
    if (error != null) {
      return codec.encodeMessage(<Object?>[
        error.code,
        error.message,
        error.details,
      ]);
    }
    return codec.encodeMessage(<Object?>[null]);
  });
  addTearDown(() => _messenger.setMockMessageHandler('$_prefix$method', null));
}

/// The event channel's sink, once the session listens.
Future<MockStreamHandlerEventSink> _events() {
  final sink = Completer<MockStreamHandlerEventSink>();
  _messenger.setMockStreamHandler(
    eventChannel,
    MockStreamHandler.inline(
      onListen: (arguments, events) => sink.complete(events),
    ),
  );
  addTearDown(() => _messenger.setMockStreamHandler(eventChannel, null));
  return sink.future;
}

MobileInferenceModelSession _legacy({String? system}) =>
    MobileInferenceModelSession(
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.task,
      supportImage: false,
      supportAudio: false,
      systemInstruction: system,
      onClose: () {},
    );

MultiSessionMobileInferenceModelSession _open() =>
    MultiSessionMobileInferenceModelSession(
      sessionId: 9,
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.task,
      supportImage: false,
      supportAudio: false,
      systemInstruction: 'Be brief',
      generationMutex: Mutex(),
      onClose: () {},
    );

const _generate = 'generateResponseAsync';

/// Answers the pigeon call [method] after [takes]; returns the prompts sent.
List<String> _prompts(String method, {Duration takes = Duration.zero}) {
  const codec = PlatformService.pigeonChannelCodec;
  final prompts = <String>[];
  _messenger.setMockMessageHandler('$_prefix$method', (message) async {
    prompts.add((codec.decodeMessage(message)! as List).last! as String);
    await Future<void>.delayed(takes);
    return codec.encodeMessage(<Object?>[null]);
  });
  addTearDown(() => _messenger.setMockMessageHandler('$_prefix$method', null));
  return prompts;
}

// ignore: invalid_use_of_protected_member
EngineTurn _turn(InferenceModelSession session) => session.startTurn();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a cancelled turn waits up to 60 s for native, core\'s bound on a '
      'close', () {
    expect(nativeStopWait, const Duration(seconds: 60));
  });

  test('a native start that fails is the turn\'s error, not a wait', () async {
    unawaited(_events());
    _answer(
      'generateResponseAsync',
      error: PlatformException(
        code: 'busy',
        message: 'Previous invocation still processing',
      ),
    );
    final text = _legacy().getResponseAsync().toList();
    await expectLater(
      text.timeout(const Duration(seconds: 5)),
      throwsA(isA<PlatformException>()),
    );
  });

  test(
    'a stop keeps the partial reply although the native cancel arrives '
    'as an error with no end after it (iOS), and the next turn runs',
    () async {
      final events = _events();
      _answer('generateResponseAsync');
      final session = _legacy();
      _answer(
        'stopGeneration',
        then: () => events.then(
          (sink) =>
              sink.error(code: 'cancelled', message: 'MediaPipe cancelled'),
        ),
      );
      final turn = _turn(session);
      final text = turn.text.toList();
      final sink = await events;
      sink.success({'partialResult': 'Par'});
      await pumpEventQueue();
      await session.stopGeneration();
      expect(await text.timeout(const Duration(seconds: 5)), ['Par']);
      expect(await turn.end, TurnEnd.stopped);

      // The stopped turn released the session: the next one starts and ends.
      final next = _turn(session);
      final nextText = next.text.toList();
      await pumpEventQueue();
      sink
        ..success({'partialResult': 'ok'})
        ..endOfStream();
      expect(await nextText.timeout(const Duration(seconds: 5)), ['ok']);
    },
  );

  test('a failed generation ends the stream: an error, then done', () async {
    final events = _events();
    _answer('generateResponseAsync');
    final ended = Completer<List<Object>>();
    final errors = <Object>[];
    _legacy().getResponseAsync().listen(
      (_) {},
      onError: errors.add,
      onDone: () => ended.complete(errors),
    );
    (await events).error(code: 'ERROR', message: 'decode failed');
    expect(await ended.future.timeout(const Duration(seconds: 5)), [
      isA<PlatformException>(),
    ]);
  });

  test('a failed native start ends the stream after its error', () async {
    unawaited(_events());
    _answer('generateResponseAsync', error: PlatformException(code: 'busy'));
    final ended = Completer<void>();
    _legacy().getResponseAsync().listen(
      (_) {},
      onError: (_) {},
      onDone: ended.complete,
    );
    await ended.future.timeout(const Duration(seconds: 5));
  });

  test('closing an open session while its turn waits for the generation '
      'lock leaves the lock free', () async {
    unawaited(_events());
    _answer('generateResponseAsyncForSession');
    _answer('closeSessionId');
    final mutex = Mutex();
    final session = MultiSessionMobileInferenceModelSession(
      sessionId: 8,
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.task,
      supportImage: false,
      supportAudio: false,
      generationMutex: mutex,
      onClose: () {},
    );
    // Another session holds the lock.
    await mutex.acquire();
    final turn = _turn(session);
    final text = turn.text.toList();
    await pumpEventQueue();
    await session.close();
    expect(await text.timeout(const Duration(seconds: 5)), isEmpty);
    mutex.release();
    await pumpEventQueue();
    expect(mutex.isLocked, isFalse, reason: 'the closed turn took the lock');
  });

  test('a close the consumer did not ask for is TurnEnd.closed, with the '
      'partial reply kept', () async {
    final events = _events();
    _answer('generateResponseAsync');
    _answer('stopGeneration');
    _answer('closeSession');
    final session = _legacy();
    final turn = _turn(session);
    final text = turn.text.toList();
    (await events).success({'partialResult': 'Par'});
    await pumpEventQueue();
    await session.close();
    expect(await text, ['Par']);
    expect(await turn.end, TurnEnd.closed);
  });

  test('closing an open session ends its running turn as closed instead of '
      'leaving it waiting for a done that never comes', () async {
    final events = _events();
    _answer('generateResponseAsyncForSession');
    _answer('closeSessionId');
    final session = MultiSessionMobileInferenceModelSession(
      sessionId: 7,
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.task,
      supportImage: false,
      supportAudio: false,
      generationMutex: Mutex(),
      onClose: () {},
    );
    final turn = _turn(session);
    final text = turn.text.toList();
    (await events).success({'sessionId': 7, 'partialResult': 'Par'});
    await pumpEventQueue();
    await session.close();
    expect(await text.timeout(const Duration(seconds: 5)), ['Par']);
    expect(await turn.end, TurnEnd.closed);
  });

  test('a turn that runs to its end is endOfSequence', () async {
    final events = _events();
    _answer('generateResponseAsync');
    final turn = _turn(_legacy());
    final text = turn.text.toList();
    final sink = await events;
    sink
      ..success({'partialResult': 'ok'})
      ..endOfStream();
    expect(await text, ['ok']);
    expect(await turn.end, TurnEnd.endOfSequence);
  });

  for (final (lane, build, suffix)
      in <(String, InferenceModelSession Function(), String)>[
        ('legacy', () => _legacy(system: 'Be brief'), ''),
        ('open', _open, 'ToSession'),
      ]) {
    test('$lane session: a video is refused before anything changes, so the '
        'next message still carries the system instruction', () async {
      final sent = _prompts('addQueryChunk$suffix');
      final session = build();
      await expectLater(
        session.addQueryChunk(
          Message.withVideo(
            text: 'What happens?',
            frames: [
              Uint8List.fromList([1, 2, 3]),
            ],
            isUser: true,
          ),
        ),
        throwsUnsupportedError,
      );
      expect(sent, isEmpty);
      await session.addQueryChunk(const Message(text: 'Hi', isUser: true));
      expect(sent.single, contains('[System: Be brief]'));
    });

    test('$lane session: the time to the first text leaves out the input '
        'added before the turn', () async {
      final open = lane == 'open';
      _prompts('addQueryChunk$suffix', takes: const Duration(seconds: 1));
      _answer(open ? 'generateResponseAsyncForSession' : _generate);
      final session = build();
      // Adding takes a second; a getResponse-style add also never counts.
      await session.addQueryChunk(const Message(text: 'Hi', isUser: true));
      final events = _events();
      final turn = _turn(session);
      final text = turn.text.toList();
      final sink = await events;
      await pumpEventQueue();
      sink.success({if (open) 'sessionId': 9, 'partialResult': 'ok'});
      if (open) {
        sink.success({'sessionId': 9, 'partialResult': '', 'done': true});
      } else {
        sink.endOfStream();
      }
      await text;
      expect(
        (await turn.metrics)!.timeToFirstToken,
        lessThan(const Duration(seconds: 1)),
      );
    });

    test('$lane session: a cancelled turn stops native, and the next turn '
        'waits until native has ended it', () async {
      final open = lane == 'open';
      final stops = <String>[];
      final events = _events();
      _answer(open ? 'generateResponseAsyncForSession' : _generate);
      _answer(
        open ? 'stopGenerationForSession' : 'stopGeneration',
        then: () => stops.add('stop'),
      );
      final mutex = Mutex();
      final session = open
          ? MultiSessionMobileInferenceModelSession(
              sessionId: 9,
              modelType: ModelType.gemmaIt,
              fileType: ModelFileType.task,
              supportImage: false,
              supportAudio: false,
              generationMutex: mutex,
              onClose: () {},
            )
          : build();
      final turn = _turn(session);
      final first = Completer<void>();
      final sub = turn.text.listen((_) {
        if (!first.isCompleted) first.complete();
      });
      final sink = await events;
      sink.success({if (open) 'sessionId': 9, 'partialResult': 'Par'});
      await first.future;

      var cancelled = false;
      unawaited(sub.cancel().then((_) => cancelled = true));
      // The legacy stream sees a cancel at its next chunk, which a running
      // generation sends.
      if (!open) sink.success({'partialResult': 'is'});
      await pumpEventQueue();
      expect(stops, ['stop'], reason: 'native was not asked to stop');
      expect(cancelled, isFalse, reason: 'the turn ended before native did');
      if (open) {
        expect(
          mutex.isLocked,
          isTrue,
          reason: 'the lock went before native ended',
        );
      }

      // Native ends the stopped generation.
      if (open) {
        sink.success({'sessionId': 9, 'partialResult': '', 'done': true});
      } else {
        sink.endOfStream();
      }
      await pumpEventQueue();
      expect(cancelled, isTrue);
      expect(await turn.end, TurnEnd.stopped);
      if (open) expect(mutex.isLocked, isFalse);
    });

    for (final (platform, consequence) in [
      (TargetPlatform.android, 'and its generation still waits for the engine'),
      (
        TargetPlatform.iOS,
        'and is refused while it runs, or waits if its session is closed',
      ),
    ]) {
      test('$lane session on ${platform.name}: a cancelled turn waits for '
          'native to end a generation it cannot stop (a running prefill) as '
          'long as the cap, then warns with what follows', () async {
        nativeStopWait = const Duration(milliseconds: 300);
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() {
          nativeStopWait = const Duration(seconds: 60);
          debugDefaultTargetPlatformOverride = null;
        });
        final printed = <String>[];
        await runZoned(
          () async {
            final open = lane == 'open';
            final events = _events();
            _answer(open ? 'generateResponseAsyncForSession' : _generate);
            _answer(open ? 'stopGenerationForSession' : 'stopGeneration');
            final mutex = Mutex();
            final session = open
                ? MultiSessionMobileInferenceModelSession(
                    sessionId: 9,
                    modelType: ModelType.gemmaIt,
                    fileType: ModelFileType.task,
                    supportImage: false,
                    supportAudio: false,
                    generationMutex: mutex,
                    onClose: () {},
                  )
                : build();
            final turn = _turn(session);
            final first = Completer<void>();
            final sub = turn.text.listen((_) {
              if (!first.isCompleted) first.complete();
            });
            final sink = await events;
            sink.success({if (open) 'sessionId': 9, 'partialResult': 'Par'});
            await first.future;

            var cancelled = false;
            unawaited(sub.cancel().then((_) => cancelled = true));
            if (!open) sink.success({'partialResult': 'is'});
            await Future<void>.delayed(const Duration(milliseconds: 150));
            expect(cancelled, isFalse, reason: 'the wait ended before the cap');
            if (open) expect(mutex.isLocked, isTrue);
            expect(printed.where((l) => l.contains('WARNING')), isEmpty);

            await Future<void>.delayed(const Duration(milliseconds: 400));
            expect(cancelled, isTrue);
            expect(printed.where((l) => l.contains('WARNING')), [
              '[flutter_edge_ai_mediapipe] WARNING: the generation of a '
                  'cancelled turn did not end within 0.3 s; the next turn '
                  'starts $consequence',
            ]);
            if (open) expect(mutex.isLocked, isFalse);
          },
          zoneSpecification: ZoneSpecification(
            print: (self, parent, zone, line) {
              printed.add(line);
              parent.print(zone, line);
            },
          ),
        );
      });
    }

    if (lane == 'open') {
      test('open session: a cancel waits for native to take the start before '
          'it sends the stop, which would otherwise reach native first and '
          'stop nothing', () async {
        final order = <String>[];
        final events = _events();
        final start = Completer<void>();
        const codec = PlatformService.pigeonChannelCodec;
        _messenger.setMockMessageHandler(
          '${_prefix}generateResponseAsyncForSession',
          (message) async {
            order.add('start asked');
            await start.future;
            order.add('start taken');
            return codec.encodeMessage(<Object?>[null]);
          },
        );
        addTearDown(
          () => _messenger.setMockMessageHandler(
            '${_prefix}generateResponseAsyncForSession',
            null,
          ),
        );
        _answer('stopGenerationForSession', then: () => order.add('stop'));
        final turn = _turn(build());
        final sub = turn.text.listen((_) {});
        final sink = await events;
        await pumpEventQueue();
        expect(order, ['start asked']);

        unawaited(sub.cancel());
        await pumpEventQueue();
        expect(order, [
          'start asked',
        ], reason: 'the stop went before the start');
        start.complete();
        await pumpEventQueue();
        expect(order, ['start asked', 'start taken', 'stop']);
        sink.success({'sessionId': 9, 'partialResult': '', 'done': true});
        expect(await turn.end, TurnEnd.stopped);
      });

      test('open session: a start native refuses after the cancel is not '
          'stopped', () async {
        final stops = <String>[];
        unawaited(_events());
        final start = Completer<void>();
        const codec = PlatformService.pigeonChannelCodec;
        _messenger.setMockMessageHandler(
          '${_prefix}generateResponseAsyncForSession',
          (message) async {
            await start.future;
            return codec.encodeMessage(<Object?>['busy', 'refused', null]);
          },
        );
        addTearDown(
          () => _messenger.setMockMessageHandler(
            '${_prefix}generateResponseAsyncForSession',
            null,
          ),
        );
        _answer('stopGenerationForSession', then: () => stops.add('stop'));
        final turn = _turn(build());
        final sub = turn.text.listen((_) {}, onError: (Object _) {});
        await pumpEventQueue();
        final cancel = sub.cancel();
        await pumpEventQueue();
        start.complete();
        await cancel.timeout(const Duration(seconds: 2));
        expect(stops, isEmpty);
      });
    }

    if (lane == 'open') {
      test('open session: a close while a cancel waits for the start stops '
          'native before it closes the session, and ends the wait', () async {
        final order = <String>[];
        unawaited(_events());
        final start = Completer<void>();
        const codec = PlatformService.pigeonChannelCodec;
        _messenger.setMockMessageHandler(
          '${_prefix}generateResponseAsyncForSession',
          (message) async {
            await start.future;
            order.add('started');
            return codec.encodeMessage(<Object?>[null]);
          },
        );
        addTearDown(
          () => _messenger.setMockMessageHandler(
            '${_prefix}generateResponseAsyncForSession',
            null,
          ),
        );
        _answer('stopGenerationForSession', then: () => order.add('stop'));
        _answer('closeSessionId', then: () => order.add('close'));
        final session = build();
        final turn = _turn(session);
        final sub = turn.text.listen((_) {}, onError: (Object _) {});
        await pumpEventQueue();
        final cancel = sub.cancel();
        await pumpEventQueue();
        final closing = session.close();
        await pumpEventQueue();
        expect(order, isEmpty, reason: 'the close went on before the start');
        start.complete();
        await closing.timeout(const Duration(seconds: 2));
        await cancel.timeout(const Duration(seconds: 2));
        expect(order, ['started', 'stop', 'close']);
      });

      test('open session: a close during a blocking turn after a cancelled '
          'one still stops native', () async {
        final order = <String>[];
        final events = _events();
        _answer('generateResponseAsyncForSession');
        _answer('stopGenerationForSession', then: () => order.add('stop'));
        _answer('closeSessionId', then: () => order.add('close'));
        final session = build();
        // A cancelled streamed turn: its cancel sends the stop.
        final first = Completer<void>();
        final sub = _turn(session).text.listen((_) {
          if (!first.isCompleted) first.complete();
        }, onError: (Object _) {});
        final sink = await events;
        sink.success({'sessionId': 9, 'partialResult': 'Par'});
        await first.future;
        final cancel = sub.cancel();
        await pumpEventQueue();
        sink.success({'sessionId': 9, 'partialResult': '', 'done': true});
        await cancel;
        expect(order, ['stop']);
        order.clear();

        // A blocking turn that native is still generating when the close comes.
        final reply = Completer<void>();
        const codec = PlatformService.pigeonChannelCodec;
        _messenger.setMockMessageHandler(
          '${_prefix}generateResponseForSession',
          (message) async {
            await reply.future;
            return codec.encodeMessage(<Object?>['ok']);
          },
        );
        addTearDown(
          () => _messenger.setMockMessageHandler(
            '${_prefix}generateResponseForSession',
            null,
          ),
        );
        unawaited(session.getResponse().then<void>((_) {}, onError: (_) {}));
        await pumpEventQueue();
        await session.close().timeout(const Duration(seconds: 2));
        reply.complete();
        expect(order, ['stop', 'close']);
      });

      test('open session: a close during a running turn stops native before '
          'it closes the session', () async {
        final order = <String>[];
        final events = _events();
        _answer('generateResponseAsyncForSession');
        _answer(
          'stopGenerationForSession',
          error: PlatformException(code: 'no_generation'),
          then: () => order.add('stop'),
        );
        _answer('closeSessionId', then: () => order.add('close'));
        final session = build();
        final turn = _turn(session);
        final first = Completer<void>();
        turn.text.listen((_) {
          if (!first.isCompleted) first.complete();
        }, onError: (Object _) {});
        final sink = await events;
        sink.success({'sessionId': 9, 'partialResult': 'Par'});
        await first.future;
        await session.close();
        expect(order, ['stop', 'close']);
      });
    }

    test('legacy session: a close while a cancel waits for native ends the '
        'wait', () async {
      if (lane != 'legacy') return;
      final events = _events();
      _answer(_generate);
      _answer('stopGeneration');
      _answer('closeSession');
      final session = build();
      final turn = _turn(session);
      final first = Completer<void>();
      final sub = turn.text.listen((_) {
        if (!first.isCompleted) first.complete();
      });
      final sink = await events;
      sink.success({'partialResult': 'Par'});
      await first.future;
      final cancel = sub.cancel();
      sink.success({'partialResult': 'is'});
      await pumpEventQueue();
      final clock = Stopwatch()..start();
      await session.close();
      await cancel.timeout(const Duration(seconds: 10));
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('$lane session: a turn that ran to its end asks native for no '
        'stop', () async {
      final open = lane == 'open';
      final stops = <String>[];
      final events = _events();
      _answer(open ? 'generateResponseAsyncForSession' : _generate);
      _answer(
        open ? 'stopGenerationForSession' : 'stopGeneration',
        then: () => stops.add('stop'),
      );
      final turn = _turn(build());
      final text = turn.text.toList();
      final sink = await events;
      sink.success({if (open) 'sessionId': 9, 'partialResult': 'ok'});
      if (open) {
        sink.success({'sessionId': 9, 'partialResult': '', 'done': true});
      } else {
        sink.endOfStream();
      }
      expect(await text, ['ok']);
      expect(await turn.end, TurnEnd.endOfSequence);
      expect(stops, isEmpty);
    });
  }
}
