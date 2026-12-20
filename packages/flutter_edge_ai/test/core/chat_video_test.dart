import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/structured/structured_session.dart'
    show StructuredSession;
import 'package:flutter_test/flutter_test.dart';

base class _Session extends InferenceModelSession {
  final staged = <Message>[];

  @override
  Future<void> addQueryChunk(Message message) async => staged.add(message);

  @override
  Stream<String> getResponseAsync() => Stream.value('Hi');

  @override
  Future<String> getResponse() async => 'Hi';

  @override
  Future<int> sizeInTokens(String text) async => text.length;

  @override
  Future<void> stopGeneration() async {}

  @override
  SessionMetrics getSessionMetrics() => SessionMetrics();

  @override
  Future<void> closeSession() async {}
}

final class _VideoSession extends _Session {
  @override
  bool get supportsVideoFrames => true;
}

final _format = ResponseFormat.jsonSchema({
  'type': 'object',
  'properties': {},
}) as JsonSchemaResponseFormat;

Future<InferenceChat> _chat(
  List<InferenceModelSession> sessions, {
  ModelType modelType = ModelType.general,
}) async {
  final chat = InferenceChat(
    sessionCreator: () async => sessions.removeAt(0),
    maxTokens: 4096,
    modelType: modelType,
  );
  await chat.initSession();
  return chat;
}

void main() {
  final video = Message.withVideo(
    text: 'four',
    frames: [
      for (var i = 0; i < 3; i++) Uint8List.fromList([i]),
    ],
    fps: 2,
    isUser: true,
  );

  test('a session that takes no video: refused by name, and nothing '
      'changes', () async {
    for (final session in [
      _Session(),
      StructuredSession(_Session(), _format, engine: _Session),
    ]) {
      final chat = await _chat([session]);
      await expectLater(
        chat.addQueryChunk(video),
        throwsA(
          isA<UnsupportedError>().having(
            (e) => e.message,
            'message',
            allOf(contains('videoFrames'), contains('(_Session)')),
          ),
        ),
      );
      expect(chat.fullHistory, isEmpty);
      expect(chat.currentTokens, 0);
      await chat.addQueryChunk(const Message(text: 'text', isUser: true));
      expect(chat.fullHistory, hasLength(1));
    }
  });

  test('a session that takes it gets every frame, in the history and a '
      'replay too, each counted as one image', () async {
    final first = _VideoSession();
    final second = _VideoSession();
    // Qwen3: the model gets a copy of the message with /no_think.
    final chat = await _chat([first, second], modelType: ModelType.qwen3);
    await chat.addQueryChunk(video);
    expect(first.staged.single.videoFrames, video.videoFrames);
    expect(first.staged.single.videoFps, 2);
    expect(chat.fullHistory, [video]);
    expect(chat.currentTokens, first.staged.single.text.length + 3 * 257);
    await chat.clearHistory(replayHistory: [video]);
    expect(second.staged.single.videoFrames, video.videoFrames);
  });

  test('a rate that is none is an ArgumentError, before the support '
      'check', () async {
    final frames = video.videoFrames;
    for (final bad in [
      const Message(text: 'x', videoFps: 2),
      for (final fps in [0.0, -1.0, double.nan, double.infinity])
        Message(text: 'x', videoFrames: frames, videoFps: fps),
    ]) {
      for (final session in [_Session(), _VideoSession()]) {
        final chat = await _chat([session]);
        await expectLater(chat.addQueryChunk(bad), throwsArgumentError);
        expect(chat.fullHistory, isEmpty);
        expect(session.staged, isEmpty);
        await expectLater(
          StructuredSession(
            session,
            _format,
            engine: _Session,
          ).addQueryChunk(bad),
          throwsArgumentError,
        );
      }
    }
  });

  test('a replay with a video the session does not take fails, and the chat '
      'starts over empty', () async {
    final last = _Session();
    final chat = await _chat([_Session(), _Session(), last]);
    await expectLater(
      chat.clearHistory(
        replayHistory: [
          const Message(text: 'old', isUser: true),
          video,
        ],
      ),
      throwsUnsupportedError,
    );
    expect(chat.fullHistory, isEmpty);
    expect(chat.currentTokens, 0);
    await chat.addQueryChunk(const Message(text: 'text', isUser: true));
    expect(last.staged.single.text, 'text');
    expect(await chat.generateChatResponse(), isA<TextResponse>());
  });

  test('a structured session used directly refuses it too', () async {
    final engine = _Session();
    final session = StructuredSession(engine, _format, engine: _Session);
    await expectLater(
      session.addQueryChunk(video),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(contains('videoFrames'), contains('(_Session)')),
        ),
      ),
    );
    expect(engine.staged, isEmpty);
    final taking = _VideoSession();
    await StructuredSession(
      taking,
      _format,
      engine: _VideoSession,
    ).addQueryChunk(video);
    expect(taking.staged, [video]);
  });

  test('a structured session passes it to an engine that takes it', () async {
    final engine = _VideoSession();
    final chat = await _chat([
      StructuredSession(engine, _format, engine: _VideoSession),
    ]);
    await chat.addQueryChunk(video);
    expect(engine.staged, [video]);
  });
}
