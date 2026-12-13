// A history with tool calls that cannot be replayed by role (it starts with
// a model turn, or ends with one) is sent as one user message, the replay
// under which FunctionGemma repeats a call it made. That is said once, in a
// release build too (`print`, not the debug-only log).
import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

import 'ffi_test_support.dart';

class _Handle implements ConversationHandle {
  @override
  Stream<String> chatRawMessage(
    String messageJson, {
    bool enableThinking = false,
    SendOptions options = SendOptions.none,
  }) => const Stream.empty();

  @override
  void cancelGeneration() {}

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _call = Message.toolCall(
  calls: const [
    FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
  ],
);

Future<List<String>> _printed(List<Message> staged) async {
  final lines = <String>[];
  await runZoned(
    () async {
      final FfiInferenceModelSession session = ffiSessionForHandle(
        handle: _Handle(),
        modelType: ModelType.functionGemma,
        fileType: ModelFileType.litertlm,
        supportImage: false,
        supportAudio: false,
        tools: [lm.Tool(name: 'get_weather')],
        reopenWith: (_) async => throw StateError('not reached'),
        onClose: () {},
      );
      for (final message in staged) {
        await session.addQueryChunk(message);
      }
      for (var turn = 0; turn < 2; turn++) {
        try {
          await session.getResponse();
        } on Object {
          // What the turn does is not this test's question.
        }
        await session.addQueryChunk(const Message(text: 'More', isUser: true));
      }
      await session.close();
    },
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => lines.add(line),
    ),
  );
  return lines
      .where((l) => l.contains('replayed as one user message'))
      .toList();
}

void main() {
  test(
    'a tool history that starts with a model turn says it is flat',
    () async {
      final lines = await _printed([
        const Message(text: 'Earlier answer.'),
        const Message(text: 'Weather in Paris?', isUser: true),
        _call,
        Message.toolResponse(toolName: 'get_weather', response: {'t': 1}),
      ]);
      expect(lines, hasLength(1));
      expect(lines.single, contains('WARNING'));
    },
  );

  test('a tool history that ends with a model turn says it is flat', () async {
    final lines = await _printed([
      const Message(text: 'Weather in Paris?', isUser: true),
      _call,
    ]);
    expect(lines, hasLength(1));
  });

  test('a history replayed by role, and a live turn, say nothing', () async {
    expect(
      await _printed([
        const Message(text: 'Weather in Paris?', isUser: true),
        _call,
        Message.toolResponse(toolName: 'get_weather', response: {'t': 1}),
      ]),
      isEmpty,
    );
    expect(
      await _printed([const Message(text: 'Hello', isUser: true)]),
      isEmpty,
    );
  });
}
