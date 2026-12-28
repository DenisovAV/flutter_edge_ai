@TestOn('vm')
library;

// SentencePiece's user-defined pieces on toy models small enough to reason
// about, in all three file forms the loader reads: a SentencePiece `.model` and
// the dependency's own JSON (which the dependency keeps whole itself), and a
// HuggingFace `tokenizer.json` (the pass in `src/user_defined_pieces.dart`).
// The real vocabularies are sentencepiece_reference_test.dart's.
//
// The toy vocabulary has the user-defined pieces `<a>`, `<ab>`, `▁▁`, an
// emoji and `<sot>` (which a tokenizer.json marks `special`, as Gemma's
// `<start_of_turn>`), and the normal piece `x<` with the best score of all —
// the merge the dependency makes in `x<a>` when nothing freezes `<a>`.

import 'dart:convert';
import 'dart:io';

import 'package:dart_sentencepiece_tokenizer/dart_sentencepiece_tokenizer.dart';
import 'package:flutter_edge_ai_embeddings/src/embedding_tokenizer.dart';
import 'package:flutter_edge_ai_embeddings/src/user_defined_pieces.dart';
import 'package:flutter_test/flutter_test.dart';

import 'proto_builder.dart';

final _space = String.fromCharCode(0x2581);

/// SentencePiece's `ModelProto` enum values the toy model uses.
const _bpeModelType = 2;
const _userDefinedPieceType = 4;
final _emoji = String.fromCharCodes([0xD83D, 0xDE00]);

/// (text, type, score); ids are the indices.
final _toyPieces = [
  ('<pad>', 3, 0.0),
  ('<eos>', 3, 0.0),
  ('<bos>', 3, 0.0),
  ('<unk>', 2, 0.0),
  ('<a>', _userDefinedPieceType, 0.0), // 4
  ('<ab>', _userDefinedPieceType, 0.0), // 5
  ('$_space$_space', _userDefinedPieceType, 0.0), // 6
  (_emoji, _userDefinedPieceType, 0.0), // 7
  ('a', 1, -1.0), // 8
  ('b', 1, -2.0), // 9
  ('<', 1, -3.0), // 10
  ('>', 1, -4.0), // 11
  (_space, 1, -5.0), // 12
  ('x', 1, -6.0), // 13
  ('x<', 1, -0.5), // 14
  ('ab', 1, -0.7), // 15
  ('<sot>', _userDefinedPieceType, 0.0), // 16
];

List<int> _toyModel({
  bool dummyPrefix = false,
  bool removeExtraWhitespaces = false,
}) => [
  for (final (text, type, score) in _toyPieces)
    ...piece(text, score: score, type: type),
  ...trainerSpec(
    modelType: _bpeModelType,
    unkId: 3,
    bosId: 2,
    eosId: 1,
    padId: 0,
  ),
  ...normalizerSpec(
    name: 'identity',
    addDummyPrefix: dummyPrefix,
    removeExtraWhitespaces: removeExtraWhitespaces,
    escapeWhitespaces: true,
  ),
];

/// The toy vocabulary as a HuggingFace `tokenizer.json`, the way the converter
/// writes one: every user-defined piece and the four specials as added tokens
/// — `<sot>` marked `special` like Gemma's `<start_of_turn>` — plus `<img>`,
/// an added token outside the vocabulary.
Map<String, dynamic> _toyHfJson() => {
  'version': '1.0',
  'truncation': null,
  'padding': null,
  'added_tokens': [
    for (final (id, content, special) in [
      (0, '<pad>', true),
      (1, '<eos>', true),
      (2, '<bos>', true),
      (3, '<unk>', true),
      (4, '<a>', false),
      (5, '<ab>', false),
      (6, '$_space$_space', false),
      (7, _emoji, false),
      (16, '<sot>', true),
      (17, '<img>', true),
    ])
      {
        'id': id,
        'content': content,
        'single_word': false,
        'lstrip': false,
        'rstrip': false,
        'normalized': false,
        'special': special,
      },
  ],
  'normalizer': {
    'type': 'Replace',
    'pattern': {'String': ' '},
    'content': _space,
  },
  'pre_tokenizer': {
    'type': 'Split',
    'pattern': {'String': ' '},
    'behavior': 'MergedWithPrevious',
    'invert': false,
  },
  'post_processor': null,
  'decoder': null,
  'model': {
    'type': 'BPE',
    'unk_token': '<unk>',
    'vocab': {for (final (id, (text, _, _)) in _toyPieces.indexed) text: id},
    'merges': [
      ['x', '<'],
      ['a', 'b'],
      [_space, _space],
    ],
  },
};

late Directory _dir;

Future<String> _write(String name, List<int> bytes) async {
  final file = File('${_dir.path}/$name');
  await file.writeAsBytes(bytes);
  return file.path;
}

/// Content ids (BOS and EOS stripped) of [text] through [encodeForEmbedding].
List<int> _content(SentencePieceTokenizer tokenizer, String text) {
  final ids = encodeForEmbedding(tokenizer, '', text);
  expect(ids.first, 2);
  expect(ids.last, 1);
  return ids.sublist(1, ids.length - 1);
}

void main() {
  setUp(() async {
    _dir = await Directory.systemTemp.createTemp('user_defined_pieces_test');
  });
  tearDown(() async {
    await _dir.delete(recursive: true);
  });

  /// What every form must produce (SentencePiece's answer, by hand).
  void expectSentencePieceIds(SentencePieceTokenizer tokenizer) {
    // `<a>` is frozen: `x` and `<` never merge into the best-scored `x<`.
    expect(_content(tokenizer, 'x<a>'), [13, 4]);
    // Longest match: `<ab>`, not `<a>` + `b>`.
    expect(_content(tokenizer, '<ab>'), [5]);
    expect(_content(tokenizer, '<a>b'), [4, 9]);
    expect(_content(tokenizer, '<a><a>'), [4, 4]);
    // Spaces are escaped before matching: two spaces are the `▁▁` piece.
    expect(_content(tokenizer, 'a  <a>'), [8, 6, 4]);
    // A surrogate pair is one character, and can be a piece.
    expect(_content(tokenizer, 'x$_emoji$_emoji'), [13, 7, 7]);
    // A piece that is not complete is ordinary text.
    expect(_content(tokenizer, '<a'), [10, 8]);
    expect(_content(tokenizer, ''), isEmpty);
    // A user-defined piece a tokenizer.json marks `special` is still one.
    expect(_content(tokenizer, 'x<sot>'), [13, 16]);
  }

  Future<String> writeJson(String name, Map<String, dynamic> json) =>
      _write(name, utf8.encode(jsonEncode(json)));

  test('a SentencePiece .model: user-defined pieces are kept whole as '
      'SentencePiece keeps them', () async {
    final tokenizer = await loadEmbeddingTokenizer(
      await _write('toy.model', _toyModel()),
    );
    expectSentencePieceIds(tokenizer);
  });

  // SentencePiece's ids for these, by hand: the dummy prefix is the piece
  // `▁` (12) in front, which `x` (13) does not merge with; collapsing changes
  // nothing in text without a space run.
  for (final (name, model, xa, ab) in [
    ('a dummy prefix', _toyModel(dummyPrefix: true), [12, 13, 4], [12, 5]),
    (
      'whitespace collapsing',
      _toyModel(removeExtraWhitespaces: true),
      [13, 4],
      [5],
    ),
  ]) {
    test('a BPE .model with user-defined pieces and $name loads, its pieces '
        'kept whole', () async {
      final tokenizer = await loadEmbeddingTokenizer(
        await _write('toy.model', model),
      );
      expect(_content(tokenizer, 'x<a>'), xa);
      expect(_content(tokenizer, '<ab>'), ab);
    });
  }

  // Whitespace under each normalizer (dart_sentencepiece_tokenizer#68, fixed
  // in 1.4.4): a leading space, a tab (no piece: `<unk>` 3) and runs of two
  // and three spaces, which meet the user-defined piece `▁▁` (6). The ids are
  // sentencepiece 0.2.1's for these toy models.
  for (final (name, model, ids) in [
    (
      'no dummy prefix and no collapsing',
      _toyModel(),
      [
        [12, 13, 4],
        [13, 3, 4],
        [13, 6, 4],
        [13, 6, 12, 4],
      ],
    ),
    (
      'a dummy prefix',
      _toyModel(dummyPrefix: true),
      [
        [6, 13, 4],
        [12, 13, 3, 4],
        [12, 13, 6, 4],
        [12, 13, 6, 12, 4],
      ],
    ),
    (
      'whitespace collapsing',
      _toyModel(removeExtraWhitespaces: true),
      [
        [13, 4],
        [13, 3, 4],
        [13, 12, 4],
        [13, 12, 4],
      ],
    ),
  ]) {
    test('a BPE .model with $name gives SentencePiece\'s ids around '
        'whitespace', () async {
      final tokenizer = await loadEmbeddingTokenizer(
        await _write('toy.model', model),
      );
      final texts = [' x<a>', 'x\t<a>', 'x  <a>', 'x   <a>'];
      expect([for (final text in texts) _content(tokenizer, text)], ids);
    });
  }

  test('an empty .model is refused, naming the file', () async {
    final path = await _write('empty.model', const []);
    await expectLater(
      loadEmbeddingTokenizer(path),
      throwsA(
        isFormatException.having((e) => e.message, 'message', contains(path)),
      ),
    );
  });

  group('a HuggingFace tokenizer.json in Gemma\'s shape', () {
    test('matches the same pieces, and turns no literal control token or '
        'out-of-vocabulary added token into its id', () async {
      final tokenizer = await loadEmbeddingTokenizer(
        await writeJson('tokenizer.json', _toyHfJson()),
      );
      expectSentencePieceIds(tokenizer);
      for (final text in ['<bos>', '<eos>', '<pad>', '<unk>', 'x<img>']) {
        final content = _content(tokenizer, text);
        expect(content, isNot(contains(anyOf(0, 1, 2, 17))), reason: text);
      }
    });

    test('the returned tokenizer\'s own encode() is what the dependency gives '
        'for the file, added tokens and special ids included', () async {
      final json = _toyHfJson();
      final tokenizer = await loadEmbeddingTokenizer(
        await writeJson('tokenizer.json', json),
      );
      final plain = HuggingFaceTokenizerLoader.fromMap(
        json,
        config: const SentencePieceConfig(),
      );
      expect(tokenizer.encode('<a>').ids, [4]);
      expect(tokenizer.encode('<bos>x<img>').ids, [2, 13, 17]);
      expect(tokenizer.encode('a', addSpecialTokens: true).ids, [2, 8, 1]);
      for (final text in [
        '<a>',
        'x<a>',
        '<bos>',
        '<img>',
        'a  <ab>',
        '<sot>',
      ]) {
        expect(
          tokenizer.encode(text).ids,
          plain.encode(text).ids,
          reason: text,
        );
      }
    });

    test('the embedding route builds one added-token-free tokenizer and '
        'never needs the file again', () async {
      final path = await writeJson('tokenizer.json', _toyHfJson());
      final route = await loadGemmaSentencePieceEmbeddingTokenizer(path);
      await File(path).delete();
      expect(route.encode('', 'x<a><bos>').ids, [2, 13, 4, 10, 9, 3, 3, 11, 1]);
      expect(route.encode('', 'x<sot>').ids, [2, 13, 16, 1]);
    });

    test('the public tokenizer builds its stretch tokenizer only when '
        'encodeForEmbedding first needs it, from the file it was loaded '
        'from', () async {
      final path = await writeJson('tokenizer.json', _toyHfJson());
      final tokenizer = await loadEmbeddingTokenizer(path);
      // Its own encode() needs nothing more than the dependency's load.
      await File(path).rename('$path.moved');
      expect(tokenizer.encode('<a>').ids, [4]);
      await expectLater(
        () => encodeForEmbedding(tokenizer, '', 'x<a>'),
        throwsA(
          isStateError.having((e) => e.message, 'message', contains(path)),
        ),
      );
      await File('$path.moved').rename(path);
      expect(encodeForEmbedding(tokenizer, '', 'x<a>'), [2, 13, 4, 1]);
    });

    test('a file changed after the public load is not used for the lazy '
        'stretch tokenizer', () async {
      final path = await writeJson('tokenizer.json', _toyHfJson());
      final tokenizer = await loadEmbeddingTokenizer(path);
      final changed = _toyHfJson()..['padding'] = null;
      (changed['model'] as Map)['merges'] = <Object>[];
      await File(path).writeAsString('${jsonEncode(changed)}\n');
      expect(
        () => encodeForEmbedding(tokenizer, '', 'x<a>'),
        throwsA(
          isStateError.having(
            (e) => e.message,
            'message',
            allOf(contains(path), contains('changed')),
          ),
        ),
      );
    });

    test('the pieces are every added token in the vocabulary but <pad>, '
        '<eos>, <bos> and <unk>, `special` or not; the map for the stretches '
        'has no added tokens, and the input map is untouched', () {
      final json = _toyHfJson();
      final read = UserDefinedPieces.fromHuggingFaceJson(json, source: 't')!;
      expect(read.pieces.length, 5, reason: '<a> <ab> ▁▁ emoji <sot>');
      expect(read.stretchJson['added_tokens'], isEmpty);
      expect(read.stretchJson['model'], same(json['model']));
      expect(json['added_tokens'], hasLength(10));
    });

    for (final (name, change, token)
        in <(String, void Function(Map<String, dynamic>), String)>[
          (
            'a control token not marked special',
            (j) => ((j['added_tokens'] as List)[0] as Map)['special'] = false,
            '<pad>',
          ),
          (
            'an added token whose text the vocabulary gives another id',
            (j) => (j['added_tokens'] as List).add(_added(9, '<a>')),
            '<a>',
          ),
          (
            'an added token at a vocabulary id that holds other text',
            (j) => (j['added_tokens'] as List).add(_added(12, '<zz>')),
            '<zz>',
          ),
          (
            'a post-processor that uses another token as a sequence special',
            (j) => j['post_processor'] = {
              'type': 'TemplateProcessing',
              'single': [
                {
                  'SpecialToken': {'id': '<sot>', 'type_id': 0},
                },
                {
                  'Sequence': {'id': 'A', 'type_id': 0},
                },
              ],
              'pair': <Object>[],
              'special_tokens': {
                '<sot>': {
                  'id': '<sot>',
                  'ids': [16],
                  'tokens': ['<sot>'],
                },
              },
            },
            '<sot>',
          ),
        ]) {
      test('$name cannot be typed from the file alone: refused, naming '
          'the token and the file', () async {
        final json = _toyHfJson();
        change(json);
        final path = await writeJson('ambiguous.json', json);
        await expectLater(
          loadEmbeddingTokenizer(path),
          throwsA(
            isFormatException.having(
              (e) => e.message,
              'message',
              allOf(
                contains(token),
                contains(path),
                contains('tokenizer.model'),
              ),
            ),
          ),
        );
      });
    }

    for (final (name, change)
        in <(String, void Function(Map<String, dynamic>))>[
          ('a Unigram model', (j) => (j['model'] as Map)['type'] = 'Unigram'),
          ('no normalizer', (j) => j['normalizer'] = null),
          (
            'a Metaspace pre-tokenizer',
            (j) => j['pre_tokenizer'] = {
              'type': 'Metaspace',
              'replacement': _space,
            },
          ),
          (
            'an inverted Split',
            (j) => (j['pre_tokenizer'] as Map)['invert'] = true,
          ),
          (
            '<bos> at another id',
            (j) => ((j['model'] as Map)['vocab'] as Map)['<bos>'] = 9,
          ),
          (
            'an lstrip added token',
            (j) => ((j['added_tokens'] as List)[4] as Map)['lstrip'] = true,
          ),
        ]) {
      test('is not Gemma\'s shape with $name: no pass — the dependency\'s '
          'own HuggingFace added-token matching applies', () {
        final json = _toyHfJson();
        change(json);
        expect(
          UserDefinedPieces.fromHuggingFaceJson(json, source: 't'),
          isNull,
        );
      });
    }
  });

  test(
    'the dependency\'s own JSON format: the same pieces kept whole',
    () async {
      final fromModel = await loadEmbeddingTokenizer(
        await _write('toy.model', _toyModel()),
      );
      final tokenizer = await loadEmbeddingTokenizer(
        await _write('library.json', utf8.encode(fromModel.toJson())),
      );
      expectSentencePieceIds(tokenizer);
    },
  );
}

Map<String, Object> _added(int id, String content) => {
  'id': id,
  'content': content,
  'single_word': false,
  'lstrip': false,
  'rstrip': false,
  'normalized': false,
  'special': false,
};
