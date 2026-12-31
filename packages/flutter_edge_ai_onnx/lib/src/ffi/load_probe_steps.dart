// The steps of the probe every ONNX GenAI load on a GPU runs (src-only).
import 'dart:convert' show base64Decode;
import 'dart:math' show pi, sin;
import 'dart:typed_data';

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

/// The image the load probe of a model that takes images runs its vision
/// encoder on: a 32x32 PNG of one colour.
final Uint8List loadProbeImage = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR42mM4UWFDU8QwasGoBaMWj'
  'FowasGoBaMWjFowasGoBaMWDBULAFhN8EwEYLp/AAAAAElFTkSuQmCC',
);

/// The clip the load probe of a model that takes audio runs its audio
/// encoder on: one second of a 440 Hz tone, 16 kHz mono PCM16 WAV.
Uint8List loadProbeClip() {
  const rate = 16000;
  final pcm = ByteData(rate * 2);
  for (var i = 0; i < rate; i++) {
    pcm.setInt16(
      i * 2,
      (sin(2 * pi * 440 * i / rate) * 8000).round(),
      Endian.little,
    );
  }
  return pcm16MonoWav(pcm.buffer.asUint8List());
}

/// [pcm] (16-bit little-endian mono samples, an odd trailing byte left out)
/// in a WAV file of the canonical 44-byte header at [sampleRate], the form
/// ORT-GenAI's `OgaLoadAudiosFromBuffers` decodes.
Uint8List pcm16MonoWav(Uint8List pcm, {int sampleRate = 16000}) {
  final data = pcm.length & ~1;
  final wav = ByteData(44 + data);
  void tag(int at, String text) {
    for (var i = 0; i < text.length; i++) {
      wav.setUint8(at + i, text.codeUnitAt(i));
    }
  }

  const le = Endian.little;
  tag(0, 'RIFF');
  wav.setUint32(4, 36 + data, le);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  wav
    ..setUint32(16, 16, le)
    ..setUint16(20, 1, le) // PCM
    ..setUint16(22, 1, le) // mono
    ..setUint32(24, sampleRate, le)
    ..setUint32(28, sampleRate * 2, le) // byte rate
    ..setUint16(32, 2, le) // block align
    ..setUint16(34, 16, le); // bits per sample
  tag(36, 'data');
  wav.setUint32(40, data, le);
  final bytes = wav.buffer.asUint8List();
  bytes.setRange(44, 44 + data, pcm);
  return bytes;
}
