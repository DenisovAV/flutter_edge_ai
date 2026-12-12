import 'dart:math' as math;
import 'dart:typed_data';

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
              contains(
                'Install the bundle again with installTts().fromCatalog',
              ),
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

  group('checkInflectEncoderOutput', () {
    void check(List<double> logw, List<double> logs, [List<double>? mP]) =>
        checkInflectEncoderOutput(
          Float32List.fromList(logw),
          Float32List.fromList(logs),
          Float32List.fromList(mP ?? [0]),
          graph: 'enc.tflite',
          backend: 'gpu',
          maxFramesPerPhoneme: 1024,
          maxTotalFrames: 8192,
        );

    Matcher refusal(String what) => throwsA(
      isA<StateError>().having(
        (e) => e.message,
        'message',
        allOf(
          contains('enc.tflite'),
          contains('gpu'),
          contains('PreferredBackend.cpu'),
          contains(what),
        ),
      ),
    );

    test('passes durations, scales and means a real clause has', () {
      check([0, 1.5, 2.3, -3, -20], [-1, 0.5, -0.2], [-3, 0, 4]);
    });

    test('passes the bounds themselves', () {
      // Just under 1024 frames, a scale just under 1e36 (ln = 82.89) and a
      // mean just under 1e37 pass.
      check([math.log(1024) - 1e-4], [82.8], [9.9e36]);
      // 8 x 1024 = 8192 frames.
      check(List.filled(8, math.log(1023.9)), [0]);
    });

    test('refuses a duration the CPU path would clamp', () {
      // exp(7) = 1097 frames > 1024.
      expect(() => check([1, 7], [0]), refusal('log-duration 7.0 at 1'));
      expect(() => check([double.nan], [0]), refusal('log-duration NaN'));
    });

    test('refuses a phoneme whose duration underflows to no frame', () {
      expect(
        () => check([1, -800], [0]),
        refusal('log-duration -800.0 at 1 (no frame)'),
      );
    });

    test('refuses durations whose sum the CPU path would cut', () {
      // 9 x ceil(exp(6.9)) = 9 x 993 frames > 8192.
      expect(
        () => check(List.filled(9, 6.9), [0]),
        refusal('durations of more than 8192 frames'),
      );
    });

    test('refuses a log-scale or mean that would overflow z_p in float32', () {
      // exp(84) = 3.0e36 > 1e36; exp(80) = 5.5e34 passed above.
      expect(() => check([1], [0, 84]), refusal('log-scale 84.0 at 1'));
      expect(() => check([1], [double.infinity]), refusal('log-scale'));
      // -2^125 = -4.25e37, exact in float32.
      expect(
        () => check([1], [0], [0, -math.pow(2.0, 125).toDouble()]),
        refusal('mean -4.253529586511731e+37 at 1'),
      );
    });
  });
}
