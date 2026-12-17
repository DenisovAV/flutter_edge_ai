// A turn the context window refuses is a context limit, not a plain failure:
// MediaPipe either throws OUT_OF_RANGE when the async predict starts after the
// graph rejected the chunk, or settles with no text when it started before.
// The native side turns both into one code and has already put the session
// back to what it held before the turn, so the session must report
// ContextLimitException and must not replay the log to rebuild.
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(_calls.clear);

  group('createSession session', () {
    late int recreated;
    MobileInferenceModelSession session({int? maxTokens}) =>
        MobileInferenceModelSession(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.task,
          onClose: () {},
          systemInstruction: 'Be brief',
          maxTokens: maxTokens,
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
          'sizeInTokens',
        ],
        replies: {'generateResponse': 'A1', 'sizeInTokens': 5},
      );
    });

    test('a refused turn ends the stream with ContextLimitException and '
        'does not replay the log', () async {
      final events = _Events();
      final s = session(maxTokens: 4);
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
      expect(_calls.where((call) => call.$1 == 'sizeInTokens'), isEmpty);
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

    test('a blocking prompt that reaches maxTokens is taken back before the '
        'native blocking call', () async {
      _Events();
      final s = session(maxTokens: 5);
      await s.addQueryChunk(_q1);

      await expectLater(s.getResponse(), throwsA(isA<ContextLimitException>()));

      final countCall = _calls.singleWhere((call) => call.$1 == 'sizeInTokens');
      expect(countCall.$2.single, contains('[System: Be brief]'));
      expect(countCall.$2.single, contains('Q1'));
      expect(_calls.where((call) => call.$1 == 'generateResponse'), isEmpty);
      expect(recreated, 1);
    });

    test('a blocking prompt below maxTokens reaches MediaPipe', () async {
      _Events();
      final s = session(maxTokens: 6);
      await s.addQueryChunk(_q1);

      await expectLater(s.getResponse(), completion('A1'));
      expect(
        _calls.where((call) => call.$1 == 'generateResponse'),
        hasLength(1),
      );
      expect(recreated, 0);
    });
  });

  group('openSession session', () {
    late int recreated;
    MultiSessionMobileInferenceModelSession session({int? maxTokens}) =>
        MultiSessionMobileInferenceModelSession(
          sessionId: 3,
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.task,
          supportImage: false,
          supportAudio: false,
          generationMutex: Mutex(),
          onClose: () {},
          systemInstruction: 'Be brief',
          maxTokens: maxTokens,
          recreateNative: () async => recreated++,
        );

    setUp(() {
      recreated = 0;
      _record(
        [
          'addQueryChunkToSession',
          'generateResponseForSession',
          'generateResponseAsyncForSession',
          'stopGenerationForSession',
          'closeSessionId',
          'sizeInTokensForSession',
        ],
        replies: {
          'generateResponseForSession': 'A1',
          'sizeInTokensForSession': 5,
        },
      );
    });

    test('a tagged CONTEXT_LIMIT ends the turn as a context limit, without a '
        'rebuild', () async {
      final events = _Events();
      final s = session(maxTokens: 5);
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
      expect(
        _calls.where((call) => call.$1 == 'sizeInTokensForSession'),
        isEmpty,
      );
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

    test('a blocking prompt that reaches maxTokens is taken back before the '
        'native blocking call', () async {
      _Events();
      final s = session(maxTokens: 5);
      await s.addQueryChunk(_q1);

      await expectLater(s.getResponse(), throwsA(isA<ContextLimitException>()));

      final countCall = _calls.singleWhere(
        (call) => call.$1 == 'sizeInTokensForSession',
      );
      expect(countCall.$2.last, contains('[System: Be brief]'));
      expect(countCall.$2.last, contains('Q1'));
      expect(
        _calls.where((call) => call.$1 == 'generateResponseForSession'),
        isEmpty,
      );
      expect(recreated, 1);
    });

    test('a blocking prompt below maxTokens reaches MediaPipe', () async {
      _Events();
      final s = session(maxTokens: 6);
      await s.addQueryChunk(_q1);

      await expectLater(s.getResponse(), completion('A1'));
      expect(
        _calls.where((call) => call.$1 == 'generateResponseForSession'),
        hasLength(1),
      );
      expect(recreated, 0);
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
