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

({List<lm.Message> history, lm.Message send})? _replay(
  List<Message> staged, {
  bool tools = true,
  ModelType? modelType,
  MultimodalOrder order = const MultimodalOrder(),
}) => liteRtLmReplay(
  staged,
  modelType: modelType ?? (tools ? ModelType.gemma4 : ModelType.qwen3),
  fileType: ModelFileType.litertlm,
  sendsToolResults: tools,
  order: order,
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

  test('a call\'s narration is the model turn\'s text beside its calls, '
      'where core keeps it for the family', () {
    final narrated = Message.toolCall(
      calls: const [
        FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
      ],
      narration: 'Let me check the weather.',
    );
    final native = _replay([
      _question,
      narrated,
      _result,
    ], modelType: ModelType.functionGemma)!;
    expect(native.history.last.text, 'Let me check the weather.');
    expect(native.history.last.toolCalls.single.name, 'get_weather');
    final text = _replay([_question, narrated, _result], tools: false)!;
    expect(text.history.last.toolCalls, isEmpty);
    expect(
      text.history.last.text,
      'Let me check the weather.\n${narrated.text}',
    );
  });

  test('core leaves a call\'s narration out for Gemma 4 and Llama 3, '
      'structured or as text', () {
    final narrated = Message.toolCall(
      calls: const [
        FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
      ],
      narration: 'Let me check the weather.',
    );
    for (final type in [ModelType.gemma4, ModelType.llama]) {
      final structured = _replay([
        _question,
        narrated,
        _result,
      ], modelType: type)!;
      expect(structured.history.last.contents, isEmpty, reason: '$type');
      final asText = _replay(
        [_question, narrated, _result],
        tools: false,
        modelType: type,
      )!;
      expect(asText.history.last.text, narrated.text, reason: '$type');
    }
  });

  test('an empty narration is no text', () {
    final call = Message.toolCall(
      calls: const [FunctionCallResponse(name: 'get_weather', args: {})],
      narration: '',
    );
    final r = _replay([_question, call, _result], modelType: ModelType.qwen3)!;
    expect(r.history.last.contents, isEmpty);
  });

  test('a history that starts with a model turn is not replayed by role', () {
    // InferenceChat trims the oldest user message first, so a restored
    // history can start with its reply: LiteRT-LM's templates refuse a
    // conversation that does not start with the user (ONNX's replay too).
    const reply = Message(text: 'A cat.');
    expect(_replay([reply, _question, _call, _result]), isNull);
    expect(_replay([_call, _result, _question, _call, _result]), isNull);
    // The same history from its first user turn on is replayed.
    expect(_replay([_question, _call, _result]), isNotNull);
  });

  test('a result that follows no call is user text, not a tool message', () {
    // A call core could not read is the model's text; its result then
    // answers nothing the conversation holds a call for.
    const call = Message(
      text: 'get_weather(Paris)',
      type: MessageType.toolCall,
    );
    final r = _replay([_question, call, _result])!;
    expect(r.history.map((m) => m.role), [lm.Role.user, lm.Role.model]);
    expect(r.history.last.toolCalls, isEmpty);
    expect(r.send.role, lm.Role.user);
    expect(r.send.text, contains('<tool_response>'));
  });

  test('a model turn is its text, then its calls, whichever came first', () {
    final r = _replay([
      _question,
      _call,
      const Message(text: 'Done.'),
      _result,
    ])!;
    expect(r.history.last.text, 'Done.');
    expect(r.history.last.toolCalls, hasLength(1));
  });

  test('an empty model message is no turn', () {
    expect(_replay([_question, const Message(text: ''), _question]), isNull);
    final r = _replay([
      _question,
      const Message(text: ''),
      const Message(text: 'Hi.'),
      _question,
    ])!;
    expect(r.history.last.text, 'Hi.');
  });

  test('nothing staged is nothing to replay', () {
    expect(_replay(const []), isNull);
  });

  test('media: a message\'s images list and audio, and where they go', () {
    final a = Uint8List.fromList([1, 2]);
    final b = Uint8List.fromList([3]);
    final clip = Uint8List.fromList([9, 9]);
    final many = Message(
      text: 'Compare',
      isUser: true,
      images: [a, b],
      audioBytes: clip,
    );
    final staged = [many, const Message(text: 'x'), _question];
    final before = _replay(staged)!;
    expect(before.history.first.contents.map((c) => c.runtimeType), [
      lm.ImageBytesContent,
      lm.ImageBytesContent,
      lm.AudioBytesContent,
      lm.TextContent,
    ]);
    final after = _replay(
      staged,
      order: const MultimodalOrder(
        images: MediaPosition.afterText,
        audio: MediaPosition.afterText,
      ),
    )!;
    expect(after.history.first.contents.map((c) => c.runtimeType), [
      lm.TextContent,
      lm.ImageBytesContent,
      lm.ImageBytesContent,
      lm.AudioBytesContent,
    ]);
  });

  test('the notice for a tool history that replays flat', () {
    expect(liteRtLmFlatReplayNotice([_question, _call]), contains('WARNING'));
    expect(
      liteRtLmFlatReplayNotice([_question, const Message(text: 'x')]),
      isNull,
    );
  });
}
