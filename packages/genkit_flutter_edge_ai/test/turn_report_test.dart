import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/plugin.dart';
import 'package:genkit_flutter_edge_ai/src/converters/response_converter.dart';
import 'package:genkit_flutter_edge_ai/src/flutter_edge_ai_model.dart';

import 'src/fake_runtime.dart';

/// What core 2.9.x reports about a turn reaches Genkit: how it ended
/// (`finishReason`), its numbers (`usage`) and the text the model wrote
/// before its calls (a narration).
void main() {
  late FakeRuntime runtime;
  late FakeInferenceChat fakeChat;
  late FakeInferenceModel fakeModel;

  setUp(() {
    fakeChat = FakeInferenceChat();
    fakeModel = FakeInferenceModel()..chatToReturn = fakeChat;
    runtime = FakeRuntime(model: fakeModel);
  });

  Model buildModel() => createFlutterEdgeAiModel(
    name: 'flutter-edge-ai/model',
    loader: runtime.getActiveModel,
  );

  ModelRequest request({List<ToolDefinition>? tools}) => ModelRequest(
    messages: [
      Message(
        role: Role.user,
        content: [TextPart(text: 'Weather in Paris?')],
      ),
    ],
    tools: tools,
  );

  group('finishReason', () {
    test('every TurnEnd has its Genkit reason', () {
      expect(
        {
          for (final end in [...gemma.TurnEnd.values, null])
            end: finishReasonOf(end),
        },
        {
          gemma.TurnEnd.endOfSequence: FinishReason.stop,
          gemma.TurnEnd.outputLimit: FinishReason.length,
          gemma.TurnEnd.contextLimit: FinishReason.length,
          gemma.TurnEnd.stopped: FinishReason.aborted,
          gemma.TurnEnd.closed: FinishReason.aborted,
          null: FinishReason.unknown,
        },
      );
    });

    for (final streaming in [false, true]) {
      final how = streaming ? 'streamed' : 'blocking';

      test('a $how reply capped by maxOutputTokens is length', () async {
        fakeChat.turnEnd = gemma.TurnEnd.outputLimit;
        final response = await buildModel()(
          request(),
          onChunk: streaming ? (_) {} : null,
        );
        expect(response.finishReason, FinishReason.length);
      });

      test('a $how reply whose end the engine cannot say is unknown', () async {
        fakeChat.turnEnd = null;
        final response = await buildModel()(
          request(),
          onChunk: streaming ? (_) {} : null,
        );
        expect(response.finishReason, FinishReason.unknown);
      });
    }

    test('a structured reply that ended on its own is stop', () async {
      fakeModel
        ..structuredSupport = const gemma.StructuredOutputSupport(
          keywords: gemma.ResponseFormat.dialect,
        )
        ..newSession = () => FakeStructuredSession(tokens: ['{}']);
      final response = await buildModel()(
        ModelRequest(
          messages: request().messages,
          output: OutputConfig(
            format: 'json',
            schema: {'type': 'object'},
            constrained: true,
          ),
        ),
      );
      expect(fakeModel.openedSessions, hasLength(1));
      expect(response.finishReason, FinishReason.stop);
    });
  });

  group('usage', () {
    test("the turn's own numbers come before the session's", () async {
      fakeChat
        ..sessionMetrics = gemma.SessionMetrics(
          inputTokens: 100,
          outputTokens: 50,
          timeToFirstTokenMs: 9,
          tokensPerSecond: 1,
        )
        ..turnMetrics = const gemma.TurnMetrics(
          inputTokens: 12,
          outputTokens: 5,
          timeToFirstToken: Duration(microseconds: 1500),
          tokensPerSecond: 20.5,
        );
      final usage = (await buildModel()(request())).usage!;
      expect(usage.inputTokens, 12);
      expect(usage.outputTokens, 5);
      expect(usage.totalTokens, 17);
      expect(usage.custom, {
        'timeToFirstTokenMs': 1.5,
        'tokensPerSecond': 20.5,
      });
    });

    test('without turn numbers the session metrics are used', () async {
      fakeChat
        ..turnMetrics = null
        ..sessionMetrics = gemma.SessionMetrics(
          inputTokens: 100,
          outputTokens: 50,
          totalTokens: 150,
        );
      final usage = (await buildModel()(request())).usage!;
      expect(usage.inputTokens, 100);
      expect(usage.totalTokens, 150);
    });

    test(
      'a count the turn lacks comes from the session, a turn 0 stays',
      () async {
        fakeChat
          ..sessionMetrics = gemma.SessionMetrics(
            inputTokens: 100,
            outputTokens: 50,
          )
          ..turnMetrics = const gemma.TurnMetrics(outputTokens: 0);
        final usage = (await buildModel()(request())).usage!;
        expect(usage.inputTokens, 100);
        expect(usage.outputTokens, 0);
        expect(usage.totalTokens, 100);
      },
    );

    test('a speed or first-token time that is not finite and positive is '
        'left out', () async {
      fakeChat.turnMetrics = const gemma.TurnMetrics(
        inputTokens: 3,
        timeToFirstToken: Duration.zero,
        tokensPerSecond: double.nan,
      );
      final usage = (await buildModel()(request())).usage!;
      expect(usage.inputTokens, 3);
      expect(usage.custom, isNull);
    });

    test('a NaN session speed is left out', () {
      final usage = convertUsage(
        gemma.SessionMetrics(
          inputTokens: 3,
          tokensPerSecond: double.nan,
          timeToFirstTokenMs: double.infinity,
        ),
      )!;
      expect(usage.custom, isNull);
    });
  });

  group('narration', () {
    final weather = ToolDefinition(
      name: 'get_weather',
      description: 'Weather for a city.',
      inputSchema: {
        'type': 'object',
        'properties': {
          'city': {'type': 'string'},
        },
      },
    );

    for (final streaming in [false, true]) {
      final how = streaming ? 'streamed' : 'blocking';

      test('a $how call turn returns its narration as a text part before the '
          'tool request', () async {
        fakeChat.coreTurnTokens = [
          'Let me check. ',
          '{"name": "get_weather", "parameters": {"city": "Paris"}}',
        ];
        final response = await buildModel()(
          request(tools: [weather]),
          onChunk: streaming ? (_) {} : null,
        );
        final content = response.message!.content;
        expect(content, hasLength(2));
        expect(content[0].text, 'Let me check.');
        expect(content[1].toolRequest?.name, 'get_weather');
        expect(content[1].toolRequest?.input, {'city': 'Paris'});
      });
    }

    for (final streaming in [false, true]) {
      final how = streaming ? 'streamed' : 'blocking';
      const paris = gemma.FunctionCallResponse(
        name: 'get_weather',
        args: {'city': 'Paris'},
      );
      const rome = gemma.FunctionCallResponse(
        name: 'get_weather',
        args: {'city': 'Rome'},
      );

      test('a $how turn of two call messages keeps each narration before its '
          'own calls', () async {
        fakeChat
          ..transcript = []
          ..turnCommits = [
            gemma.Message.toolCall(calls: [paris], narration: 'First Paris.'),
            gemma.Message.toolCall(calls: [rome], narration: 'Then Rome.'),
          ];
        if (streaming) {
          fakeChat.streamingResponses = [paris, rome];
        } else {
          fakeChat.blockingResponse = const gemma.ParallelFunctionCallResponse(
            calls: [paris, rome],
          );
        }
        final response = await buildModel()(
          request(tools: [weather]),
          onChunk: streaming ? (_) {} : null,
        );
        final content = response.message!.content;
        expect(content.map((p) => p.text ?? p.toolRequest?.input), [
          'First Paris.',
          {'city': 'Paris'},
          'Then Rome.',
          {'city': 'Rome'},
        ]);
      });

      test('a $how call without narration takes the model text committed '
          'before it', () async {
        fakeChat
          ..transcript = []
          ..turnCommits = [
            gemma.Message.text(text: 'Weather in Paris?', isUser: true),
            gemma.Message.thinking(text: 'The user wants weather.'),
            gemma.Message.text(text: 'Let me check.'),
            gemma.Message.toolCall(calls: [paris]),
          ];
        if (streaming) {
          fakeChat.streamingResponses = [paris];
        } else {
          fakeChat.blockingResponse = paris;
        }
        final response = await buildModel()(
          request(tools: [weather]),
          onChunk: streaming ? (_) {} : null,
        );
        final content = response.message!.content;
        expect(content.map((p) => p.text ?? p.toolRequest?.input), [
          'Let me check.',
          {'city': 'Paris'},
        ]);
      });
    }

    test('a call turn without narration is the tool request alone', () async {
      fakeChat.coreTurnTokens = [
        '{"name": "get_weather", "parameters": {"city": "Paris"}}',
      ];
      final response = await buildModel()(request(tools: [weather]));
      final content = response.message!.content;
      expect(content, hasLength(1));
      expect(content.single.isToolRequest, isTrue);
    });
  });
}
