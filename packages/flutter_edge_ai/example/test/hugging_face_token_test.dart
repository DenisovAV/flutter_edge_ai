import 'package:flutter_edge_ai_example/utils/hugging_face_token.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the token goes to an https URL on huggingface.co or a subdomain', () {
    for (final url in [
      'https://huggingface.co/org/repo/resolve/main/model.litertlm',
      'https://HuggingFace.co/org/repo/resolve/main/model.litertlm',
      'https://cdn-lfs.huggingface.co/repos/ab/cd/model.bin',
    ]) {
      expect(huggingFaceTokenFor(url, 'hf_x'), 'hf_x', reason: url);
    }
  });

  test('no token to another host, over http, or when it is empty', () {
    for (final url in [
      'https://huggingface.co.example.com/org/repo/m.bin',
      'https://myhuggingface.co/org/repo/m.bin',
      'https://huggingface.com/org/repo/m.bin',
      'https://example.com/huggingface.co/m.bin',
      'https://user@evil.test/huggingface.co/m.bin',
      'http://huggingface.co/org/repo/resolve/main/m.bin',
      'http://cdn-lfs.huggingface.co/repos/ab/cd/m.bin',
      'not a url',
    ]) {
      expect(huggingFaceTokenFor(url, 'hf_x'), isNull, reason: url);
    }
    expect(huggingFaceTokenFor('https://huggingface.co/a/b', ''), isNull);
    expect(huggingFaceTokenFor('https://huggingface.co/a/b', null), isNull);
  });
}
