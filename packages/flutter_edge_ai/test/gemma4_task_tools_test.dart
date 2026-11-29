import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

/// A MediaPipe-like session: it has no native tools (no
/// [RawSdkResponseSession]), records every staged chunk and answers each turn
/// with the next scripted reply, as text.
class _TextSession extends InferenceModelSession {
  _TextSession(this._replies);

  final List<String> _replies;
  final List<String> staged = [];
  int _turn = 0;

  String _next() => _turn < _replies.length ? _replies[_turn++] : 'done';

  @override
  Future<void> addQueryChunk(Message message) async => staged.add(message.text);

  @override
  Future<String> getResponse() async => _next();

  @override
  Stream<String> getResponseAsync() async* {
    // Token by token, as a runtime streams it.
    for (final piece in RegExp(r'.{1,4}', dotAll: true).allMatches(_next())) {
      yield piece.group(0)!;
    }
  }

  @override
  Future<int> sizeInTokens(String text) async => 0;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> close() async {}
}

/// A `.litertlm`-like session: native tools, so the call would come in
/// [lastRawResponse]; here there is none.
class _SdkSession extends _TextSession with RawSdkResponseSession {
  _SdkSession(super.replies);

  @override
  String? get lastRawResponse => null;
}

const _tool = Tool(
  name: 'get_time',
  description: 'Get the current time.',
  parameters: {
    'type': 'object',
    'properties': {
      'tz': {'type': 'string'},
    },
    'required': ['tz'],
  },
);

const _jsonCall = '{"name": "get_time", "parameters": {"tz": "CST"}}';

Future<InferenceChat> _chat(
  InferenceModelSession session, {
  required ModelFileType fileType,
}) async {
  final chat = InferenceChat(
    sessionCreator: () async => session,
    maxTokens: 1024,
    supportsFunctionCalls: true,
    tools: const [_tool],
    modelType: ModelType.gemma4,
    fileType: fileType,
  );
  await chat.initSession();
  return chat;
}

bool _wovePrompt(_TextSession s) =>
    s.staged.any((t) => t.contains('You have access to functions'));

void main() {
  // MediaPipe `.task` has no native tools: its Gemma 4 sessions drop the tools
  // they are given. Core's tools prompt and parser are then the only way a
  // Gemma 4 chat there calls a tool.
  {
    const fileType = ModelFileType.task;
    group('Gemma 4 on task', () {
      test('the chat weaves the tools prompt', () async {
        final session = _TextSession(const []);
        final chat = await _chat(session, fileType: fileType);
        expect(chat.runtimeInjectsToolDeclarations, isFalse);
        await chat.addQueryChunk(
          const Message(text: 'What time is it in Chicago?', isUser: true),
        );
        expect(_wovePrompt(session), isTrue);
      });

      test('a JSON call in the text is a function call (sync)', () async {
        final session = _TextSession(const [_jsonCall]);
        final chat = await _chat(session, fileType: fileType);
        await chat.addQueryChunk(
          const Message(text: 'What time is it in Chicago?', isUser: true),
        );
        final response = await chat.generateChatResponse();
        expect(response, isA<FunctionCallResponse>());
        final call = response as FunctionCallResponse;
        expect(call.name, 'get_time');
        expect(call.args, {'tz': 'CST'});
      });

      test('a JSON call in the stream is a function call', () async {
        final session = _TextSession(const [_jsonCall]);
        final chat = await _chat(session, fileType: fileType);
        await chat.addQueryChunk(
          const Message(text: 'What time is it in Chicago?', isUser: true),
        );
        final responses = await chat.generateChatResponseAsync().toList();
        final calls = responses.whereType<FunctionCallResponse>().toList();
        expect(calls, hasLength(1));
        expect(calls.single.name, 'get_time');
        expect(calls.single.args, {'tz': 'CST'});
        expect(
          responses.whereType<TextResponse>().map((r) => r.token).join(),
          isNot(contains('get_time')),
          reason: 'the call JSON must not reach the text stream',
        );
      });
    });
  }

  group('Gemma 4 on .bin keeps what it had', () {
    // Its turns are written by hand, one full turn per message, so the tools
    // prompt would be a user turn of its own; `.bin` is not moved to it.
    test('no tools prompt, and JSON in the text stays text', () async {
      final session = _TextSession(const [_jsonCall]);
      final chat = await _chat(session, fileType: ModelFileType.binary);
      expect(chat.runtimeInjectsToolDeclarations, isTrue);
      await chat.addQueryChunk(
        const Message(text: 'What time is it in Chicago?', isUser: true),
      );
      expect(_wovePrompt(session), isFalse);
      expect(await chat.generateChatResponse(), isA<TextResponse>());
    });
  });

  group('Gemma 4 with no file type gets the JSON format', () {
    test('FunctionCallParser reads a JSON call', () {
      final calls = FunctionCallParser.parseAll(
        _jsonCall,
        modelType: ModelType.gemma4,
      );
      expect(calls.single.name, 'get_time');
      expect(FunctionCallParser.usesSdkPassthrough(ModelType.gemma4), isFalse);
    });

    test('InferenceChat defaults to .task and weaves the prompt', () async {
      final session = _TextSession(const []);
      final chat = InferenceChat(
        sessionCreator: () async => session,
        maxTokens: 1024,
        supportsFunctionCalls: true,
        tools: const [_tool],
        modelType: ModelType.gemma4,
      );
      await chat.initSession();
      expect(chat.runtimeInjectsToolDeclarations, isFalse);
      await chat.addQueryChunk(
        const Message(text: 'What time is it in Chicago?', isUser: true),
      );
      expect(_wovePrompt(session), isTrue);
    });
  });

  group('Gemma 4 on .litertlm keeps the runtime\'s tools', () {
    test('no tools prompt: the runtime renders the declarations', () async {
      final session = _SdkSession(const []);
      final chat = await _chat(session, fileType: ModelFileType.litertlm);
      expect(chat.runtimeInjectsToolDeclarations, isTrue);
      await chat.addQueryChunk(
        const Message(text: 'What time is it in Chicago?', isUser: true),
      );
      expect(_wovePrompt(session), isFalse);
    });

    test('JSON in the text is not read as a call (sync)', () async {
      // The runtime reports calls structurally; text that looks like a call
      // is text.
      final session = _SdkSession(const [_jsonCall]);
      final chat = await _chat(session, fileType: ModelFileType.litertlm);
      await chat.addQueryChunk(
        const Message(text: 'Print a JSON example.', isUser: true),
      );
      final response = await chat.generateChatResponse();
      expect(response, isA<TextResponse>());
    });
  });
}
