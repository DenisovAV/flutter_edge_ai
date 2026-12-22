// The options and reports core 2.9.4 added, on real models through openChat
// and the embedder: how a turn ended, its numbers, a thinking budget and a
// repetition penalty per session, a tool choice for one message, a chat's
// copy, the tokens in the context, video frames and the image budget of one
// embedding request.
//
// macOS: ~/models (container Documents fallback); other desktop and iOS: app
// Documents; Android: /data/local/tmp/flutter_gemma_test/.
//   gemma-4-E2B-it.litertlm  litert-community/gemma-4-E2B-it-litert-lm
// EmbeddingGemma 2 440m, or the 740m where the 440m does not run on the
// backend, comes from the catalog, or from the file
// --dart-define=EG2_440M_MODEL_FILE / EG2_740M_MODEL_FILE names. The video
// test needs a model that takes video: --dart-define=VIDEO_MODEL_FILE=<a Qwen4
// .litertlm>; without it, only Gemma 4's refusal runs.
//
// Run, one GPU workload at a time:
//   flutter test integration_test/litertlm_core_294_test.dart -d macos
// CPU by default; --dart-define=CORE294_BACKEND=gpu for the GPU backend, npu
// with the bundles of that NPU in --dart-define=LLM_MODEL_FILE=<path> and
// EG2_440M_MODEL_FILE.
//
// No setUp (Rule 6b): each body loads what it needs first.

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_example/models/embedding_model.dart' as catalog;
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'inference_test_helpers.dart' show registerTestEngines;
import 'voice_test_helpers.dart' show stagedModelPath;

const _modelFileName = 'gemma-4-E2B-it.litertlm';
const _llmFile = String.fromEnvironment('LLM_MODEL_FILE');
const _file440m = String.fromEnvironment('EG2_440M_MODEL_FILE');
const _file740m = String.fromEnvironment('EG2_740M_MODEL_FILE');
const _videoFile = String.fromEnvironment('VIDEO_MODEL_FILE');
const _backendName = String.fromEnvironment(
  'CORE294_BACKEND',
  defaultValue: 'cpu',
);
final _backend = PreferredBackend.values.byName(_backendName);
const _onNpu = _backendName == 'npu';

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

const _time = Tool(
  name: 'get_time',
  description: 'Get the current local time in a city.',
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

Future<InferenceModel> _load(
  String path,
  ModelType type, {
  bool supportImage = false,
}) async {
  await _ensureEngines();
  await FlutterEdgeAi.installModel(
    modelType: type,
    fileType: ModelFileType.litertlm,
  ).fromFile(path).install();
  return FlutterEdgeAi.getActiveModel(
    maxTokens: 2048,
    preferredBackend: _backend,
    supportImage: supportImage,
  );
}

Future<InferenceModel> _ensureGemma() async {
  if (_gemma case final model?) return model;
  final path = _llmFile.isNotEmpty
      ? _llmFile
      : await stagedModelPath(_modelFileName);
  expect(path, isNotNull, reason: 'stage $_modelFileName (see the header)');
  return _gemma = await _load(path!, ModelType.gemma4);
}

typedef _Turn = ({
  String text,
  String thinking,
  List<FunctionCallResponse> calls,
});

/// Sends [text] and reads the reply to its end.
Future<_Turn> _say(
  InferenceChat chat,
  String text, {
  ToolChoice? toolChoice,
  Set<String>? allowedTools,
}) async {
  await chat.addQuery(Message(text: text, isUser: true));
  return _reply(chat, toolChoice: toolChoice, allowedTools: allowedTools);
}

Future<_Turn> _reply(
  InferenceChat chat, {
  ToolChoice? toolChoice,
  Set<String>? allowedTools,
}) async {
  final text = StringBuffer();
  final thinking = StringBuffer();
  final calls = <FunctionCallResponse>[];
  await for (final r in chat.generateChatResponseAsync(
    toolChoice: toolChoice,
    allowedTools: allowedTools,
  )) {
    switch (r) {
      case TextResponse(:final token):
        text.write(token);
      case ThinkingResponse(:final content):
        thinking.write(content);
      case FunctionCallResponse():
        calls.add(r);
      case ParallelFunctionCallResponse(calls: final all):
        calls.addAll(all);
    }
  }
  return (text: text.toString(), thinking: thinking.toString(), calls: calls);
}

void _log(String line) {
  // ignore: avoid_print
  print('[core294/$_backendName] $line');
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

const _timeout = Timeout(Duration(minutes: 15));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a turn says how it ended and its own numbers', (tester) async {
    final model = await _ensureGemma();
    final chat = await model.openChat(
      topK: 1,
      maxOutputTokens: 24,
      modelType: ModelType.gemma4,
    );
    addTearDown(chat.close);
    expect(chat.lastTurnEnd, isNull);
    expect(chat.lastTurnMetrics, isNull);

    final short = await _say(chat, 'Answer with one word: capital of France?');
    final first = chat.lastTurnMetrics;
    _log('short "${short.text.trim()}" ${chat.lastTurnEnd} $first');
    expect(chat.lastTurnEnd, TurnEnd.endOfSequence);

    await _say(chat, 'Write a long story about a lighthouse keeper.');
    final second = chat.lastTurnMetrics;
    _log('capped ${chat.lastTurnEnd} $second');
    expect(chat.lastTurnEnd, TurnEnd.outputLimit);

    // The turn's own numbers, not the conversation's.
    expect(first!.outputTokens, inInclusiveRange(1, 10));
    expect(second!.outputTokens, inInclusiveRange(22, 25));
    for (final m in [first, second]) {
      expect(m.inputTokens, inInclusiveRange(5, 60));
      expect(m.timeToFirstToken, greaterThan(Duration.zero));
      expect(m.tokensPerSecond, greaterThan(0));
    }

    await chat.addQuery(
      const Message(text: 'Continue the story for many pages.', isUser: true),
    );
    await for (final _ in chat.generateChatResponseAsync()) {
      break;
    }
    _log('cancelled ${chat.lastTurnEnd} ${chat.lastTurnMetrics}');
    expect(chat.lastTurnEnd, TurnEnd.stopped);
    expect(chat.lastTurnMetrics, isNull);
  }, timeout: _timeout);

  testWidgets('each session has its own thinking budget', (tester) async {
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
        _log(
          'budget $budget: thinking ${turn.thinking.length} chars, answer '
          '${turn.text.length} chars, ${chat.lastTurnEnd} '
          '${chat.lastTurnMetrics}',
        );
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

  testWidgets('a repetition penalty changes the reply, a bad one is refused', (
    tester,
  ) async {
    final model = await _ensureGemma();
    Future<String> repeat(double? penalty) async {
      final chat = await model.openChat(
        topK: 1,
        repetitionPenalty: penalty,
        maxOutputTokens: 60,
        modelType: ModelType.gemma4,
      );
      try {
        return (await _say(
          chat,
          'Write the word "tick" 30 times, separated by spaces.',
        )).text;
      } finally {
        await chat.close();
      }
    }

    int ticks(String text) => 'tick'.allMatches(text.toLowerCase()).length;
    final plain = await repeat(null);
    final none = await repeat(1);
    final penalized = await repeat(1.8);
    _log(
      'penalty: ${ticks(plain)}, 1.0: ${ticks(none)}, 1.8: '
      '${ticks(penalized)} ticks; "${penalized.trim()}"',
    );
    expect(none, plain);
    expect(ticks(penalized), lessThan(ticks(plain)));
    await expectLater(
      model.openChat(repetitionPenalty: 0, modelType: ModelType.gemma4),
      throwsArgumentError,
    );
  }, timeout: _timeout);

  testWidgets('a repetition penalty works with a thinking budget that is '
      'reached, a schema and a tool choice', (tester) async {
    final model = await _ensureGemma();
    // A host LiteRT-LM constrains no decoding on refuses the schema and the
    // choice, whatever the penalty; the penalty itself works on every one.
    final constrains = model.structuredOutputSupport.isSupported;
    Future<InferenceChat> open(
      double? penalty, {
      bool thinking = false,
      ResponseFormat? format,
      List<Tool> tools = const [],
    }) => model.openChat(
      topK: 1,
      repetitionPenalty: penalty,
      enableThinking: thinking,
      thinkingTokenBudget: thinking ? 32 : null,
      responseFormat: format,
      tools: tools,
      supportsFunctionCalls: tools.isNotEmpty,
      maxOutputTokens: 160,
      modelType: ModelType.gemma4,
    );
    final city = ResponseFormat.jsonSchema(const {
      'type': 'object',
      'properties': {
        'city': {'type': 'string'},
        'country': {'type': 'string'},
        'founded': {'type': 'integer'},
      },
      'required': ['city', 'country', 'founded'],
      'additionalProperties': false,
    });

    for (final penalty in [null, 1.0, 1.5]) {
      final thinker = await open(penalty, thinking: true);
      final thought = await _say(thinker, _puzzle);
      _log(
        'penalty $penalty, budget 32: thinking ${thought.thinking.length} '
        'chars, "${thought.text.trim()}" ${thinker.lastTurnEnd} '
        '${thinker.lastTurnMetrics}',
      );
      await thinker.close();
      expect(thought.thinking.trim(), isNotEmpty);
      expect(thought.thinking.length, lessThan(300));
      expect(thought.text.trim(), isNotEmpty);

      if (!constrains) {
        await expectLater(
          open(penalty, format: city),
          throwsA(isA<ResponseFormatUnsupportedException>()),
        );
        final chat = await open(penalty, tools: const [_weather]);
        await chat.addQuery(const Message(text: 'Hi', isUser: true));
        await expectLater(
          chat.generateChatResponseAsync(toolChoice: ToolChoice.required),
          emitsError(isA<UnsupportedError>()),
        );
        await chat.close();
        continue;
      }

      final json = await open(penalty, format: city);
      final reply = await _say(json, 'Describe the capital of France.');
      _log('penalty $penalty, schema: ${reply.text.trim()}');
      await json.close();
      expect((jsonDecode(reply.text) as Map).keys.toSet(), {
        'city',
        'country',
        'founded',
      });

      final chat = await open(penalty, tools: const [_weather]);
      final call = (await _say(
        chat,
        'What is the weather in Paris?',
        toolChoice: ToolChoice.required,
      )).calls.single;
      final asked = chat.lastTurnMetrics;
      await chat.addQuery(
        Message.toolResponse(
          toolName: call.name,
          response: const {'sky': 'clear', 'temperature_c': 21},
        ),
      );
      final answer = await _reply(chat);
      _log(
        'penalty $penalty, required: ${call.name}${call.args} $asked, then '
        '"${answer.text.trim()}" ${chat.lastTurnEnd} '
        '${chat.lastTurnMetrics}',
      );
      await chat.close();
      expect(call.name, 'get_weather');
      expect('${call.args['city']}', contains('Paris'));
      // A call comes whole, so nothing timed its first token.
      expect(asked!.timeToFirstToken, isNull);
      expect(answer.calls, isEmpty);
      expect(answer.text, contains('21'));
    }
  }, timeout: _timeout);

  testWidgets('a thinking turn with tools counts its input', (tester) async {
    final model = await _ensureGemma();
    final chat = await model.openChat(
      topK: 1,
      enableThinking: true,
      thinkingTokenBudget: 32,
      tools: const [_weather],
      supportsFunctionCalls: true,
      maxOutputTokens: 120,
      modelType: ModelType.gemma4,
    );
    addTearDown(chat.close);
    final turn = await _say(chat, _puzzle);
    _log(
      'tools and thinking: ${turn.thinking.length} chars, '
      '${chat.lastTurnMetrics}',
    );
    expect(turn.thinking.trim(), isNotEmpty);
    expect(chat.lastTurnMetrics!.inputTokens, inInclusiveRange(80, 400));
  }, timeout: _timeout);

  // LiteRT-LM constrains no decoding on an NPU, so a choice is refused there.
  testWidgets('a tool choice holds for one message', skip: _onNpu, (
    tester,
  ) async {
    final model = await _ensureGemma();
    Future<InferenceChat> open([ToolChoice choice = ToolChoice.auto]) =>
        model.openChat(
          topK: 1,
          tools: const [_weather, _time],
          supportsFunctionCalls: true,
          toolChoice: choice,
          maxOutputTokens: 128,
          modelType: ModelType.gemma4,
        );
    const joke = 'Tell me a short joke about cats.';
    const ask = 'What is the weather in Paris?';

    Future<_Turn> once(
      String text, {
      ToolChoice? choice,
      Set<String>? allowed,
    }) async {
      final chat = await open();
      try {
        final turn = await _say(
          chat,
          text,
          toolChoice: choice,
          allowedTools: allowed,
        );
        _log(
          'tools $choice $allowed "$text": '
          '${[for (final c in turn.calls) '${c.name}${c.args}']} '
          '"${turn.text.trim()}"',
        );
        return turn;
      } finally {
        await chat.close();
      }
    }

    expect((await once(joke)).calls, isEmpty);
    expect((await once(ask)).calls.single.name, 'get_weather');
    expect((await once(joke, choice: ToolChoice.required)).calls, isNotEmpty);
    expect(
      (await once(
        ask,
        choice: ToolChoice.required,
        allowed: {'get_time'},
      )).calls.map((c) => c.name).toSet(),
      {'get_time'},
    );
    expect(
      (await once(ask, allowed: {'get_time'})).calls.map((c) => c.name),
      isNot(contains('get_weather')),
    );
    // It never calls; it may still write the call as text.
    final none = await once(ask, choice: ToolChoice.none);
    expect(none.calls, isEmpty);

    // The choice ends with its message.
    final chat = await open();
    addTearDown(chat.close);
    await _say(chat, joke, toolChoice: ToolChoice.none);
    expect((await _say(chat, ask)).calls.single.name, 'get_weather');

    final without = await open(ToolChoice.none);
    addTearDown(without.close);
    await without.addQuery(const Message(text: ask, isUser: true));
    await expectLater(
      without.generateChatResponseAsync(toolChoice: ToolChoice.required),
      emitsError(isA<UnsupportedError>()),
    );
  }, timeout: _timeout);

  testWidgets('a copy of a chat goes its own way, and tokens are counted', (
    tester,
  ) async {
    final model = await _ensureGemma();
    final chat = await model.openChat(
      topK: 1,
      maxOutputTokens: 32,
      modelType: ModelType.gemma4,
    );
    addTearDown(chat.close);
    final empty = await chat.contextTokens();
    await _say(chat, 'My name is Zorblax. Reply with one short sentence.');
    final before = await chat.contextTokens();
    final copy = await chat.clone();
    addTearDown(copy.close);
    final copied = await copy.contextTokens();
    _log('tokens: empty $empty, after a turn $before, the copy $copied');
    // Null where a chat has no context of its own: it replays its history.
    final counted = empty != null;
    if (counted) {
      expect(before, greaterThan(empty));
      expect(copied, before);
    } else {
      expect([before, copied], [null, null]);
    }
    expect(model.sessions, hasLength(2));

    await _say(copy, 'My favourite colour is green. Reply with one word.');
    expect(await copy.contextTokens(), counted ? greaterThan(before!) : isNull);
    expect(await chat.contextTokens(), before);

    const name = 'What is my name? Answer with the name only.';
    final own = await _say(chat, name);
    final other = await _say(copy, name);
    _log('name: "${own.text.trim()}" / copy "${other.text.trim()}"');
    expect(own.text, contains('Zorblax'));
    expect(other.text, contains('Zorblax'));

    await chat.close();
    final colour = await _say(
      copy,
      'What is my favourite colour? Answer with one word.',
    );
    _log('copy after the original closed: "${colour.text.trim()}"');
    expect(colour.text.toLowerCase(), contains('green'));
  }, timeout: _timeout);

  testWidgets('a model without video refuses the frames', (tester) async {
    final model = await _ensureGemma();
    final chat = await model.openChat(modelType: ModelType.gemma4);
    addTearDown(chat.close);
    final message = Message.withVideo(
      text: 'What is in the video?',
      frames: [await _image('circle.png')],
      isUser: true,
    );
    await expectLater(chat.addQuery(message), throwsUnsupportedError);
    await expectLater(
      chat.session.addQueryChunk(message),
      throwsUnsupportedError,
    );
    expect(chat.fullHistory, isEmpty);
    expect(
      (await _say(chat, 'Answer with one word: capital of France?')).text,
      contains('Paris'),
    );
  }, timeout: _timeout);

  testWidgets(
    'a model with video reads the frames',
    (tester) async {
      await _gemma?.close();
      _gemma = null;
      final model = await _load(
        _videoFile,
        ModelType.qwen35,
        supportImage: true,
      );
      addTearDown(model.close);
      final chat = await model.openChat(
        topK: 1,
        supportImage: true,
        maxOutputTokens: 200,
        modelType: ModelType.qwen35,
      );
      await chat.addQuery(
        Message.withVideo(
          text:
              'These are the frames of a video. Say in one sentence what the '
              'frames show, in order.',
          frames: [
            await _image('circle.png'),
            await _image('bar_chart.png'),
            await _image('house_scene.png'),
          ],
          fps: 1,
          isUser: true,
        ),
      );
      final turn = await _reply(chat);
      _log(
        'video: "${turn.text.trim()}" ${chat.lastTurnEnd} '
        '${chat.lastTurnMetrics} core ${chat.currentTokens}',
      );
      expect(turn.text.toLowerCase(), contains('circle'));
      expect(turn.text.toLowerCase(), contains('house'));
    },
    timeout: _timeout,
    skip: _videoFile.isEmpty,
  );

  testWidgets('one embedding request asks for its own image budget', (
    tester,
  ) async {
    await _gemma?.close();
    _gemma = null;
    await _ensureEngines();
    final on440m = _onNpu
        ? _file440m.isNotEmpty
        : LiteRtEmbedders.embeddinggemma2TextVision440m.generic.backendsHere
              .contains(_backend);
    if (!on440m &&
        !LiteRtEmbedders.embeddinggemma2_740m.generic.backendsHere.contains(
          _backend,
        )) {
      markTestSkipped('no image bundle for $_backendName here');
      return;
    }
    final (eg2, file) = on440m
        ? (catalog.EmbeddingModel.embeddingGemma2TextVision440m, _file440m)
        : (
            catalog.EmbeddingModel.embeddingGemma2TextVisionAudio740m,
            _file740m,
          );
    final builder = FlutterEdgeAi.installEmbedder();
    if (file.isNotEmpty) {
      builder.modelFromFile(file, filename: eg2.filename);
    } else {
      builder.modelFromNetwork(eg2.url, filename: eg2.filename);
    }
    await builder.install();
    final embedder = await FlutterEdgeAi.getActiveEmbedder(
      preferredBackend: _backend,
      supportImage: true,
    );
    addTearDown(embedder.close);
    final image = await _image('house_scene.png');
    Future<List<double>> embed(int? budget) => embedder.embed(
      EmbeddingInput(images: [image], visionTokensPerImage: budget),
      taskType: TaskType.retrievalDocument,
    );

    final standard = await embed(null);
    final same = await embed(140);
    if (_onNpu) {
      // Compiled for one budget.
      expect(_cos(standard, same), greaterThan(0.99999));
      await expectLater(embed(70), throwsArgumentError);
      return;
    }
    final small = await embed(70);
    final again = await embed(null);
    _log(
      '${eg2.name} on ${embedder.activeBackend}: cos 140 ${_cos(standard, same)}, '
      '70 ${_cos(standard, small)}, after 70 ${_cos(standard, again)}',
    );
    expect(_cos(standard, same), greaterThan(0.99999));
    expect(_cos(standard, again), greaterThan(0.99999));
    expect(_cos(standard, small), inInclusiveRange(0.7, 0.9999));
    await expectLater(embed(280), throwsArgumentError);
  }, timeout: _timeout);
}
