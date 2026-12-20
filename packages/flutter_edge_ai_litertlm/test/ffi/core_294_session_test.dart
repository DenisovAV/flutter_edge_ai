// What core 2.9.4 asks of a native session: how a turn ended, its numbers,
// the thinking budget, the repetition penalty, video, a tool choice for one
// message, a copy of the session and the tokens in its context.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:flutter_edge_ai_litertlm/src/thinking_token_budget.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

import 'ffi_test_support.dart';

/// A conversation that answers "ok" and ends its stream as LiteRT-LM does.
class _Handle implements ConversationHandle, ConversationStateAccess {
  _Handle({this.finishReason = 'stop', this.end, this.benchmark});

  final String? finishReason;
  final NativeLastTurnEnd? end;
  final NativeBenchmark? benchmark;

  /// What the conversation holds.
  int held = 40;
  Object? countFailure;
  final sends = <({Map<String, Object?> message, SendOptions options})>[];

  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) async* {
    sends.add((
      message: jsonDecode(messageJson) as Map<String, Object?>,
      options: options,
    ));
    yield '{"role":"assistant","content":[{"type":"text","text":"ok"}]}';
    if (finishReason case final reason?) {
      yield '{"role":"assistant","finish_reason":"$reason"}';
    }
  }

  @override
  Future<int> kvTokenCount() async {
    if (countFailure case final failure?) throw failure;
    return held;
  }

  @override
  Future<int?> tokenCount(String text) async => text.length;

  @override
  NativeBenchmark? getNativeBenchmark() => benchmark;

  @override
  NativeLastTurnEnd? get lastTurnEnd => end;

  @override
  int? get lastTurnCode => null;

  @override
  BenchmarkInfo getSessionMetrics() => const BenchmarkInfo();

  @override
  void cancelGeneration() {}

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _weather = lm.Tool(name: 'get_weather', description: 'The weather');

FfiInferenceModelSession _session(
  _Handle handle, {
  ModelType modelType = ModelType.gemma4,
  int? maxOutputTokens,
  bool enableThinking = false,
  int? thinkingTokenBudget,
  lm.RepetitionPenaltyConfig? repetitionPenalty,
  bool supportVideo = false,
  List<lm.Tool> tools = const [],
  lm.ToolChoice? userTurnToolChoice,
  String? toolChoiceRefusal,
}) {
  final session = ffiSessionForHandle(
    handle: handle,
    modelType: modelType,
    fileType: ModelFileType.litertlm,
    supportImage: supportVideo,
    supportAudio: false,
    supportVideo: supportVideo,
    maxOutputTokens: maxOutputTokens,
    enableThinking: enableThinking,
    thinkingTokenBudget: thinkingTokenBudget,
    repetitionPenalty: repetitionPenalty,
    tools: tools,
    userTurnToolChoice: userTurnToolChoice,
    toolChoiceRefusal: toolChoiceRefusal,
    onClose: () {},
  );
  addTearDown(session.close);
  return session;
}

FfiInferenceModel _model({
  ModelType modelType = ModelType.gemma4,
  int? thinkingTokenBudget,
  int? maxConcurrentSessions,
  bool supportVideo = false,
}) {
  final model = ffiModelForClient(
    ffiClient: LiteRtLmFfiClient(),
    maxTokens: 1024,
    modelType: modelType,
    activeBackend: PreferredBackend.cpu,
    supportImage: supportVideo,
    supportVideo: supportVideo,
    thinkingTokenBudget: thinkingTokenBudget,
    maxConcurrentSessions: maxConcurrentSessions,
    onClose: () {},
  );
  addTearDown(model.close);
  return model;
}

const _hi = Message(text: 'Hi', isUser: true);

// startTurn, startTurnWith and cloneSession are core's to call.
// ignore_for_file: invalid_use_of_protected_member

void main() {
  group('a turn\'s end', () {
    for (final (record, reason, cap, exact) in [
      (NativeLastTurnEnd.completed, 'stop', 64, TurnEnd.endOfSequence),
      (NativeLastTurnEnd.outputLimit, 'stop', 64, TurnEnd.outputLimit),
      (null, 'max_tokens', null, TurnEnd.contextLimit),
      (null, 'stop', null, TurnEnd.endOfSequence),
      (null, 'stop', 64, null),
      (null, null, null, null),
    ]) {
      test('record $record, finish reason $reason, cap $cap: exactly '
          '$exact', () async {
        final session = _session(
          _Handle(finishReason: reason, end: record),
          maxOutputTokens: cap,
        );
        await session.addQueryChunk(_hi);
        final turn = session.startTurn();
        expect(await turn.text.join(), 'ok');
        expect(await turn.exactEnd, exact);
      });
    }
  });

  group('a turn\'s numbers', () {
    NativeBenchmark benchmark({
      List<NativeBenchmarkTurn> prefill = const [
        (tokens: 900, tokensPerSecond: 90),
        (tokens: 20, tokensPerSecond: 100),
      ],
      List<NativeBenchmarkTurn> decode = const [
        (tokens: 300, tokensPerSecond: 5),
        (tokens: 8, tokensPerSecond: 50),
      ],
    }) => (
      initSeconds: 1,
      timeToFirstTokenSeconds: 10,
      initToFirstTokenSeconds: 11,
      prefill: prefill,
      decode: decode,
      maxNumTokens: 1024,
    );

    Future<TurnMetrics?> metricsOf(_Handle handle) async {
      final session = _session(handle);
      await session.addQueryChunk(_hi);
      final turn = session.startTurn();
      await turn.text.drain<void>();
      return turn.metrics;
    }

    test('are the last turn\'s alone', () async {
      final metrics = (await metricsOf(_Handle(benchmark: benchmark())))!;
      expect(metrics.inputTokens, 20);
      expect(metrics.outputTokens, 8);
      expect(metrics.tokensPerSecond, 50);
      // 20 tokens at 100/s and one decode step at 50/s.
      expect(metrics.timeToFirstToken, const Duration(milliseconds: 220));
    });

    test('LiteRT-LM did not measure are null, not 0', () async {
      final metrics = (await metricsOf(
        _Handle(
          benchmark: benchmark(decode: const [(tokens: 1, tokensPerSecond: 0)]),
        ),
      ))!;
      expect(metrics.outputTokens, 1);
      expect(metrics.tokensPerSecond, isNull);
      expect(metrics.timeToFirstToken, isNull);
    });

    test('are null without a record, and for a turn that did not reach its '
        'end', () async {
      expect(await metricsOf(_Handle()), isNull);
      expect(
        await metricsOf(_Handle(finishReason: null, benchmark: benchmark())),
        isNull,
      );
    });
  });

  group('the thinking budget', () {
    test('of a session replaces the engine\'s', () async {
      final model = _model(thinkingTokenBudget: 512);
      expect(model.supportsThinkingTokenBudget, isTrue);
      for (final (own, expected) in [(64, 64), (null, 512)]) {
        final session =
            await model.openSession(
                  enableThinking: true,
                  thinkingTokenBudget: own,
                )
                as FfiInferenceModelSession;
        expect(session.thinkingTokenBudget, expected);
      }
    });

    test('goes with every message', () async {
      final handle = _Handle();
      final session = _session(
        handle,
        enableThinking: true,
        thinkingTokenBudget: 64,
      );
      for (var i = 0; i < 2; i++) {
        await session.addQueryChunk(_hi);
        await session.getResponse();
      }
      expect(handle.sends.map((s) => s.options.thinkingTokenBudget), [64, 64]);
    });

    test('LiteRT-LM cannot take fails the open', () async {
      await expectLater(
        _model().openEngineSession(
          SessionRequest(
            enableThinking: true,
            thinkingTokenBudget: maxThinkingTokenBudget + 1,
          ),
        ),
        throwsArgumentError,
      );
    });
  });

  group('the repetition penalty', () {
    test('goes with every message', () async {
      final model = _model();
      expect(model.supportsRepetitionPenalty, isTrue);
      final opened =
          await model.openSession(repetitionPenalty: 1.3)
              as FfiInferenceModelSession;
      expect(opened.repetitionPenalty?.repetitionPenalty, 1.3);

      final handle = _Handle();
      final session = _session(
        handle,
        repetitionPenalty: opened.repetitionPenalty,
      );
      for (var i = 0; i < 2; i++) {
        await session.addQueryChunk(_hi);
        await session.getResponse();
      }
      expect(
        handle.sends.map((s) => s.options.repetitionPenalty?.repetitionPenalty),
        [1.3, 1.3],
      );
    });

    test('LiteRT-LM refuses fails the open', () async {
      await expectLater(
        _model().openEngineSession(SessionRequest(repetitionPenalty: 0)),
        throwsArgumentError,
      );
    });
  });

  group('video', () {
    final frames = [
      Uint8List.fromList([1]),
      Uint8List.fromList([2]),
    ];
    final clip = Message.withVideo(
      text: 'What happens?',
      frames: frames,
      fps: 2,
      isUser: true,
    );

    test(
      'goes as one part with its frames and rate, beside the text',
      () async {
        final handle = _Handle();
        final session = _session(
          handle,
          modelType: ModelType.qwen3,
          supportVideo: true,
        );
        expect(session.supportsVideoFrames, isTrue);
        await session.addQueryChunk(clip);
        await session.getResponse();
        final parts = (handle.sends.single.message['content']! as List)
            .cast<Map<String, Object?>>();
        expect(parts.singleWhere((p) => p['type'] == 'video'), {
          'type': 'video',
          'frames': [
            for (final frame in frames) {'blob': base64Encode(frame)},
          ],
          'fps': 2.0,
        });
        expect(
          parts.singleWhere((p) => p['type'] == 'text')['text'],
          contains('What happens?'),
        );

        // The next turn does not send the frames again.
        await session.addQueryChunk(_hi);
        await session.getResponse();
        expect(jsonEncode(handle.sends.last.message), isNot(contains('video')));
      },
    );

    test(
      'is refused before anything is staged by a session without it',
      () async {
        final handle = _Handle();
        final session = _session(handle);
        expect(session.supportsVideoFrames, isFalse);
        await expectLater(session.addQueryChunk(clip), throwsUnsupportedError);
        await session.addQueryChunk(_hi);
        await session.getResponse();
        expect(
          jsonEncode(handle.sends.single.message),
          isNot(contains('What')),
        );
      },
    );

    test('needs the bundle and the session\'s images', () async {
      final model = _model(modelType: ModelType.qwen3, supportVideo: true);
      expect((await model.openSession()).supportsVideoFrames, isTrue);
      expect(
        (await model.openSession(
          enableVisionModality: false,
        )).supportsVideoFrames,
        isFalse,
      );
      expect((await _model().openSession()).supportsVideoFrames, isFalse);
    });

    test('is counted as LiteRT-LM counted it once it was sent', () async {
      final model = _model(modelType: ModelType.qwen3, supportVideo: true);
      final hooks = model.createChatTurnHooks(
        model.resolveChatRequest(ChatRequest()),
      );
      final handle = _Handle()..held = 300;
      final session = _session(
        handle,
        modelType: ModelType.qwen3,
        supportVideo: true,
      );
      await session.addQueryChunk(clip);
      expect(hooks.tokenCount(session), isNull);
      await session.getResponse();
      expect(hooks.tokenCount(session), 300);
      await session.addQueryChunk(clip);
      final staged = hooks.tokenCount(session)!;
      expect(staged, greaterThan(300 + 2 * 257));

      // A count that fails leaves the reply, and the estimate to core.
      handle.countFailure = Exception('no count');
      expect(await session.getResponse(), 'ok');
      expect(hooks.tokenCount(session), isNull);
    });

    test('leaves the count of other models to core', () async {
      final model = _model();
      final hooks = model.createChatTurnHooks(
        model.resolveChatRequest(ChatRequest()),
      );
      final session = _session(_Handle());
      await session.addQueryChunk(_hi);
      await session.getResponse();
      expect(hooks.tokenCount(session), isNull);
    });
  });

  group('a tool choice for one message', () {
    for (final (options, session, expected)
        in <(TurnOptions, lm.ToolChoice?, Object)>[
          (const TurnOptions(toolChoice: ToolChoice.auto), null, 'auto'),
          (const TurnOptions(toolChoice: ToolChoice.none), null, 'none'),
          (
            const TurnOptions(toolChoice: ToolChoice.required),
            null,
            'required',
          ),
          (
            const TurnOptions(toolChoice: ToolChoice.auto),
            lm.ToolChoice.required,
            'auto',
          ),
          (
            const TurnOptions(
              toolChoice: ToolChoice.required,
              allowedTools: {'get_weather'},
            ),
            null,
            lm.ToolChoice.forcedFunction('get_weather'),
          ),
          (
            const TurnOptions(allowedTools: {'get_weather'}),
            lm.ToolChoice.required,
            lm.ToolChoice.forcedFunction('get_weather'),
          ),
          (
            const TurnOptions(allowedTools: {'get_weather'}),
            null,
            lm.ToolChoice.allowedTools(['get_weather'], required: false),
          ),
          (
            const TurnOptions(
              toolChoice: ToolChoice.required,
              allowedTools: {'get_weather', 'get_time'},
            ),
            null,
            lm.ToolChoice.allowedTools([
              'get_weather',
              'get_time',
            ], required: true),
          ),
        ]) {
      test('${options.toolChoice} ${options.allowedTools}, the session\'s '
          '${session == null ? 'auto' : 'required'}, then the session\'s '
          'again', () async {
        Future<String?> sent(
          Future<void> Function(FfiInferenceModelSession) turn,
        ) async {
          final handle = _Handle();
          final s = _session(
            handle,
            tools: [
              _weather,
              lm.Tool(name: 'get_time', description: 'The time'),
            ],
            userTurnToolChoice: session,
          );
          await s.addQueryChunk(_hi);
          await turn(s);
          await s.addQueryChunk(_hi);
          await s.getResponse();
          expect(
            handle.sends.last.options.toolChoiceJson,
            session == null ? isNull : '"required"',
          );
          return handle.sends.first.options.toolChoiceJson;
        }

        final json = await sent(
          (s) => s.startTurnWith(options).text.drain<void>(),
        );
        if (expected is lm.ToolChoice) {
          // What litertlm_dart sends for that choice itself.
          final handle = _Handle();
          final s = _session(
            handle,
            tools: [
              _weather,
              lm.Tool(name: 'get_time', description: 'The time'),
            ],
          );
          await s.conversation
              .sendMessageStream(lm.Message.user('Hi'), toolChoice: expected)
              .drain<void>();
          expect(json, handle.sends.single.options.toolChoiceJson);
          expect(json, isNotNull);
        } else {
          expect(json, '"$expected"');
        }
      });
    }

    for (final (why, session) in [
      (
        'a model that reads its tools from a prompt',
        () => _session(
          _Handle(),
          modelType: ModelType.gemmaIt,
          tools: [_weather],
        ),
      ),
      ('a session opened without the tools', () => _session(_Handle())),
      (
        'a host LiteRT-LM constrains nothing on',
        () => _session(
          _Handle(),
          tools: [_weather],
          toolChoiceRefusal: 'not on this bundle',
        ),
      ),
    ]) {
      test(
        'is refused at once for $why, and the message stays queued',
        () async {
          final s = session();
          await s.addQueryChunk(_hi);
          for (final choice in ToolChoice.values) {
            expect(
              () => s.startTurnWith(TurnOptions(toolChoice: choice)),
              throwsUnsupportedError,
            );
          }
          expect(await s.getResponse(), 'ok');
          final handle = conversationHandle(s.conversation) as _Handle;
          expect(jsonEncode(handle.sends.single.message), contains('Hi'));
          expect(handle.sends.single.options.toolChoiceJson, isNull);
        },
      );
    }
  });

  group('a copy of a session', () {
    test('counts against the cap, is listed, and carries the queued '
        'messages and the options', () async {
      final model = _model(maxConcurrentSessions: 2);
      final session =
          await model.openSession(
                maxOutputTokens: 9,
                enableThinking: true,
                thinkingTokenBudget: 64,
                repetitionPenalty: 1.2,
              )
              as FfiInferenceModelSession;
      await session.addQueryChunk(_hi);
      final copy = await session.cloneSession() as FfiInferenceModelSession;
      expect(model.engineSessions, containsAll([session, copy]));
      expect(copy.conversation, isNot(same(session.conversation)));
      expect(copy.maxOutputTokens, 9);
      expect(copy.thinkingTokenBudget, 64);
      expect(copy.repetitionPenalty, same(session.repetitionPenalty));
      await expectLater(session.cloneSession(), throwsStateError);
      await expectLater(copy.cloneSession(), throwsStateError);

      await session.close();
      expect(model.engineSessions, [copy]);
      // The copy makes copies of its own.
      final second = await copy.cloneSession();
      expect(model.engineSessions, hasLength(2));
      await second.close();
    });

    test(
      'through a chat: the queued message and the history are in both',
      () async {
        final chat = await _model().openChat();
        await chat.addQueryChunk(_hi);
        final copy = await chat.clone();
        expect(copy.fullHistory.map((m) => m.text), ['Hi']);
        expect(copy.session, isNot(same(chat.session)));
        await chat.close();
        await copy.addQueryChunk(const Message(text: 'there', isUser: true));
        expect(copy.fullHistory, hasLength(2));
        expect(chat.fullHistory, hasLength(1));
      },
    );

    test('sends what was queued, as the original does', () async {
      final (own, other) = (_Handle(), _Handle());
      final session = _session(
        own,
        modelType: ModelType.qwen3,
        supportVideo: true,
      );
      await session.addQueryChunk(
        Message.withImage(
          text: 'Compare.',
          imageBytes: Uint8List.fromList([7]),
          isUser: true,
        ),
      );
      await session.addQueryChunk(
        Message.withVideo(
          text: 'And this?',
          frames: [
            Uint8List.fromList([1]),
          ],
          isUser: true,
        ),
      );
      final copy = session.copyOver(conversationForTest(other), onClose: () {});
      addTearDown(copy.close);
      await session.getResponse();
      await copy.getResponse();
      final sent = jsonEncode(own.sends.single.message);
      expect(sent, allOf(contains('Compare.'), contains('And this?')));
      expect(sent, allOf(contains('"image"'), contains('"video"')));
      expect(jsonEncode(other.sends.single.message), sent);
    });

    test('is refused by a session without a model behind it', () async {
      await expectLater(
        _session(_Handle()).cloneSession(),
        throwsUnsupportedError,
      );
    });
  });

  group('the tokens in the context', () {
    test('are LiteRT-LM\'s count', () async {
      expect(await _session(_Handle()..held = 77).contextTokens(), 77);
    });

    test('are null in a session that replays its history', () async {
      final session = await _model().openSession();
      expect(await session.contextTokens(), isNull);
    });

    test('are a StateError after close', () async {
      final session = _session(_Handle());
      await session.close();
      await expectLater(session.contextTokens(), throwsStateError);
    });
  });
}
