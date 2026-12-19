// From LiteRT-LM 0.21 a reply ends with a chunk that has no content, only its
// finish reason and the executor's statistics. It is not reply text: a virtual
// session must neither show it nor replay it as the assistant's words.
import 'dart:convert';
import 'dart:ffi';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:test/test.dart';

const _endOfTurn =
    '{"role":"assistant","finish_reason":"stop","executor_stats":'
    '{"module_name":"LLM","metrics":{"plain_steps":2}}}';

void main() {
  group('extractResponseText', () {
    for (final chunk in const [
      _endOfTurn,
      '{"role":"assistant","finish_reason":"stop"}',
      '{"role":"assistant","executor_stats":{"module_name":"LLM"}}',
      '{"role":"assistant","tool_calls":[],"finish_reason":"stop"}',
    ]) {
      test('reads no text from the end-of-turn chunk $chunk', () {
        expect(extractResponseText(chunk), '');
      });
    }

    test('keeps what a chunk with a finish reason carries', () {
      expect(
        extractResponseText(
          '{"role":"assistant","content":"hi","finish_reason":"stop"}',
        ),
        'hi',
      );
      expect(
        extractResponseText(
          '{"channels":{"thought":"hmm"},"finish_reason":"stop"}',
        ),
        startsWith(thoughtChunkPrefix),
      );
      const call =
          '{"role":"assistant","tool_calls":[{"type":"function","function":'
          '{"name":"f","arguments":{}}}],"finish_reason":"stop"}';
      expect(extractResponseText(call), call);
    });
  });

  for (final raw in [false, true]) {
    test('a virtual session replays the reply without its end-of-turn chunk '
        '(${raw ? 'raw' : 'text'} stream)', () async {
      final client = LiteRtLmFfiClient();
      final seeds = <String?>[];
      final sends = <NativeTurnStream<Pointer<LiteRtLmConversation>>>[];
      client
        ..virtualCreateForTest = (history) async {
          seeds.add(history);
          final c = Pointer<LiteRtLmConversation>.fromAddress(
            0x7000 + 16 * seeds.length,
          );
          client.registerLiveForTest(c);
          return c;
        }
        ..virtualSendForTest = (c) {
          final send = client.newTurnForTest(c);
          sends.add(send);
          return send;
        };
      final handle = VirtualConversationHandle(
        client: client,
        systemMessage: null,
        toolsJson: null,
        sampling: const Sampler(
          temperature: 1,
          topK: 40,
          topP: 0.95,
          randomSeed: 1,
        ),
        samplingExplicit: false,
        multimodalOrder: MediaOrder.imagesAudioText,
        filterChannelContent: false,
        toolCallsOf: nativeToolCalls,
        freshConversationEachTurn: true,
      );
      Stream<String> ask(String text) =>
          raw ? handle.chatRaw(text) : handle.chat(text);
      Future<void> sent(int count) async {
        for (var i = 0; sends.length < count && i < 200; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      final first = ask('one').join();
      await sent(1);
      sends.single
        ..chunk(
          jsonEncode({
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'OK'},
            ],
          }),
        )
        ..chunk(_endOfTurn)
        ..finished();
      final reply = await first;
      // The raw stream carries the chunk on: `Message.finishReason` is read
      // from it.
      expect(reply, raw ? endsWith(_endOfTurn) : 'OK');

      final second = ask('two').join();
      await sent(2);
      sends.last.finished();
      await second;

      final replayed = jsonDecode(seeds.last!) as List<Object?>;
      expect(replayed.last, {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'OK'},
        ],
      });
    }, timeout: const Timeout(Duration(seconds: 60)));
  }
}
