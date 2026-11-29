/// Function calling on Gemma 4 E2B's MediaPipe `-web.task`: the chat's JSON
/// tools prompt and parser, since MediaPipe has no native tools.
///
/// The example's own tools (chat_screen.dart) and prompts that need one of
/// them, each run synchronously and streamed, plus the turn after a tool
/// result, a question that needs no tool, and an image with tools. Every
/// case runs under two sampling settings, each on a model loaded for it:
/// MediaPipe web sets the sampling on the `LlmInference` at the first load and
/// every later session shares it, so a second setting needs a fresh load.
///   greedy:  topK 1
///   example: the entry's own (temperature 1.0, topK 64; topP is not a
///            MediaPipe web option), randomSeed 1, three runs per call prompt
///
/// Asserted: the call's name and arguments, a text answer after the tool
/// result, no call on the question. Recorded, not asserted: any text the
/// model writes after a call in the same turn (it may claim the outcome
/// before the tool ran). The record is printed by the driver.
///
/// Run: chromedriver --port=4444 & ; from example/
///   flutter drive --driver=test_driver/web_record_driver.dart \
///     --target=integration_test/web_mediapipe_gemma4_tools_test.dart \
///     -d chrome --web-browser-flag=--enable-unsafe-webgpu
/// `--dart-define=WEB_TASK_URL=...` reads the file from elsewhere.
///
/// Rule 6b: nothing that can fail runs in setUp; each test loads what it
/// needs, and the last test checks that every test started.
@TestOn('chrome')
library;

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _url = String.fromEnvironment(
  'WEB_TASK_URL',
  defaultValue:
      'https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/main/gemma-4-E2B-it-web.task',
);

// chat_screen.dart's tools, verbatim.
const _tools = [
  Tool(
    name: 'change_background_color',
    description: 'Changes the app background color',
    parameters: {
      'type': 'object',
      'properties': {
        'color': {
          'type': 'string',
          'description':
              'The color name (red, green, blue, yellow, purple, orange)',
        },
      },
      'required': ['color'],
    },
  ),
  Tool(
    name: 'change_app_title',
    description: 'Changes the application title text in the AppBar',
    parameters: {
      'type': 'object',
      'properties': {
        'title': {
          'type': 'string',
          'description': 'The new title text to display',
        },
      },
      'required': ['title'],
    },
  ),
  Tool(
    name: 'show_alert',
    description: 'Shows an alert dialog with a custom message and title',
    parameters: {
      'type': 'object',
      'properties': {
        'title': {
          'type': 'string',
          'description': 'The title of the alert dialog',
        },
        'message': {
          'type': 'string',
          'description': 'The message content of the alert dialog',
        },
      },
      'required': ['title', 'message'],
    },
  ),
];

/// A prompt that needs one tool, and what the call must carry.
class _CallCase {
  const _CallCase(this.key, this.prompt, this.name, this.args);
  final String key;
  final String prompt;
  final String name;

  /// Argument name -> a lowercase substring its value must contain.
  final Map<String, String> args;
}

const _callCases = [
  _CallCase(
    'color',
    'Change the background color to green.',
    'change_background_color',
    {'color': 'green'},
  ),
  _CallCase('title', 'Set the app title to Hello World.', 'change_app_title', {
    'title': 'hello world',
  }),
  _CallCase(
    'alert',
    'Show an alert titled Warning with the message Battery low.',
    'show_alert',
    {'title': 'warning', 'message': 'battery low'},
  ),
];

/// A sampling setting and the number of runs per call prompt.
class _Sampling {
  const _Sampling(
    this.name, {
    this.temperature,
    required this.topK,
    this.runs = 1,
  });
  final String name;
  final double? temperature;
  final int topK;
  final int runs;
}

const _settings = [
  _Sampling('greedy', topK: 1),
  _Sampling('example', temperature: 1.0, topK: 64, runs: 3),
];

InferenceModel? _model;
String? _loadedFor;
bool _initialized = false;
final _report = <String, Object?>{};
final _started = <String>{};

/// The model, loaded for [s]: a fresh load when another setting holds it.
Future<InferenceModel> _ensureModel(_Sampling s) async {
  if (!_initialized) {
    await FlutterEdgeAi.initialize(
      webStorageMode: WebStorageMode.streaming,
      inferenceEngines: const [MediaPipeEngine()],
    );
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.task,
    ).fromNetwork(_url).install();
    _initialized = true;
  }
  if (_model != null && _loadedFor == s.name) return _model!;
  final previous = _model;
  await previous?.close();
  final model = await FlutterEdgeAi.getActiveModel(
    maxTokens: 4096,
    preferredBackend: PreferredBackend.gpu,
    supportImage: true,
    maxNumImages: 4,
  );
  expect(identical(model, previous), isFalse, reason: 'a fresh load');
  _loadedFor = s.name;
  return _model = model;
}

Future<InferenceChat> _openChat(_Sampling s) async =>
    (await _ensureModel(s)).openChat(
      tools: _tools,
      supportsFunctionCalls: true,
      modelType: ModelType.gemma4,
      supportImage: true,
      temperature: s.temperature,
      topK: s.topK,
      randomSeed: 1,
    );

/// One turn, synchronous or streamed, as a record.
Future<Map<String, Object?>> _turn(
  InferenceChat chat,
  Message message, {
  required bool streamed,
}) async {
  await chat.addQueryChunk(message);
  final events = streamed
      ? await chat.generateChatResponseAsync().toList()
      : [await chat.generateChatResponse()];
  final calls = <FunctionCallResponse>[
    for (final e in events)
      if (e is FunctionCallResponse)
        e
      else if (e is ParallelFunctionCallResponse)
        ...e.calls,
  ];
  final firstCall = events.indexWhere(
    (e) => e is FunctionCallResponse || e is ParallelFunctionCallResponse,
  );
  String textOf(Iterable<ModelResponse> r) =>
      r.whereType<TextResponse>().map((e) => e.token).join();
  return {
    'calls': [
      for (final c in calls) {'name': c.name, 'args': c.args},
    ],
    'textBeforeCall': textOf(firstCall < 0 ? events : events.take(firstCall)),
    'textAfterCall': firstCall < 0 ? '' : textOf(events.skip(firstCall + 1)),
    'callText': [
      for (final m in chat.fullHistory)
        if (m.type == MessageType.toolCall) m.text,
    ],
  };
}

/// Problems with [record] against [c]; empty when the call is right.
List<String> _callProblems(_CallCase c, Map<String, Object?> record) {
  final calls = record['calls']! as List;
  if (calls.length != 1) return ['${calls.length} calls: $record'];
  final call = calls.single as Map;
  final problems = <String>[];
  if (call['name'] != c.name) problems.add('name ${call['name']}');
  final args = call['args'] as Map;
  c.args.forEach((key, want) {
    final got = args[key]?.toString().toLowerCase() ?? '';
    if (!got.contains(want)) problems.add('$key="${args[key]}"');
  });
  return problems;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final s in _settings) {
    for (final c in _callCases) {
      for (final streamed in [false, true]) {
        final mode = streamed ? 'stream' : 'sync';
        final name = '${s.name}/${c.key}/$mode';
        testWidgets(name, (tester) async {
          _started.add(name);
          final problems = <String>[];
          for (var run = 0; run < s.runs; run++) {
            final chat = await _openChat(s);
            try {
              final record = await _turn(
                chat,
                Message(text: c.prompt, isUser: true),
                streamed: streamed,
              );
              _report['$name/$run'] = record;
              problems.addAll(
                _callProblems(c, record).map((p) => 'run $run: $p'),
              );
            } finally {
              await chat.close();
            }
          }
          expect(problems, isEmpty);
        }, timeout: const Timeout(Duration(minutes: 15)));
      }
    }

    final roundTrip = '${s.name}/round-trip';
    testWidgets(roundTrip, (tester) async {
      _started.add(roundTrip);
      final chat = await _openChat(s);
      try {
        final first = await _turn(
          chat,
          Message(text: _callCases.first.prompt, isUser: true),
          streamed: true,
        );
        _report['$roundTrip/call'] = first;
        expect(_callProblems(_callCases.first, first), isEmpty);
        final call = (first['calls']! as List).single as Map;
        final after = await _turn(
          chat,
          Message.toolResponse(
            toolName: call['name'] as String,
            response: {'status': 'ok', 'color': call['args']['color']},
          ),
          streamed: true,
        );
        _report['$roundTrip/after'] = after;
        expect(after['calls'], isEmpty);
        expect((after['textBeforeCall']! as String).trim(), isNotEmpty);
      } finally {
        await chat.close();
      }
    }, timeout: const Timeout(Duration(minutes: 15)));

    final chitChat = '${s.name}/chit-chat';
    testWidgets(chitChat, (tester) async {
      _started.add(chitChat);
      final chat = await _openChat(s);
      try {
        final record = await _turn(
          chat,
          const Message(text: 'What is the capital of France?', isUser: true),
          streamed: true,
        );
        _report[chitChat] = record;
        expect(record['calls'], isEmpty);
        expect((record['textBeforeCall']! as String).trim(), isNotEmpty);
      } finally {
        await chat.close();
      }
    }, timeout: const Timeout(Duration(minutes: 15)));

    // The same image with no tools: whether a failure is the image's or the
    // tools'.
    final imageOnly = '${s.name}/image-no-tools';
    testWidgets(imageOnly, (tester) async {
      _started.add(imageOnly);
      final bytes = (await rootBundle.load(
        'assets/eg2_vision/circle.png',
      )).buffer.asUint8List();
      final chat = await (await _ensureModel(s)).openChat(
        modelType: ModelType.gemma4,
        supportImage: true,
        temperature: s.temperature,
        topK: s.topK,
        randomSeed: 1,
      );
      try {
        final record = await _turn(
          chat,
          Message.withImage(
            text: 'What color is the circle in this picture?',
            imageBytes: bytes,
            isUser: true,
          ),
          streamed: true,
        );
        _report[imageOnly] = record;
        expect(
          (record['textBeforeCall']! as String).toLowerCase(),
          contains('red'),
        );
      } catch (e) {
        _report['$imageOnly/error'] = '$e'.split('\n').first;
        rethrow;
      } finally {
        await chat.close();
      }
    }, timeout: const Timeout(Duration(minutes: 15)));

    final image = '${s.name}/image';
    testWidgets(image, (tester) async {
      _started.add(image);
      final bytes = (await rootBundle.load(
        'assets/eg2_vision/circle.png',
      )).buffer.asUint8List();
      final chat = await _openChat(s);
      try {
        final record = await _turn(
          chat,
          Message.withImage(
            text:
                'Change the app background to the color of the circle in '
                'this picture.',
            imageBytes: bytes,
            isUser: true,
          ),
          streamed: true,
        );
        _report[image] = record;
        expect(
          _callProblems(
            const _CallCase('image', '', 'change_background_color', {
              'color': 'red',
            }),
            record,
          ),
          isEmpty,
        );
      } catch (e) {
        _report['$image/error'] = '$e'.split('\n').first;
        rethrow;
      } finally {
        await chat.close();
      }
    }, timeout: const Timeout(Duration(minutes: 15)));
  }

  // Rule 6b: under flutter drive a test that never ran reads as a pass.
  testWidgets('every test above started', (tester) async {
    _report['started'] = _started.toList();
    binding.reportData = _report;
    await _model?.close();
    expect(_started, hasLength(_settings.length * (_callCases.length * 2 + 4)));
  });
}
