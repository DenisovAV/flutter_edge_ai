import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/image_tokenizer.dart' as tokenizer;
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

    test('a structured message image with short data counts once', () {
      const prompt =
          '{"role":"user","content":[{"type":"image","image_data":'
          '{"data":"iVBORw0KGgo=","format":"png"}}]}';
      expect(ImageTokenizer.validateImageTokens(prompt, 1), isTrue);
      expect(ImageTokenizer.validateImageTokens(prompt, 2), isFalse);
    });

    test('image_data without a data value carries no image', () {
      expect(
        ImageTokenizer.validateImageTokens('{"image_data":{}}', 1),
        isFalse,
      );
      expect(
        ImageTokenizer.validateImageTokens('the image_data field', 1),
        isFalse,
      );
      for (final empty in [
        '{"image_data":{"data":null}}',
        '{"image_data":{"data":"","format":"png"}}',
        '{image_data: {data: null, format: png}}',
        '{image_data: {data: , format: png}}',
      ]) {
        expect(
          ImageTokenizer.validateImageTokens(empty, 1),
          isFalse,
          reason: empty,
        );
      }
    });

    test('a DeepSeek image counts once, two count two', () {
      final one = '<｜User｜>look<｜image｜>$base64<｜/image｜><｜Assistant｜>';
      expect(ImageTokenizer.validateImageTokens(one, 1), isTrue);
      expect(ImageTokenizer.validateImageTokens(one, 2), isFalse);
      expect(ImageTokenizer.validateImageTokens('$one$one', 2), isTrue);
    });

    test('an [IMAGE] image counts once, two on separate lines count two', () {
      final one = 'look\n[IMAGE]$base64[/IMAGE]\n';
      expect(ImageTokenizer.validateImageTokens(one, 1), isTrue);
      expect(ImageTokenizer.validateImageTokens(one, 2), isFalse);
      expect(ImageTokenizer.validateImageTokens('$one$one', 2), isTrue);
    });

    test('a prompt with no image carries none', () {
      expect(ImageTokenizer.validateImageTokens('just words', 1), isFalse);
    });
  });

  group('ImageTokenizer.validateImageTokens, DeepSeek prompt', () {
    // What _createDeepSeekImagePrompt writes: the close tag is <｜/image｜>,
    // and the image here is short enough that its Base64 cannot stand in for
    // the tag.
    test('a DeepSeek tagged image counts, short Base64 or not', () {
      const prompt = '<｜User｜>look<｜image｜>abc<｜/image｜><｜Assistant｜>';
      expect(ImageTokenizer.validateImageTokens(prompt, 1), isTrue);
    });

    test('two DeepSeek tagged images satisfy two', () {
      const prompt =
          '<｜User｜>a<｜image｜>abc<｜/image｜>'
          'b<｜image｜>def<｜/image｜><｜Assistant｜>';
      expect(ImageTokenizer.validateImageTokens(prompt, 2), isTrue);
    });
  });

  group(
    'ImageTokenizer.validateImageTokens accepts what ImageTokenizer writes',
    () {
      // Short Base64, so the bare-Base64 rule cannot stand in for a tag the
      // validator no longer matches (#1050).
      final image = ProcessedImage(
        originalBytes: Uint8List(0),
        processedBytes: Uint8List(0),
        base64String: 'iVBORw0KGgo=',
        width: 1,
        height: 1,
        format: 'png',
      );

      for (final modelType in tokenizer.ModelType.values) {
        test('createImagePrompt for ${modelType.name}', () {
          final prompt = ImageTokenizer.createImagePrompt(
            text: 'look',
            processedImage: image,
            modelType: modelType,
          );
          expect(ImageTokenizer.validateImageTokens(prompt, 1), isTrue);
          expect(ImageTokenizer.validateImageTokens(prompt, 2), isFalse);
        });
      }

      test('createImageMessage, as JSON and as a map', () {
        final message = ImageTokenizer.createImageMessage(
          text: 'look',
          processedImage: image,
          role: 'user',
        );
        for (final prompt in [jsonEncode(message), message.toString()]) {
          expect(
            ImageTokenizer.validateImageTokens(prompt, 1),
            isTrue,
            reason: prompt,
          );
          expect(
            ImageTokenizer.validateImageTokens(prompt, 2),
            isFalse,
            reason: prompt,
          );
        }
      });
    },
  );
}
