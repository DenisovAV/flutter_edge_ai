// A turn the context window refuses is a context limit, not a plain failure:
// MediaPipe either throws OUT_OF_RANGE when the async predict starts after the
// graph rejected the chunk, or settles with no text when it started before.
// The native side turns both into one code and has already put the session
// back to what it held before the turn, so the session must report
// ContextLimitException and must not replay the log to rebuild, unless the
// native session still held a replay no turn had run over: its snapshot was
// taken before that replay, so the history has to go out again.
// ignore_for_file: deprecated_member_use

import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_mediapipe/pigeon.g.dart';
import 'package:flutter_edge_ai_mediapipe/src/mobile/mobile_inference_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mutex/mutex.dart';

const _prefix = 'dev.flutter.pigeon.flutter_gemma_mediapipe.PlatformService.';

final _messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// Every pigeon call's name and arguments, in order.
final _calls = <(String, List<Object?>)>[];

/// Answers each of [methods], recording the call; [replies] gives a
/// method's return value (null otherwise).
void _record(List<String> methods, {Map<String, Object?> replies = const {}}) {
  const codec = PlatformService.pigeonChannelCodec;
  for (final method in methods) {
    _messenger.setMockMessageHandler('$_prefix$method', (message) async {
      _calls.add((
        method,
        (codec.decodeMessage(message) as List<Object?>?) ?? const [],
      ));
      return codec.encodeMessage(<Object?>[replies[method]]);
    });
    addTearDown(
      () => _messenger.setMockMessageHandler('$_prefix$method', null),
    );
  }
}

/// The event channel's sinks, one per listen: [next] is the sink of the
/// next listen (or of the current one, when a session already listens).
final class _Events {
  _Events() {
    _messenger.setMockStreamHandler(
      eventChannel,
      MockStreamHandler.inline(
        onListen: (arguments, events) {
          _current = events;
          final waiting = _waiting;
          _waiting = null;
          waiting?.complete(events);
        },
      ),
    );
    addTearDown(() => _messenger.setMockStreamHandler(eventChannel, null));
  }

  MockStreamHandlerEventSink? _current;
  Completer<MockStreamHandlerEventSink>? _waiting;

  /// The sink of the listen in progress.
  MockStreamHandlerEventSink get current => _current!;
}

/// The prompt chunks sent by [method] since index [from] of [_calls].
List<String> _chunks(String method, {int from = 0}) => [
  for (final (name, args) in _calls.skip(from))
    if (name == method) args.last as String,
];

const _q1 = Message(text: 'Q1', isUser: true);
const _q2 = Message(text: 'Q2', isUser: true);

const _refusal =
    'Input is too long for the model to process: '
    'current_step(449) + input_size(94) was not less than maxTokens(512)';

/// Answers the blocking [method] with [replies] in order, one per call: a
/// string is the model's reply, a `(code, message)` record a host failure.
void _replyInTurn(String method, List<Object> replies) {
  const codec = PlatformService.pigeonChannelCodec;
  var call = 0;
  _messenger.setMockMessageHandler('$_prefix$method', (message) async {
    _calls.add((method, const []));
    final reply = replies[call++];
    // Pigeon carries a host-side failure as [code, message, details].
    return codec.encodeMessage(switch (reply) {
      (String code, String message) => <Object?>[code, message, null],
      _ => <Object?>[reply],
    });
  });
  addTearDown(() => _messenger.setMockMessageHandler('$_prefix$method', null));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(_calls.clear);

  group('createSession session', () {
    late int recreated;
    MobileInferenceModelSession session() => MobileInferenceModelSession(
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.task,
      onClose: () {},
      systemInstruction: 'Be brief',
      supportImage: false,
      recreateNative: () async => recreated++,
    );

    setUp(() {
      recreated = 0;
      _record(
        [
          'addQueryChunk',
          'addImage',
          'generateResponse',
          'generateResponseAsync',
          'stopGeneration',
          'closeSession',
        ],
        replies: {'generateResponse': 'A1'},
      );
    });

    test('a refused turn ends the stream with ContextLimitException and '
        'does not replay the log', () async {
      final events = _Events();
      final s = session();
      await s.addQueryChunk(_q1);
      final before = _calls.length;

      final text = s.getResponseAsync().toList();
      await pumpEventQueue();
      events.current.error(code: 'CONTEXT_LIMIT', message: _refusal);

      await expectLater(text, throwsA(isA<ContextLimitException>()));
      await pumpEventQueue();

      // The native side restored itself: no rebuild, no replay.
      expect(recreated, 0);
      expect(_chunks('addQueryChunk', from: before), isEmpty);
    });

    test('a blocking refusal is a ContextLimitException too, and the next '
        'turn still carries the system instruction', () async {
      _Events();
      _messenger.setMockMessageHandler('${_prefix}generateResponse', (
        message,
      ) async {
        const codec = PlatformService.pigeonChannelCodec;
        _calls.add(('generateResponse', const []));
        // Pigeon carries a host-side failure as [code, message, details].
        return codec.encodeMessage(<Object?>['CONTEXT_LIMIT', _refusal, null]);
      });
      final s = session();
      await s.addQueryChunk(_q1);

      await expectLater(s.getResponse(), throwsA(isA<ContextLimitException>()));
      expect(recreated, 0);

      final before = _calls.length;
      await s.addQueryChunk(_q2);
      expect(
        _chunks('addQueryChunk', from: before).single,
        contains('[System: Be brief]'),
      );
    });
    test('a refusal after a rebuild replays the history again: the native '
        'snapshot predates the replay', () async {
      _Events();
      _replyInTurn('generateResponse', [
        'A1',
        ('ERROR', 'decode failed'),
        ('CONTEXT_LIMIT', _refusal),
      ]);
      final s = session();
      expect(await s.getResponse(message: _q1), 'A1');
      final history = _chunks('addQueryChunk');

      // An ordinary failure: rebuilt, and the history replayed into the new
      // native session, whose snapshot is taken before the replay.
      await expectLater(s.getResponse(message: _q2), throwsA(anything));
      expect(recreated, 1);

      // The next turn is refused natively. The native side goes back to the
      // snapshot, which holds nothing, so the history has to go out again.
      final before = _calls.length;
      await expectLater(
        s.getResponse(message: _q2),
        throwsA(isA<ContextLimitException>()),
      );
      expect(recreated, 2);
      // The refused turn's own chunk, then the history it lost.
      expect(_chunks('addQueryChunk', from: before), [
        contains('Q2'),
        ...history,
        contains('A1'),
      ]);
    });

    test('a refused turn that staged nothing after a rebuild replays the '
        'history again', () async {
      _Events();
      _replyInTurn('generateResponse', [
        'A1',
        ('ERROR', 'decode failed'),
        ('CONTEXT_LIMIT', _refusal),
      ]);
      final s = session();
      await s.getResponse(message: _q1);
      final history = _chunks('addQueryChunk');
      await expectLater(s.getResponse(message: _q2), throwsA(anything));
      expect(recreated, 1);

      // No input of its own: the generation runs over the replay alone.
      final before = _calls.length;
      await expectLater(s.getResponse(), throwsA(isA<ContextLimitException>()));
      expect(recreated, 2);
      expect(_chunks('addQueryChunk', from: before), [
        ...history,
        contains('A1'),
      ]);
    });

    test(
      'a refusal after a kept turn on a rebuilt session replays nothing',
      () async {
        _Events();
        _replyInTurn('generateResponse', [
          'A1',
          ('ERROR', 'decode failed'),
          'A2',
          ('CONTEXT_LIMIT', _refusal),
        ]);
        final s = session();
        await s.getResponse(message: _q1);
        await expectLater(s.getResponse(message: _q2), throwsA(anything));
        expect(recreated, 1);
        // This turn ran over the replay, so the next snapshot holds it.
        await s.getResponse(message: _q2);

        final before = _calls.length;
        await expectLater(
          s.getResponse(message: _q1),
          throwsA(isA<ContextLimitException>()),
        );
        expect(recreated, 1);
        // Only the refused turn's own chunk: nothing replayed after it.
        expect(_chunks('addQueryChunk', from: before), ['Q1']);
      },
    );
  });

  group('openSession session', () {
    late int recreated;
    MultiSessionMobileInferenceModelSession session() =>
        MultiSessionMobileInferenceModelSession(
          sessionId: 3,
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.task,
          supportImage: false,
          supportAudio: false,
          generationMutex: Mutex(),
          onClose: () {},
          systemInstruction: 'Be brief',
          recreateNative: () async => recreated++,
        );

    setUp(() {
      recreated = 0;
      _record([
        'addQueryChunkToSession',
        'generateResponseAsyncForSession',
        'stopGenerationForSession',
        'closeSessionId',
      ]);
    });

    test('a tagged CONTEXT_LIMIT ends the turn as a context limit, without a '
        'rebuild', () async {
      final events = _Events();
      final s = session();
      await s.addQueryChunk(_q1);
      final before = _calls.length;

      // ignore: invalid_use_of_protected_member
      final turn = s.startTurn();
      final text = turn.text.toList();
      await pumpEventQueue();
      events.current.success({
        'code': 'CONTEXT_LIMIT',
        'message': _refusal,
        'sessionId': 3,
      });

      await expectLater(text, throwsA(isA<ContextLimitException>()));
      await pumpEventQueue();

      expect(recreated, 0);
      expect(_chunks('addQueryChunkToSession', from: before), isEmpty);
      // The generation lock is free again: a second turn gets to the platform.
      final second = s.getResponseAsync().listen(null);
      await pumpEventQueue();
      expect(
        _calls.where((c) => c.$1 == 'generateResponseAsyncForSession'),
        hasLength(2),
      );
      await second.cancel();
    });

    test('a blocking refusal on a session is a ContextLimitException too, '
        'without a rebuild', () async {
      _Events();
      _messenger.setMockMessageHandler('${_prefix}generateResponseForSession', (
        message,
      ) async {
        const codec = PlatformService.pigeonChannelCodec;
        _calls.add(('generateResponseForSession', const []));
        // Pigeon carries a host-side failure as [code, message, details].
        return codec.encodeMessage(<Object?>['CONTEXT_LIMIT', _refusal, null]);
      });
      addTearDown(
        () => _messenger.setMockMessageHandler(
          '${_prefix}generateResponseForSession',
          null,
        ),
      );
      final s = session();
      await s.addQueryChunk(_q1);
      final before = _calls.length;

      await expectLater(s.getResponse(), throwsA(isA<ContextLimitException>()));

      // The native side restored itself: no rebuild, no replay.
      expect(recreated, 0);
      expect(_chunks('addQueryChunkToSession', from: before), isEmpty);
    });

    test('a refused turn ends as TurnEnd.contextLimit', () async {
      final events = _Events();
      final s = session();
      await s.addQueryChunk(_q1);

      final turn = s.startTurn();
      final text = turn.text.toList();
      await pumpEventQueue();
      events.current.success({
        'code': 'CONTEXT_LIMIT',
        'message': _refusal,
        'sessionId': 3,
      });

      await expectLater(text, throwsA(isA<ContextLimitException>()));
      // Core reads the pair: the text fails with the refusal and the turn says
      // why, so it takes the turn back instead of keeping an empty reply.
      expect(await turn.end, TurnEnd.contextLimit);
    });

    test('a refusal after a rebuild replays the history again: the native '
        'snapshot predates the replay', () async {
      _Events();
      _replyInTurn('generateResponseForSession', [
        'A1',
        ('ERROR', 'decode failed'),
        ('CONTEXT_LIMIT', _refusal),
      ]);
      final s = session();
      expect(await s.getResponse(message: _q1), 'A1');
      final history = _chunks('addQueryChunkToSession');

      await expectLater(s.getResponse(message: _q2), throwsA(anything));
      expect(recreated, 1);

      final before = _calls.length;
      await expectLater(
        s.getResponse(message: _q2),
        throwsA(isA<ContextLimitException>()),
      );
      expect(recreated, 2);
      // The refused turn's own chunk, then the history it lost.
      expect(_chunks('addQueryChunkToSession', from: before), [
        contains('Q2'),
        ...history,
        contains('A1'),
      ]);
    });

    test(
      'a tagged CONTEXT_LIMIT after a rebuild replays the history again',
      () async {
        final events = _Events();
        _replyInTurn('generateResponseForSession', [
          'A1',
          ('ERROR', 'decode failed'),
        ]);
        final s = session();
        await s.getResponse(message: _q1);
        final history = _chunks('addQueryChunkToSession');
        await expectLater(s.getResponse(message: _q2), throwsA(anything));
        expect(recreated, 1);

        await s.addQueryChunk(_q2);
        final before = _calls.length;
        final text = s.getResponseAsync().toList();
        await pumpEventQueue();
        events.current.success({
          'code': 'CONTEXT_LIMIT',
          'message': _refusal,
          'sessionId': 3,
        });

        await expectLater(text, throwsA(isA<ContextLimitException>()));
        expect(recreated, 2);
        expect(_chunks('addQueryChunkToSession', from: before), [
          ...history,
          contains('A1'),
        ]);
      },
    );

    test('a plain ERROR is still a plain failure, and it is taken back by '
        'rebuilding', () async {
      final events = _Events();
      final s = session();
      await s.addQueryChunk(_q1);

      // ignore: invalid_use_of_protected_member
      final turn = s.startTurn();
      final text = turn.text.toList();
      await pumpEventQueue();
      events.current.success({
        'code': 'ERROR',
        'message': 'decode failed',
        'sessionId': 3,
      });

      await expectLater(text, throwsA(anything));
      await pumpEventQueue();
      expect(recreated, 1);
    });
  });
}
