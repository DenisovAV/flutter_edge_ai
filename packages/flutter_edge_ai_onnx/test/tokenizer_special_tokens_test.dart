import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai_onnx/src/ffi/tokenizer_special_tokens.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('special_tokens'));
  tearDown(() => dir.deleteSync(recursive: true));

  String write(String text) {
    final path = '${dir.path}/tokenizer.json';
    File(path).writeAsStringSync(text);
    return path;
  }

  Map<String, Object?> token(int id, String content, {required bool special}) =>
      {'id': id, 'content': content, 'special': special};

  test('reads the ids marked special, across read chunks, strings with '
      'brackets and escapes skipped', () {
    final path = write(
      jsonEncode({
        'version': '1.0',
        // Over one 64 KB read before the array, and brackets in a string.
        'truncation': {'note': '[{"added_tokens": ]} ${'x' * 70000}'},
        'padding': null,
        'added_tokens': [
          token(0, '<unk>', special: true),
          token(29871, '\u2581', special: false),
          token(106, '<end_of_turn>', special: true),
          token(7, 'quote " and ] {', special: true),
          for (var i = 1000; i < 4000; i++)
            token(i, '<unused$i>', special: false),
        ],
        'model': {
          'vocab': {'added_tokens': 5},
        },
      }),
    );
    expect(readSpecialTokenIds(path), {0, 106, 7});
  });

  test('null when the file is missing, has no added_tokens array, or does '
      'not parse', () {
    expect(readSpecialTokenIds('${dir.path}/none.json'), isNull);
    expect(
      readSpecialTokenIds(
        write(
          jsonEncode({
            'version': '1.0',
            'model': {
              'added_tokens': [token(1, '<s>', special: true)],
            },
          }),
        ),
      ),
      isNull,
    );
    expect(readSpecialTokenIds(write('{"added_tokens": [{"id": 1,')), isNull);
    expect(readSpecialTokenIds(write('')), isNull);
  });
}
