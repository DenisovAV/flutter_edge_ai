// The real turn bookkeeping of the FFI engine (`lib/src/ffi/gen_ai_turns.dart`)
// over a scripted generator: what a settled turn leaves in the generator and
// in the history a rebuild replays — including where a rewind fails — and how
// a turn's end is told from what the generator says.
import 'dart:typed_data';

import 'package:flutter_edge_ai_onnx/src/runtime/runtime_types.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_turns.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_worker.dart' show AfterTurn;
import 'package:flutter_test/flutter_test.dart';

/// A generator as a list of tokens; every call is logged, and a call can be
/// made to throw.
final class _Generator implements GeneratorOps {
  _Generator(this.tokens);

  final List<int> tokens;
  final List<String> calls = [];
  bool throwOnRewind = false;
  bool throwOnAppend = false;

  @override
  int get length => tokens.length;

  @override
  int tokenAt(int index) => tokens[index];

  @override
  void rewindTo(int length) {
    calls.add('rewindTo($length)');
    if (throwOnRewind) throw StateError('RewindTo is not supported for lfm2');
    tokens.removeRange(length, tokens.length);
  }

  @override
  void append(List<int> more) {
    calls.add('append($more)');
    if (throwOnAppend) throw StateError('append failed');
    tokens.addAll(more);
  }
}

const _end = 99;

void main() {
  late List<Object> failures;
  late SessionTurns turns;
  late _Generator generator;
  var dropped = 0;

  setUp(() {
    failures = [];
    dropped = 0;
    turns = SessionTurns(
      contextWindow: 20,
      endOfTurnToken: _end,
      onRewindFailure: failures.add,
    );
    turns.begin(1, system: 'be brief');
    generator = _Generator([1, 2, 3]); // the system message's tokens
  });

  /// One turn: [prompt] tokens prefilled, [reply] tokens generated.
  void runTurn(String user, List<int> prompt, List<int> reply, String text) {
    turns.started(1, generator.length);
    generator.tokens.addAll(prompt);
    turns.prefilled(1, user);
    generator.tokens.addAll(reply);
    turns.emitted(1, text);
  }

  bool settle(AfterTurn how) =>
      turns.settle(1, how, generator: generator, drop: () => dropped++);

  test('a kept turn stays in the generator and joins the history', () {
    runTurn('hi', [10, 11], [20, 21], 'hello');
    expect(settle(AfterTurn.keep), isTrue);
    expect(generator.tokens, [1, 2, 3, 10, 11, 20, 21]);
    expect(turns.history(1), [
      {'role': 'system', 'content': 'be brief'},
      {'role': 'user', 'content': 'hi'},
      {'role': 'assistant', 'content': 'hello'},
    ]);
  });

  test('a kept turn with media keeps its images and clip in the history', () {
    final image = Uint8List.fromList([1]);
    final clip = Uint8List.fromList([2]);
    expect(turns.hasMedia(1), isFalse);
    turns.started(1, generator.length);
    generator.tokens.addAll([10]);
    turns.prefilled(1, 'what is this?', images: [image], audios: [clip]);
    turns.emitted(1, 'a cat');
    expect(settle(AfterTurn.keep), isTrue);
    expect(turns.history(1)[1], {
      'role': 'user',
      'content': 'what is this?',
      'images': [image],
      'audios': [clip],
    });
    expect(turns.hasMedia(1), isTrue);
    turns.forget(1);
    expect(turns.hasMedia(1), isFalse);
  });

  for (final how in [AfterTurn.rewind, AfterTurn.keepStopped]) {
    test('$how of a turn that brought media drops its generator: the media '
        'its first inputs gave the model state stay', () {
      runTurn('hi', [10, 11], [20], 'hello');
      expect(settle(AfterTurn.keep), isTrue);
      turns.started(1, generator.length);
      generator.tokens.addAll([12, 13]);
      turns.prefilled(1, 'look', images: [Uint8List(1)]);
      expect(settle(how), isTrue);
      expect(dropped, 1);
      expect(turns.history(1), hasLength(3));
      expect(turns.hasMedia(1), isFalse);
    });
  }

  group('planGenAiTurn', () {
    // (live, turnMedia, historyMedia) -> (fresh, withMedia)
    const rows = [
      (false, false, false, true, false), // a first text turn
      (false, false, true, true, true), // a rebuild of a media history
      (false, true, false, true, true), // a first turn with media
      (true, false, false, false, false), // text on a live generator
      (true, false, true, false, false), // text after media: appended
      (true, true, false, true, true), // media: a fresh generator
      (true, true, true, true, true),
    ];
    for (final (live, turnMedia, historyMedia, fresh, withMedia) in rows) {
      test('live=$live turnMedia=$turnMedia historyMedia=$historyMedia', () {
        expect(
          planGenAiTurn(
            live: live,
            turnMedia: turnMedia,
            historyMedia: historyMedia,
          ),
          (fresh: fresh, withMedia: withMedia),
        );
      });
    }
  });

  test('a rewound turn goes from the generator and is never recorded', () {
    runTurn('hi', [10, 11], [20, 21], 'hello');
    expect(settle(AfterTurn.rewind), isTrue);
    expect(generator.tokens, [1, 2, 3]);
    expect(turns.history(1), hasLength(1));
  });

  group('a first turn rewound to its start', () {
    // The first turn's prompt carries the system message and a replayed seed
    // (the generator is created with them in its prompt), so its start is an
    // empty generator while the history holds them. Kept empty, the next turn
    // would find a generator, not rebuild from the history, and the system
    // message and the seed would be gone from the context.
    setUp(() {
      generator = _Generator([]);
      turns.begin(
        1,
        system: 'be brief',
        seed: [
          {'role': 'user', 'content': 'earlier question'},
          {'role': 'assistant', 'content': 'earlier answer'},
        ],
      );
    });

    for (final how in [AfterTurn.rewind, AfterTurn.keepStopped]) {
      test('$how drops the empty generator, so the next turn rebuilds it '
          'from the history', () {
        runTurn('hi', [10, 11, 12], [], '');
        expect(settle(how), isTrue);
        expect(generator.tokens, isEmpty);
        expect(dropped, 1);
        expect(turns.history(1), hasLength(3));
      });
    }

    test('a first turn with no history keeps its empty generator', () {
      turns.begin(1);
      runTurn('hi', [10, 11, 12], [], '');
      expect(settle(AfterTurn.rewind), isTrue);
      expect(dropped, 0);
    });

    test('a later turn rewound to its start keeps the generator', () {
      runTurn('hi', [10, 11], [20], 'hello');
      expect(settle(AfterTurn.keep), isTrue);
      runTurn('again', [12], [21], 'x');
      expect(settle(AfterTurn.rewind), isTrue);
      expect(dropped, 0);
      expect(generator.tokens, [10, 11, 20]);
    });
  });

  test('a rewind that fails drops the generator; the history, without the '
      'turn, rebuilds it', () {
    runTurn('hi', [10, 11], [20, 21], 'hello');
    generator.throwOnRewind = true;
    expect(settle(AfterTurn.rewind), isFalse);
    expect(dropped, 1);
    expect(failures, hasLength(1));
    expect(turns.history(1), hasLength(1));
  });

  test('a stopped turn keeps its tokens, closed with the end-of-turn token, '
      'and joins the history', () {
    runTurn('story', [10, 11], [20, 21], 'Once upon');
    expect(settle(AfterTurn.keepStopped), isTrue);
    expect(generator.calls, ['rewindTo(6)', 'append([21, $_end])']);
    expect(generator.tokens, [1, 2, 3, 10, 11, 20, 21, _end]);
    expect(turns.history(1).last, {
      'role': 'assistant',
      'content': 'Once upon',
    });
  });

  test('a turn that filled the window is kept as it is: no room for the end '
      'token, and the generator is done at max_length', () {
    turns = SessionTurns(
      contextWindow: 7,
      endOfTurnToken: _end,
      onRewindFailure: failures.add,
    )..begin(1, system: 'be brief');
    runTurn('story', [10, 11], [20, 21], 'Once upon'); // 7 of 7
    expect(settle(AfterTurn.keepCut), isTrue);
    expect(generator.calls, isEmpty);
    expect(generator.tokens, [1, 2, 3, 10, 11, 20, 21]);
    expect(turns.history(1).last, {
      'role': 'assistant',
      'content': 'Once upon',
    });
  });

  test('a cut turn one short of the window is closed: the end token fills '
      'it exactly', () {
    turns = SessionTurns(
      contextWindow: 8,
      endOfTurnToken: _end,
      onRewindFailure: failures.add,
    )..begin(1, system: 'be brief');
    runTurn('story', [10, 11], [20, 21], 'Once upon'); // 7 of 8
    expect(settle(AfterTurn.keepStopped), isTrue);
    expect(generator.tokens, [1, 2, 3, 10, 11, 20, 21, _end]);
  });

  test('a stopped turn with no end token known is rewound to its start', () {
    turns = SessionTurns(contextWindow: 20, onRewindFailure: failures.add)
      ..begin(1, system: 'be brief');
    runTurn('story', [10, 11], [20, 21], 'Once upon');
    expect(settle(AfterTurn.keepStopped), isTrue);
    expect(generator.tokens, [1, 2, 3]);
  });

  test('a stopped turn whose close fails drops the generator, and the '
      'history keeps the exchange for the rebuild', () {
    for (final throwOn in ['rewind', 'append']) {
      turns = SessionTurns(
        contextWindow: 20,
        endOfTurnToken: _end,
        onRewindFailure: failures.add,
      )..begin(1, system: 'be brief');
      generator = _Generator([1, 2, 3])
        ..throwOnRewind = throwOn == 'rewind'
        ..throwOnAppend = throwOn == 'append';
      dropped = 0;
      runTurn('story', [10, 11], [20, 21], 'Once upon');
      expect(settle(AfterTurn.keepStopped), isFalse, reason: throwOn);
      expect(dropped, 1, reason: throwOn);
      expect(turns.history(1).last, {
        'role': 'assistant',
        'content': 'Once upon',
      }, reason: throwOn);
    }
    expect(failures, hasLength(2));
  });

  test('the fallback of a stopped turn rewinds to the turn start, which the '
      'settle was given', () {
    turns = SessionTurns(contextWindow: 20, onRewindFailure: failures.add)
      ..begin(1);
    generator = _Generator([1, 2, 3]);
    runTurn('story', [10, 11], [20], 'Once');
    expect(settle(AfterTurn.keepStopped), isTrue);
    expect(generator.tokens, [1, 2, 3]);
  });

  test('a first turn starts the history again from its system message and '
      'seed', () {
    runTurn('hi', [10], [20], 'hello');
    settle(AfterTurn.keep);
    turns.begin(
      1,
      system: 'new',
      seed: [
        {'role': 'user', 'content': 'u'},
      ],
    );
    expect(turns.history(1), [
      {'role': 'system', 'content': 'new'},
      {'role': 'user', 'content': 'u'},
    ]);
    turns.forget(1);
    expect(turns.history(1), isEmpty);
  });

  test('a session starts on its first turn to reach the worker, flagged '
      'first or not, and on no later one: its system message is in the '
      'history once, whatever a turn leaves behind', () {
    final fresh = SessionTurns(contextWindow: 20, onRewindFailure: (_) {});
    expect(fresh.startsSession(2, isFirstTurn: false), isTrue);
    fresh.begin(2, system: 'be brief');
    expect(fresh.startsSession(2, isFirstTurn: false), isFalse);
    expect(fresh.startsSession(2, isFirstTurn: true), isTrue);
    // A first turn rewound to its start drops its generator; the next turn
    // rebuilds it from the history, which still holds the system message.
    final empty = _Generator([]);
    for (final how in [
      AfterTurn.rewind,
      AfterTurn.keep,
      AfterTurn.keepStopped,
    ]) {
      fresh.started(2, empty.length);
      empty.tokens.addAll([10]);
      fresh.prefilled(2, 'hi');
      empty.tokens.addAll([20]);
      fresh.emitted(2, 'hello');
      fresh.settle(2, how, generator: empty, drop: () => empty.tokens.clear());
      expect(
        fresh.startsSession(2, isFirstTurn: false),
        isFalse,
        reason: '$how',
      );
      expect(fresh.history(2).where((m) => m['role'] == 'system'), [
        {'role': 'system', 'content': 'be brief'},
      ], reason: '$how');
    }
    // Any turn that reached the generator leaves a history ([started]), so
    // the session is not started again after it.
    fresh.started(3, 0);
    expect(fresh.startsSession(3, isFirstTurn: false), isFalse);
    fresh.forget(2);
    expect(fresh.startsSession(2, isFirstTurn: false), isTrue);
  });

  test('a stopped turn that streamed no text keeps nothing, its prompt '
      'included', () {
    for (final reply in [
      <int>[],
      [20],
    ]) {
      generator = _Generator([1, 2, 3]);
      // Prefilled; stopped before any text (a token whose piece is empty,
      // or none at all).
      runTurn('story', [10, 11], reply, '');
      expect(settle(AfterTurn.keepStopped), isTrue, reason: '$reply');
      expect(generator.tokens, [1, 2, 3], reason: '$reply');
      expect(turns.history(1), hasLength(1), reason: '$reply');
    }
  });

  test('a turn cut by the model\'s limits with no text keeps its prompt, '
      'closed with the end token, as core\'s chat keeps its message', () {
    runTurn('story', [10, 11], [20], '');
    expect(settle(AfterTurn.keepCut), isTrue);
    expect(generator.tokens, [1, 2, 3, 10, 11, 20, _end]);
    expect(turns.history(1).last, {'role': 'assistant', 'content': ''});
  });

  test('a turn that never reached its prefill leaves nothing to settle', () {
    turns.started(1, generator.length);
    expect(settle(AfterTurn.keepStopped), isTrue);
    expect(settle(AfterTurn.rewind), isTrue);
    expect(generator.calls, isEmpty);
    expect(turns.history(1), hasLength(1));
  });

  group('imagesHeld: the images the history holds once a turn is settled', () {
    final image = Uint8List.fromList([1]);

    /// A turn bringing [images] images, with [text] as its reply.
    void imageTurn(int images, {String text = 'a cat'}) {
      turns.started(1, generator.length);
      generator.tokens.addAll([10, 11]);
      turns.prefilled(1, 'look', images: List.filled(images, image));
      if (text.isNotEmpty) {
        generator.tokens.addAll([20]);
        turns.emitted(1, text);
      }
    }

    test('a kept turn adds its images', () {
      imageTurn(2);
      settle(AfterTurn.keep);
      expect(turns.imagesHeld(1), 2);
      imageTurn(1);
      settle(AfterTurn.keep);
      expect(turns.imagesHeld(1), 3);
    });

    test('a rewound turn adds none', () {
      imageTurn(1);
      settle(AfterTurn.rewind);
      expect(turns.imagesHeld(1), 0);
    });

    test('a stop with no text is taken back: none', () {
      imageTurn(1, text: '');
      settle(AfterTurn.keepStopped);
      expect(turns.imagesHeld(1), 0);
    });

    test('a stopped or cut turn with text keeps its images', () {
      imageTurn(1);
      settle(AfterTurn.keepStopped);
      expect(turns.imagesHeld(1), 1);
      imageTurn(1);
      settle(AfterTurn.keepCut);
      expect(turns.imagesHeld(1), 2);
    });

    test('a stopped turn with no end token known is rewound: none', () {
      turns = SessionTurns(contextWindow: 20, onRewindFailure: failures.add)
        ..begin(1, system: 'be brief');
      imageTurn(1);
      settle(AfterTurn.keepStopped);
      expect(turns.imagesHeld(1), 0);
    });

    test('a failed rewind drops the generator; the history, and so the '
        'count, stays without the turn', () {
      imageTurn(1);
      settle(AfterTurn.keep);
      // A text turn: one with media is dropped, never rewound.
      generator.throwOnRewind = true;
      imageTurn(0);
      expect(settle(AfterTurn.rewind), isFalse);
      expect(dropped, 1);
      expect(turns.imagesHeld(1), 1);
    });

    test("a first turn's seed counts, whatever becomes of its prompt", () {
      turns.begin(
        1,
        seed: [
          {
            'role': 'user',
            'content': 'look',
            'images': [image],
          },
          {'role': 'assistant', 'content': 'a cat'},
        ],
      );
      expect(turns.imagesHeld(1), 1);
      imageTurn(0);
      settle(AfterTurn.rewind);
      expect(turns.imagesHeld(1), 1);
    });

    test("a session holds its own images, not another's", () {
      imageTurn(1);
      settle(AfterTurn.keep);
      turns.begin(2);
      expect(turns.imagesHeld(1), 1);
      expect(turns.imagesHeld(2), 0);
    });

    test('a forgotten session holds none', () {
      imageTurn(1);
      settle(AfterTurn.keep);
      turns.forget(1);
      expect(turns.imagesHeld(1), 0);
    });
  });

  group('classifyTurnEnd', () {
    test('a generator done with the whole window is a full context, not an '
        'end of sequence', () {
      expect(
        classifyTurnEnd(
          stopped: false,
          done: true,
          length: 512,
          contextWindow: 512,
        ),
        RuntimeTurnEnd.contextLimit,
      );
      expect(
        classifyTurnEnd(
          stopped: false,
          done: true,
          length: 511,
          contextWindow: 512,
        ),
        RuntimeTurnEnd.endOfSequence,
      );
    });

    test('not done is the cap; a stop wins over everything', () {
      expect(
        classifyTurnEnd(
          stopped: false,
          done: false,
          length: 100,
          contextWindow: 512,
        ),
        RuntimeTurnEnd.outputLimit,
      );
      expect(
        classifyTurnEnd(
          stopped: true,
          done: true,
          length: 512,
          contextWindow: 512,
        ),
        RuntimeTurnEnd.stopped,
      );
    });
  });

  group('a later turn\'s prompt', () {
    // Qwen2.5's template: a default system prompt when the conversation has
    // none, `<|im_end|>\n` after every message.
    String qwen(List<Map<String, Object>> messages) => [
      if (messages.first['role'] != 'system')
        '<|im_start|>system\nYou are Qwen.<|im_end|>\n',
      for (final m in messages)
        '<|im_start|>${m['role']}\n${m['content']}<|im_end|>\n',
      '<|im_start|>assistant\n',
    ].join();
    const user = {'role': 'user', 'content': 'Name?'};
    List<Map<String, Object>> history(String reply) => [
      {'role': 'user', 'content': 'Hi'},
      {'role': 'assistant', 'content': reply},
    ];
    const next =
        '<|im_end|>\n<|im_start|>user\nName?<|im_end|>\n<|im_start|>assistant\n';

    test('is the text after the last reply, its end marker included, '
        'whatever the reply holds', () {
      for (final reply in ['Hello!', 'end', 'im_end', '\n', '', ' ', 'user']) {
        expect(continuationOf(history(reply), user, qwen), next, reason: reply);
      }
    });

    test('is null when the reply is not rendered exactly once, or the '
        'template throws', () {
      expect(continuationOf(history('x'), user, (m) => 'nothing'), isNull);
      expect(
        continuationOf(history('x'), user, (m) => qwen(m) + qwen(m)),
        isNull,
      );
      expect(
        continuationOf(
          history('x'),
          user,
          (m) => throw StateError('jinja: no assistant last'),
        ),
        isNull,
      );
      expect(
        continuationOf(
          [
            {'role': 'system', 'content': 'S'},
          ],
          user,
          qwen,
        ),
        isNull,
      );
    });

    test('a live generator with a history gets the continuation; a fresh one, '
        'or one with no history, the whole render', () {
      expect(
        turnPrompt(
          history: history('Hello!'),
          user: user,
          freshGenerator: false,
          render: qwen,
        ),
        (prompt: next, fellBack: false),
      );
      expect(
        turnPrompt(
          history: history('Hello!'),
          user: user,
          freshGenerator: true,
          render: qwen,
        ).prompt,
        qwen([...history('Hello!'), user]),
      );
      expect(
        turnPrompt(
          history: const [],
          user: user,
          freshGenerator: false,
          render: qwen,
        ),
        (prompt: qwen([user]), fellBack: false),
      );
    });

    test('falls back to the new message alone when the continuation cannot '
        'be told', () {
      var calls = 0;
      String throwsOnHistory(List<Map<String, Object>> m) {
        calls++;
        if (m.length > 1) throw StateError('jinja');
        return qwen(m);
      }

      expect(
        turnPrompt(
          history: history('Hello!'),
          user: user,
          freshGenerator: false,
          render: throwsOnHistory,
        ),
        (prompt: qwen([user]), fellBack: true),
      );
      expect(calls, 2);
    });

    test('the template\'s end marker is the continuation\'s first token only '
        'when tokenizer.json marks it special and it is not the BOS', () {
      // Gemma 3: <end_of_turn> (106) is not in an export's eos_token_id [1].
      String gemma(List<Map<String, Object>> messages) => [
        for (final m in messages)
          '<start_of_turn>${m['role']}\n${m['content']}<end_of_turn>\n',
        '<start_of_turn>model\n',
      ].join();
      List<int> encode(String text) => [
        if (text.startsWith('<end_of_turn>')) 106,
        if (text.startsWith('\n')) 10,
        5,
      ];
      expect(
        templateEndMarker(
          render: gemma,
          encode: encode,
          specialTokens: const {1, 2, 105, 106},
        ),
        106,
      );
      // Llama 2: the continuation starts with a space, encoded as the bare
      // SentencePiece `▁` (29871), which decodes alone to nothing but is not
      // special.
      String llama2(List<Map<String, Object>> messages) => [
        for (final m in messages) '[INST] ${m['content']} [/INST] </s><s>',
      ].join();
      List<int> spm(String text) => [
        if (text.startsWith(' ')) 29871,
        if (text.startsWith('x')) 921,
        5,
      ];
      expect(
        templateEndMarker(
          render: llama2,
          encode: spm,
          specialTokens: const {0, 1, 2},
        ),
        isNull,
      );
      // An encode that puts a BOS (2) first: the BOS is no marker.
      List<int> withBos(String text) => [2, ...encode(text)];
      expect(
        templateEndMarker(
          render: gemma,
          encode: withBos,
          specialTokens: const {1, 2, 105, 106},
        ),
        isNull,
      );
      // No readable tokenizer.json, or a template that cannot be told.
      expect(
        templateEndMarker(render: gemma, encode: encode, specialTokens: null),
        isNull,
      );
      expect(
        templateEndMarker(
          render: (m) => throw StateError('jinja'),
          encode: encode,
          specialTokens: const {106},
        ),
        isNull,
      );
    });

    test('leaves out the end token a closed turn already holds', () {
      expect(
        repeatsHeldEnd(generatorLast: 7, promptFirst: 7, endOfTurn: 7),
        isTrue,
      );
      for (final (last, first, end) in [
        (7, 7, null),
        (null, null, null),
        (6, 7, 7),
        (7, 6, 7),
      ]) {
        expect(
          repeatsHeldEnd(
            generatorLast: last,
            promptFirst: first,
            endOfTurn: end,
          ),
          isFalse,
        );
      }
    });

    test('a template\'s end marker is not replaced by the end token a turn '
        'was sampled with', () {
      final fixed = SessionTurns(
        contextWindow: 20,
        endOfTurnToken: 7,
        endOfTurnFixed: true,
        onRewindFailure: (_) {},
      )..finished(8);
      expect(fixed.endOfTurnToken, 7);
      final sampled = SessionTurns(
        contextWindow: 20,
        endOfTurnToken: 7,
        onRewindFailure: (_) {},
      )..finished(8);
      expect(sampled.endOfTurnToken, 8);
    });
  });
}
