import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

/// The validator answers "does this prompt carry the images it should", so one
/// image must count once, whatever shape it is written in.
void main() {
  final base64 = 'A' * 200;

  group('ImageTokenizer.validateImageTokens', () {
    test('a tagged image counts once, and satisfies one expected image', () {
      final prompt = 'look at this <image>$base64</image> please';
      expect(ImageTokenizer.validateImageTokens(prompt, 1), isTrue);
    });

    test('one tagged image does not satisfy two expected images', () {
      final prompt = 'first <image>$base64</image> and the second one follows';
      expect(ImageTokenizer.validateImageTokens(prompt, 2), isFalse);
    });

    test('two tagged images satisfy two expected images', () {
      final prompt = '<image>$base64</image><image>$base64</image>';
      expect(ImageTokenizer.validateImageTokens(prompt, 2), isTrue);
    });

    test('a structured message image counts once', () {
      final prompt =
          '{"role":"user","content":[{"type":"image","image_data":'
          '{"data":"$base64","format":"png"}}]}';
      expect(ImageTokenizer.validateImageTokens(prompt, 1), isTrue);
      expect(ImageTokenizer.validateImageTokens(prompt, 2), isFalse);
    });

    test('a prompt with no image carries none', () {
      expect(ImageTokenizer.validateImageTokens('just words', 1), isFalse);
    });
  });
}
