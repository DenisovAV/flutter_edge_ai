import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

/// A tool call is counted before it is committed. When counting it fails,
/// the turn fails with that error: the call is neither committed nor shown,
/// as text or as a call.

final _countFailure = StateError('sizeInTokens failed');

/// Answers one turn with [reply]; special tokens stream in one piece, the
/// rest a few characters at a time. [sizeInTokens] throws [_countFailure]
/// for the call's text.
final class _Session extends InferenceModelSession with RawSdkResponseSession {
  _Session(this.reply, {this.raw});

  final String reply;
  final String? raw;

  /// Counting a call fails only once this is set: the user's message and
  /// the tools prompt are counted before it.
  bool armed = false;

  @override
  String? get lastRawResponse => raw;

  bool _isCall(String text) =>
      text.contains('"name"') ||
      text.contains('<|python_tag|>') ||
      text.contains('"tool_calls"');

  @override
  Future<int> sizeInTokens(String text) async {
    if (armed && _isCall(text)) throw _countFailure;
    return text.length;
  }

  @override
  Future<void> addQueryChunk(Message message) async {}

  @override
  Future<String> getResponse() async => reply;

  @override
  Stream<String> getResponseAsync() async* {
    final pieces = RegExp(
      r'<\|python_tag\|>|<\|eot_id\|>|[^<]{1,3}|<',
      dotAll: true,
    ).allMatches(reply);
    for (final piece in pieces) {
      yield piece.group(0)!;
    }
  }

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> closeSession() async {}
}

Future<(InferenceChat, _Session)> _chat(
  String reply, {
  required ModelType modelType,
  ModelFileType fileType = ModelFileType.task,
  String? raw,
}) async {
  final session = _Session(reply, raw: raw);
  final chat = InferenceChat(
    sessionCreator: () async => session,
    maxTokens: 100000,
    tokenBuffer: 0,
    supportsFunctionCalls: true,
    tools: const [Tool(name: 'f', description: 'f')],
    modelType: modelType,
    fileType: fileType,
  );
  await chat.initSession();
  return (chat, session);
}

void main() {
  const cases = <(String, ModelType, ModelFileType, String, String?)>[
    // Decided at the end of the stream (a tagged Llama call waits for it).
    (
      'Llama, end of stream',
      ModelType.llama,
      ModelFileType.task,
      '<|python_tag|>[f(a="x")]',
      null,
    ),
    // Completed mid-stream.
    (
      'JSON, mid-stream',
      ModelType.gemmaIt,
      ModelFileType.task,
      '{"name": "f", "parameters": {"a": "x"}}',
      null,
    ),
    // From the session's structured response.
    (
      'SDK passthrough',
      ModelType.gemma4,
      ModelFileType.litertlm,
      '{"role":"assistant","tool_calls":[{"type":"function",'
          '"function":{"name":"f","arguments":{"a":"x"}}}]}',
      '{"role":"assistant","tool_calls":[{"type":"function",'
          '"function":{"name":"f","arguments":{"a":"x"}}}]}',
    ),
  ];

  for (final (label, modelType, fileType, reply, raw) in cases) {
    for (final streamed in [true, false]) {
      final mode = streamed ? 'streamed' : 'blocking';
      test('$label, $mode: a failed count fails the turn', () async {
        final (chat, session) = await _chat(
          reply,
          modelType: modelType,
          fileType: fileType,
          raw: raw,
        );
        await chat.addQueryChunk(const Message(text: 'go', isUser: true));
        final countBefore = chat.currentTokens;
        session.armed = true;
        final shown = <ModelResponse>[];
        Object? failure;
        try {
          if (streamed) {
            await for (final r in chat.generateChatResponseAsync()) {
              shown.add(r);
            }
          } else {
            shown.add(await chat.generateChatResponse());
          }
        } catch (e) {
          failure = e;
        }
        expect(failure, same(_countFailure), reason: 'shown: $shown');
        expect(
          shown.whereType<FunctionCallResponse>(),
          isEmpty,
          reason: 'the call is not shown as a call',
        );
        expect(
          shown
              .whereType<TextResponse>()
              .map((r) => r.token)
              .join()
              .contains('f'),
          isFalse,
          reason: 'the call is not shown as text: $shown',
        );
        expect(
          chat.fullHistory.where((m) => m.type == MessageType.toolCall),
          isEmpty,
          reason: 'nothing committed',
        );
        expect(
          chat.fullHistory.map((m) => m.text),
          isNot(contains(contains('"name"'))),
        );
        // A count failure is not an engine failure: the staged message stays,
        // and nothing of the call was counted.
        expect(chat.currentTokens, countBefore);
        expect(chat.fullHistory.last.text, 'go');
        expect(chat.fullHistory.last.isUser, isTrue);
      });
    }
  }
}
