// What a conversation's token count and benchmark record read right after a
// reply with thinking, against what they read once nothing runs on it any
// more (opt-in, a real model).
//
//   GEMMA4_E2B_LITERTLM      Gemma 4 E2B (.litertlm)
//   LITERTLM_SESSION_BACKEND cpu (default) or gpu
//   LITERTLM_SESSION_CACHE   the engine's cache directory
//
// Since LiteRT-LM v0.20.0 a reply with a thought is put back into the KV
// cache without it by a prefill that runs in the background after the final
// chunk, so a read that does not wait for it can see the record before that
// prefill. Prints each number, for the record.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

String? _file(String name) {
  final value = Platform.environment[name];
  return value != null && value.isNotEmpty && File(value).existsSync()
      ? value
      : null;
}

void main() {
  final model = _file('GEMMA4_E2B_LITERTLM');
  final gpu = Platform.environment['LITERTLM_SESSION_BACKEND'] == 'gpu';
  final tag = gpu ? 'gpu' : 'cpu';
  final skip = model == null ? 'GEMMA4_E2B_LITERTLM' : null;
  final thinking = ThinkingConfig();

  Future<Engine> engine() => Engine.create(
    EngineConfig(
      modelPath: model!,
      backend: gpu ? const Backend.gpu() : const Backend.cpu(),
      maxNumTokens: 4096,
      cacheDir: Platform.environment['LITERTLM_SESSION_CACHE'],
    ),
  );

  // The record and the count right after [reply] ended, and again once
  // whatever native still ran on the conversation has had time to end. The
  // record is read first: the count's own call already waited natively on
  // macOS (measured), the record's did not.
  Future<void> expectSettled(
    Conversation conversation,
    String what,
    Future<void> reply,
  ) async {
    await reply;
    final watch = Stopwatch()..start();
    final info = conversation.getBenchmarkInfo();
    final infoMs = watch.elapsedMilliseconds;
    final count = await conversation.getTokenCount();
    await Future<void>.delayed(const Duration(seconds: 3));
    final laterInfo = conversation.getBenchmarkInfo();
    final later = await conversation.getTokenCount();
    print(
      '[settled $tag] $what: record in ${info.inputTokens} out '
      '${info.outputTokens} (read in $infoMs ms), 3 s later in '
      '${laterInfo.inputTokens} out ${laterInfo.outputTokens}; count '
      '$count, 3 s later $later',
    );
    expect(
      (info.inputTokens, info.outputTokens),
      (laterInfo.inputTokens, laterInfo.outputTokens),
      reason: '$what: the benchmark record',
    );
    expect(count, later, reason: '$what: the token count');
  }

  test(
    'the token count and the benchmark record after a thinking reply, and '
    'after a thinking reply right after a stop, are the settled ones ($tag)',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
    () async {
      final e = await engine();
      try {
        final c = await e.createConversation();
        // A long answer after the thought: the refill prefills all of it.
        await expectSettled(
          c,
          'a long thinking reply',
          c.sendMessage(
            Message.user('Explain in about 200 words how a rainbow forms.'),
            thinkingConfig: thinking,
          ),
        );

        // A stop mid-reply, then a thinking reply.
        final stopped = Completer<void>();
        var pieces = 0;
        c
            .sendMessageStream(
              Message.user(
                'Count from 1 to 300, one number per line, with no other '
                'text.',
              ),
            )
            .listen(
              (_) {
                if (++pieces == 10) c.cancel();
              },
              onError: stopped.completeError,
              onDone: stopped.complete,
            );
        await stopped.future;
        await expectSettled(
          c,
          'a thinking reply after a stop',
          c.sendMessage(
            Message.user('Describe Paris in about 150 words.'),
            thinkingConfig: thinking,
          ),
        );

        // A thought kept to one token.
        await expectSettled(
          c,
          'a one-token thought',
          c.sendMessage(
            Message.user('Describe the Moon in about 100 words.'),
            thinkingConfig: ThinkingConfig(thinkingTokenBudget: 1),
          ),
        );
        await c.close();
      } finally {
        await e.close();
      }
    },
  );
}
