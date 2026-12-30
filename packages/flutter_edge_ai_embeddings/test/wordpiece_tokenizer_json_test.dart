// Unit tests for `parseWordPieceTokenizerJson` — pure Dart, no
// `dart:js_interop`, runs under plain `flutter test` (VM).

import 'dart:convert';

import 'package:flutter_edge_ai_embeddings/wordpiece_embedding_tokenizer.dart';
import 'package:flutter_edge_ai_embeddings/src/wordpiece_tokenizer_json.dart';
import 'package:flutter_test/flutter_test.dart';

String _wordPieceJson({bool withType = true}) {
  return jsonEncode({
    'model': {
      if (withType) 'type': 'WordPiece',
      'unk_token': '[UNK]',
      'continuing_subword_prefix': '##',
      'max_input_chars_per_word': 100,
      'vocab': {'[UNK]': 100, '[CLS]': 101, '[SEP]': 102, 'hello': 7592},
    },
  });
}

String _bpeJson() {
  return jsonEncode({
    'model': {'type': 'BPE', 'vocab': <String, int>{}, 'merges': <String>[]},
  });
}

void main() {
  group('parseWordPieceTokenizerJson', () {
    test(
      'routes a WordPiece tokenizer.json to WordPieceEmbeddingTokenizer',
      () {
        final tokenizer = parseWordPieceTokenizerJson(_wordPieceJson());
        expect(tokenizer, isA<WordPieceEmbeddingTokenizer>());
      },
    );

    test('a WordPiece tokenizer tokenizes correctly through the seam', () {
      final tokenizer = parseWordPieceTokenizerJson(_wordPieceJson());
      final result = tokenizer.encode('', 'hello');
      expect(result.ids, [101, 7592, 102]);
    });

    test('a file without model.type is read as WordPiece by its fields '
        '(google-bert/bert-base-uncased)', () {
      final tokenizer = parseWordPieceTokenizerJson(
        _wordPieceJson(withType: false),
      );
      expect(tokenizer.encode('', 'hello').ids, [101, 7592, 102]);
    });

    test('a file without model.type that is not WordPiece is refused', () {
      const vocab = {'[UNK]': 0};
      for (final model in <Map<String, Object?>>[
        // GPT-2 and RoBERTa: BPE.
        {'continuing_subword_prefix': '', 'vocab': vocab, 'merges': <String>[]},
        // WordPiece's fields, but with merges.
        {
          'continuing_subword_prefix': '##',
          'max_input_chars_per_word': 100,
          'vocab': vocab,
          'merges': <String>[],
        },
        // WordLevel.
        {'unk_token': '[UNK]', 'vocab': vocab},
        // Unigram: the vocabulary is a list.
        {
          'continuing_subword_prefix': '##',
          'max_input_chars_per_word': 100,
          'vocab': <Object?>[],
        },
        {'max_input_chars_per_word': 100, 'vocab': vocab},
        {'continuing_subword_prefix': '##', 'vocab': vocab},
      ]) {
        final text = jsonEncode({'model': model});
        expect(
          () => parseWordPieceTokenizerJson(text),
          throwsA(isA<UnsupportedError>()),
          reason: text,
        );
        expect(
          () => WordPieceEmbeddingTokenizer.fromJsonString(text),
          throwsFormatException,
          reason: text,
        );
      }
    });

    test('throws UnsupportedError for a non-WordPiece tokenizer.json (BPE — '
        'SentencePiece/EmbeddingGemma-family is not supported on web)', () {
      expect(
        () => parseWordPieceTokenizerJson(_bpeJson()),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('throws FormatException for invalid JSON', () {
      expect(
        () => parseWordPieceTokenizerJson('not json'),
        throwsFormatException,
      );
    });
  });
}
