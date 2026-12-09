import 'package:flutter_edge_ai_onnx/src/ffi/load_probe_steps.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // ORT-GenAI's AppendTokenSequences runs the prompt through the model; the
  // first GenerateNextToken only samples from those logits, and the second
  // runs the model on the sampled token over the KV cache the prefill wrote.
  test('the probe runs a decode step after the prefill', () {
    final steps = <String>[];
    runLoadProbeSteps(
      appendPrompt: () => steps.add('prefill'),
      nextToken: () => steps.add('next'),
      isDone: () => false,
      onDoneBeforeDecode: () => steps.add('done'),
    );
    expect(steps, ['prefill', 'next', 'next']);
  });

  test('a first token that ends the reply says the decode was not run', () {
    final steps = <String>[];
    runLoadProbeSteps(
      appendPrompt: () => steps.add('prefill'),
      nextToken: () => steps.add('next'),
      isDone: () => true,
      onDoneBeforeDecode: () => steps.add('done'),
    );
    expect(steps, ['prefill', 'next', 'done']);
  });

  // ONNX Runtime's WebGPU provider compiles a shader at the first dispatch
  // of each shape: below 4 prompt tokens and below 32 the MatMulNBits and
  // attention prefill run other shaders than a real turn does (on a Galaxy
  // S24 the 36-token first turn crashed the driver after a 1-token probe).
  group('loadProbeMessage', () {
    test('the rendered prompt reaches at least 32 tokens', () {
      // One token per word, and a template that adds none: the worst case.
      int words(String message) =>
          message.split(' ').where((w) => w.isNotEmpty).length;
      final message = loadProbeMessage(words);
      expect(words(message), greaterThanOrEqualTo(loadProbeMinPromptTokens));
      expect(loadProbeMinPromptTokens, 32);
    });

    test('a template that already makes it long keeps one sentence', () {
      final message = loadProbeMessage((m) => 40 + m.length ~/ 100);
      expect(message.split('. ').where((s) => s.isNotEmpty), hasLength(1));
    });

    test('a context window too small for 32 tokens gets the longest probe '
        'that fits: a turn there cannot be longer', () {
      int words(String message) =>
          message.split(' ').where((w) => w.isNotEmpty).length;
      final message = loadProbeMessage(words, maxPromptTokens: 20);
      expect(words(message), lessThanOrEqualTo(20));
      expect(words(message), greaterThanOrEqualTo(12));
      // Not even one sentence fits: a one-word message.
      expect(loadProbeMessage(words, maxPromptTokens: 5), 'Hi');
    });

    test('a window that cannot hold even a one-word turn through the '
        'template fails the load, saying so', () {
      // A template that adds 10 tokens to any message.
      int templated(String message) =>
          10 + message.split(' ').where((w) => w.isNotEmpty).length;
      expect(
        () => loadProbeMessage(templated, maxPromptTokens: 8),
        throwsA(
          isA<ProbeWindowTooSmall>().having(
            (e) => e.message,
            'message',
            allOf(contains('context window'), contains('11 tokens')),
          ),
        ),
      );
    });

    test('a tokenizer that never reaches 32 is a StateError, not a short '
        'probe', () {
      expect(() => loadProbeMessage((_) => 3), throwsStateError);
    });
  });
}
