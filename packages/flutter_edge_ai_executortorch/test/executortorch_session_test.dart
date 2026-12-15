import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_executortorch/flutter_edge_ai_executortorch.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<ExecuTorchInferenceModel> model(
    FakeExecuTorchPlatform platform, {
    int maxTokens = 2048,
  }) async =>
      ExecuTorchInferenceModel(
        platform: platform,
        report: const ExecuTorchLoadReport(
          runtime: 'extension-llm',
          backend: 'Xnnpack',
        ),
        maxTokens: maxTokens,
        activeBackend: edge.PreferredBackend.cpu,
      );

  test('a streamed turn yields tokens, records the reply, and renders '
      'history next turn', () async {
    final platform = FakeExecuTorchPlatform();
    final m = await model(platform);
    addTearDown(m.close);
    final session = await m.openSession(systemInstruction: 'Be brief.');
    await session.addQueryChunk(edge.Message(text: 'hi', isUser: true));
    final reply = await session.getResponse();
    expect(reply, 'Hello world');
    // The output cap defaults to the context minus one.
    expect(platform.generateParams.single.maxOutputTokens, 2047);

    // The next turn renders the accumulated history, reply included.
    platform.nextTurnTokens = ['Again.'];
    platform.fullReply = 'Again.';
    await session.addQueryChunk(edge.Message(text: 'more', isUser: true));
    await session.getResponse();
    expect(platform.generatePrompts, hasLength(2));
    expect(platform.generatePrompts.last, contains('assistant'));
    expect(platform.generatePrompts.last, contains('Hello world'));
    expect(platform.generatePrompts.last, endsWith('assistant<|end_header_id|>\n\n'));
    await session.close();
  });

  test('a turn without token streaming falls back to the method result',
      () async {
    final platform = FakeExecuTorchPlatform(streamsTokens: false)
      ..fullReply = 'Whole reply';
    final m = await model(platform);
    addTearDown(m.close);
    final session = await m.createSession();
    await session.addQueryChunk(edge.Message(text: 'q', isUser: true));
    final reply = await session.getResponse();
    expect(reply, 'Whole reply');
    expect(session.history.last.text, 'Whole reply');
    await session.close();
  });

  test('a failing turn surfaces the plugin error and keeps the session open',
      () async {
    final platform = FakeExecuTorchPlatform(streamsTokens: false);
    final m = await model(platform);
    addTearDown(m.close);
    final session = await m.createSession();
    await session.addQueryChunk(edge.Message(text: 'q', isUser: true));
    final streamed = session.getResponseAsync().toList();
    platform.failNextTurn(session.sessionId, 'backend unavailable');
    await expectLater(
      streamed,
      throwsA(
        isA<ExecuTorchTurnException>()
            .having((e) => e.message, 'message', 'backend unavailable'),
      ),
    );
    // The reply is not recorded: the next turn renders no assistant content.
    expect(
      session.history.where((msg) => !msg.isUser),
      isEmpty,
    );
    await session.close();
  });

  test('stopGeneration reaches the seam with the session id', () async {
    final platform = FakeExecuTorchPlatform();
    final m = await model(platform);
    addTearDown(m.close);
    final session = await m.createSession();
    await session.stopGeneration();
    expect(platform.stopped, [session.sessionId]);
    await session.close();
  });

  test('sizeInTokens estimates and metrics count the streamed tokens',
      () async {
    final platform = FakeExecuTorchPlatform();
    final m = await model(platform);
    addTearDown(m.close);
    final session = await m.createSession();
    expect(await session.sizeInTokens('abcd'), 1);
    await session.addQueryChunk(edge.Message(text: 'q', isUser: true));
    await session.getResponse();
    final metrics = session.getSessionMetrics();
    expect(metrics.outputTokens, 2);
    expect(metrics.totalTokens, greaterThan(0));
    // A synchronous turn can legitimately report no elapsed time.
    expect(metrics.tokensPerSecond, anyOf(isNull, greaterThan(0)));
    await session.close();
  });

  test('multimodal input is refused with a named error', () async {
    final platform = FakeExecuTorchPlatform();
    final m = await model(platform);
    addTearDown(m.close);
    final session = await m.createSession();
    await expectLater(
      session.addQueryChunk(
        edge.Message(text: 'look', isUser: true, imageBytes: Uint8List(0)),
      ),
      throwsA(isA<UnsupportedError>()),
    );
    await session.close();
  });

  test('the legacy singleton lane replaces its session', () async {
    final platform = FakeExecuTorchPlatform();
    final m = await model(platform);
    addTearDown(m.close);
    final first = await m.createSession();
    final second = await m.createSession();
    expect(m.session, same(second));
    expect(platform.closed, contains(first.sessionId));
    expect(m.engineSessions, [second]);
    await m.close();
    expect(platform.unloads, 1);
    expect(m.isClosed, isTrue);
  });

  test('model.close closes detached sessions and notifies listeners',
      () async {
    final platform = FakeExecuTorchPlatform();
    final m = await model(platform);
    final a = await m.openSession() as ExecuTorchSession;
    var notified = false;
    m.addCloseListener(() => notified = true);
    await a.getResponseAsync().drain<void>();
    await m.close();
    expect(notified, isTrue);
    expect(platform.closed, contains(a.sessionId));
    expect(platform.unloads, 1);
    await expectLater(m.createSession(), throwsStateError);
  });
}
