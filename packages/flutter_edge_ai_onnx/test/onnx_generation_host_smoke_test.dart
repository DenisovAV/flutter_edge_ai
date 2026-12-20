// Host smoke test — REAL ORT-GenAI generation through the real `dart:ffi`
// GenAiFfiClient worker isolate (hardened plan Phase 3, Task 6). Not a fake:
// this is the one file in the inference arm that actually dlopens
// libonnxruntime/libonnxruntime-genai and runs a real decode loop. This is
// also the AOT-adjacent `Isolate.spawn` boundary proof for D4 (paired with
// `onnx_gen_ai_client_isolate_test.dart`'s failure-path spawn/handshake
// proof).
//
// Guarded to skip cleanly when the dylibs/model aren't available locally
// (multi-GB, not checked in) — set:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=/path/to/dir/containing/both/dylibs
//   ONNX_SMOKE_GENAI_MODEL_DIR=/path/to/dir/containing/genai_config.json+...
// then `flutter test test/onnx_generation_host_smoke_test.dart`.
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final libsDir = Platform.environment[genAiLibsDirEnvVar];
  final modelDir = Platform.environment['ONNX_SMOKE_GENAI_MODEL_DIR'];
  final available =
      libsDir != null &&
      libsDir.isNotEmpty &&
      modelDir != null &&
      Directory(modelDir).existsSync() &&
      File('$modelDir/genai_config.json').existsSync();

  test(
    'real ORT-GenAI generation: non-empty text, multiple chunks, stop '
    'truncates, second turn on the same session works, close is clean',
    () async {
      final client = GenAiFfiClient();
      await client.load(modelDir!, contextWindow: 1024);

      final session = OnnxSession(
        client: client,
        modelType: ModelType.phi,
        fileType: ModelFileType.onnx,
        maxOutputTokens: 64,
        onClose: () {},
      );

      // --- Turn 1: full generation, unassisted --------------------------
      await session.addQueryChunk(
        const Message(
          text:
              'Write a detailed, at least 150-word paragraph describing the '
              'water cycle, covering evaporation, condensation, and '
              'precipitation.',
          isUser: true,
        ),
      );

      final chunks = <String>[];
      await for (final chunk in session.getResponseAsync()) {
        chunks.add(chunk);
      }
      final fullText = chunks.join();

      // (a) non-empty streamed text
      expect(fullText.trim(), isNotEmpty);
      // (b) more than one chunk
      expect(chunks.length, greaterThan(1));
      // ignore: avoid_print
      print('[onnx smoke] turn 1 generated text: $fullText');
      final metrics = session.getSessionMetrics();
      // ignore: avoid_print
      print(
        '[onnx smoke] turn 1 metrics: prompt=${metrics.inputTokens} '
        'generated=${metrics.outputTokens} tok/s=${metrics.tokensPerSecond}',
      );

      // --- Turn 2: stopGeneration after a few chunks terminates early ----
      await session.addQueryChunk(
        const Message(
          text:
              'Now write another, completely different long paragraph, '
              'this time about the rock cycle.',
          isUser: true,
        ),
      );
      final turn2Chunks = <String>[];
      final sub = session.getResponseAsync().listen((chunk) {
        turn2Chunks.add(chunk);
      }, onDone: () {});
      // Let a few chunks land, then cut it short.
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await session.stopGeneration();
      await sub.asFuture<void>();
      await sub.cancel();

      // (c) stopGeneration after N chunks terminates the stream with fewer
      // than max tokens.
      final turn2Metrics = session.getSessionMetrics();
      // ignore: avoid_print
      print(
        '[onnx smoke] turn 2 (stopped) text: ${turn2Chunks.join()} '
        '(generated=${turn2Metrics.outputTokens})',
      );
      expect(turn2Metrics.outputTokens, lessThan(64));

      // --- Turn 3: the same session still works after a stop -------------
      await session.addQueryChunk(
        const Message(text: 'Say hello in one short sentence.', isUser: true),
      );
      final turn3 = await session.getResponse();
      // (d) second (well, third) turn on the same session succeeds.
      expect(turn3.trim(), isNotEmpty);
      // ignore: avoid_print
      print('[onnx smoke] turn 3 text: $turn3');

      // --- Close: no hang -------------------------------------------------
      // (e) close frees cleanly.
      await session.close().timeout(const Duration(seconds: 10));
      await client.shutdown().timeout(const Duration(seconds: 10));
    },
    skip: available
        ? false
        : 'FLUTTER_GEMMA_ORT_GENAI_LIBS / ONNX_SMOKE_GENAI_MODEL_DIR not '
              'set or the files are absent locally — see this file\'s header.',
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'real-worker close-during-generation: stopGeneration() + resetSession() '
    'while a REAL generation is still in flight does not hang or throw, and '
    'the client is reusable afterward — regression guard for the worker '
    'never freeing the generator while a generation is suspended on its '
    'per-token yield (a reset or close stops the turn and is served only '
    'after it returns; `serveGenAiWorker` in gen_ai_worker.dart). '
    'gen_ai_client_lifecycle_test.dart\'s fake-worker test (b) exercises the '
    'same shape against a zero-FFI engine and cannot detect a '
    'use-after-free — only real native handles can.',
    () async {
      final client = GenAiFfiClient();
      await client.load(modelDir!, contextWindow: 1024);

      final received = <String>[];
      Object? error;
      var done = false;
      final doneCompleter = Completer<void>();
      client
          .generate(
            const GenAiTurn(
              userContent:
                  'Write a detailed, at least 150-word paragraph describing '
                  'the water cycle, covering evaporation, condensation, and '
                  'precipitation.',
              isFirstTurn: true,
            ),
          )
          .listen(
            received.add,
            onError: (Object e) => error = e,
            onDone: () {
              done = true;
              doneCompleter.complete();
            },
          );

      // Give the worker a moment to start prefill/decode before tearing
      // down mid-flight — the goal is to land ResetSessionRequest while the
      // decode loop is genuinely suspended on its per-token yield, not
      // after it has already finished.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await client.stopGeneration();
      await client.resetSession();

      await doneCompleter.future.timeout(const Duration(seconds: 15));

      expect(done, isTrue);
      expect(
        error,
        isNull,
        reason:
            'a mid-stream stop completes the stream normally, never as a '
            'stream error — and never crashes the process via a freed '
            'generator/tokenizer/model handle',
      );

      // The client is still usable: resetSession() destroyed the real
      // generator, so the next turn starts fresh.
      final nextChunks = <String>[];
      await client
          .generate(
            const GenAiTurn(
              userContent: 'Say hello in one short sentence.',
              isFirstTurn: true,
            ),
          )
          .forEach(nextChunks.add);
      expect(nextChunks.join().trim(), isNotEmpty);

      await client.shutdown().timeout(const Duration(seconds: 10));
    },
    skip: available
        ? false
        : 'FLUTTER_GEMMA_ORT_GENAI_LIBS / ONNX_SMOKE_GENAI_MODEL_DIR not '
              'set or the files are absent locally — see this file\'s header.',
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'what a session reports about a turn, against the real generator: exact '
    'end, metrics, contextTokens, and a repetition penalty that changes a '
    'greedy reply',
    () async {
      final client = GenAiFfiClient();
      await client.load(modelDir!, contextWindow: 1024);
      final model = OnnxInferenceModel(
        client: client,
        maxTokens: 1024,
        modelType: ModelType.general,
        activeBackend: null,
        onClose: () {},
      );
      const prompt = 'Repeat the word "apple" forty times.';
      Future<(String, EngineTurn)> ask(
        InferenceModelSession session,
        String text,
      ) async {
        await session.addQueryChunk(Message(text: text, isUser: true));
        // ignore: invalid_use_of_protected_member
        final turn = session.startTurn();
        return (await turn.text.join(), turn);
      }

      final replies = <double?, String>{};
      for (final penalty in [null, 1.0, 1.5]) {
        final session = await model.openSession(
          topK: 1,
          maxOutputTokens: 48,
          repetitionPenalty: penalty,
        );
        expect(await session.contextTokens(), 0);
        final clock = Stopwatch()..start();
        final (text, turn) = await ask(session, prompt);
        final metrics = (await turn.metrics)!;
        final context = await session.contextTokens();
        // ignore: avoid_print
        print(
          '[onnx smoke] ${client.deviceType} penalty=$penalty ${await turn.exactEnd} $metrics '
          'context=$context in ${clock.elapsedMilliseconds} ms: $text',
        );
        replies[penalty] = text;
        // ORT-GenAI does not keep the end-of-sequence token in the sequence.
        int added(TurnMetrics m, TurnEnd? end) =>
            m.inputTokens! +
            m.outputTokens! -
            (end == TurnEnd.endOfSequence ? 1 : 0);
        expect(context, added(metrics, await turn.exactEnd));
        expect(metrics.timeToFirstToken!, lessThan(clock.elapsed));
        expect(metrics.tokensPerSecond, greaterThan(0));
        expect(
          await turn.exactEnd,
          metrics.outputTokens == 48
              ? TurnEnd.outputLimit
              : TurnEnd.endOfSequence,
        );

        final (_, second) = await ask(session, 'Now say only: done');
        final next = (await second.metrics)!;
        expect(
          await session.contextTokens(),
          context! + added(next, await second.exactEnd),
        );
        await session.close();
      }
      expect(replies[1.5], isNot(replies[1.0]));

      final short = await model.openSession(topK: 1, maxOutputTokens: 200);
      final (_, turn) = await ask(short, 'What is 2+2? One number only.');
      expect(await turn.exactEnd, TurnEnd.endOfSequence);
      await model.close();
    },
    skip: available
        ? false
        : 'FLUTTER_GEMMA_ORT_GENAI_LIBS / ONNX_SMOKE_GENAI_MODEL_DIR not '
              'set or the files are absent locally — see this file\'s header.',
    timeout: const Timeout(Duration(minutes: 5)),
  );

  // A Qwen2.5 export (its template adds a default system prompt to a
  // conversation without one), loaded on the CPU:
  //   ONNX_SMOKE_QWEN25_MODEL_DIR=/dir/with/genai_config.json+tokenizer.json
  final qwenDir = Platform.environment['ONNX_SMOKE_QWEN25_MODEL_DIR'];
  test(
    'Qwen2.5: a later turn feeds only what follows the last reply, and a '
    'stopped turn\'s end marker once',
    () async {
      final client = GenAiFfiClient();
      await client.loadWithProviders(
        qwenDir!,
        providers: const [],
        contextWindow: 2048,
      );
      final model = OnnxInferenceModel(
        client: client,
        maxTokens: 2048,
        modelType: ModelType.general,
        activeBackend: null,
        onClose: () {},
      );
      addTearDown(model.close);
      final chat = await model.openChat(topK: 1);
      Future<int> continuation(String message) => client.countTokens(
        '<|im_end|>\n<|im_start|>user\n$message<|im_end|>\n'
        '<|im_start|>assistant\n',
      );

      await chat.addQueryChunk(
        const Message(text: 'Hi, my name is Sasha.', isUser: true),
      );
      await chat.generateChatResponse();
      final first = (await chat.contextTokens())!;
      const second = 'What is the capital of France? One word.';
      await chat.addQueryChunk(const Message(text: second, isUser: true));
      await chat.generateChatResponse();
      final metrics = chat.lastTurnMetrics!;
      expect(metrics.inputTokens, await continuation(second));
      // The end token of a reply that ended on its own is not held.
      expect(
        await chat.contextTokens(),
        first + metrics.inputTokens! + metrics.outputTokens! - 1,
      );

      await chat.addQueryChunk(
        const Message(text: 'Count from 1 to 50.', isUser: true),
      );
      await chat.generateChatResponseAsync().first;
      final stopped = (await chat.contextTokens())!;
      const after = 'Say OK.';
      await chat.addQueryChunk(const Message(text: after, isUser: true));
      await chat.generateChatResponse();
      final next = chat.lastTurnMetrics!;
      // The stopped turn holds its <|im_end|>: the prompt's is left out.
      expect(next.inputTokens, await continuation(after) - 1);
      expect(
        await chat.contextTokens(),
        stopped + next.inputTokens! + next.outputTokens! - 1,
      );
    },
    skip: libsDir != null && qwenDir != null && Directory(qwenDir).existsSync()
        ? false
        : 'FLUTTER_GEMMA_ORT_GENAI_LIBS / ONNX_SMOKE_QWEN25_MODEL_DIR not set.',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
