// The ids a Hugging Face `tokenizer.json` marks special (`added_tokens[]`
// with `special: true`), read from the file's top-level `added_tokens` array
// only: the file is read in chunks up to that array's end, so in the order
// Hugging Face writes (added_tokens before model) the vocabulary and merges
// (most of a 33 MB Gemma file) are never read.
// src-only, not barrel-exported.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The special token ids of the `tokenizer.json` at [path]; null when the
/// file is missing, has no top-level `added_tokens` array, or does not parse.
Set<int>? readSpecialTokenIds(String path) {
  final RandomAccessFile file;
  try {
    file = File(path).openSync();
  } on FileSystemException {
    return null;
  }
  try {
    final array = _topLevelArray(file, utf8.encode('added_tokens'));
    if (array == null) return null;
    final tokens = jsonDecode(utf8.decode(array));
    if (tokens is! List) return null;
    return {
      for (final token in tokens)
        if (token is Map && token['special'] == true && token['id'] is int)
          token['id'] as int,
    };
  } on Object {
    return null;
  } finally {
    file.closeSync();
  }
}

/// The bytes of the array that is the value of the top-level key [key], or
/// null when the file ends first. Structural characters are ASCII, so they
/// are found in UTF-8 bytes without decoding; strings are skipped whole.
Uint8List? _topLevelArray(RandomAccessFile file, List<int> key) {
  const quote = 0x22, backslash = 0x5C;
  var depth = 0;
  var inString = false;
  var escaped = false;
  var keySeen = false;
  final string = <int>[];
  BytesBuilder? array;
  while (true) {
    final chunk = file.readSync(1 << 16);
    if (chunk.isEmpty) return null;
    var arrayFrom = 0;
    for (var i = 0; i < chunk.length; i++) {
      final b = chunk[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (b == backslash) {
          escaped = true;
        } else if (b == quote) {
          inString = false;
          if (depth == 1 && array == null) {
            keySeen = _equal(string, key);
          }
        } else if (depth == 1 && array == null && string.length <= key.length) {
          string.add(b);
        }
        continue;
      }
      switch (b) {
        case quote:
          inString = true;
          string.clear();
        case 0x7B: // {
          depth++;
        case 0x5B: // [
          if (depth == 1 && keySeen && array == null) {
            array = BytesBuilder(copy: false);
            arrayFrom = i;
          }
          depth++;
        case 0x7D || 0x5D: // } ]
          depth--;
          if (array != null && depth == 1) {
            array.add(Uint8List.sublistView(chunk, arrayFrom, i + 1));
            return array.takeBytes();
          }
          if (depth <= 0) return null;
        case 0x2C: // ,
          if (depth == 1) keySeen = false;
      }
    }
    array?.add(Uint8List.sublistView(chunk, arrayFrom));
  }
}

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
