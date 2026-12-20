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
  _Handle({
    this.finishReason = 'stop',
    this.end,
    this.benchmark,
    this.earlier,
    this.streaming,
    this.thought,
    this.callFirst = false,
    this.beforeReply,
  });

  final String? finishReason;
  final NativeLastTurnEnd? end;
  final NativeBenchmark? benchmark;

  /// The record before the first send.
  final NativeBenchmark? earlier;

  /// The record while the reply streams; [benchmark] where not given.
  final NativeBenchmark? streaming;
  bool _replied = false;

  /// A thought streamed before the answer.
  final String? thought;

  /// A tool call before the answer.
  final bool callFirst;

  /// What the model takes before its first chunk.
  final Duration? beforeReply;

  /// What the conversation holds.
  int held = 40;
  int counts = 0;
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
    if (beforeReply case final wait?) await Future<void>.delayed(wait);
    if (thought case final thought?) {
      yield '{"role":"assistant","channels":{"thought":"$thought"}}';
    }
    if (callFirst) {
      yield '{"role":"assistant","tool_calls":[{"type":"function",'
          '"function":{"name":"get_weather","arguments":{}}}]}';
    }
    yield '{"role":"assistant","content":[{"type":"text","text":"ok"}]}';
    if (finishReason case final reason?) {
      yield '{"role":"assistant","finish_reason":"$reason"}';
    }
    _replied = true;
  }

  @override
  Future<int> kvTokenCount() async {
    counts++;
    return held;
  }

  @override
  Future<int?> tokenCount(String text) async => text.length;

  @override
  NativeBenchmark? getNativeBenchmark() => sends.isEmpty
      ? earlier
      : _replied
      ? benchmark
      : streaming ?? benchmark;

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
  bool filtersThoughts = false,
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
    filtersThoughts: filtersThoughts,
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
  bool? linearAttentionState = false,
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
    linearAttentionState: linearAttentionState,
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

    Future<TurnMetrics?> metricsOf(
      _Handle handle, {
      bool filtersThoughts = false,
    }) async {
      final session = _session(handle, filtersThoughts: filtersThoughts);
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
    });

    test('count the time to the first token by the clock, from the send to '
        'the first chunk', () async {
      // LiteRT-LM's own speeds leave out the encoding of an image or audio.
      final metrics = (await metricsOf(
        _Handle(
          benchmark: benchmark(),
          beforeReply: const Duration(milliseconds: 600),
        ),
      ))!;
      expect(
        metrics.timeToFirstToken!.inMilliseconds,
        inInclusiveRange(590, 5000),
      );
    });

    test('leave the input out where LiteRT-LM may have put the answer back '
        'without its thought: the last prefill is that one then', () async {
      const old = (tokens: 20, tokensPerSecond: 90.0);
      const other = (tokens: 20, tokensPerSecond: 91.0);
      const own = (tokens: 20, tokensPerSecond: 100.0);
      const refill = (tokens: 13, tokensPerSecond: 500.0);
      for (final (name, filters, thought, before, after, input) in [
        ('a plain turn', true, null, [old], [old, own], 20),
        ('a first turn', true, null, null, [own], 20),
        ('a thought', true, 'Hm.', [old], [old, own], null),
        ('a thought kept', false, 'Hm.', [old], [old, own], 20),
        ('an empty thought', true, null, [old], [old, own, refill], null),
        ('rebuilt', true, null, [old, other], [own], 20),
        ('rebuilt, as long', true, null, [old, other], [own, refill], null),
        ('rebuilt, longer', true, null, [old], [own, refill], null),
        (
          'rebuilt, its input like an old one',
          true,
          null,
          [old, other],
          [other, refill],
          null,
        ),
        ('nothing new', true, null, [old, own], [old, own], null),
      ]) {
        final metrics = (await metricsOf(
          _Handle(
            benchmark: benchmark(prefill: after),
            earlier: before == null ? null : benchmark(prefill: before),
            thought: thought,
          ),
          filtersThoughts: filters,
        ))!;
        expect(metrics.inputTokens, input, reason: name);
        expect(metrics.outputTokens, 8, reason: name);
        expect(metrics.timeToFirstToken, isNotNull, reason: name);
      }
    });

    test('have no time to the first token when the reply starts with a tool '
        'call, which comes whole', () async {
      final metrics = (await metricsOf(
        _Handle(benchmark: benchmark(), callFirst: true),
      ))!;
      expect(metrics.timeToFirstToken, isNull);
      expect(metrics.outputTokens, 8);
    });

    test('LiteRT-LM did not measure are null, not 0', () async {
      final metrics = (await metricsOf(
        _Handle(
          benchmark: benchmark(decode: const [(tokens: 1, tokensPerSecond: 0)]),
        ),
      ))!;
      expect(metrics.outputTokens, 1);
      expect(metrics.tokensPerSecond, isNull);
    });

    test('are the time to the first token alone without a record, and null '
        'for a turn that did not reach its end', () async {
      final metrics = (await metricsOf(_Handle()))!;
      expect(metrics.timeToFirstToken, isNotNull);
      expect(metrics.inputTokens, isNull);
      expect(metrics.outputTokens, isNull);
      expect(metrics.tokensPerSecond, isNull);
      expect(
        await metricsOf(_Handle(finishReason: null, benchmark: benchmark())),
        isNull,
      );
    });
  });

  test('LiteRT-LM takes thoughts out of the context of a session without '
      'tools, its copy included, where the engine does', () async {
    Future<bool> filters({
      bool? linearAttentionState = false,
      List<Tool> tools = const [],
      ModelType modelType = ModelType.gemma4,
      bool copy = false,
    }) async {
      final session = await _model(
        modelType: modelType,
        linearAttentionState: linearAttentionState,
      ).openSession(tools: tools);
      return ((copy ? await session.cloneSession() : session)
              as FfiInferenceModelSession)
          .filtersThoughts;
    }

    const tool = Tool(
      name: 'get_weather',
      description: 'The weather',
      parameters: {'type': 'object', 'properties': <String, Object?>{}},
    );
    expect(await filters(), isTrue);
    expect(await filters(copy: true), isTrue);
    expect(await filters(tools: [tool]), isFalse);
    // Its tools are in the prompt, so LiteRT-LM is given none.
    expect(await filters(tools: [tool], modelType: ModelType.qwen3), isTrue);
    expect(await filters(linearAttentionState: true), isFalse);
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

    test('leaves the chat\'s count to core, and a turn counts '
        'nothing', () async {
      final model = _model(modelType: ModelType.qwen3, supportVideo: true);
      final hooks = model.createChatTurnHooks(
        model.resolveChatRequest(ChatRequest()),
      );
      final handle = _Handle();
      final session = _session(
        handle,
        modelType: ModelType.qwen3,
        supportVideo: true,
      );
      await session.addQueryChunk(clip);
      await session.getResponse();
      expect(hooks.tokenCount(session), isNull);
      expect(handle.counts, 0);
    });
  });

  group('a tool choice for one message', () {
    for (final (options, session, expected)
        in <(TurnOptions, lm.ToolChoice?, Object)>[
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

    test('auto over all tools on a chat that chooses itself is an ordinary '
        'message, also where LiteRT-LM constrains nothing', () async {
      for (final refusal in [null, 'not on this bundle']) {
        final handle = _Handle();
        final s = _session(
          handle,
          tools: [_weather],
          toolChoiceRefusal: refusal,
        );
        await s.addQueryChunk(_hi);
        final turn = s.startTurnWith(
          const TurnOptions(toolChoice: ToolChoice.auto),
        );
        expect(await turn.text.join(), 'ok');
        expect(handle.sends.single.options.toolChoiceJson, isNull);
      }
    });

    test('allowedTools alone asks for no call from the message that answers '
        'one, on a required chat too', () async {
      const result = Message(
        text: '{"sky":"clear"}',
        toolName: 'get_weather',
        type: MessageType.toolResponse,
        isUser: true,
      );
      Future<String?> sent(TurnOptions options) async {
        final handle = _Handle();
        final s = _session(
          handle,
          tools: [_weather],
          userTurnToolChoice: lm.ToolChoice.required,
        );
        await s.addQueryChunk(result);
        await s.startTurnWith(options).text.drain<void>();
        expect(handle.sends.single.message['role'], 'tool');
        return handle.sends.single.options.toolChoiceJson;
      }

      const names = {'get_weather'};
      final free = await sent(const TurnOptions(allowedTools: names));
      expect(free, contains('"auto"'));
      expect(free, isNot(contains('required')));
      // Asked for, the call is forced there too.
      final asked = await sent(
        const TurnOptions(toolChoice: ToolChoice.required, allowedTools: names),
      );
      expect(asked, isNot(free));
    });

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
          for (final options in const [
            TurnOptions(toolChoice: ToolChoice.required),
            TurnOptions(toolChoice: ToolChoice.none),
            TurnOptions(allowedTools: {'get_weather'}),
          ]) {
            expect(() => s.startTurnWith(options), throwsUnsupportedError);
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

    test('are unknown, not 0, while LiteRT-LM has yet to read the history of '
        'a turn taken', () async {
      final handle = _Handle()..held = 0;
      final session = _session(handle);
      expect(await session.contextTokens(), 0);
      await session.addQueryChunk(_hi);
      handle.held = 40;
      await session.getResponse();
      expect(await session.contextTokens(), 40);
      await session.addQueryChunk(_hi);
      final turn = session.startTurn().text.listen(null);
      await session.stopGeneration();
      await turn.cancel();
      // Rebuilt from its messages, which go with the next turn.
      handle.held = 0;
      expect(await session.contextTokens(), isNull);
    });

    test('are unknown after a thought until LiteRT-LM has put the answer '
        'back without it', () async {
      const old = (tokens: 20, tokensPerSecond: 90.0);
      const own = (tokens: 22, tokensPerSecond: 100.0);
      const refill = (tokens: 192, tokensPerSecond: 500.0);
      // The answer before, or a stopped exchange, put back by the next send.
      const putBack = (tokens: 60, tokensPerSecond: 400.0);
      for (final (filters, thought, streaming, after, count) in [
        (true, 'Hm.', [old, own], [old, own], null),
        (true, 'Hm.', [old, own], [old, own, refill], 40),
        (true, 'Hm.', [old, putBack, own], [old, putBack, own], null),
        (true, 'Hm.', [old, putBack, own], [old, putBack, own, refill], 40),
        (true, null, [old, own], [old, own], 40),
        (false, 'Hm.', [old, own], [old, own], 40),
      ]) {
        NativeBenchmark record(List<NativeBenchmarkTurn> prefill) => (
          initSeconds: 0,
          timeToFirstTokenSeconds: 0,
          initToFirstTokenSeconds: 0,
          prefill: prefill,
          decode: const [],
          maxNumTokens: 1024,
        );
        final session = _session(
          _Handle(
            earlier: record(const [old]),
            streaming: record(streaming),
            benchmark: record(after),
            thought: thought,
          ),
          filtersThoughts: filters,
        );
        await session.addQueryChunk(_hi);
        await session.startTurn().text.drain<void>();
        expect(
          await session.contextTokens(),
          count,
          reason: '$filters $thought ${after.length}',
        );
      }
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
