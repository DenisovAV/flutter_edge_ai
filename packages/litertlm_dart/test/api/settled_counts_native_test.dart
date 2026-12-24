// What a conversation's token count and benchmark record read right after a
// reply with thinking, against what they read once nothing could still run on
// it (opt-in, a real model).
//
//   GEMMA4_E2B_LITERTLM      Gemma 4 E2B (.litertlm)
//   LITERTLM_SESSION_BACKEND cpu (default) or gpu
//   LITERTLM_SESSION_CACHE   the engine's cache directory
//
// Since LiteRT-LM v0.20.0 a reply with a thought is put back into the KV
// cache without it by a prefill that runs in the background after the final
// chunk. A completed turn's stream ends once that prefill has ended, so a
// read right after the stream ends is settled and does not wait: the record
// has the refill's prefill turn, and 3 s later nothing has moved. Prints each
// number, for the record. Skipped where conversations share one native conversation by
// replay (no count of their own) or the channel filter is off (no refill).
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:litertlm_dart/internal_io.dart';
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

  int prefills(Conversation c) =>
      conversationNativeBenchmark(c)?.prefill.length ?? -1;

  // Streams [message]; right after the stream ends reads the record and the
  // count, timed, and again 3 s later.
  Future<void> expectSettled(
    Conversation conversation,
    String what,
    Message message,
    ThinkingConfig config,
  ) async {
    final before = prefills(conversation);
    var thought = false;
    await for (final m in conversation.sendMessageStream(
      message,
      thinkingConfig: config,
    )) {
      if (m.channels.isNotEmpty) thought = true;
    }
    final watch = Stopwatch()..start();
    final info = conversation.getBenchmarkInfo();
    final after = prefills(conversation);
    final readMs = watch.elapsedMicroseconds / 1000;
    final count = await conversation.getTokenCount();
    await Future<void>.delayed(const Duration(seconds: 3));
    final laterInfo = conversation.getBenchmarkInfo();
    final later = await conversation.getTokenCount();
    final laterPrefills = prefills(conversation);
    print(
      '[settled $tag] $what: read in '
      '${readMs.toStringAsFixed(2)} ms; prefill turns $before -> $after '
      '(3 s later $laterPrefills); record in ${info.inputTokens} out '
      '${info.outputTokens}, 3 s later in ${laterInfo.inputTokens} out '
      '${laterInfo.outputTokens}; count $count, 3 s later $later; thought '
      '$thought',
    );
    expect(thought, isTrue, reason: '$what: a reply with a thought');
    // The message's prefill, then the refill without the thought.
    expect(after, greaterThanOrEqualTo(before + 2), reason: '$what: refill');
    expect(laterPrefills, after, reason: '$what: prefill turns');
    expect(
      (info.inputTokens, info.outputTokens),
      (laterInfo.inputTokens, laterInfo.outputTokens),
      reason: '$what: the benchmark record',
    );
    expect(count, later, reason: '$what: the token count');
    expect(readMs, lessThan(50), reason: '$what: a read does not wait');
  }

  test(
    'the token count and the benchmark record right after a thinking reply, '
    'and after a thinking reply right after a stop, are the settled ones '
    'and are read at once ($tag)',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
    () async {
      final e = await engine();
      try {
        if (engineConversationBacking(e) != OpenSessionBacking.native) {
          markTestSkipped('conversations here share one by replay');
          return;
        }
        if (!engineFiltersChannelContent(e)) {
          markTestSkipped('the channel filter is off here: no refill');
          return;
        }
        final c = await e.createConversation();
        // A long answer after the thought: the refill prefills all of it.
        await expectSettled(
          c,
          'a long thinking reply',
          Message.user('Explain in about 200 words how a rainbow forms.'),
          thinking,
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
          Message.user('Describe Paris in about 150 words.'),
          thinking,
        );

        // A thought kept to one token.
        await expectSettled(
          c,
          'a one-token thought',
          Message.user('Describe the Moon in about 100 words.'),
          ThinkingConfig(thinkingTokenBudget: 1),
        );
        await c.close();
      } finally {
        await e.close();
      }
    },
  );
}
