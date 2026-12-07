// Pure-Dart coverage of litert_graph.dart's [GraphInput] tagged-union type
// contract: no native FFI call is made anywhere in this file (no
// LiteRtBindings.open(), no loadLiteRtGraph/runLiteRtGraph/
// createF32TensorBuffer/createI32TensorBuffer call) — mirrors
// tts_core_test.dart's "no native in unit tests" constraint. This pins the
// public shape both Matcha (all-F32) and the upcoming Qwen3 talker/codec
// graphs (mixed F32/I32) depend on: each variant carries its own typed
// payload but exposes a common `shape` via the sealed base class.

import 'dart:typed_data';

import 'package:flutter_edge_ai_speech/src/litert/litert_graph.dart'
    show F32Input, GraphInput, I32Input, checkFiniteFramesOf, checkFiniteOutput;
import 'package:litertlm_dart/litert_bindings.dart'
    show kLiteRtHwAcceleratorCpu, kLiteRtHwAcceleratorGpu;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('GraphInput', () {
    test('F32Input exposes its shape through the GraphInput base type', () {
      final data = Float32List.fromList([1.0, 2.0, 3.0]);
      final GraphInput input = F32Input([1, 3], data);
      expect(input.shape, [1, 3]);
      expect(input, isA<F32Input>());
      expect((input as F32Input).data, same(data));
    });

    test('I32Input exposes its shape through the GraphInput base type', () {
      final data = Int32List.fromList([5, 6]);
      final GraphInput input = I32Input([1, 2], data);
      expect(input.shape, [1, 2]);
      expect(input, isA<I32Input>());
      expect((input as I32Input).data, same(data));
    });

    test('a mixed-dtype input list keeps each element\'s own payload type', () {
      // This is exactly the shape the Qwen3 talker `decode` signature needs:
      // 58 F32 inputs + 1 I32 input (`input_pos`), in one ordered list.
      final inputs = <GraphInput>[
        F32Input([1, 4], Float32List.fromList([0.0, 1.0, 2.0, 3.0])),
        I32Input([1, 1], Int32List.fromList([7])),
      ];
      expect(inputs[0], isA<F32Input>());
      expect(inputs[1], isA<I32Input>());
      expect(inputs.map((i) => i.shape), [
        [1, 4],
        [1, 1],
      ]);
    });
  });

  group('checkFiniteOutput', () {
    test('passes finite values', () {
      checkFiniteOutput(
        Float32List.fromList([0, -1.5, 3e38]),
        graph: 'decoder.tflite',
        accelerator: kLiteRtHwAcceleratorGpu,
      );
    });

    test('names the graph and the GPU, and points to the CPU', () {
      for (final bad in [
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expect(
          () => checkFiniteOutput(
            Float32List.fromList([1, bad]),
            graph: 'matcha_decoder_fp16.tflite',
            accelerator: kLiteRtHwAcceleratorGpu,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('matcha_decoder_fp16.tflite'),
                contains('gpu'),
                contains('PreferredBackend.cpu'),
              ),
            ),
          ),
        );
      }
    });

    test('on the CPU it names the CPU without pointing to it', () {
      expect(
        () => checkFiniteOutput(
          Float32List.fromList([double.nan]),
          graph: 'g',
          accelerator: kLiteRtHwAcceleratorCpu,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('cpu'), isNot(contains('PreferredBackend.cpu'))),
          ),
        ),
      );
    });

    test('checks only the first count values', () {
      checkFiniteOutput(
        Float32List.fromList([1, double.nan]),
        graph: 'g',
        accelerator: kLiteRtHwAcceleratorGpu,
        count: 1,
      );
    });
  });

  group('checkFiniteFramesOf', () {
    // Two rows of stride 4, three real frames each: the last column is
    // padding.
    Float32List rows(double pad, {double? at, int index = 0}) {
      final v = Float32List.fromList([1, 2, 3, pad, 4, 5, 6, pad]);
      if (at != null) v[index] = at;
      return v;
    }

    void check(Float32List v) => checkFiniteFramesOf(
      v,
      graph: 'g.tflite',
      accelerator: kLiteRtHwAcceleratorGpu,
      rows: 2,
      stride: 4,
      frames: 3,
    );

    test('refuses frames that do not fit the layout', () {
      for (final (frames, stride) in [(5, 4), (-1, 4), (3, 5)]) {
        expect(
          () => checkFiniteFramesOf(
            rows(0),
            graph: 'g',
            accelerator: kLiteRtHwAcceleratorGpu,
            rows: 2,
            stride: stride,
            frames: frames,
          ),
          throwsArgumentError,
          reason: '$frames/$stride',
        );
      }
    });

    test('ignores the columns past the real frames', () {
      check(rows(double.nan));
      check(rows(double.infinity));
    });

    test('names the row and the frame of a non-finite value', () {
      expect(
        () => check(rows(0, at: double.nan, index: 6)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('g.tflite'),
              contains('row 1, frame 2'),
              contains('PreferredBackend.cpu'),
            ),
          ),
        ),
      );
      expect(
        () => check(rows(0, at: double.negativeInfinity, index: 0)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('row 0, frame 0'),
          ),
        ),
      );
    });
  });
}
