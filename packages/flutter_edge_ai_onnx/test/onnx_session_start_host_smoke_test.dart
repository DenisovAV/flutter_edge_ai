// Host smoke test for how a session starts in the worker — REAL ORT-GenAI
// through the real `dart:ffi` worker (`GenAiFfiClient`, whose engine decides
// with `SessionTurns.startsSession`; the fake worker only copies that call):
// a session whose first turn is stopped while it waits, with the next turn
// started before that report, must still start with its system instruction.
//
// Skips cleanly unless the libraries and a model are available locally:
//   FLUTTER_GEMMA_ORT_GENAI_LIBS=/dir/with/libonnxruntime+libonnxruntime-genai
//   ONNX_SMOKE_GENAI_MODEL_DIR=/dir/with/genai_config.json
// (Qwen2.5-0.5B-Instruct `cpu-int4` is what it was written against: greedy,
// it answers the instruction's word and nothing else.)
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';

const _system =
    'You are a parrot. Whatever the user says, answer with the single word '
    'BANANA and nothing else.';
const _question = 'What is the capital of France?';

Future<String> _ask(InferenceModelSession session, String text) async {
  await session.addQueryChunk(Message(text: text, isUser: true));
  return session.getResponse();
}

void main() {
  final libsDir = Platform.environment[genAiLibsDirEnvVar];
  final modelDir = Platform.environment['ONNX_SMOKE_GENAI_MODEL_DIR'];
  final available =
      libsDir != null &&
      libsDir.isNotEmpty &&
      modelDir != null &&
      File('$modelDir/genai_config.json').existsSync();

  test(
    'a first turn stopped before it is sent: the next turn, started before '
    'its report, holds the system instruction',
    () async {
      final client = GenAiFfiClient();
      await client.loadWithProviders(
        modelDir!,
        providers: const [],
        contextWindow: 1024,
      );
      final model = OnnxInferenceModel(
        client: client,
        maxTokens: 1024,
        modelType: ModelType.qwen,
        activeBackend: null,
        maxConcurrentSessions: 3,
        onClose: () {},
      );
      addTearDown(model.close);

      // The same instruction and question with the first turn run normally,
      // and the question without the instruction: what a lost one gives.
      final control = await model.openSession(
        systemInstruction: _system,
        topK: 1,
        maxOutputTokens: 16,
      );
      final controlReply = await _ask(control, _question);
      final controlTokens = await control.contextTokens();
      final plain = await model.openSession(topK: 1, maxOutputTokens: 16);
      final plainReply = await _ask(plain, _question);
      final plainTokens = await plain.contextTokens();
      await plain.close();
      await control.close();
      // ignore: avoid_print
      print(
        '[session-start] control "$controlReply" tokens=$controlTokens; '
        'no instruction "$plainReply" tokens=$plainTokens',
      );
      // The check below means something only when the two differ.
      expect(controlReply, isNot(plainReply));
      expect(controlTokens, isNot(plainTokens));

      // [busy] holds the worker, so the session's turns wait behind it.
      final busy = await model.openSession(topK: 1, maxOutputTokens: 200);
      await busy.addQueryChunk(
        const Message(
          text: 'Write a long essay about the history of Rome.',
          isUser: true,
        ),
      );
      final busyReply = busy.getResponse();

      final session = await model.openSession(
        systemInstruction: _system,
        topK: 1,
        maxOutputTokens: 16,
      );
      await session.addQueryChunk(const Message(text: 'Hello.', isUser: true));
      // ignore: invalid_use_of_protected_member
      final first = session.startTurn();
      final firstText = first.text.join();
      await session.stopGeneration();
      await session.addQueryChunk(const Message(text: _question, isUser: true));
      // ignore: invalid_use_of_protected_member
      final secondText = session.startTurn().text.join();

      final busyText = await busyReply;
      // ignore: avoid_print
      print('[session-start] busy produced ${busyText.length} chars');
      expect(await firstText, isEmpty);
      expect(await first.end, TurnEnd.stopped);
      final reply = await secondText;
      final tokens = await session.contextTokens();
      // ignore: avoid_print
      print('[session-start] T2 "$reply" tokens=$tokens');
      expect(reply, controlReply);
      expect(tokens, controlTokens);

      // The session goes on from T2: T3 continues its context.
      final third = await _ask(session, 'And of Germany?');
      final tokens3 = await session.contextTokens();
      // ignore: avoid_print
      print('[session-start] T3 "$third" tokens=$tokens3');
      expect(tokens3, greaterThan(tokens!));
    },
    skip: available ? false : 'no ORT-GenAI libs/model',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
