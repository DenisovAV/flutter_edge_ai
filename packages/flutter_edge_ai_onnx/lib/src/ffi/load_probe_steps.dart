// The steps of the probe every ONNX GenAI load runs (src-only).

/// Runs the load probe: the prompt's prefill ([appendPrompt]), [nextToken]
/// to sample from the prefill's logits, then [nextToken] again — the decode
/// step, which runs the model on the sampled token over the KV cache the
/// prefill wrote. ORT-GenAI's `AppendTokenSequences` computes the prompt's
/// logits and `GenerateNextToken` runs the model only when none are pending,
/// so without the second call no decode kernel would run before the first
/// real turn.
///
/// A first token that ends the reply ([isDone]) leaves nothing to decode:
/// [onDoneBeforeDecode] says so instead of passing over it.
void runLoadProbeSteps({
  required void Function() appendPrompt,
  required void Function() nextToken,
  required bool Function() isDone,
  required void Function() onDoneBeforeDecode,
}) {
  appendPrompt();
  nextToken();
  if (isDone()) {
    onDoneBeforeDecode();
    return;
  }
  nextToken();
}
