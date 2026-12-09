// The LoRA adapter bookkeeping of the FFI engine
// (`lib/src/ffi/gen_ai_adapters.dart`) over scripted adapter calls: an
// adapter is loaded once per path and model, checked once, held by the
// sessions bound to it, and unloaded when the last of them lets go; and the
// ORT-GenAI failures behind a wrong base are told apart.
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_adapters.dart';
import 'package:flutter_test/flutter_test.dart';

/// Adapter calls as a log; a load or a check can be made to fail.
final class _Ops implements AdapterOps {
  final List<String> calls = [];
  final Set<String> loaded = {};
  String? refuseLoad;
  String? refuseCheck;

  @override
  void load(String path, String name) {
    calls.add('load:$path:$name');
    if (loadError case final e?) throw e;
    if (refuseLoad case final message?) {
      throw GenAiAdapterRefusedException(message);
    }
    loaded.add(name);
  }

  String? failUnload;

  /// Thrown as is by [load] / [check], as the FFI ops throw ORT-GenAI's own
  /// error.
  Object? loadError;
  Object? checkError;

  @override
  void check(String name, String path) {
    calls.add('check:$name');
    if (checkError case final e?) throw e;
    if (refuseCheck case final message?) {
      throw GenAiAdapterRefusedException(message);
    }
  }

  @override
  void unload(String name) {
    calls.add('unload:$name');
    if (failUnload case final message?) throw StateError(message);
    if (!loaded.remove(name)) throw StateError('$name is not loaded');
  }
}

/// Ops whose check fails as an engine failure would (no generator).
final class _ThrowingCheckOps implements AdapterOps {
  final List<String> calls = [];

  @override
  void load(String path, String name) => calls.add('load');

  @override
  void check(String name, String path) {
    calls.add('check');
    throw StateError('OgaCreateGenerator failed: out of memory');
  }

  @override
  void unload(String name) => calls.add('unload');
}

void main() {
  group('SessionAdapters', () {
    test('loads and checks a path once, for every session bound to it', () {
      final ops = _Ops();
      final adapters = SessionAdapters(ops);
      adapters.acquire(1, '/a.onnx_adapter');
      adapters.acquire(2, '/a.onnx_adapter');
      adapters.acquire(null, '/a.onnx_adapter');
      expect(ops.calls, ['load:/a.onnx_adapter:adapter0', 'check:adapter0']);
      expect(adapters.nameFor(1), 'adapter0');
      expect(adapters.nameFor(2), 'adapter0');
      expect(adapters.nameFor(null), 'adapter0');
      expect(adapters.nameFor(3), isNull);
    });

    test('two paths are two adapters', () {
      final ops = _Ops();
      final adapters = SessionAdapters(ops);
      adapters.acquire(1, '/a.onnx_adapter');
      adapters.acquire(2, '/b.onnx_adapter');
      expect(adapters.nameFor(1), isNot(adapters.nameFor(2)));
      expect(ops.loaded, hasLength(2));
    });

    test('unloads only when the last session bound to it lets go', () {
      final ops = _Ops();
      final adapters = SessionAdapters(ops);
      adapters.acquire(1, '/a.onnx_adapter');
      adapters.acquire(2, '/a.onnx_adapter');
      adapters.release(1);
      expect(ops.calls, isNot(contains('unload:adapter0')));
      expect(adapters.nameFor(2), 'adapter0');
      adapters.release(2);
      expect(ops.calls.last, 'unload:adapter0');
      expect(ops.loaded, isEmpty);
    });

    test(
      'a path loaded again after its unload is loaded and checked again',
      () {
        final ops = _Ops();
        final adapters = SessionAdapters(ops);
        adapters.acquire(1, '/a.onnx_adapter');
        adapters.release(1);
        adapters.acquire(2, '/a.onnx_adapter');
        expect(ops.calls.where((c) => c.startsWith('load:')), hasLength(2));
        expect(adapters.nameFor(2), isNotNull);
      },
    );

    test('releasing a session without an adapter does nothing', () {
      final ops = _Ops();
      SessionAdapters(ops)
        ..release(1)
        ..release(null);
      expect(ops.calls, isEmpty);
    });

    test('a session keeps one adapter for its lifetime', () {
      final adapters = SessionAdapters(_Ops());
      adapters.acquire(1, '/a.onnx_adapter');
      expect(() => adapters.acquire(1, '/b.onnx_adapter'), throwsStateError);
      expect(() => adapters.acquire(1, '/a.onnx_adapter'), throwsStateError);
      expect(adapters.nameFor(1), 'adapter0');
    });

    test('a refused load binds nothing and holds nothing', () {
      final ops = _Ops()..refuseLoad = 'buffer does not appear to be';
      final adapters = SessionAdapters(ops);
      expect(
        () => adapters.acquire(1, '/bad.onnx_adapter'),
        throwsA(isA<GenAiAdapterRefusedException>()),
      );
      expect(adapters.nameFor(1), isNull);
      ops.refuseLoad = null;
      adapters.acquire(1, '/bad.onnx_adapter');
      expect(adapters.nameFor(1), isNotNull);
    });

    test('a refused check unloads the adapter and binds nothing', () {
      final ops = _Ops()..refuseCheck = 'no LoRA inputs';
      final adapters = SessionAdapters(ops);
      expect(
        () => adapters.acquire(1, '/a.onnx_adapter'),
        throwsA(isA<GenAiAdapterRefusedException>()),
      );
      expect(ops.calls, [
        'load:/a.onnx_adapter:adapter0',
        'check:adapter0',
        'unload:adapter0',
      ]);
      expect(ops.loaded, isEmpty);
      expect(adapters.nameFor(1), isNull);
    });
    test('a failed unload unbinds the session, and the next session of the '
        'path takes the adapter still loaded instead of a second copy', () {
      final ops = _Ops();
      final adapters = SessionAdapters(ops);
      adapters.acquire(1, '/a.onnx_adapter');
      ops.failUnload = 'Adapter still in use';
      expect(() => adapters.release(1), throwsStateError);
      expect(adapters.nameFor(1), isNull);
      ops.failUnload = null;
      adapters.acquire(2, '/a.onnx_adapter');
      expect(adapters.nameFor(2), 'adapter0');
      expect(ops.calls.where((c) => c.startsWith('load:')), hasLength(1));
      adapters.release(2);
      expect(ops.loaded, isEmpty);
    });

    test('a refused adapter whose unload failed is checked again from what '
        'is still loaded, not loaded a second time', () {
      final ops = _Ops()
        ..refuseCheck = 'Invalid input name: x.lora_B'
        ..failUnload = 'Adapter still in use';
      final adapters = SessionAdapters(ops);
      expect(
        () => adapters.acquire(1, '/a.onnx_adapter'),
        throwsA(isA<GenAiAdapterRefusedException>()),
      );
      expect(
        () => adapters.acquire(2, '/a.onnx_adapter'),
        throwsA(isA<GenAiAdapterRefusedException>()),
      );
      expect(ops.calls.where((c) => c.startsWith('load:')), hasLength(1));
      expect(ops.calls.where((c) => c.startsWith('check:')), hasLength(2));
      // Once the unload works, the adapter goes; a later open loads afresh.
      ops.failUnload = null;
      expect(
        () => adapters.acquire(3, '/a.onnx_adapter'),
        throwsA(isA<GenAiAdapterRefusedException>()),
      );
      expect(ops.calls.last, 'unload:adapter0');
      ops.refuseCheck = null;
      adapters.acquire(4, '/a.onnx_adapter');
      expect(ops.calls.where((c) => c.startsWith('load:')), hasLength(2));
    });

    test('an engine failure of the check is not a refusal, and unloads', () {
      final failing = _ThrowingCheckOps();
      final other = SessionAdapters(failing);
      expect(
        () => other.acquire(1, '/a.onnx_adapter'),
        throwsA(isA<StateError>()),
      );
      expect(failing.calls, ['load', 'check', 'unload']);
      expect(other.nameFor(1), isNull);
    });
  });

  group('what an ORT-GenAI failure means', () {
    test('a check that finds an input the base does not have is a refusal '
        'naming the base', () {
      final ops = _Ops()
        ..checkError = StateError(
          'ORT-GenAI OgaGenerator_AppendTokens failed: Invalid input name: '
          'model.layers.0.attn.q_proj.lora_B.MatMul.weight',
        );
      expect(
        () =>
            SessionAdapters(ops, modelDir: '/m').acquire(1, '/a.onnx_adapter'),
        throwsA(
          isA<GenAiAdapterRefusedException>().having(
            (e) => e.message,
            'message',
            allOf(contains('/m'), contains('no LoRA inputs')),
          ),
        ),
      );
      expect(ops.loaded, isEmpty);
    });

    for (final mismatch in [
      'Got invalid dimensions for input: model.layers.0.attn.q_proj.lora_A.'
          'MatMul.weight for the following indices',
      'Unexpected input data type. Actual: (tensor(float16)) , expected: '
          '(tensor(float))',
      "Non-zero status code returned while running MatMul node. Name:'/model/"
          "layers.0/attn/q_proj/lora_A/MatMul' Status Message: Shape mismatch "
          'attempting to re-use buffer. {1,16,1} != {1,16,16}',
    ]) {
      test('a mismatch is a refusal: $mismatch', () {
        final ops = _Ops()
          ..checkError = StateError(
            'ORT-GenAI OgaGenerator_AppendTokens failed: $mismatch',
          );
        expect(
          () => SessionAdapters(ops).acquire(1, '/a.onnx_adapter'),
          throwsA(isA<GenAiAdapterRefusedException>()),
        );
      });
    }

    test('a check that fails for another reason keeps its own error', () {
      final error = StateError(
        'ORT-GenAI OgaGenerator_AppendTokens failed: std::bad_alloc',
      );
      final ops = _Ops()..checkError = error;
      expect(
        () => SessionAdapters(ops).acquire(1, '/a.onnx_adapter'),
        throwsA(same(error)),
      );
      expect(ops.loaded, isEmpty);
    });

    test('a file ORT-GenAI cannot read as an adapter is a refusal; any other '
        'load failure keeps its own error', () {
      final ops = _Ops()
        ..loadError = StateError(
          'ORT-GenAI OgaLoadAdapter failed: The buffer does not appear to be '
          'a valid lora parameter format',
        );
      expect(
        () => SessionAdapters(ops).acquire(1, '/a.onnx_adapter'),
        throwsA(
          isA<GenAiAdapterRefusedException>().having(
            (e) => e.message,
            'message',
            contains('does not appear'),
          ),
        ),
      );
      ops.loadError = StateError(
        'ORT-GenAI OgaLoadAdapter failed: MemoryMapAdapterFile '
        '[ONNXRuntimeError] : 2 : INVALID_ARGUMENT : Invalid fd was supplied: -1',
      );
      expect(
        () => SessionAdapters(ops).acquire(1, '/a.onnx_adapter'),
        throwsA(isA<GenAiAdapterRefusedException>()),
      );
      final oom = StateError('ORT-GenAI OgaLoadAdapter failed: bad_alloc');
      ops.loadError = oom;
      expect(
        () => SessionAdapters(ops).acquire(1, '/a.onnx_adapter'),
        throwsA(same(oom)),
      );
    });
  });

  group('adapterCheckRefusal', () {
    test('an adapter input the base does not have: the base has no slots', () {
      final message = adapterCheckRefusal(
        'ORT-GenAI OgaGenerator_AppendTokens failed: Invalid input name: '
        'model.layers.0.attn.q_proj.lora_B.MatMul.weight',
        path: '/x/pirate.onnx_adapter',
        modelDir: '/m',
      );
      expect(message, contains('/m'));
      expect(message, contains('has no LoRA inputs'));
      expect(message, contains('README'));
    });

    test('any other failure keeps ORT-GenAI\'s message', () {
      final message = adapterCheckRefusal(
        'ORT-GenAI OgaGenerator_AppendTokens failed: shape mismatch',
        path: '/x/pirate.onnx_adapter',
        modelDir: '/m',
      );
      expect(message, contains('shape mismatch'));
      expect(message, isNot(contains('has no LoRA inputs')));
    });
  });

  group('loraLoadFailure', () {
    test('a load probe stopped by a LoRA input without a default says the '
        'base needs zero defaults', () {
      final message = loraLoadFailure(
        'ORT-GenAI OgaGenerator_AppendTokenSequences (probe on CPU) failed: '
        'Missing Input: model.layers.0.attn.k_proj.lora_A.MatMul.weight',
      );
      expect(message, contains('Missing Input'));
      // Names the input, says every LoRA input needs a zero default and
      // where such bases come from.
      expect(
        message,
        contains(
          'LoRA input model.layers.0.attn.k_proj.lora_A.MatMul.weight '
          'has no default value',
        ),
      );
      expect(message, contains('must carry a zero default'));
      expect(message, contains('Olive'));
    });

    test('any other load failure is left as it is', () {
      const other = 'OgaCreateModel failed: no such file';
      expect(loraLoadFailure(other), other);
    });
  });
}
