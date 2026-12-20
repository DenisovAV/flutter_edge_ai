// On the MediaTek NPU every turn runs in a fresh conversation that replays
// the history, which answers right only while the replayed prompt fits one
// prefill chunk (LiteRT-LM #4256). These hold the notes a turn there gets.
// The call after each streamed turn (`_noteAfterTurn`) needs a native send
// and is not reached here.
import 'dart:async';

import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:test/test.dart';

NativeBenchmark _record(List<int> prefill) => (
  initSeconds: 0,
  timeToFirstTokenSeconds: 0,
  initToFirstTokenSeconds: 0,
  prefill: [for (final t in prefill) (tokens: t, tokensPerSecond: 0)],
  decode: [(tokens: 40, tokensPerSecond: 0)],
  maxNumTokens: 1280,
);

List<String> _printsOf(void Function() body) {
  final printed = <String>[];
  runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => printed.add(line),
    ),
  );
  return printed;
}

void main() {
  test('the prompt is every prefill turn summed, decode left out', () {
    expect(freshConversationPromptTokens(_record([100])), 100);
    expect(freshConversationPromptTokens(_record([300, 29])), 329);
    expect(freshConversationPromptTokens(null), isNull);
    expect(freshConversationPromptTokens(_record([])), isNull);
  });

  group('freshConversationTurnNote', () {
    test('nothing at or below the chunk', () {
      for (final tokens in [1, 127, 128]) {
        expect(
          freshConversationTurnNote(
            _record([tokens]),
            chunk: 128,
            assumed: false,
            completed: true,
          ),
          isNull,
        );
      }
    });

    test('above the chunk: the warning, with advice that can be followed', () {
      final note = freshConversationTurnNote(
        _record([129]),
        chunk: 128,
        assumed: false,
        completed: true,
      )!;
      expect(note, contains('WARNING'));
      expect(note, contains('a prompt of 129 tokens'));
      expect(
        note,
        contains('MediaTek NPU, which prefills 128 tokens at a time:'),
      );
      expect(note, contains('longer than 128 tokens'));
      expect(note, contains('LiteRT-LM #4256'));
      expect(note, contains('a generic (non-NPU) build'));
      expect(note, isNot(contains('assumed')));
    });

    test('an assumed chunk is not stated as the bundle\'s', () {
      final note = freshConversationTurnNote(
        _record([500]),
        chunk: 128,
        assumed: true,
        completed: true,
      )!;
      expect(note, contains('128 tokens at a time (assumed'));
    });

    test('a record without prefill turns says the length is unreadable', () {
      for (final turns in [null, _record([])]) {
        final note = freshConversationTurnNote(
          turns,
          chunk: 128,
          assumed: false,
          completed: true,
        )!;
        expect(note, contains('could not be read'));
        expect(note, contains('longer than 128 tokens'));
        expect(note, contains('#4256'));
      }
    });
  });

  test('the assumed-chunk note names the chunk, the reason and the issue', () {
    final note = freshConversationChunkAssumedNote(128, 'no prefill_<N>');
    expect(note, contains('WARNING'));
    expect(note, contains('(no prefill_<N>)'));
    expect(note, contains('128 tokens is assumed'));
    expect(note, contains('#4256'));
  });

  group('the client', () {
    test('says nothing without a chunk (every engine but MediaTek)', () {
      final client = LiteRtLmFfiClient();
      expect(
        _printsOf(() {
          client.noteFreshConversationTurn(_record([900]), completed: true);
          client.noteFreshConversationTurn(null, completed: true);
        }),
        isEmpty,
      );
    });

    test('warns once, at the first prompt above the chunk', () {
      final client = LiteRtLmFfiClient()..setFreshConversationChunk(128);
      final printed = _printsOf(() {
        client.noteFreshConversationTurn(_record([100]), completed: true);
        client.noteFreshConversationTurn(_record([128]), completed: true);
        client.noteFreshConversationTurn(_record([529]), completed: true);
        client.noteFreshConversationTurn(_record([600]), completed: true);
        client.noteFreshConversationTurn(null, completed: true);
      });
      expect(printed, hasLength(1));
      expect(printed.single, contains('a prompt of 529 tokens'));
    });

    test('an unreadable length is said once, and ends the checks', () {
      final client = LiteRtLmFfiClient()..setFreshConversationChunk(128);
      final printed = _printsOf(() {
        client.noteFreshConversationTurn(null, completed: true);
        client.noteFreshConversationTurn(_record([]), completed: true);
        client.noteFreshConversationTurn(_record([529]), completed: true);
      });
      expect(printed, hasLength(1));
      expect(printed.single, contains('could not be read'));
    });

    test('a cancelled or failed turn with no prefill recorded is skipped, '
        'and the next over-long turn still warns', () {
      final client = LiteRtLmFfiClient()..setFreshConversationChunk(128);
      final printed = _printsOf(() {
        client.noteFreshConversationTurn(_record([]), completed: false);
        client.noteFreshConversationTurn(_record([529]), completed: false);
      });
      expect(printed, hasLength(1));
      expect(printed.single, contains('a prompt of 529 tokens'));
      expect(
        freshConversationTurnNote(
          null,
          chunk: 128,
          assumed: false,
          completed: false,
        ),
        contains('could not be read'),
        reason: 'no record at all is said whatever ended the turn',
      );
    });

    test('an assumed chunk is said when set, and in the turn warning', () {
      final client = LiteRtLmFfiClient();
      final printed = _printsOf(() {
        client.setFreshConversationChunk(128, assumedBecause: 'why');
        client.noteFreshConversationTurn(_record([300]), completed: true);
      });
      expect(printed, hasLength(2));
      expect(printed.first, contains('128 tokens is assumed'));
      expect(printed.last, contains('(assumed'));
    });

    test('shutdown forgets the chunk and the latch', () async {
      final client = LiteRtLmFfiClient()..setFreshConversationChunk(128);
      _printsOf(
        () => client.noteFreshConversationTurn(_record([529]), completed: true),
      );
      await client.shutdown();
      expect(
        _printsOf(
          () =>
              client.noteFreshConversationTurn(_record([529]), completed: true),
        ),
        isEmpty,
      );
      client.setFreshConversationChunk(128);
      expect(
        _printsOf(
          () =>
              client.noteFreshConversationTurn(_record([529]), completed: true),
        ),
        hasLength(1),
      );
    });
  });
}
