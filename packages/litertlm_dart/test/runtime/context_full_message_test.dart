import 'package:litertlm_dart/src/runtime/gpu_artisan.dart';
import 'package:test/test.dart';

void main() {
  test('every LiteRT-LM text for a full context window is recognised', () {
    for (final text in [
      'Max number of tokens reached, the context window is full.',
      'Input token ids are too long. Exceeding the maximum number of tokens '
          'allowed: 4099 >= 4096',
      'Not enough space left in the context window for the input: 4020 tokens '
          'in the context + 90 input tokens >= 4096 max number of tokens.',
    ]) {
      expect(isLiteRtLmContextFullMessage('INVALID_ARGUMENT: $text'), isTrue);
    }
    expect(isLiteRtLmContextFullMessage('INTERNAL: failed'), isFalse);
  });
}
