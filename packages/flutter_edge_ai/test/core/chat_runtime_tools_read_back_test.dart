import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/engine.dart' show EngineTurn;
import 'package:flutter_test/flutter_test.dart';

/// An engine that renders and parses a model's tools itself reports it with
/// `runtimeInjectsToolDeclarations: true` (LiteRT-LM for Qwen3.5, Qwen2.5 and
/// LFM2 bundles, whose model types have a text format of their own). On a
/// session that reports calls structurally the chat then reads calls from
/// `lastRawResponse`, never from the reply's text.
final class _SdkSession extends InferenceModelSession
    with RawSdkResponseSession {
  _SdkSession(this.tokens, this.raw);

  final List<String> tokens;
  final String? raw;
  final List<Message> staged = [];

  @override
  EngineTurn startTurn() => EngineTurn(text: getResponseAsync(), end: null);

  @override
  void validateMessage(Message message) {}

  @override
  String? get lastRawResponse => raw;

  @override
  Future<void> addQueryChunk(Message message) async => staged.add(message);
  @override
  Future<String> getResponse() async => tokens.join();
  @override
  Stream<String> getResponseAsync() => Stream.fromIterable(tokens);
  @override
  Future<int> sizeInTokens(String text) async => text.length ~/ 4;
  @override
  Future<void> stopGeneration() async {}
  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();
  @override
  Future<void> closeSession() async {}
}

const _tool = Tool(
  name: 'set_volume',
  description: 'Set the volume',
  parameters: {
    'type': 'object',
    'properties': {
      'level': {'type': 'integer'},
    },
  },
);

const _rawCall =
    '{"role":"assistant","tool_calls":[{"type":"function","function":'
    '{"name":"set_volume","arguments":{"level":7}}}]}';

/// Text a Qwen model may write that core's Qwen format would read as a call.
const _callLikeText =
    '<tool_call>{"name": "set_volume", "arguments": {"level": 3}}</tool_call>';

Future<(InferenceChat, _SdkSession)> _chat(
  List<String> tokens, {
  String? raw,
  bool? runtimeInjects,
  ModelType modelType = ModelType.qwen35,
}) async {
  final session = _SdkSession(tokens, raw);
  final chat = InferenceChat(
    sessionCreator: () async => session,
    maxTokens: 1024,
    modelType: modelType,
    fileType: ModelFileType.litertlm,
    supportsFunctionCalls: true,
    tools: const [_tool],
    runtimeInjectsToolDeclarations: runtimeInjects,
  );
  await chat.initSession();
  await chat.addQuery(const Message(text: 'louder', isUser: true));
  return (chat, session);
}

void main() {
  for (final modelType in [
    ModelType.qwen35,
    ModelType.qwen,
    ModelType.general,
  ]) {
    group('${modelType.name} chat whose engine runs the tools', () {
      test('writes no tools prompt', () async {
        final (_, session) = await _chat(
          const ['ok'],
          runtimeInjects: true,
          modelType: modelType,
        );
        expect(
          session.staged.map((m) => m.text).join(),
          isNot(contains('You have access to functions')),
        );
      });

      test('sync: the call comes from lastRawResponse', () async {
        final (chat, _) = await _chat(
          const [_rawCall],
          raw: _rawCall,
          runtimeInjects: true,
          modelType: modelType,
        );
        final response = await chat.generateChatResponse();
        expect(response, isA<FunctionCallResponse>());
        final call = response as FunctionCallResponse;
        expect(call.name, 'set_volume');
        expect(call.args, {'level': 7});
      });

      test(
        'stream: the call comes from lastRawResponse, no JSON leaks',
        () async {
          // LiteRT-LM streams a call as one chunk of its own.
          final (chat, _) = await _chat(
            const [_rawCall],
            raw: _rawCall,
            runtimeInjects: true,
            modelType: modelType,
          );
          final out = await chat.generateChatResponseAsync().toList();
          expect(out.whereType<TextResponse>(), isEmpty);
          final calls = out.whereType<FunctionCallResponse>().toList();
          expect(calls.single.args, {'level': 7});
        },
      );

      test('sync: call-like text with no structured call stays text', () async {
        final (chat, _) = await _chat(
          const [_callLikeText],
          raw: '{"role":"assistant","content":[]}',
          runtimeInjects: true,
          modelType: modelType,
        );
        final response = await chat.generateChatResponse();
        expect(response, isA<TextResponse>());
      });

      test(
        'stream: an answer that starts with "{" streams and is kept',
        () async {
          final (chat, _) = await _chat(
            const ['{"volume": ', '3}'],
            raw: '{"role":"assistant","content":[]}',
            runtimeInjects: true,
            modelType: modelType,
          );
          final out = await chat.generateChatResponseAsync().toList();
          expect(out.whereType<FunctionCallResponse>(), isEmpty);
          expect(out.whereType<TextResponse>().length, 2);
          expect(chat.fullHistory.last.text, '{"volume": 3}');
        },
      );

      test(
        'stream: call-like text with no structured call stays text',
        () async {
          final (chat, _) = await _chat(
            const [_callLikeText],
            raw: '{"role":"assistant","content":[]}',
            runtimeInjects: true,
            modelType: modelType,
          );
          final out = await chat.generateChatResponseAsync().toList();
          expect(out.whereType<FunctionCallResponse>(), isEmpty);
          expect(
            out.whereType<TextResponse>().map((t) => t.token).join(),
            _callLikeText,
          );
        },
      );
    });
  }

  test('without the flag a Qwen chat still parses its text format', () async {
    final (chat, session) = await _chat(const [_callLikeText], raw: _rawCall);
    expect(
      session.staged.map((m) => m.text).join(),
      contains('You have access to functions'),
    );
    final response = await chat.generateChatResponse();
    expect(response, isA<FunctionCallResponse>());
    expect((response as FunctionCallResponse).args, {'level': 3});
  });

  test('the flag on a session without a structured response still parses '
      'the text (an engine that only renders the tools)', () async {
    final session = _TextSession(const [_callLikeText]);
    final chat = InferenceChat(
      sessionCreator: () async => session,
      maxTokens: 1024,
      modelType: ModelType.qwen,
      fileType: ModelFileType.gguf,
      supportsFunctionCalls: true,
      tools: const [_tool],
      runtimeInjectsToolDeclarations: true,
    );
    await chat.initSession();
    await chat.addQuery(const Message(text: 'louder', isUser: true));
    final response = await chat.generateChatResponse();
    expect(response, isA<FunctionCallResponse>());
    expect((response as FunctionCallResponse).args, {'level': 3});
  });
}

/// A session that reports no structured response (llama's).
final class _TextSession extends InferenceModelSession {
  _TextSession(this.tokens);

  final List<String> tokens;

  @override
  EngineTurn startTurn() => EngineTurn(text: getResponseAsync(), end: null);
  @override
  void validateMessage(Message message) {}
  @override
  Future<void> addQueryChunk(Message message) async {}
  @override
  Future<String> getResponse() async => tokens.join();
  @override
  Stream<String> getResponseAsync() => Stream.fromIterable(tokens);
  @override
  Future<int> sizeInTokens(String text) async => text.length ~/ 4;
  @override
  Future<void> stopGeneration() async {}
  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();
  @override
  Future<void> closeSession() async {}
}
