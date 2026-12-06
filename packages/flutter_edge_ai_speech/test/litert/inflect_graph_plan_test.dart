import 'package:flutter_edge_ai_speech/src/litert/inflect_graph_plan.dart';
import 'package:flutter_edge_ai_speech/src/model/tts_model_profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const profile = InflectProfile();
  final firstPair = {profile.textEncoderFile, profile.decoderFile};
  final staticSet = {
    ...profile.staticTextEncoderFiles.values,
    profile.staticDecoderFile,
  };

  test('the CPU runs the pair that takes any length', () {
    for (final staged in [
      firstPair,
      {...firstPair, ...staticSet},
    ]) {
      final plan = planInflectGraphs(profile, staged, gpu: false);
      expect(plan.gpu, isFalse);
      expect(plan.dynamicEncoder, profile.textEncoderFile);
      expect(plan.staticEncoders, isEmpty);
      expect(plan.decoder, profile.decoderFile);
      expect(plan.decoderLength, isNull);
    }
  });

  test('the GPU runs the static set', () {
    final plan = planInflectGraphs(profile, {
      ...firstPair,
      ...staticSet,
    }, gpu: true);
    expect(plan.gpu, isTrue);
    expect(plan.dynamicEncoder, isNull);
    expect(plan.staticEncoders.keys, [64, 128, 256, 512]);
    expect(plan.decoder, profile.staticDecoderFile);
    expect(plan.decoderLength, same(profile.staticDecoderLength));
  });

  test('the GPU refuses an install without the static set, naming it', () {
    expect(
      () => planInflectGraphs(profile, firstPair, gpu: true),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('inflect_text_encoder_static_n64_fp16.tflite'),
            contains('inflect_decoder_static_c256x32_fp16.tflite'),
            contains('PreferredBackend.cpu'),
            contains('#923'),
          ),
        ),
      ),
    );
  });

  test('one missing static file is enough to refuse', () {
    final staged = {...firstPair, ...staticSet}
      ..remove('inflect_text_encoder_static_n256_fp16.tflite');
    expect(
      () => planInflectGraphs(profile, staged, gpu: true),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('inflect_text_encoder_static_n256_fp16.tflite'),
            isNot(contains('n64')),
          ),
        ),
      ),
    );
  });

  test('the decoder runs 256 frames with 32 frames of context each side', () {
    final d = profile.staticDecoderLength;
    expect(
      [d.length, d.context, d.chunk, d.outputPerStep],
      [320, 32, 256, 256],
    );
  });

  group('inflectEncoderLength', () {
    const lengths = [256, 64, 512, 128];
    test('picks the smallest length that holds the tokens', () {
      expect(inflectEncoderLength(lengths, 1), 64);
      expect(inflectEncoderLength(lengths, 64), 64);
      expect(inflectEncoderLength(lengths, 65), 128);
      expect(inflectEncoderLength(lengths, 512), 512);
    });
    test('refuses a clause longer than the largest', () {
      expect(
        () => inflectEncoderLength(lengths, 513),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('513'),
              contains('512'),
              contains('PreferredBackend.cpu'),
            ),
          ),
        ),
      );
    });
  });
}
