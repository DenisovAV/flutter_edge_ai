// Three turns, each opening with a thought, on a model whose template renders
// a reply's thought only while the reply is the latest unless
// `preserve_thinking` is set (opt-in, a real model, CPU).
//
//   LITERTLM_PRESERVE_MODEL  litert-community's LFM2.5-230M .litertlm
//
// LFM2.5-230M seldom thinks on its own: a regex response format makes each
// reply open with one.
@TestOn('vm')
library;

import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

void main() {
  final model = Platform.environment['LITERTLM_PRESERVE_MODEL'];

  test(
    'every turn after a thought is answered',
    () async {
      final engine = await Engine.create(
        EngineConfig(modelPath: model!, backend: const Backend.cpu()),
      );
      addTearDown(engine.close);
      final c = await engine.createConversation(
        ConversationConfig(
          samplerConfig: SamplerConfig(topK: 1, topP: 1, temperature: 0),
          maxOutputTokens: 64,
          responseFormat: ResponseFormat.regex(
            r'<think>[a-z]{3,30}</think>[A-Za-z0-9 .]{1,40}',
          ),
        ),
      );
      addTearDown(c.close);
      for (final q in [
        'What is the capital of France?',
        'And of Italy?',
        'And of Spain?',
      ]) {
        final thought = StringBuffer();
        final text = StringBuffer();
        await for (final m in c.sendMessageStream(Message.user(q))) {
          thought.write(m.channels['thought'] ?? '');
          text.write(m.text);
        }
        print('"$q" thought="$thought" reply="$text"');
        expect('$thought', isNotEmpty, reason: q);
        expect('$text', isNotEmpty, reason: q);
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
    skip: model == null ? 'LITERTLM_PRESERVE_MODEL' : null,
  );
}
