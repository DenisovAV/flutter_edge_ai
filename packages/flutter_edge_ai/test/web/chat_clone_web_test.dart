// A cancelled hooked turn in a browser: its engine stream may never send
// another event, and the chat must still see the turn end.
@TestOn('browser')
library;

import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Session extends InferenceModelSession {
  @override
  Future<void> addQueryChunk(Message message) async {}

  @override
  Stream<String> getResponseAsync() => const Stream.empty();

  @override
  Future<String> getResponse() async => '';

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<InferenceModelSession> cloneSession() async => _Session();

  @override
  Future<void> closeSession() async {}
}

final class _Hooks extends ChatTurnHooks {
  _Hooks(this.stream);

  final Stream<ModelResponse> stream;

  @override
  Stream<ModelResponse> responses(
    InferenceModelSession session, {
    required int tokenBuffer,
  }) => stream;

  @override
  TurnEnd lastTurnEnd(InferenceModelSession session) => TurnEnd.stopped;
}

final class _Model extends InferenceModel {
  _Model(this.stream);

  final Stream<ModelResponse> stream;

  @override
  InferenceModelSession? get session => null;

  @override
  int get maxTokens => 4096;

  @override
  ModelFileType get fileType => ModelFileType.task;

  @override
  PreferredBackend? get activeBackend => null;

  @override
  Future<InferenceModelSession> createSession({
    double? temperature,
    int? randomSeed,
    int? topK,
    double? topP,
    String? loraPath,
    bool? enableVisionModality,
    bool? enableAudioModality,
    String? systemInstruction,
    bool enableThinking = false,
    List<Tool> tools = const [],
    int? maxOutputTokens,
  }) async => _Session();

  @override
  Future<InferenceModelSession> openEngineSession(
    SessionRequest request,
  ) async => _Session();

  @override
  ChatTurnHooks createChatTurnHooks(ResolvedChatRequest request) =>
      _Hooks(stream);

  @override
  Future<void> closeModel() async {}
}

void main() {
  test('a hooked turn cancelled while its engine stream is silent ends, and '
      'the chat can be cloned', () async {
    final text = StreamController<ModelResponse>();
    final chat = await _Model(text.stream).openChat();
    await chat.addQueryChunk(const Message(text: 'q', isUser: true));
    final turn = chat.generateChatResponseAsync().listen((_) {});
    await expectLater(chat.clone(), throwsStateError);
    text.add(const TextResponse('Hi'));
    await pumpEventQueue();
    await turn.cancel();
    expect(text.hasListener, isFalse);
    expect(chat.lastTurnEnd, TurnEnd.stopped);
    final copy = await chat.clone();
    expect(copy.fullHistory, chat.fullHistory);
  });
}
