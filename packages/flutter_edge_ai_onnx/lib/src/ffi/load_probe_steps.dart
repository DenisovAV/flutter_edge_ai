// The steps of the probe every ONNX GenAI load on a GPU runs (src-only).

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

/// The fewest prompt tokens the load probe prefills. ONNX Runtime's WebGPU
/// provider compiles each shader at its first dispatch, and the prompt
/// length picks the shader: MatMulNBits takes a tiled kernel from 4 tokens,
/// and GroupQueryAttention its dense flash-attention prefill from 32 (ORT
/// 1.32.0 `flash_attention.cc`), where a 1-token prompt runs neither. A
/// first real turn is 30-40 tokens with a chat template, so the probe
/// reaches the shaders a turn compiles. 128 tokens and above select yet
/// another MatMulNBits kernel on Qualcomm, which this probe does not reach.
const loadProbeMinPromptTokens = 32;

const _probeSentence =
    'The quick brown fox jumps over the lazy dog beside the quiet river. ';

/// The probe's user message: [_probeSentence], repeated until the prompt the
/// model's chat template renders from it has at least
/// [loadProbeMinPromptTokens] tokens, as [promptTokens] counts them (the
/// template applied, then encoded). It never grows past [maxPromptTokens]
/// (the context window less one token, as a turn is checked): a turn there
/// cannot be longer either, so the longest message that fits is kept, and a
/// one-word `Hi` when not even one sentence fits. A window that cannot hold
/// even that is a [ProbeWindowTooSmall]: no turn would fit it. A tokenizer that stays
/// short after eight sentences is a [StateError]: a shorter probe would pass
/// a model whose first turn crashes.
String loadProbeMessage(
  int Function(String message) promptTokens, {
  int? maxPromptTokens,
}) {
  String? fits;
  var tokens = 0;
  for (var sentences = 1; sentences <= 8; sentences++) {
    final message = (_probeSentence * sentences).trimRight();
    tokens = promptTokens(message);
    if (maxPromptTokens != null && tokens > maxPromptTokens) {
      if (fits != null) return fits;
      final shortest = promptTokens('Hi');
      if (shortest > maxPromptTokens) {
        throw ProbeWindowTooSmall(
          'the context window cannot hold even a one-word turn: through '
          "this model's chat template it is $shortest tokens, and at most "
          '$maxPromptTokens fit beside the reply. Load it with a larger '
          'maxTokens.',
        );
      }
      return 'Hi';
    }
    if (tokens >= loadProbeMinPromptTokens) return message;
    fits = message;
  }
  throw StateError(
    'the load probe could not build a prompt of $loadProbeMinPromptTokens '
    'tokens: eight sentences made $tokens',
  );
}

/// The context window (the caller's `maxTokens`) holds no turn of this
/// model: the load is refused with an [ArgumentError].
final class ProbeWindowTooSmall implements Exception {
  ProbeWindowTooSmall(this.message);
  final String message;

  @override
  String toString() => message;
}
