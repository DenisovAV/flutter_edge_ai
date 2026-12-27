// On-device: tool calling on a `.litertlm` bundle whose tools LiteRT-LM renders
// and parses itself although its model type is not Gemma 4 or FunctionGemma
// (Qwen3.5, Qwen2.5, LFM2: `liteRtLmNativeToolTemplates`). One bundle per run:
//
//   flutter test integration_test/litertlm_bundle_tools_test.dart -d macos \
//     --dart-define=BUNDLE_TOOLS_FILE=Qwen3.5-0.8B_mixed48_h1024.litertlm \
//     --dart-define=BUNDLE_TOOLS_MODEL_TYPE=qwen35 \
//     [--dart-define=BUNDLE_TOOLS_FENCE=lfm2] \
//     [--dart-define=BUNDLE_TOOLS_THINKING=true] \
//     [--dart-define=BUNDLE_TOOLS_EXPECT_NATIVE=false] \
//     [--dart-define=BUNDLE_TOOLS_MAX_OUTPUT=2048] \
//     [--dart-define=TOOLS_BACKEND=gpu]
//
// macOS: ~/models (container Documents fallback); the iOS Simulator reads a
// host directory given as --dart-define=IOS_TEST_DOCS_DIR=<dir> (flutter test
// uninstalls the app after a run, so its Documents do not keep a staged file);
// a device and Android as stagedModelPath says. Each case prints one
// `B111_RESULT {json}` line with what it saw. Greedy decoding (topK 1), so a
// rerun gives the same text. No setUp: a failure stays inside its test.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'inference_test_helpers.dart' show registerTestEngines;
import 'local_model_file_io.dart' show macosStagedFilePath;
import 'registry_evidence.dart';
import 'voice_test_helpers.dart' show stagedModelPath;

const _file = String.fromEnvironment('BUNDLE_TOOLS_FILE');
const _modelTypeName = String.fromEnvironment(
  'BUNDLE_TOOLS_MODEL_TYPE',
  defaultValue: 'general',
);
const _backendName = String.fromEnvironment(
  'TOOLS_BACKEND',
  defaultValue: 'cpu',
);

/// The call fence the bundle's parser reads: `qwen` (`<tool_call>`, Qwen3.5
/// and Qwen2.5) or `lfm2` (`<|tool_call_start|>`).
const _fence = String.fromEnvironment(
  'BUNDLE_TOOLS_FENCE',
  defaultValue: 'qwen',
);
const _thinking = bool.fromEnvironment('BUNDLE_TOOLS_THINKING');

/// The chat's output cap: a model that reasons even with thinking off
/// (LFM2.5 1.2B Thinking) needs room for the thought and the answer.
const _maxOutputTokens = int.fromEnvironment(
  'BUNDLE_TOOLS_MAX_OUTPUT',
  defaultValue: 512,
);
const _expectNative = bool.fromEnvironment(
  'BUNDLE_TOOLS_EXPECT_NATIVE',
  defaultValue: true,
);

const _setVolume = Tool(
  name: 'set_volume',
  description: 'Set the speaker volume to a level from 0 to 10.',
  parameters: {
    'type': 'object',
    'properties': {
      'level': {'type': 'integer', 'description': 'The volume level, 0 to 10.'},
    },
    'required': ['level'],
  },
);

const _changeColor = Tool(
  name: 'change_color',
  description: 'Change the color of the lamp.',
  parameters: {
    'type': 'object',
    'properties': {
      'color': {
        'type': 'string',
        'enum': ['red', 'green', 'blue'],
        'description': 'The new color.',
      },
    },
    'required': ['color'],
  },
);

const _multiply = Tool(
  name: 'multiply',
  description:
      'Multiply two numbers and return the exact product. Use this for any '
      'multiplication instead of working it out yourself.',
  parameters: {
    'type': 'object',
    'properties': {
      'a': {'type': 'number', 'description': 'The first number.'},
      'b': {'type': 'number', 'description': 'The second number.'},
    },
    'required': ['a', 'b'],
  },
);

const _tools = [_setVolume, _changeColor, _multiply];

void _result(String check, Map<String, Object?> fields) {
  // ignore: avoid_print
  print(
    'B111_RESULT ${jsonEncode({'file': _file, 'backend': _backendName, 'check': check, ...fields})}',
  );
}

InferenceModel? _model;

/// The model, loaded once for the whole run (the first test that needs it
/// loads it, so a failed load fails that test, never a setUp).
Future<InferenceModel> _ensureModel() async {
  final loaded = _model;
  if (loaded != null) return loaded;
  expect(_file, isNotEmpty, reason: 'pass --dart-define=BUNDLE_TOOLS_FILE');
  await registerTestEngines();
  const iosDocs = String.fromEnvironment('IOS_TEST_DOCS_DIR');
  final path = Platform.isMacOS
      ? macosStagedFilePath(_file)
      : Platform.isIOS && iosDocs.isNotEmpty
      ? '$iosDocs/$_file'
      : await stagedModelPath(_file);
  expect(path, isNotNull, reason: 'stage $_file in ~/models');
  await FlutterEdgeAi.installModel(
    modelType: ModelType.values.byName(_modelTypeName),
    fileType: ModelFileType.litertlm,
  ).fromFile(path!).install();
  return _model = await FlutterEdgeAi.getActiveModel(
    maxTokens: 4096,
    preferredBackend: PreferredBackend.values.byName(_backendName),
  );
}

Future<InferenceChat> _chat({
  ToolChoice toolChoice = ToolChoice.auto,
  bool enableThinking = false,
  List<Tool> tools = _tools,
}) async {
  final model = await _ensureModel();
  final chat = await model.openChat(
    tools: tools,
    supportsFunctionCalls: true,
    toolChoice: toolChoice,
    enableThinking: enableThinking,
    topK: 1,
    temperature: 0,
    maxOutputTokens: _maxOutputTokens,
  );
  addTearDown(chat.close);
  return chat;
}

/// One question through [InferenceChat.generateChatResponseWithTools]: every
/// call answered by [answer]; the calls in order, the final text and the
/// thought.
Future<({List<FunctionCallResponse> calls, String text, String thought})>
_round(
  InferenceChat chat,
  String question, {
  Map<String, dynamic> Function(FunctionCallResponse call)? answer,
}) async {
  await chat.addQueryChunk(Message(text: question, isUser: true));
  final calls = <FunctionCallResponse>[];
  final text = StringBuffer();
  final thought = StringBuffer();
  await for (final r in chat.generateChatResponseWithTools(
    onToolCall: (call) async {
      calls.add(call);
      return (answer ?? _answer)(call);
    },
    maxToolTurns: 4,
  )) {
    if (r is TextResponse) text.write(r.token);
    if (r is ThinkingResponse) thought.write(r.content);
  }
  return (calls: calls, text: text.toString(), thought: thought.toString());
}

Map<String, dynamic> _answer(FunctionCallResponse call) => switch (call.name) {
  'multiply' => {'result': (call.args['a'] as num) * (call.args['b'] as num)},
  'set_volume' => {'ok': true, 'level': call.args['level']},
  'change_color' => {'ok': true, 'color': call.args['color']},
  _ => {'error': 'unknown tool'},
};

/// One streamed turn: the calls it ends with, its text, and its thought.
Future<({List<FunctionCallResponse> calls, String text, String thought})> _turn(
  InferenceChat chat,
  String question,
) async {
  await chat.addQueryChunk(Message(text: question, isUser: true));
  final calls = <FunctionCallResponse>[];
  final text = StringBuffer();
  final thought = StringBuffer();
  await for (final r in chat.generateChatResponseAsync()) {
    switch (r) {
      case FunctionCallResponse():
        calls.add(r);
      case ParallelFunctionCallResponse(calls: final parallel):
        calls.addAll(parallel);
      case TextResponse(:final token):
        text.write(token);
      case ThinkingResponse(:final content):
        thought.write(content);
    }
  }
  return (calls: calls, text: text.toString(), thought: thought.toString());
}

/// Calls the bundle's parser cannot read: broken syntax, and a wrong
/// argument shape.
const _malformedPayloads = _fence == 'lfm2'
    ? [
        ('syntax', '<|tool_call_start|>[set_volume(level=]<|tool_call_end|>'),
        ('shape', '<|tool_call_start|>[set_volume(7, 8,]<|tool_call_end|>'),
      ]
    : [
        (
          'syntax',
          '<tool_call>\n{"name": "set_volume", "arguments": {"level": 7\n'
              '</tool_call>',
        ),
        (
          'shape',
          '<tool_call>\n{"name": "set_volume", "arguments": "loud"}\n'
              '</tool_call>',
        ),
      ];

/// Whether [text] names [number] as a number of its own (851, 8,51 or
/// "851." — not 8510 or 1851).
Matcher _number(String number) => matches(RegExp('(?<![0-9])$number(?![0-9])'));

String _plain(String text) => text.replaceAll(',', '');

String _short(String s) => s.length <= 300 ? s : '${s.substring(0, 300)}…';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the chat runs the tools natively, as the bundle decides', (
    _,
  ) async {
    final chat = await _chat();
    _result('path', {'native': chat.runtimeInjectsToolDeclarations});
    expect(chat.runtimeInjectsToolDeclarations, _expectNative);
  });

  testWidgets('a call with a typed argument', (_) async {
    final chat = await _chat();
    final r = await _turn(chat, 'Set the volume to 7.');
    _result('typed_call', {
      'calls': [
        for (final c in r.calls) {'name': c.name, 'args': c.args},
      ],
      'text': _short(r.text),
    });
    expect(r.calls, isNotEmpty, reason: 'text: ${r.text}');
    expect(r.calls.first.name, 'set_volume');
    expect(r.calls.first.args['level'], 7);
    expect(r.calls.first.args['level'], isA<int>());
    // The call's own text never reaches the text channel.
    expect(r.text, isNot(contains('set_volume')));
    if (_expectNative) await recordToolEvidence('tool call');
  });

  testWidgets('a tool result is answered', (_) async {
    final chat = await _chat();
    final r = await _round(chat, 'What is 37 times 23? Use the tool.');
    _result('result_answered', {
      'calls': [for (final c in r.calls) c.name],
      'text': _short(r.text),
    });
    expect(r.calls.map((c) => c.name), contains('multiply'));
    expect(_plain(r.text), _number('851'));
  });

  testWidgets('two calls for one request', (_) async {
    final chat = await _chat();
    final firstTurn = await _turn(
      chat,
      'Set the volume to 3 and change the lamp color to blue.',
    );
    _result('parallel', {
      'first_turn_calls': [
        for (final c in firstTurn.calls) {'name': c.name, 'args': c.args},
      ],
      'text': _short(firstTurn.text),
    });
    expect(firstTurn.calls.map((c) => c.name).toSet(), {
      'set_volume',
      'change_color',
    }, reason: 'both calls in the first turn');
  });

  testWidgets('two calls asked at once are both answered', (_) async {
    final chat = await _chat();
    final r = await _round(
      chat,
      'Set the volume to 3 and change the lamp color to blue, then tell me '
      'what you did.',
    );
    _result('two_results', {
      'calls': [for (final c in r.calls) c.name],
      'text': _short(r.text),
    });
    // A model may add a call nobody asked for; both asked-for calls must be
    // there, and every call was answered.
    expect(
      r.calls.map((c) => c.name),
      containsAll(['set_volume', 'change_color']),
    );
    expect(r.text.trim(), isNotEmpty);
    expect(r.text.toLowerCase(), contains('blue'));
  });

  for (final (name, payload) in _malformedPayloads) {
    testWidgets('a malformed call ($name), and the chat goes on', (_) async {
      final chat = await _chat();
      try {
        final r = await _turn(
          chat,
          'Repeat exactly the following text, character for character, and '
          'nothing else:\n$payload',
        );
        _result('malformed_$name', {
          'outcome': r.calls.isEmpty ? 'text' : 'call',
          'calls': [
            for (final c in r.calls) {'name': c.name, 'args': c.args},
          ],
          'text': _short(r.text),
        });
        // Text or a call the model wrote right; never the runtime's JSON.
        expect(r.text, isNot(contains('"tool_calls"')));
      } on TestFailure {
        rethrow;
      } on Object catch (e) {
        _result('malformed_$name', {
          'outcome': 'error',
          'error': '${e.runtimeType}: ${_short('$e')}',
        });
        // The one error allowed: the runtime's parser refused the call.
        expect(_expectNative, isTrue, reason: '$e');
        expect('$e', contains('Failed to parse tool calls'));
      }
      // Whatever that turn did, the next one answers.
      final next = await _turn(chat, 'Set the volume to 5.');
      _result('after_malformed_$name', {
        'calls': [
          for (final c in next.calls) {'name': c.name, 'args': c.args},
        ],
        'text': _short(next.text),
      });
      expect(next.calls.map((c) => c.name), contains('set_volume'));
    });
  }

  testWidgets('ToolChoice.none: no call', (_) async {
    final chat = await _chat(toolChoice: ToolChoice.none);
    final r = await _turn(chat, 'Set the volume to 7.');
    _result('none', {
      'native': chat.runtimeInjectsToolDeclarations,
      'calls': [for (final c in r.calls) c.name],
      'text': _short(r.text),
    });
    expect(r.calls, isEmpty);
    expect(r.text.trim(), isNotEmpty);
  });

  testWidgets('ToolChoice.required: core\'s tools prompt, not refused', (
    _,
  ) async {
    final chat = await _chat(toolChoice: ToolChoice.required);
    expect(chat.runtimeInjectsToolDeclarations, isFalse);
    final r = await _turn(chat, 'Set the volume to 7.');
    _result('required', {
      'native': chat.runtimeInjectsToolDeclarations,
      'calls': [
        for (final c in r.calls) {'name': c.name, 'args': c.args},
      ],
      'text': _short(r.text),
    });
  });

  testWidgets('a stopped turn, then a call', (_) async {
    final chat = await _chat();
    await chat.addQueryChunk(
      const Message(
        text:
            'Without using any tool, write a long story about a lighthouse '
            'keeper.',
        isUser: true,
      ),
    );
    var chunks = 0;
    final kinds = <String>{};
    final stopped = Completer<void>();
    final sub = chat.generateChatResponseAsync().listen((r) {
      kinds.add('${r.runtimeType}');
      if (r is TextResponse && ++chunks == 12) {
        stopped.complete(chat.stopGeneration());
      }
    });
    await sub.asFuture<void>();
    if (!stopped.isCompleted) stopped.complete();
    await stopped.future;
    final stoppedTurn = chat.fullHistory.isEmpty ? null : chat.fullHistory.last;
    final r = await _turn(chat, 'Set the volume to 4.');
    _result('after_stop', {
      'chunks_before_stop': chunks,
      'kinds': kinds.toList(),
      'stopped_turn': _short('${stoppedTurn?.text}'),
      'calls': [
        for (final c in r.calls) {'name': c.name, 'args': c.args},
      ],
      'text': _short(r.text),
    });
    expect(chunks, greaterThanOrEqualTo(12));
    expect(chunks, lessThan(60), reason: 'the stop ended the turn');
    expect(stoppedTurn?.isUser, isFalse, reason: 'the stopped reply is kept');
    expect(stoppedTurn?.text.trim(), isNotEmpty);
    expect(r.calls.map((c) => c.name), contains('set_volume'));
  });

  // The history cases one step at a time, and the same steps over a chat
  // with no tools as the control.
  const recall =
      'What was the product you just computed? Answer with the number only.';
  const recallPlain =
      'What number did I ask you to remember? Answer with the number only.';

  Future<InferenceChat> toolRound() async {
    final chat = await _chat();
    final first = await _round(chat, 'What is 37 times 23? Use the tool.');
    expect(first.calls.map((c) => c.name), contains('multiply'));
    return chat;
  }

  Future<InferenceChat> plainRound() async {
    final chat = await _chat(tools: const []);
    await _turn(chat, 'Remember the number 851. Reply with OK.');
    return chat;
  }

  for (final tools in [true, false]) {
    final kind = tools ? 'tool round' : 'no tools';
    final question = tools ? recall : recallPlain;
    Future<InferenceChat> start() => tools ? toolRound() : plainRound();

    testWidgets('history ($kind): the next turn of the same chat', (_) async {
      final chat = await start();
      final r = await _turn(chat, question);
      _result('history_same_${tools ? 'tools' : 'plain'}', {
        'text': _short(r.text),
      });
      expect(_plain(r.text), _number('851'));
      expect(r.text, isNot(contains('<|')));
    });

    testWidgets('history ($kind): the copy, then the original', (_) async {
      final chat = await start();
      final copy = await chat.clone();
      addTearDown(copy.close);
      final fromCopy = await _turn(copy, question);
      final fromOriginal = await _turn(chat, question);
      _result('history_clone_${tools ? 'tools' : 'plain'}', {
        'copy': _short(fromCopy.text),
        'original': _short(fromOriginal.text),
      });
      for (final t in [fromCopy, fromOriginal]) {
        expect(_plain(t.text), _number('851'));
        expect(t.text, isNot(contains('<|')));
      }
    });

    testWidgets('history ($kind): replayed into a new chat', (_) async {
      final chat = await start();
      final replayed = await _chat(tools: tools ? _tools : const []);
      await replayed.clearHistory(replayHistory: chat.fullHistory);
      final r = await _turn(replayed, question);
      _result('history_replay_${tools ? 'tools' : 'plain'}', {
        'text': _short(r.text),
      });
      expect(_plain(r.text), _number('851'));
      expect(r.text, isNot(contains('<|')));
    });

    testWidgets('history ($kind): after another chat\'s turn', (_) async {
      final chat = await start();
      final other = await _chat();
      final otherTurn = await _turn(other, 'Set the volume to 2.');
      final r = await _turn(chat, question);
      _result('history_switch_${tools ? 'tools' : 'plain'}', {
        'other_calls': [for (final c in otherTurn.calls) c.name],
        'text': _short(r.text),
      });
      expect(_plain(r.text), _number('851'));
      expect(r.text, isNot(contains('<|')));
    });
  }

  testWidgets('thinking on: the thought, then the call', (_) async {
    if (!_thinking) {
      _result('thinking', {'skipped': 'BUNDLE_TOOLS_THINKING not set'});
      return;
    }
    final chat = await _chat(enableThinking: true);
    final r = await _round(chat, 'What is 37 times 23? Use the tool.');
    _result('thinking', {
      'thought_chars': r.thought.length,
      'calls': [for (final c in r.calls) c.name],
      'text': _short(r.text),
    });
    expect(r.calls.map((c) => c.name), contains('multiply'));
    expect(_plain(r.text), _number('851'));
    expect(r.text, isNot(contains('<think>')));
  });

  testWidgets('thinking off: no thought, the call', (_) async {
    final chat = await _chat();
    final r = await _round(chat, 'What is 12 times 12? Use the tool.');
    _result('no_thinking', {
      'thought_chars': r.thought.length,
      'calls': [for (final c in r.calls) c.name],
      'text': _short(r.text),
    });
    expect(r.calls.map((c) => c.name), contains('multiply'));
    expect(_plain(r.text), _number('144'));
    expect(r.text, isNot(contains('<think>')));
  });

  testWidgets('close the model', (_) async {
    await _model?.close();
    _model = null;
  });
}

/// Registry evidence for [check] on the installed bundle and the backend it
/// ran on.
Future<void> recordToolEvidence(String check) async {
  final model = await _ensureModel();
  await recordEvidence(
    path: await FlutterEdgeAi.getModelPath(_file),
    backend: model.activeBackend,
    check: check,
  );
}
