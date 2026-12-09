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
}
