// liteRtLmReplay: which staged messages are a replayed history, and the
// LiteRT-LM messages they become.
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/history_replay.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

final _question = const Message(text: 'Weather in Paris?', isUser: true);
final _call = Message.toolCall(
  calls: const [
    FunctionCallResponse(
      name: 'get_weather',
      args: {'city': 'Paris'},
      id: 'c1',
    ),
  ],
);
final _result = Message.toolResponse(
  toolName: 'get_weather',
  response: {'temp_c': 18},
  toolCallId: 'c1',
);

({List<lm.Message> history, lm.Message send, bool carriesToolResponse})?
_replay(List<Message> staged, {bool tools = true}) => liteRtLmReplay(
  staged,
  modelType: tools ? ModelType.gemma4 : ModelType.qwen3,
  fileType: ModelFileType.litertlm,
  sendsToolResults: tools,
  order: const MultimodalOrder(),
);

void main() {
  test('nothing to replay without a model message', () {
    expect(_replay([_question]), isNull);
    expect(_replay([_question, _result]), isNull);
    expect(_replay([_question, _call]), isNull, reason: 'no turn to answer');
  });

  test('a tool history: the call in the model turn, the results sent', () {
    final r = _replay([_question, _call, _result])!;
    expect(r.history.map((m) => m.role), [lm.Role.user, lm.Role.model]);
    expect(r.history.last.contents, isEmpty);
    final call = r.history.last.toolCalls.single;
    expect(call.name, 'get_weather');
    expect(call.arguments, {'city': 'Paris'});
    expect(call.id, 'c1');
    expect(r.send.role, lm.Role.tool);
    expect(r.carriesToolResponse, isTrue);
    final result = r.send.contents.single as lm.ToolResponseContent;
    expect(result.name, 'get_weather');
    expect(result.response, {'temp_c': 18});
    expect(result.id, 'c1');
  });

  test('consecutive messages of a role are one turn', () {
    final r = _replay([
      const Message(text: 'Tools prompt. ', isUser: true),
      _question,
      const Message(text: 'Let me check.'),
      _call,
      _call,
      _result,
      _result,
      const Message(text: 'Thanks', isUser: true),
    ])!;
    expect(r.history.map((m) => m.role), [
      lm.Role.user,
      lm.Role.model,
      lm.Role.tool,
    ]);
    expect(r.history.first.text, 'Tools prompt. Weather in Paris?');
    expect(r.history[1].text, 'Let me check.');
    expect(r.history[1].toolCalls, hasLength(2));
    expect(r.history[2].contents, hasLength(2));
    expect(r.send.role, lm.Role.user);
    expect(r.send.text, 'Thanks');
    expect(r.carriesToolResponse, isFalse);
  });

  test('a model whose tools core runs: the call as model text, the result '
      'as user text', () {
    final r = _replay([_question, _call, _result], tools: false)!;
    expect(r.history.map((m) => m.role), [lm.Role.user, lm.Role.model]);
    expect(r.history.last.toolCalls, isEmpty);
    expect(r.history.last.text, _call.text);
    expect(r.send.role, lm.Role.user);
    expect(r.send.text, startsWith('<tool_response>\nTool Name: get_weather'));
  });

  test('UI-only messages are left out, media stay with their turn', () {
    final image = Uint8List.fromList([0xFF, 0xD8, 0xFF]);
    final r = _replay([
      Message.withImage(text: 'What is this?', imageBytes: image, isUser: true),
      const Message(text: 'A cat.'),
      Message.thinking(text: 'hmm'),
      Message.systemInfo(text: 'Calling a tool'),
      const Message(text: 'Sure?', isUser: true),
    ])!;
    expect(r.history.map((m) => m.role), [lm.Role.user, lm.Role.model]);
    expect(r.history.first.contents.whereType<lm.ImageBytesContent>(), [
      isA<lm.ImageBytesContent>(),
    ]);
    expect(r.history.last.text, 'A cat.');
    expect(r.send.text, 'Sure?');
  });

  test('a call\'s narration is the model turn\'s text beside its calls', () {
    final narrated = Message.toolCall(
      calls: const [
        FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
      ],
      narration: 'Let me check the weather.',
    );
    final native = _replay([_question, narrated, _result])!;
    expect(native.history.last.text, 'Let me check the weather.');
    expect(native.history.last.toolCalls.single.name, 'get_weather');
    final text = _replay([_question, narrated, _result], tools: false)!;
    expect(text.history.last.toolCalls, isEmpty);
    expect(
      text.history.last.text,
      'Let me check the weather.\n${narrated.text}',
    );
  });
}
