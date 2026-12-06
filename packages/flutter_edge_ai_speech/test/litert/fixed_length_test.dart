import 'dart:typed_data';

import 'package:flutter_edge_ai_speech/src/litert/fixed_length.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FixedLength.pad', () {
    test('pads rows of a width with the pad value', () {
      const g = FixedLength(4, padValue: -1);
      final out = g.pad(Float32List.fromList([1, 2, 3, 4]), width: 2);
      expect(out, [1, 2, 3, 4, -1, -1, -1, -1]);
    });
    test('returns the data itself at the length', () {
      const g = FixedLength(2);
      final data = Float32List.fromList([1, 2]);
      expect(g.pad(data), same(data));
    });
    test('refuses a longer sequence unless trimming', () {
      const g = FixedLength(2);
      final data = Float32List.fromList([1, 2, 3]);
      expect(() => g.pad(data), throwsA(isA<ArgumentError>()));
      expect(g.pad(data, trim: true), [1, 2]);
    });
    test('refuses data that is not whole rows', () {
      const g = FixedLength(4);
      expect(
        () => g.pad(Float32List.fromList([1, 2, 3]), width: 2),
        throwsA(isA<ArgumentError>()),
      );
    });
    test('pads ints', () {
      const g = FixedLength(5);
      expect(g.padInts([7, 8, 9]), [7, 8, 9, 0, 0]);
      expect(const FixedLength(5, padValue: 3).padInts([7, 8]), [
        7,
        8,
        3,
        3,
        3,
      ]);
      expect(
        () => const FixedLength(5, padValue: 0.5).padInts([7]),
        throwsA(isA<StateError>()),
      );
      expect(() => g.padInts(List.filled(6, 1)), throwsA(isA<ArgumentError>()));
    });
  });

  group('FixedLength.mask', () {
    test('is one for the valid steps, zero after', () {
      expect(const FixedLength(5).mask(3), [1, 1, 1, 0, 0]);
    });
    test('refuses a length outside 0..length', () {
      expect(() => const FixedLength(2).mask(3), throwsA(isA<ArgumentError>()));
      expect(
        () => const FixedLength(2).mask(-1),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('FixedLength.runChunked', () {
    // A fake graph: each step's output is `outputPerStep` copies of
    // (first value of the step * mask), so the stitched result shows which
    // input step every output came from and whether its mask was set.
    Float32List fakeGraph(
      Float32List chunk,
      Float32List mask,
      int width,
      int perStep,
    ) {
      final steps = mask.length;
      final out = Float32List(steps * perStep);
      for (var s = 0; s < steps; s++) {
        for (var k = 0; k < perStep; k++) {
          out[s * perStep + k] = chunk[s * width] * mask[s];
        }
      }
      return out;
    }

    test('keeps each chunk centre and drops the context', () {
      const g = FixedLength(6, context: 1, outputPerStep: 2);
      final steps = 9; // 4 + 4 + 1: the last chunk is partial
      final data = Float32List(steps * 3);
      for (var s = 0; s < steps; s++) {
        data[s * 3] = s + 1.0;
      }
      final calls = <Float32List>[];
      final out = g.runChunked(
        data,
        width: 3,
        run: (chunk, mask) {
          expect(chunk.length, 6 * 3);
          expect(mask.length, 6);
          calls.add(mask);
          return fakeGraph(chunk, mask, 3, 2);
        },
      );
      expect(calls, hasLength(3));
      expect(out.length, steps * 2);
      for (var s = 0; s < steps; s++) {
        expect(out[s * 2], s + 1.0, reason: 'step $s');
        expect(out[s * 2 + 1], s + 1.0, reason: 'step $s');
      }
      // The first chunk has no left neighbour: its context step is masked.
      expect(calls.first, [0, 1, 1, 1, 1, 1]);
      // The last chunk holds one real step and its left context.
      expect(calls.last, [1, 1, 0, 0, 0, 0]);
    });

    test('gives a chunk its real neighbours as context', () {
      const g = FixedLength(4, context: 1);
      final data = Float32List.fromList([1, 2, 3, 4]);
      final seen = <List<double>>[];
      g.runChunked(
        data,
        width: 1,
        run: (chunk, mask) {
          seen.add(chunk.toList());
          return fakeGraph(chunk, mask, 1, 1);
        },
      );
      expect(seen, [
        [0, 1, 2, 3],
        [2, 3, 4, 0],
      ]);
    });

    test('refuses a graph output of the wrong size', () {
      const g = FixedLength(4, context: 1, outputPerStep: 2);
      expect(
        () => g.runChunked(
          Float32List(4),
          width: 1,
          run: (c, m) => Float32List(3),
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('runs nothing for an empty sequence', () {
      const g = FixedLength(4, context: 1);
      var calls = 0;
      final out = g.runChunked(
        Float32List(0),
        width: 1,
        run: (c, m) {
          calls++;
          return Float32List(4);
        },
      );
      expect(out, isEmpty);
      expect(calls, 0);
    });

    test('refuses a length, context or output it cannot run', () {
      // An AssertionError where asserts run (tests, debug), a StateError
      // from every method where they do not.
      // Not const: a const invalid FixedLength is a compile error.
      for (final make in <FixedLength Function()>[
        () => FixedLength(4, context: 2),
        () => FixedLength(4, context: -1),
        () => FixedLength(0),
        () => FixedLength(4, outputPerStep: 0),
      ]) {
        expect(() => make().chunk, throwsA(isA<Error>()));
      }
    });

    test('fills steps outside the sequence with the pad value', () {
      const g = FixedLength(4, context: 1, padValue: -1);
      final seen = <List<double>>[];
      g.runChunked(
        Float32List.fromList([1, 2]),
        width: 1,
        run: (chunk, mask) {
          seen.add(chunk.toList());
          return Float32List(4);
        },
      );
      expect(seen, [
        [-1, 1, 2, -1],
      ]);
    });

    test('copies every value of a row', () {
      const g = FixedLength(3, context: 1, outputPerStep: 2);
      final data = Float32List.fromList([1, 2, 3, 4, 5, 6]); // 3 rows of 2
      final seen = <List<double>>[];
      final out = g.runChunked(
        data,
        width: 2,
        run: (chunk, mask) {
          seen.add(chunk.toList());
          return Float32List.fromList(chunk); // a step's output: its two values
        },
      );
      expect(seen, [
        [0, 0, 1, 2, 3, 4],
        [1, 2, 3, 4, 5, 6],
        [3, 4, 5, 6, 0, 0],
      ]);
      expect(out, [1, 2, 3, 4, 5, 6]);
    });
  });
}
