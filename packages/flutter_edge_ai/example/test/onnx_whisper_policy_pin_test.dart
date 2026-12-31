// flutter_edge_ai_onnx decodes Whisper with its own copy of the policy
// flutter_edge_ai_speech runs over LiteRT (the prompt, the end token, the
// suppression, the 128-token cap, the 30 s window, the language check):
// neither package depends on the other. The example depends on both, so this
// test holds the two copies equal. A change to one fails here until the
// other follows.
// ignore: implementation_imports — the ONNX backend's copy of the Whisper decoding
import 'package:flutter_edge_ai_onnx/src/runtime/whisper_policy.dart';
// ignore: implementation_imports — speech's Whisper profile, the copy it is held to
import 'package:flutter_edge_ai_speech/src/model/stt_model_profile.dart';
// ignore: implementation_imports — the profile's token references, to compare them
import 'package:flutter_edge_ai_speech/src/tokenizer/stt_special_tokens.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const profile = SttModelProfile.whisper();

  test('the same prompt, language slot included', () {
    expect(profile.languagePromptIndex, whisperLanguagePromptIndex);
    expect(profile.decoderPromptTokens, [
      for (final token in whisperPromptTokens)
        SttTokenRef.name(
          token.replaceFirst('{language}', whisperDefaultLanguage),
        ),
    ]);
  });

  test('the same end, suppression, cap and window', () {
    expect(profile.eosToken, const SttTokenRef.name(whisperEndToken));
    expect(
      profile.suppressTokens?.suppressAbove,
      const SttTokenRef.name(whisperEndToken),
    );
    expect(profile.suppressTokens?.suppressAtStepZero, [
      for (final token in whisperFirstStepSuppressed) SttTokenRef.name(token),
    ]);
    expect(profile.maxDecodeTokens, whisperMaxTokens);
    expect(profile.windowSamples, whisperWindowSamples);
  });

  test('the same language codes accepted and refused', () {
    bool speech(String code) {
      try {
        assertWhisperLanguage(code);
        return true;
      } on ArgumentError {
        return false;
      }
    }

    bool onnx(String code) {
      try {
        checkWhisperLanguageShape(code);
        return true;
      } on ArgumentError {
        return false;
      }
    }

    for (final code in [
      'en', 'de', 'sw', 'yue', 'haw', //
      '', 'e', 'abcd', 'de-DE', 'DE', 'En', 'german', 'zh_CN', ' en', 'en ',
    ]) {
      expect(onnx(code), speech(code), reason: '"$code"');
    }
  });
}
