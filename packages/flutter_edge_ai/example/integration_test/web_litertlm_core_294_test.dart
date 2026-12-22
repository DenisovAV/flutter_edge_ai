/// The options and reports core 2.9.4 added, on the web `.litertlm` engine
/// and EmbeddingGemma 2: the web counterpart of litertlm_core_294_test.dart.
/// What the web runtime cannot apply is refused: a repetition penalty, video,
/// and a tool choice other than auto for one message.
///
/// Run: chromedriver --port=4444 & ; from example/
///   flutter drive --driver=test_driver/web_record_driver.dart \
///     --target=integration_test/web_litertlm_core_294_test.dart -d web-server
/// A local copy of the models keeps runs off the network:
/// --dart-define=WEB_MODEL_URL=… and --dart-define=EG2_440M_MODEL_URL=…
///
/// Rule 6b: no setUp; each body loads what it needs first, and the last test
/// checks that every test before it started.
@TestOn('chrome')
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_example/models/embedding_model.dart' as catalog;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'inference_test_helpers.dart' show kWebGemma4E2bUrl, registerTestEngines;

const _modelUrl = String.fromEnvironment(
  'WEB_MODEL_URL',
  defaultValue: kWebGemma4E2bUrl,
);
const _eg2Url = String.fromEnvironment('EG2_440M_MODEL_URL');

const _weather = Tool(
  name: 'get_weather',
  description: 'Get the current weather for a city.',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string', 'description': 'The city name.'},
    },
    'required': ['city'],
  },
);

const _puzzle =
    'A train leaves at 09:40 and arrives at 13:05. A second train leaves at '
    '10:15 and takes 25 minutes less. When does the second train arrive? '
    'Reason carefully before you answer.';

bool _initialized = false;
InferenceModel? _gemma;

Future<void> _ensureEngines() async {
  if (_initialized) return;
  await registerTestEngines();
  _initialized = true;
}

Future<InferenceModel> _ensureGemma() async {
  if (_gemma case final model?) return model;
  await _ensureEngines();
  await FlutterEdgeAi.installModel(
    modelType: ModelType.gemma4,
    fileType: ModelFileType.litertlm,
  ).fromNetwork(_modelUrl).install();
  return _gemma = await FlutterEdgeAi.getActiveModel(maxTokens: 2048);
}

typedef _Turn = ({
  String text,
  String thinking,
  List<FunctionCallResponse> calls,
});

Future<_Turn> _say(
  InferenceChat chat,
  String text, {
  ToolChoice? toolChoice,
}) async {
  await chat.addQuery(Message(text: text, isUser: true));
  final reply = StringBuffer();
  final thinking = StringBuffer();
  final calls = <FunctionCallResponse>[];
  await for (final r in chat.generateChatResponseAsync(
    toolChoice: toolChoice,
  )) {
    switch (r) {
      case TextResponse(:final token):
        reply.write(token);
      case ThinkingResponse(:final content):
        thinking.write(content);
      case FunctionCallResponse():
        calls.add(r);
      case ParallelFunctionCallResponse(calls: final all):
        calls.addAll(all);
    }
  }
  return (text: reply.toString(), thinking: thinking.toString(), calls: calls);
}

Future<Uint8List> _image(String name) async {
  final data = await rootBundle.load('assets/eg2_vision/$name');
  return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
}

double _cos(List<double> a, List<double> b) {
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  return dot / (math.sqrt(na) * math.sqrt(nb));
}

const _timeout = Timeout(Duration(minutes: 10));

/// The tests that started (Rule 6b).
final _started = <int>{};

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // What each test measured; the driver prints it.
  final record = binding.reportData = <String, dynamic>{};

  testWidgets('a turn says how it ended and its own numbers', (tester) async {
    _started.add(0);
    final model = await _ensureGemma();
    final chat = await model.openChat(topK: 1, modelType: ModelType.gemma4);
    addTearDown(chat.close);
    await _say(chat, 'Answer with one word: capital of France?');
    final first = chat.lastTurnMetrics;
    record['uncapped'] = '${chat.lastTurnEnd} $first';
    expect(chat.lastTurnEnd, TurnEnd.endOfSequence);
    expect(first!.outputTokens, inInclusiveRange(1, 10));
    expect(first.inputTokens, isNull);
    expect(first.timeToFirstToken, greaterThan(Duration.zero));

    final capped = await model.openChat(
      topK: 1,
      maxOutputTokens: 24,
      modelType: ModelType.gemma4,
    );
    addTearDown(capped.close);
    await _say(capped, 'Write a long story about a lighthouse keeper.');
    final second = capped.lastTurnMetrics;
    record['capped'] = '${capped.lastTurnEnd} $second';
    // The runtime reports a reply cut at the cap as a finished one.
    expect(capped.lastTurnEnd, isNull);
    expect(second!.outputTokens, inInclusiveRange(22, 25));
    expect(second.tokensPerSecond, greaterThan(0));

    await _say(capped, 'Continue.');
    record['capped 2'] = '${capped.lastTurnMetrics}';
    expect(capped.lastTurnMetrics!.outputTokens, inInclusiveRange(1, 25));
  }, timeout: _timeout);

  testWidgets('each session has its own thinking budget', (tester) async {
    _started.add(1);
    final model = await _ensureGemma();
    Future<_Turn> think(int? budget) async {
      final chat = await model.openChat(
        topK: 1,
        enableThinking: true,
        thinkingTokenBudget: budget,
        maxOutputTokens: 1200,
        modelType: ModelType.gemma4,
      );
      try {
        final turn = await _say(chat, _puzzle);
        record['budget $budget'] =
            'thinking ${turn.thinking.length} chars, answer '
            '${turn.text.length} chars, ${chat.lastTurnMetrics}';
        return turn;
      } finally {
        await chat.close();
      }
    }

    final free = await think(null);
    final capped = await think(64);
    expect(free.thinking.length, greaterThan(600));
    expect(capped.thinking.trim(), isNotEmpty);
    expect(capped.thinking.length, lessThan(600));
    expect(capped.text.trim(), isNotEmpty);
  }, timeout: _timeout);

  testWidgets('a copy of a chat goes its own way, and tokens are counted', (
    tester,
  ) async {
    _started.add(2);
    final model = await _ensureGemma();
    final chat = await model.openChat(
      topK: 1,
      maxOutputTokens: 32,
      modelType: ModelType.gemma4,
    );
    addTearDown(chat.close);
    await _say(chat, 'My name is Zorblax. Reply with one short sentence.');
    final before = await chat.contextTokens();
    final copy = await chat.clone();
    addTearDown(copy.close);
    final copied = await copy.contextTokens();
    record['tokens'] = 'after a turn $before, the copy $copied';
    expect(before, greaterThan(10));
    expect(copied, before);

    await _say(copy, 'My favourite colour is green. Reply with one word.');
    expect(await chat.contextTokens(), before);
    const name = 'What is my name? Answer with the name only.';
    final own = await _say(chat, name);
    final other = await _say(copy, name);
    record['names'] = '${own.text.trim()} / ${other.text.trim()}';
    expect(own.text, contains('Zorblax'));
    expect(other.text, contains('Zorblax'));

    await chat.close();
    final colour = await _say(
      copy,
      'What is my favourite colour? Answer with one word.',
    );
    record['colour'] = colour.text.trim();
    expect(colour.text.toLowerCase(), contains('green'));
  }, timeout: _timeout);

  testWidgets('what the runtime cannot apply is refused', (tester) async {
    _started.add(3);
    final model = await _ensureGemma();
    await expectLater(
      model.openChat(repetitionPenalty: 1.2, modelType: ModelType.gemma4),
      throwsUnsupportedError,
    );
    const ask = 'What is the weather in Paris?';
    final chat = await model.openChat(
      topK: 1,
      tools: const [_weather],
      supportsFunctionCalls: true,
      modelType: ModelType.gemma4,
    );
    addTearDown(chat.close);
    final video = Message.withVideo(
      text: 'What is in the video?',
      frames: [await _image('circle.png')],
      isUser: true,
    );
    await expectLater(chat.addQuery(video), throwsUnsupportedError);
    await chat.addQuery(const Message(text: ask, isUser: true));
    await expectLater(
      chat.generateChatResponseAsync(toolChoice: ToolChoice.required),
      emitsError(isA<UnsupportedError>()),
    );
    // Auto is what the runtime does, and the refusal left the chat usable.
    final turn = await _say(chat, ask, toolChoice: ToolChoice.auto);
    record['auto'] = '${[for (final c in turn.calls) '${c.name}${c.args}']}';
    expect(turn.calls.map((c) => c.name), contains('get_weather'));
  }, timeout: _timeout);

  testWidgets('one embedding request asks for its own image budget', (
    tester,
  ) async {
    _started.add(4);
    await _gemma?.close();
    _gemma = null;
    await _ensureEngines();
    const eg2 = catalog.EmbeddingModel.embeddingGemma2TextVision440m;
    await FlutterEdgeAi.installEmbedder()
        .modelFromNetwork(
          _eg2Url.isEmpty ? eg2.url : _eg2Url,
          filename: eg2.filename,
        )
        .install();
    final embedder = await FlutterEdgeAi.getActiveEmbedder(supportImage: true);
    addTearDown(embedder.close);
    final image = await _image('house_scene.png');
    Future<List<double>> embed(int? budget) => embedder.embed(
      EmbeddingInput(images: [image], visionTokensPerImage: budget),
      taskType: TaskType.retrievalDocument,
    );

    final standard = await embed(null);
    final same = await embed(140);
    final small = await embed(70);
    final again = await embed(null);
    record['eg2'] =
        'cos 140 ${_cos(standard, same)}, 70 ${_cos(standard, small)}, '
        'after 70 ${_cos(standard, again)}';
    expect(_cos(standard, same), greaterThan(0.99999));
    expect(_cos(standard, again), greaterThan(0.99999));
    expect(_cos(standard, small), inInclusiveRange(0.7, 0.9999));
    await expectLater(embed(280), throwsArgumentError);
  }, timeout: _timeout);

  // Rule 6b: under flutter drive a test that never ran reads as a pass.
  testWidgets('every test above started', (tester) async {
    expect(_started, hasLength(5));
  });
}
