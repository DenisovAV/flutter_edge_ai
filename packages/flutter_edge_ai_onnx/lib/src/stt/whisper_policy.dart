// Whisper's decode policy for an ORT-GenAI folder: the prompt, the
// suppression, the length cap and the 30 s window. Pure Dart (src-only), so
// the VM tests hold every rule. The same values as `flutter_edge_ai_speech`'s
// `SttModelProfile.whisper()`, which this package cannot import; a workspace
// test (`packages/flutter_edge_ai/example/test/onnx_whisper_policy_pin_test.dart`)
// keeps the two equal.

import 'dart:typed_data';

/// The token names of Whisper's decoder prompt, `{language}` standing for
/// the language code: start, language, task, no timestamps.
const whisperPromptTokens = [
  whisperStartToken,
  '<|{language}|>',
  '<|transcribe|>',
  '<|notimestamps|>',
];

/// The index of the language in [whisperPromptTokens].
const whisperLanguagePromptIndex = 1;

/// The token that ends a transcript; every id above it is suppressed at
/// every step.
const whisperEndToken = '<|endoftext|>';

/// The tokens suppressed at the first step besides those above
/// [whisperEndToken]: a leading space and an empty transcript.
const whisperFirstStepSuppressed = ['Ġ', whisperEndToken];

/// Tokens in all, the prompt included: ORT-GenAI's `max_length`.
const whisperMaxTokens = 128;

/// 16 kHz samples Whisper is given: the first 30 s of a clip.
const whisperWindowSamples = 480000;

/// The language a recognizer with none set transcribes into.
const whisperDefaultLanguage = 'en';

/// The prompt text for [language], which ORT-GenAI's multimodal processor
/// encodes with the folder's tokenizer.
String whisperPrompt(String language) => [
  for (final token in whisperPromptTokens)
    token.replaceAll('{language}', language),
].join();

/// Throws an [ArgumentError] when [language] cannot be a Whisper language
/// token: a bare lowercase ISO 639-1/3 code (`'en'`, `'yue'`), never a
/// locale (`'de-DE'`) or a name (`'german'`). A well-formed code the
/// checkpoint lacks is refused when its prompt is encoded
/// ([checkWhisperPromptIds]).
void checkWhisperLanguageShape(String language) {
  if (!RegExp(r'^[a-z]{2,3}$').hasMatch(language)) {
    throw ArgumentError.value(
      language,
      'language',
      "must be a bare lowercase Whisper language code like 'en' or 'de' "
          "(not a locale such as 'de-DE', not a name such as 'german')",
    );
  }
}

/// Throws an [ArgumentError] unless [language]'s prompt encoded to exactly
/// one id per prompt token ([count] ids): a code the tokenizer has no
/// `<|code|>` token for is split into several.
void checkWhisperPromptIds(String language, int count) {
  if (count != whisperPromptTokens.length) {
    throw ArgumentError.value(
      language,
      'language',
      "this checkpoint's tokenizer has no <|$language|> token (its prompt "
          'encodes to $count ids, not ${whisperPromptTokens.length})',
    );
  }
}

/// Whisper's start-of-transcript token.
const whisperStartToken = '<|startoftranscript|>';

/// The id of [whisperStartToken] in a multilingual Whisper tokenizer. An
/// English-only (`.en`) one has a smaller vocabulary: its start token is
/// 50257 and `<|en|>` is 50258, so the language prompt still encodes to four
/// ids there and only this id tells the two apart (OpenAI's
/// `is_multilingual`).
const whisperMultilingualStartId = 50258;

/// Refuses a checkpoint whose tokenizer gives [startId] to
/// [whisperStartToken] unless it is multilingual: an English-only model was
/// never trained on the language prompt. An [UnsupportedError], which no
/// backend fixes.
void checkWhisperMultilingual(int startId, String modelDir) {
  if (startId == whisperMultilingualStartId) return;
  throw UnsupportedError(
    'The Whisper folder $modelDir is English-only (its tokenizer gives '
    '$whisperStartToken the id $startId, not $whisperMultilingualStartId): '
    'it has no language prompt; export a multilingual checkpoint',
  );
}

/// The greedy next token from [logits] (the vocabulary's scores for the
/// next position): no id above [endId], and at the [first] step neither
/// [spaceId] nor [endId].
/// A NaN or +infinity among those ids, or -infinity on all of them, is a
/// [StateError].
int pickWhisperToken(
  Float32List logits, {
  required int endId,
  required int spaceId,
  required bool first,
}) {
  var best = -1;
  var bestScore = double.negativeInfinity;
  final last = endId < logits.length ? endId : logits.length - 1;
  for (var id = 0; id <= last; id++) {
    if (first && (id == spaceId || id == endId)) continue;
    final score = logits[id];
    // NaN never wins `>`: id 0 would be picked, and its text returned as a
    // transcript (fp16 overflow on a GPU gives this). Refused instead.
    if (score.isNaN || score == double.infinity) {
      throw StateError(
        'Whisper logits hold $score at id $id: the model produced no usable '
        'scores',
      );
    }
    if (best < 0 || score > bestScore) {
      best = id;
      bestScore = score;
    }
  }
  if (best < 0) {
    throw StateError('Whisper logits of ${logits.length} ids leave no token');
  }
  // Every candidate at -infinity would pick id 0 the same way.
  if (bestScore == double.negativeInfinity) {
    throw StateError(
      'Whisper logits are -infinity on every id it may pick: the model '
      'produced no usable scores',
    );
  }
  return best;
}

/// The first [whisperWindowSamples] samples of [pcm16kMono] (16-bit
/// little-endian), as the LiteRT recognizer trims: the runtime's mel
/// normalises over the whole clip, so a longer clip is cut before it is
/// handed over. Shorter clips are passed as they are; padding them in Dart
/// changed 6 of 40 transcripts against litetune's reference (measured
/// 2026-12-29), the processor pads on its own.
Uint8List whisperWindow(Uint8List pcm16kMono) {
  const bytes = whisperWindowSamples * 2;
  return pcm16kMono.length <= bytes
      ? pcm16kMono
      : Uint8List.sublistView(pcm16kMono, 0, bytes);
}

/// Whisper's greedy loop over a generator that holds the prompt: each step
/// reads the next position's [logits], picks a token ([pickWhisperToken])
/// and [append]s it, until [endId], [whisperMaxTokens] tokens in all with
/// the prompt ([promptLength]), the runtime's [isDone], or [maxSteps] picks.
/// The transcript's ids, without the end token, and whether the token cap
/// ended them ([capped]: the clip may say more than they do).
typedef WhisperDecoded = ({List<int> ids, bool capped});

/// [whisperGreedyDecode]'s result; see [WhisperDecoded].
WhisperDecoded whisperGreedyDecode({
  required Float32List Function() logits,
  required void Function(int token) append,
  required bool Function() isDone,
  required int endId,
  required int spaceId,
  int promptLength = 4,
  int? maxSteps,
}) {
  final picked = <int>[];
  var capped = false;
  while (true) {
    final next = pickWhisperToken(
      logits(),
      endId: endId,
      spaceId: spaceId,
      first: picked.isEmpty,
    );
    if (next == endId) break;
    picked.add(next);
    if (promptLength + picked.length >= whisperMaxTokens) {
      capped = true;
      break;
    }
    if (maxSteps != null && picked.length >= maxSteps) break;
    append(next);
    if (isDone()) break;
  }
  return (ids: picked, capped: capped);
}
