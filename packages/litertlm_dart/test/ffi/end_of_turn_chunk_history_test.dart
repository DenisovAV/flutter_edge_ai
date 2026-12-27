// From LiteRT-LM 0.21 a reply ends with a chunk that has no content, only its
// finish reason and the executor's statistics. It is not reply text: a virtual
// session must neither show it nor replay it as the assistant's words.
import 'dart:convert';

import 'package:litertlm_dart/internal_io.dart';
import 'package:test/test.dart';

import '../virtual_handle_fixture.dart';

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

  test(
    'a virtual session replays the reply without its end-of-turn chunk',
    () async {
      final client = LiteRtLmFfiClient();
      final (:seeds, :sends) = playNativeConversations(client);
      final handle = testVirtualHandle(client, freshConversationEachTurn: true);
      Stream<String> ask(String text) =>
          handle.chatRawMessage(LiteRtLmFfiClient.buildMessageJson(text));
      Future<void> sent(int count) async {
        for (var i = 0; sends.length < count && i < 200; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      final first = ask('one').toList();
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
      final chunks = await first;
      // The raw stream carries the chunk on: `Message.finishReason` is read
      // from it. Read as text, it adds nothing.
      expect(chunks.join(), endsWith(_endOfTurn));
      expect(chunks.map(extractResponseText).join(), 'OK');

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
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
