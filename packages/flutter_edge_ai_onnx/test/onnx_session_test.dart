// Fake-backed unit tests for OnnxSession — zero dlopen (hardened plan
// Phase 3, Task 6).
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';
import 'fakes/fake_gen_ai_worker.dart';

OnnxSession _session(
  FakeGenAiClient client, {
  String? systemInstruction,
  int? maxOutputTokens,
  VoidCallback? onClose,
}) {
  return OnnxSession(
    client: client,
    modelType: ModelType.gemmaIt,
    fileType: ModelFileType.onnx,
    systemInstruction: systemInstruction,
    maxOutputTokens: maxOutputTokens,
    onClose: onClose ?? () {},
  );
}

typedef VoidCallback = void Function();

/// A client whose countTokens throws from the call itself, as a GenAiClient
/// handed to OnnxEngine(clientFactory:) may.
class _SyncThrowingCountClient extends FakeGenAiClient {
  @override
  Future<int> countTokens(String text) => throw StateError('count refused');
}

void main() {
  group('streaming', () {
    test('getResponseAsync yields chunks in fake-emission order', () async {
      final client = FakeGenAiClient(chunksToEmit: ['Hel', 'lo, ', 'world!']);
      final session = _session(client);
      await session.addQueryChunk(const Message(text: 'hi', isUser: true));

      final chunks = await session.getResponseAsync().toList();

      expect(chunks, ['Hel', 'lo, ', 'world!']);
    });

    test(
      'getResponse equals the concatenation of the streamed chunks',
      () async {
        final client = FakeGenAiClient(chunksToEmit: ['Hel', 'lo, ', 'world!']);
        final session = _session(client);
        await session.addQueryChunk(const Message(text: 'hi', isUser: true));

        final full = await session.getResponse();

        expect(
          full,
          'Hel'
          'lo, '
          'world!',
        );
      },
    );
  });

  group('addQueryChunk buffering', () {
    test(
      'two chunks become one generate() call with concatenated content',
      () async {
        final client = FakeGenAiClient(chunksToEmit: ['ok']);
        final session = _session(client);

        await session.addQueryChunk(
          const Message(text: 'Hello ', isUser: true),
        );
        await session.addQueryChunk(const Message(text: 'world', isUser: true));
        await session.getResponse();

        expect(client.generateCalls, hasLength(1));
        expect(client.generateCalls.single.userContent, 'Hello world');
      },
    );

    test('buffer is cleared after drain — next turn starts empty', () async {
      final client = FakeGenAiClient(chunksToEmit: ['ok']);
      final session = _session(client);

      await session.addQueryChunk(const Message(text: 'first', isUser: true));
      await session.getResponse();
      await session.getResponse(); // no new addQueryChunk in between

      expect(client.generateCalls, hasLength(2));
      expect(client.generateCalls[0].userContent, 'first');
      expect(client.generateCalls[1].userContent, '');
    });

    test('first turn carries systemInstruction; later turns do not', () async {
      final client = FakeGenAiClient(chunksToEmit: ['ok']);
      final session = _session(client, systemInstruction: 'Be terse.');

      await session.addQueryChunk(const Message(text: 'one', isUser: true));
      await session.getResponse();
      await session.addQueryChunk(const Message(text: 'two', isUser: true));
      await session.getResponse();

      expect(client.generateCalls[0].isFirstTurn, isTrue);
      expect(client.generateCalls[0].systemInstruction, 'Be terse.');
      expect(client.generateCalls[1].isFirstTurn, isFalse);
      expect(client.generateCalls[1].systemInstruction, isNull);
    });

    test('systemInstruction is RE-SENT on the post-stop reset turn — not '
        'dropped for the rest of the conversation', () async {
      final client = FakeGenAiClient(chunksToEmit: ['a', 'b', 'c', 'd']);
      final session = _session(client, systemInstruction: 'Be terse.');

      // Turn 1: natural first turn.
      await session.addQueryChunk(const Message(text: 'one', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[0].systemInstruction, 'Be terse.');

      // Turn 2: stopped mid-stream.
      await session.addQueryChunk(const Message(text: 'two', isUser: true));
      var count = 0;
      await for (final _ in session.getResponseAsync()) {
        count++;
        if (count == 1) await session.stopGeneration();
      }
      expect(client.generateCalls[1].systemInstruction, isNull);

      // Turn 3: forced reset (fresh generator, empty KV) — the system
      // instruction MUST be re-sent, or the model silently loses it.
      await session.addQueryChunk(const Message(text: 'three', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[2].isFirstTurn, isTrue);
      expect(client.generateCalls[2].systemInstruction, 'Be terse.');

      // Turn 4: back to normal — no forced reset, no system instruction.
      await session.addQueryChunk(const Message(text: 'four', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[3].isFirstTurn, isFalse);
      expect(client.generateCalls[3].systemInstruction, isNull);
    });
  });

  group('stopGeneration', () {
    test(
      'mid-stream stop ends the stream early; session stays usable',
      () async {
        final client = FakeGenAiClient(chunksToEmit: ['a', 'b', 'c', 'd']);
        final session = _session(client);
        await session.addQueryChunk(const Message(text: 'hi', isUser: true));

        final received = <String>[];
        await for (final chunk in session.getResponseAsync()) {
          received.add(chunk);
          if (received.length == 1) {
            await session.stopGeneration();
          }
        }

        expect(client.stopGenerationCalls, 1);
        expect(received.length, lessThan(4));

        // Session is usable for the next turn — a fresh generate() isn't
        // permanently wedged by the earlier stop flag.
        await session.addQueryChunk(const Message(text: 'again', isUser: true));
        final next = await session.getResponse();
        expect(next, 'abcd');
      },
    );

    test('a stopped turn forces the NEXT turn to start a fresh generator '
        '(no KV-cache-dangling-turn bleed — see host smoke finding)', () async {
      final client = FakeGenAiClient(chunksToEmit: ['a', 'b', 'c', 'd']);
      final session = _session(client);

      // Turn 1: the natural first turn.
      await session.addQueryChunk(const Message(text: 'one', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[0].isFirstTurn, isTrue);

      // Turn 2: stopped mid-stream.
      await session.addQueryChunk(const Message(text: 'two', isUser: true));
      var count = 0;
      await for (final _ in session.getResponseAsync()) {
        count++;
        if (count == 1) await session.stopGeneration();
      }
      expect(client.generateCalls[1].isFirstTurn, isFalse);

      // Turn 3: MUST start fresh — turn 2 left a dangling, incomplete
      // assistant turn in the KV cache that would otherwise bleed into
      // turn 3's continuation.
      await session.addQueryChunk(const Message(text: 'three', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[2].isFirstTurn, isTrue);

      // Turn 4: back to normal (no forced reset without a stop).
      await session.addQueryChunk(const Message(text: 'four', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[3].isFirstTurn, isFalse);
    });
  });

  group('barge-in / mid-stream error force a reset', () {
    test(
      'consumer cancelling the stream (barge-in, no explicit stopGeneration) '
      'forces the NEXT turn to start a fresh generator',
      () async {
        final client = FakeGenAiClient(chunksToEmit: ['a', 'b', 'c', 'd']);
        final session = _session(client);

        // Turn 1: natural first turn.
        await session.addQueryChunk(const Message(text: 'one', isUser: true));
        await session.getResponse();
        expect(client.generateCalls[0].isFirstTurn, isTrue);

        // Turn 2: consumer breaks out of the stream mid-generation WITHOUT
        // calling session.stopGeneration() — the barge-in path (e.g. a
        // voice-loop interrupt cancelling its subscription).
        await session.addQueryChunk(const Message(text: 'two', isUser: true));
        var count = 0;
        await for (final _ in session.getResponseAsync()) {
          count++;
          if (count == 1) break;
        }
        expect(client.stopGenerationCalls, 0);

        // Turn 3: MUST start fresh — the cancelled turn left a dangling,
        // incomplete assistant turn in the KV cache just like an explicit
        // stop would.
        await session.addQueryChunk(const Message(text: 'three', isUser: true));
        await session.getResponse();
        expect(client.generateCalls[2].isFirstTurn, isTrue);
      },
    );

    test('a mid-stream native generate() error forces the NEXT turn to start '
        'a fresh generator', () async {
      final client = FakeGenAiClient(chunksToEmit: ['a', 'b']);
      final session = _session(client);

      // Turn 1: natural first turn.
      await session.addQueryChunk(const Message(text: 'one', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[0].isFirstTurn, isTrue);

      // Turn 2: the native worker fails mid-stream.
      client.generateError = StateError('native GenerateError');
      await session.addQueryChunk(const Message(text: 'two', isUser: true));
      await expectLater(
        () => session.getResponse(),
        throwsA(isA<StateError>()),
      );

      // Turn 3: MUST start fresh — the errored turn must not leave a
      // dangling assistant turn behind for the next generator to inherit.
      client.generateError = null;
      await session.addQueryChunk(const Message(text: 'three', isUser: true));
      await session.getResponse();
      expect(client.generateCalls[2].isFirstTurn, isTrue);
    });
  });

  group('close', () {
    test('is idempotent', () async {
      final client = FakeGenAiClient();
      var closeCount = 0;
      final session = _session(client, onClose: () => closeCount++);

      await session.close();
      await session.close();

      expect(closeCount, 1);
      expect(client.resetSessionCalls, 1);
    });

    test('close-then-call throws StateError', () async {
      final client = FakeGenAiClient();
      final session = _session(client);
      await session.close();

      expect(
        () => session.addQueryChunk(const Message(text: 'x', isUser: true)),
        throwsStateError,
      );
      expect(() => session.getResponse(), throwsStateError);
    });
  });

  group('unsupported input', () {
    test('image Message throws UnsupportedError', () async {
      final client = FakeGenAiClient();
      final session = _session(client);

      expect(
        () => session.addQueryChunk(
          Message(
            text: 'look',
            isUser: true,
            imageBytes: Uint8List.fromList([1, 2, 3]),
          ),
        ),
        throwsUnsupportedError,
      );
    });

    test('audio Message throws UnsupportedError', () async {
      final client = FakeGenAiClient();
      final session = _session(client);

      expect(
        () => session.addQueryChunk(
          Message(
            text: 'listen',
            isUser: true,
            audioBytes: Uint8List.fromList([1, 2, 3]),
          ),
        ),
        throwsUnsupportedError,
      );
    });
  });

  test('a chat asks the session first: a refused image leaves no tools '
      'prompt behind it', () async {
    const tool = Tool(name: 'get_time', description: 'Tells the time');
    final client = FakeGenAiClient(chunksToEmit: ['ok']);
    final chat = InferenceChat(
      sessionCreator: () async => _session(client),
      maxTokens: 4096,
      supportsFunctionCalls: true,
      tools: const [tool],
      fileType: ModelFileType.onnx,
    );
    await chat.initSession();
    final prompt = chat.createToolsPrompt();
    await expectLater(
      chat.addQuery(
        Message(text: 'look', isUser: true, imageBytes: Uint8List(3)),
      ),
      throwsUnsupportedError,
    );
    expect(chat.currentTokens, 0);
    await chat.addQuery(const Message(text: 'hi', isUser: true));
    await chat.generateChatResponse();
    final sent = client.generateCalls.single.userContent;
    expect(prompt.allMatches(sent), hasLength(1));
    await chat.close();
  });

  // ONNX stages what a session is given until the next turn sends it, so a
  // turn refused right after a replay took the replay with it (#913).
  test('a chat turn refused right after a restore: the next turn sends the '
      'restored messages', () async {
    final client = FakeGenAiClient(chunksToEmit: ['ok']);
    final chat = InferenceChat(
      sessionCreator: () async => _session(client),
      maxTokens: 4096,
      fileType: ModelFileType.onnx,
    );
    await chat.initSession();
    await chat.clearHistory(
      replayHistory: const [
        Message(text: 'aaaa', isUser: true),
        Message(text: 'reply', isUser: false),
      ],
    );
    await chat.addQuery(const Message(text: 'cc', isUser: true));
    client.generateError = Exception('refused');
    await expectLater(chat.generateChatResponse(), throwsException);
    client.generateError = null;
    await chat.addQuery(const Message(text: 'dd', isUser: true));
    await chat.generateChatResponse();
    final sent = client.generateCalls.last.userContent;
    expect(sent, allOf(contains('aaaa'), contains('reply'), contains('dd')));
    expect(sent, isNot(contains('cc')));
    await chat.close();
  });

  group('sizeInTokens / getSessionMetrics', () {
    test('sizeInTokens delegates to client.countTokens', () async {
      final client = FakeGenAiClient();
      final session = _session(client);

      final count = await session.sizeInTokens('abcdefgh');

      expect(client.countTokensCalls, ['abcdefgh']);
      expect(count, 2); // fake: ceil(length / 4)
    });

    test('sizeInTokens on a session of a closed model fails through its '
        'Future, never synchronously', () async {
      // The real client over the fake worker isolate: the refusal comes from
      // GenAiFfiClient.countTokens, which sizeInTokens passes through.
      final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
      await client.load('/tmp/unused-fake-model-dir');
      final model = OnnxInferenceModel(
        client: client,
        maxTokens: 1024,
        modelType: ModelType.gemmaIt,
        activeBackend: PreferredBackend.cpu,
        onClose: () {},
      );
      final session = await model.openSession();
      await model.close();

      // The call itself must return: a caller that chains handlers instead
      // of awaiting inside a `try` never sees a synchronous throw.
      final future = session.sizeInTokens('abcdefgh');
      await expectLater(
        future,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'GenAiFfiClient is not loaded',
          ),
        ),
      );
    });

    test('sizeInTokens fails through its Future even over a client that '
        'throws synchronously', () async {
      final session = _session(_SyncThrowingCountClient());

      final future = session.sizeInTokens('abcdefgh');
      await expectLater(
        future,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'count refused',
          ),
        ),
      );
    });

    test('getSessionMetrics is empty before any generation', () {
      final client = FakeGenAiClient();
      final session = _session(client);

      final metrics = session.getSessionMetrics();

      expect(metrics.inputTokens, 0);
      expect(metrics.outputTokens, 0);
    });

    test('getSessionMetrics reflects the last generate() call', () async {
      final client = FakeGenAiClient(chunksToEmit: ['a', 'b', 'c']);
      final session = _session(client);
      await session.addQueryChunk(const Message(text: 'hi', isUser: true));
      await session.getResponse();

      final metrics = session.getSessionMetrics();

      expect(metrics.outputTokens, 3);
    });
  });
}
