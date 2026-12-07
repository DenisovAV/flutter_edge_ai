import 'package:flutter_edge_ai/engine.dart' show PreferredBackend;
import 'package:flutter_edge_ai_speech/src/litert/inflect_graph_plan.dart';
import 'package:flutter_edge_ai_speech/src/litert/inflect_tts_core.dart';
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
      expect(plan, isA<InflectCpuGraphs>());
      plan as InflectCpuGraphs;
      expect(plan.encoder, profile.textEncoderFile);
      expect(plan.decoder, profile.decoderFile);
    }
  });

  test('the GPU runs the fixed-length set', () {
    final plan = planInflectGraphs(profile, {
      ...firstPair,
      ...staticSet,
    }, gpu: true);
    expect(plan, isA<InflectGpuGraphs>());
    plan as InflectGpuGraphs;
    expect(plan.encoders.keys, [64, 128, 256, 512]);
    expect(plan.maxTokenIds, 512);
    expect(plan.decoder, profile.staticDecoderFile);
    expect(plan.decoderLength, same(profile.staticDecoderLength));
  });

  test('a GPU plan needs an encoder of a positive token count', () {
    for (final encoders in [
      <int, String>{},
      {0: 'e'},
      {64: 'e', -1: 'f'},
    ]) {
      expect(
        () => InflectGpuGraphs(
          encoders: encoders,
          decoder: 'd',
          decoderLength: profile.staticDecoderLength,
        ),
        throwsA(isA<ArgumentError>()),
        reason: '$encoders',
      );
    }
  });

  test('a GPU plan keeps its own copy of the encoders', () {
    final encoders = {64: 'a', 128: 'b'};
    final plan = InflectGpuGraphs(
      encoders: encoders,
      decoder: 'd',
      decoderLength: profile.staticDecoderLength,
    );
    encoders[512] = 'c';
    expect(plan.encoders.keys, [64, 128]);
    expect(plan.maxTokenIds, 128);
    expect(() => plan.encoders[256] = 'x', throwsUnsupportedError);
  });

  test(
    'the GPU refuses an install without the fixed-length set, naming it',
    () {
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
              contains('LiteRtSpeechModels.inflectNanoV2.bundle'),
              isNot(contains('again')),
            ),
          ),
        ),
      );
    },
  );

  test('one missing fixed-length file is enough to refuse', () {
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

  test('the refusal comes before any native call', () async {
    // Paths that do not exist: a load that opened LiteRT or a file first
    // would fail with another error.
    await expectLater(
      InflectTtsCore.load(
        profile: profile,
        artifactPaths: {for (final f in firstPair) f: '/nonexistent/$f'},
        backend: PreferredBackend.gpu,
      ),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test('the file names carry the lengths the profile feeds them', () {
    for (final MapEntry(:key, :value)
        in profile.staticTextEncoderFiles.entries) {
      expect(value, 'inflect_text_encoder_static_n${key}_fp16.tflite');
    }
    final d = profile.staticDecoderLength;
    expect(
      profile.staticDecoderFile,
      'inflect_decoder_static_c${d.chunk}x${d.context}_fp16.tflite',
    );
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
    test('refuses more tokens than the largest takes', () {
      expect(
        () => inflectEncoderLength(lengths, 513),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('512'),
          ),
        ),
      );
    });
  });

  group('inflectEncodeWithin', () {
    // Two ids per letter, as the blank-interspersed encoding roughly gives.
    List<int> encode(String text) => [
      for (final c in text.replaceAll(' ', '').split('')) ...[
        0,
        c.codeUnitAt(0),
      ],
    ];

    test('keeps a clause that fits whole', () {
      expect(inflectEncodeWithin('ab cd', encode, limit: 8), [encode('ab cd')]);
      expect(inflectEncodeWithin('ab cd', encode, limit: null), [
        encode('ab cd'),
      ]);
    });

    test('splits a longer clause at word boundaries, in order', () {
      final parts = inflectEncodeWithin('aa bb cc dd', encode, limit: 8);
      expect(parts, [encode('aa bb'), encode('cc dd')]);
      final finer = inflectEncodeWithin('aa bb cc dd', encode, limit: 4);
      expect(finer, [encode('aa'), encode('bb'), encode('cc'), encode('dd')]);
      for (final p in finer) {
        expect(p.length, lessThanOrEqualTo(4));
      }
    });

    test('refuses a single word longer than the limit, without its text', () {
      expect(
        () => inflectEncodeWithin('abcdef', encode, limit: 4),
        throwsA(
          isA<ArgumentError>()
              .having(
                (e) => e.message,
                'message',
                allOf(contains('PreferredBackend.cpu'), contains('12')),
              )
              .having((e) => e.invalidValue, 'invalidValue', 12)
              .having((e) => '$e', 'toString', isNot(contains('abcdef'))),
        ),
      );
    });
  });
}
