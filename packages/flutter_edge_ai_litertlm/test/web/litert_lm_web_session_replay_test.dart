// A history replayed into a web session (core's rebuild, clearHistory,
// a Genkit request) reaches the runtime by role: the conversation is opened
// again from the history (user, the model's turn with its calls, tool
// results) and the last turn is sent, as natively. A reopen that fails must
// not leave the session holding the conversation it closed.
//
// tool/test_all.sh runs it in Chrome (dart2js and dart2wasm). By hand:
//   flutter test --platform chrome test/web/litert_lm_web_session_replay_test.dart
@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/web_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/litertlm_dart.dart' as lm;

import 'web_session_fixture.dart';

/// A Conversation that records what it was sent and answers with an empty
/// reply, and whether it was deleted.
({JSObject conversation, List<JSAny?> sent, List<bool> deleted}) _stub() {
  final sent = <JSAny?>[];
  final deleted = <bool>[];
  JSObject iterator() {
    var step = 0;
    return JSObject()
      ..['next'] = (() {
        if (step++ > 0) {
          return Future<JSObject>.value(JSObject()..['done'] = true.toJS).toJS;
        }
        final value = {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'ok'},
          ],
        }.jsify();
        return Future<JSObject>.value(
          JSObject()
            ..['done'] = false.toJS
            ..['value'] = value,
        ).toJS;
      }).toJS;
  }

  final conversation = JSObject()
    ..['sendMessageStreaming'] = ((JSAny? message) {
      sent.add(message);
      return iterator();
    }).toJS
    ..['cancel'] = (() {}).toJS
    ..['getHistory'] = (() {
      final last = sent.last;
      final message = last.isA<JSString>()
          ? ({'role': 'user', 'content': (last as JSString).toDart}.jsify())
          : last;
      final reply = {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'ok'},
        ],
      }.jsify();
      return Future<JSArray<JSAny?>>.value([message, reply].toJS).toJS;
    }).toJS
    ..['delete'] = (() {
      deleted.add(true);
      return Future<void>.value().toJS;
    }).toJS;
  return (conversation: conversation, sent: sent, deleted: deleted);
}

final class _CreateRefused implements Exception {
  @override
  String toString() => 'CreateRefused: no room for the history';
}

final _tool = lm.Tool(name: 'get_weather');

Future<void> _stage(LiteRtLmWebSession session, {String? narration}) async {
  await session.addQueryChunk(
    const Message(text: "What's the weather in Paris?", isUser: true),
  );
  await session.addQueryChunk(
    Message.toolCall(
      calls: const [
        FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
      ],
      narration: narration,
    ),
  );
  await session.addQueryChunk(
    Message.toolResponse(toolName: 'get_weather', response: {'temp_c': 18}),
  );
}

void main() {
  test('a replayed tool history opens the conversation from the history '
      'and sends the tool result', () async {
    final first = _stub();
    final second = _stub();
    List<lm.Message>? opened;
    final session = webSessionOver(
      first.conversation,
      modelType: ModelType.functionGemma,
      tools: [_tool],
      reopenWith: (history) async {
        opened = history;
        return webConversationOver(second.conversation, tools: [_tool]);
      },
    );
    await _stage(session, narration: 'Let me check.');
    await session.getResponse();
    expect(first.deleted, isNotEmpty, reason: 'the first conversation closed');
    expect(first.sent, isEmpty);
    expect(opened!.map((m) => m.role), [lm.Role.user, lm.Role.model]);
    expect(opened!.last.text, 'Let me check.');
    expect(opened!.last.toolCalls.single.name, 'get_weather');
    expect(opened!.last.toolCalls.single.arguments, {'city': 'Paris'});
    final sent = jsonEncode(second.sent.single.dartify());
    expect(sent, contains('get_weather'));
    expect(sent, contains('temp_c'));
    await session.close();
  });

  test(
    'a replay is taken once: the second turn keeps the conversation',
    () async {
      final first = _stub();
      final second = _stub();
      var opens = 0;
      final session = webSessionOver(
        first.conversation,
        modelType: ModelType.functionGemma,
        tools: [_tool],
        reopenWith: (history) async {
          opens++;
          return webConversationOver(second.conversation, tools: [_tool]);
        },
      );
      await _stage(session);
      await session.getResponse();
      await session.addQueryChunk(
        const Message(text: 'And Rome?', isUser: true),
      );
      await session.getResponse();
      expect(opens, 1);
      expect(second.sent, hasLength(2));
      await session.close();
    },
  );

  test('a refused reopen fails the turn, and every later one, with the '
      'original error', () async {
    final first = _stub();
    final session = webSessionOver(
      first.conversation,
      modelType: ModelType.functionGemma,
      tools: [_tool],
      reopenWith: (_) async => throw _CreateRefused(),
    );
    await _stage(session);
    await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
    await session.addQueryChunk(const Message(text: 'Again?', isUser: true));
    await expectLater(session.getResponse(), throwsA(isA<_CreateRefused>()));
    // Stopping, and closing, a session that holds no live conversation.
    await session.stopGeneration();
    await session.close();
  });

  test(
    'Gemma 4 gets no narration beside the call, as core keeps it out',
    () async {
      final first = _stub();
      final second = _stub();
      List<lm.Message>? opened;
      final session = webSessionOver(
        first.conversation,
        modelType: ModelType.gemma4,
        tools: [_tool],
        reopenWith: (history) async {
          opened = history;
          return webConversationOver(second.conversation, tools: [_tool]);
        },
      );
      await _stage(session, narration: 'Let me check.');
      await session.getResponse();
      expect(opened!.last.contents, isEmpty);
      expect(opened!.last.toolCalls, hasLength(1));
      await session.close();
    },
  );

  test('a tool history that starts with a model turn is not replayed by '
      'role, and says so', () async {
    final first = _stub();
    var opens = 0;
    final printed = <String>[];
    await runZoned(
      () async {
        final session = webSessionOver(
          first.conversation,
          modelType: ModelType.functionGemma,
          tools: [_tool],
          reopenWith: (history) async {
            opens++;
            throw StateError('not reached');
          },
        );
        await session.addQueryChunk(const Message(text: 'Earlier answer.'));
        await _stage(session);
        await session.getResponse();
        await session.close();
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => printed.add(line),
      ),
    );
    expect(opens, 0);
    expect(first.sent, hasLength(1));
    expect(
      printed.where((l) => l.contains('replayed as one user message')),
      hasLength(1),
    );
  });

  test(
    'the notice for a tool history sent flat is said once per session',
    () async {
      final first = _stub();
      final printed = <String>[];
      await runZoned(
        () async {
          final session = webSessionOver(
            first.conversation,
            modelType: ModelType.functionGemma,
            tools: [_tool],
            reopenWith: (_) async => throw StateError('not reached'),
          );
          await session.addQueryChunk(const Message(text: 'Earlier answer.'));
          await _stage(session);
          await session.getResponse();
          await session.addQueryChunk(
            const Message(text: 'More', isUser: true),
          );
          await session.getResponse();
          await session.close();
        },
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => printed.add(line),
        ),
      );
      expect(
        printed.where((l) => l.contains('replayed as one user message')),
        hasLength(1),
      );
    },
  );
}
