// classifySttDecoder over fake decode signatures (#949): no native call.
import 'dart:typed_data';

import 'package:flutter_edge_ai_speech/src/litert/stt_decoder_shape.dart';
import 'package:flutter_test/flutter_test.dart';

/// A fake stateful signature of [layers] layers, listed by argument number or
/// by name, with [change] applied to the shapes first.
({
  List<String> names,
  List<int> Function(int) input,
  List<List<int>> Function(int) outputs,
})
stateful({
  int layers = 2,
  bool byName = false,
  void Function(Map<String, List<int>> shapes)? change,
}) {
  final kv = [1, 6, 256, 64];
  final shapes = <String, List<int>>{
    'args_0': [1, 1500, 384],
    'args_1': [1, 1],
    'args_2': [1],
    for (var k = 3; k < 3 + 2 * layers; k++) 'args_$k': [...kv],
    'output_0': [1, 1, 51865],
    'output_1': [1],
    for (var j = 2; j < 2 + 2 * layers; j++) 'output_$j': [...kv],
  };
  change?.call(shapes);
  List<String> order(String prefix, int count) {
    final names = [for (var i = 0; i < count; i++) '$prefix$i'];
    return byName ? (names..sort()) : names;
  }

  final names = order('args_', 3 + 2 * layers);
  return (
    names: names,
    input: (i) => shapes[names[i]]!,
    outputs: (count) => [for (final o in order('output_', count)) shapes[o]!],
  );
}

SttDecoderShape classify(
  ({
    List<String> names,
    List<int> Function(int) input,
    List<List<int>> Function(int) outputs,
  })
  sig,
) => classifySttDecoder(
  path: 'model.tflite',
  inputNames: sig.names,
  inputShape: sig.input,
  outputShapes: sig.outputs,
);

Matcher refusedFor(String why) => throwsA(
  isA<StateError>().having(
    (e) => e.message,
    'message',
    allOf(contains('model.tflite'), contains(why)),
  ),
);

void main() {
  test('three inputs are the stateless shape, read no further', () {
    var read = 0;
    final shape = classifySttDecoder(
      path: 'model.tflite',
      inputNames: const ['args_0', 'args_1', 'args_2'],
      inputShape: (_) => throw StateError('read ${++read}'),
      outputShapes: (_) => throw StateError('read ${++read}'),
    );
    expect(shape, isA<SttStatelessDecoder>());
    expect(read, 0);
  });

  test('a stateful signature listed by argument number', () {
    final d = classify(stateful(layers: 6)) as SttStatefulDecoder;
    expect((d.inputCount, d.outputCount), (15, 14));
    expect((d.hiddenInput, d.tokenInput, d.stepInput), (0, 1, 2));
    expect(d.kvInputs, [for (var k = 3; k < 15; k++) k]);
    expect((d.logitsOutput, d.stepOutput), (0, 1));
    expect(d.kvOutputs, [for (var j = 2; j < 14; j++) j]);
    expect((d.vocabSize, d.cacheLength), (51865, 256));
    expect(d.kvShapes, everyElement([1, 6, 256, 64]));
  });

  test('a stateful signature listed by name is refused', () {
    // Output names cannot be read, so the outputs' order is taken from the
    // inputs'; by name, a 10th output would sort before the 2nd unseen.
    expect(
      () => classify(stateful(layers: 6, byName: true)),
      refusedFor('not listed in argument order'),
    );
  });

  test('an input count no stateful decode has is refused', () {
    final sig = stateful();
    expect(
      () => classifySttDecoder(
        path: 'model.tflite',
        inputNames: [...sig.names, 'args_7'],
        inputShape: sig.input,
        outputShapes: sig.outputs,
      ),
      refusedFor('not 8 inputs'),
    );
    expect(
      () => classifySttDecoder(
        path: 'model.tflite',
        inputNames: const ['args_0', 'args_1', 'args_2', 'args_3'],
        inputShape: sig.input,
        outputShapes: sig.outputs,
      ),
      refusedFor('not 4 inputs'),
    );
  });

  test('inputs named otherwise are refused, naming them', () {
    final sig = stateful();
    expect(
      () => classifySttDecoder(
        path: 'model.tflite',
        inputNames: [...sig.names.take(6), 'cache_k'],
        inputShape: sig.input,
        outputShapes: sig.outputs,
      ),
      refusedFor('not named args_0 to args_6'),
    );
  });

  test('inputs in neither order are refused', () {
    final sig = stateful();
    final shuffled = [...sig.names]..swap(3, 4);
    expect(
      () => classifySttDecoder(
        path: 'model.tflite',
        inputNames: shuffled,
        inputShape: sig.input,
        outputShapes: sig.outputs,
      ),
      refusedFor('not listed in argument order'),
    );
  });

  final wrongShapes = <String, (void Function(Map<String, List<int>>), String)>{
    'hidden': ((s) => s['args_0'] = [1, 1500], 'args_0 is [1, 1500]'),
    'token': ((s) => s['args_1'] = [1, 128], 'args_1 is [1, 128]'),
    'step': ((s) => s['args_2'] = [1, 1], 'args_2 is [1, 1]'),
    'kv rank': ((s) => s['args_4'] = [1, 6, 256], 'args_4 is [1, 6, 256]'),
    'cache length': (
      (s) => s['args_6'] = [1, 6, 128, 64],
      'do not share one cache length',
    ),
    'logits': ((s) => s['output_0'] = [1, 128, 51865], 'output_0 is'),
    'next step': ((s) => s['output_1'] = [1, 1], 'output_1 is [1, 1]'),
    'kv out': (
      (s) => s['output_3'] = [1, 6, 256, 32],
      "output_3 is [1, 6, 256, 32], not args_4's",
    ),
  };
  for (final MapEntry(key: name, value: (change, why)) in wrongShapes.entries) {
    test('a wrong $name shape is refused', () {
      expect(() => classify(stateful(change: change)), refusedFor(why));
    });
  }

  test('an input shape that cannot be read is refused naming the file', () {
    final sig = stateful();
    expect(
      () => classifySttDecoder(
        path: 'model.tflite',
        inputNames: sig.names,
        inputShape: (i) => i == 4 ? throw StateError('status 2') : sig.input(i),
        outputShapes: sig.outputs,
      ),
      refusedFor("args_4's shape could not be read: Bad state: status 2"),
    );
  });

  test('a dynamic KV dimension is refused', () {
    expect(
      () => classify(stateful(change: (s) => s['args_3'] = [1, -1, 256, 64])),
      refusedFor('args_3 is [1, -1, 256, 64]'),
    );
  });

  test('the decoder keeps the encoder shape and fixed KV shapes', () {
    final d = classify(stateful()) as SttStatefulDecoder;
    expect(d.hiddenShape, [1, 1500, 384]);
    expect(() => d.kvShapes[0][1] = 7, throwsUnsupportedError);
    expect(() => d.kvShapes.add(const [1]), throwsUnsupportedError);
    expect(d.toString(), 'stateful (4 KV tensors, cache 256)');
  });

  group('kvSlotKept', () {
    const shape = [1, 2, 4, 3];
    Float32List cache() =>
        Float32List.fromList([for (var i = 0; i < 24; i++) i.toDouble()]);
    test('holds when only another slot changed', () {
      final out = cache()..[1 * 3] = 99; // head 0, slot 1
      expect(kvSlotKept(cache(), out, shape, 0), isTrue);
    });
    test('fails when slot 0 of any head changed', () {
      final out = cache()..[(1 * 4 + 0) * 3 + 2] = 99; // head 1, slot 0
      expect(kvSlotKept(cache(), out, shape, 0), isFalse);
    });
  });

  test('outputs that cannot be read are refused with the cause', () {
    final sig = stateful();
    expect(
      () => classifySttDecoder(
        path: 'model.tflite',
        inputNames: sig.names,
        inputShape: sig.input,
        outputShapes: (_) => throw StateError('status 1'),
      ),
      refusedFor('its 6 outputs (logits, step, KV) could not be read'),
    );
  });
}

extension on List<String> {
  void swap(int a, int b) {
    final t = this[a];
    this[a] = this[b];
    this[b] = t;
  }
}
