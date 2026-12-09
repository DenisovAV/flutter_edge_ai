// LoRA adapters (#944) through `OnnxInferenceModel`, the REAL
// `GenAiFfiClient` and the REAL worker loop, over the scripted engine of
// `test/fakes/fake_gen_ai_worker.dart`, which keeps the real adapter
// bookkeeping (`SessionAdapters`) and logs each adapter call: a session's
// `loraPath` reaches its own generator and no other, each path is loaded
// once and unloaded after the last session holding it is reset, a
// generator created again gets the adapter again, and each refusal is the
// error the design names.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_inference_model.dart';
import 'package:flutter_edge_ai_onnx/src/onnx_session.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';
import 'fakes/fake_gen_ai_worker.dart';

List<String> _linesOf(File log) =>
    log.existsSync() ? log.readAsLinesSync() : const <String>[];

/// The adapter lines of [log], in order.
List<String> _adapterLines(File log) => [
  for (final line in _linesOf(log))
    if (line.startsWith('adapter-') ||
        line.startsWith('activate:') ||
        line.startsWith('reset'))
      line,
];

/// Adapter files that exist (the fake engine never reads them): a missing
/// file is refused before anything reaches the worker.
late final String _pirate;
late final String _robot;

/// One turn of [session]; [script] is the fake engine's turn script.
Future<String> _ask(
  InferenceModelSession session, [
  Map<String, Object?> script = const {
    'chunks': ['ok'],
  },
]) async {
  await session.addQueryChunk(Message(text: jsonEncode(script), isUser: true));
  return session.getResponse();
}

void main() {
  late Directory tmp;
  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('lora_w');
    _pirate = (File(
      '${tmp.path}/pirate.onnx_adapter',
    )..writeAsStringSync('x')).path;
    _robot = (File(
      '${tmp.path}/robot.onnx_adapter',
    )..writeAsStringSync('x')).path;
  });
  tearDownAll(() => tmp.delete(recursive: true));

  Future<(OnnxInferenceModel, File)> loaded(
    String name, {
    Map<String, Object?> extra = const {},
    int? cap,
  }) async {
    final log = File('${tmp.path}/$name.log');
    final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
    await client.load(jsonEncode({'log': log.path, ...extra}));
    final model = OnnxInferenceModel(
      client: client,
      maxTokens: 1024,
      modelType: ModelType.general,
      activeBackend: null,
      maxConcurrentSessions: cap,
      onClose: () {},
    );
    addTearDown(model.close);
    return (model, log);
  }

  test('a session\'s adapter is active on its own generator only', () async {
    final (model, log) = await loaded('routing');
    final withAdapter = await model.openSession(loraPath: _pirate);
    final without = await model.openSession();

    await _ask(withAdapter);
    await _ask(without);
    await _ask(withAdapter);

    final id = (withAdapter as OnnxSession).sessionId!;
    expect(_adapterLines(log), [
      'adapter-load:$_pirate',
      'adapter-check:$_pirate',
      'activate:$id:$_pirate',
    ]);
  });

  test('a path is loaded once for every session that uses it, and unloaded '
      'after the last one is closed', () async {
    final (model, log) = await loaded('refcount');
    final a = await model.openSession(loraPath: _pirate);
    final b = await model.openSession(loraPath: _pirate);
    final c = await model.openSession(loraPath: _robot);
    await _ask(a);
    await _ask(b);
    await _ask(c);
    expect(_linesOf(log).where((l) => l.startsWith('adapter-load:')), [
      'adapter-load:$_pirate',
      'adapter-load:$_robot',
    ]);

    await a.close();
    expect(_linesOf(log), isNot(contains('adapter-unload:$_pirate')));
    await b.close();
    // Unloaded after the reset that destroyed the last generator using it.
    final lines = _linesOf(log);
    final bId = (b as OnnxSession).sessionId!;
    expect(lines, contains('adapter-unload:$_pirate'));
    expect(
      lines.indexOf('adapter-unload:$_pirate'),
      greaterThan(lines.indexOf('reset:$bId')),
    );
    expect(lines, isNot(contains('adapter-unload:$_robot')));
  });

  test('a generator created again gets the session\'s adapter again', () async {
    final (model, log) = await loaded('recreate');
    final session = await model.openSession(loraPath: _pirate);
    final id = (session as OnnxSession).sessionId!;
    // The fake drops the generator after this turn, as a failed rewind does;
    // the next turn creates it again from the history.
    await _ask(session, {
      'chunks': ['a'],
      'dropGenerator': true,
    });
    await _ask(session);
    expect(
      _linesOf(log).where((l) => l == 'activate:$id:$_pirate'),
      hasLength(2),
    );
    expect(
      _linesOf(log).where((l) => l.startsWith('adapter-load:')),
      hasLength(1),
    );
  });

  test('createSession takes an adapter on the legacy session; the next one '
      'without it releases it', () async {
    final (model, log) = await loaded('legacy');
    final first = await model.createSession(loraPath: _pirate);
    await _ask(first);
    final second = await model.createSession();
    await _ask(second);
    final lines = _adapterLines(log);
    expect(lines, [
      'adapter-load:$_pirate',
      'adapter-check:$_pirate',
      'activate:null:$_pirate',
      'reset',
      'adapter-unload:$_pirate',
    ]);
  });

  test('a path that is not an .onnx_adapter is an ArgumentError, and the '
      'worker never sees it', () async {
    final (model, log) = await loaded('extension');
    await expectLater(
      model.openSession(loraPath: '/adapters/pirate.safetensors'),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '$e',
          'message',
          allOf(contains('pirate.safetensors'), contains('.onnx_adapter')),
        ),
      ),
    );
    await expectLater(
      model.createSession(loraPath: '/adapters/lora.bin'),
      throwsArgumentError,
    );
    expect(_adapterLines(log), isEmpty);
    expect(model.sessions, isEmpty);
  });

  test('a file ORT-GenAI cannot load is an ArgumentError naming the path, '
      'and opens no session', () async {
    final (model, log) = await loaded(
      'unparsable',
      cap: 1,
      extra: {
        'adapterLoadRefusal':
            'ORT-GenAI OgaLoadAdapter failed: The buffer does not appear '
            'to be a valid lora parameter format',
      },
    );
    await expectLater(
      model.openSession(loraPath: _pirate),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '$e',
          'message',
          allOf(contains(_pirate), contains('does not appear')),
        ),
      ),
    );
    expect(model.sessions, isEmpty);
    // The cap slot it would have taken is free again, and the model works.
    final plain = await model.openSession();
    expect(await _ask(plain), 'ok');
  });

  test('an adapter on a base without LoRA inputs is refused at open, '
      'naming the base', () async {
    final (model, log) = await loaded(
      'no-slots',
      extra: {
        'adapterCheckFailure':
            'ORT-GenAI OgaGenerator_AppendTokens failed: Invalid input name: '
            'model.layers.0.attn.q_proj.lora_B.MatMul.weight',
      },
    );
    await expectLater(
      model.openSession(loraPath: _pirate),
      throwsA(
        isA<ArgumentError>().having(
          (e) => '$e',
          'message',
          allOf(contains(_pirate), contains('has no LoRA inputs')),
        ),
      ),
    );
    expect(_adapterLines(log), [
      'adapter-load:$_pirate',
      'adapter-check:$_pirate',
      'adapter-unload:$_pirate',
    ]);
    expect(model.sessions, isEmpty);
  });

  test('the cap counts a session still loading its adapter', () async {
    final log = File('${tmp.path}/cap.log');
    final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
    await client.load(jsonEncode({'log': log.path}));
    final model = OnnxInferenceModel(
      client: client,
      maxTokens: 1024,
      modelType: ModelType.general,
      activeBackend: null,
      maxConcurrentSessions: 1,
      onClose: () {},
    );
    addTearDown(model.close);
    final first = model.openSession(loraPath: _pirate);
    await expectLater(model.openSession(), throwsStateError);
    await first;
    expect(model.sessions, hasLength(1));
  });

  test('a client that is not GenAiFfiClient cannot load an adapter', () async {
    final model = OnnxInferenceModel(
      client: FakeGenAiClient(),
      maxTokens: 1024,
      modelType: ModelType.general,
      activeBackend: null,
      onClose: () {},
    );
    await expectLater(
      model.openSession(loraPath: _pirate),
      throwsUnsupportedError,
    );
    await expectLater(
      model.createSession(loraPath: _pirate),
      throwsUnsupportedError,
    );
    expect(model.sessions, isEmpty);
  });

  test('closing the model frees its adapters with its sessions', () async {
    final (model, log) = await loaded('close');
    final a = await model.openSession(loraPath: _pirate);
    await _ask(a);
    await model.close();
    final lines = _linesOf(log);
    expect(lines, contains('adapter-unload:$_pirate'));
    expect(lines.last, 'close');
  });

  test('a check that cannot run is the engine\'s failure, not the '
      'adapter\'s', () async {
    final (model, log) = await loaded(
      'check-engine',
      extra: {'adapterCheckEngineFailure': 'OgaCreateGenerator failed: OOM'},
    );
    await expectLater(
      model.openSession(loraPath: _pirate),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains('OOM')),
      ),
    );
    expect(_linesOf(log), contains('adapter-unload:$_pirate'));
    expect(model.sessions, isEmpty);
  });

  test('a failed unload is reported, and the next session of the path takes '
      'the adapter still loaded', () async {
    final warnings = <String>[];
    // The client prints from its port listener, which runs in the zone the
    // model was loaded in.
    late File log;
    await runZoned(
      () async {
        final (model, file) = await loaded(
          'unload-fails',
          extra: {'adapterUnloadFailure': 'Adapter still in use'},
        );
        log = file;
        final a = await model.openSession(loraPath: _pirate);
        await _ask(a);
        await a.close();
        final b = await model.openSession(loraPath: _pirate);
        await _ask(b);
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => warnings.add(line),
      ),
    );
    expect(
      warnings,
      contains(
        allOf(
          contains('stays loaded until a later unload succeeds'),
          contains('Adapter still in use'),
        ),
      ),
    );
    expect(
      warnings,
      isNot(contains(contains('continue the previous conversation'))),
    );
    expect(
      _linesOf(log).where((l) => l.startsWith('adapter-load:')),
      hasLength(1),
    );
  });

  test('createSession joining one in flight with another adapter is a '
      'StateError; with the same one it gets that session', () async {
    final (model, _) = await loaded('joining');
    final first = model.createSession(loraPath: _pirate);
    await expectLater(model.createSession(), throwsStateError);
    await expectLater(model.createSession(loraPath: _robot), throwsStateError);
    final same = model.createSession(loraPath: _pirate);
    expect(identical(await first, await same), isTrue);
  });

  test('createSession with an adapter on a client that loads none keeps the '
      'live session', () async {
    final model = OnnxInferenceModel(
      client: FakeGenAiClient(),
      maxTokens: 1024,
      modelType: ModelType.general,
      activeBackend: null,
      onClose: () {},
    );
    final live = await model.createSession();
    await expectLater(
      model.createSession(loraPath: _pirate),
      throwsUnsupportedError,
    );
    expect(model.session, same(live));
  });

  test('a model closed while a session loads its adapter fails that open '
      'with the model\'s reason', () async {
    final (model, log) = await loaded(
      'close-during-load',
      extra: {'gateAdapterCheck': true},
    );
    final opening = model.openSession(loraPath: _pirate);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!_linesOf(log).contains('adapter-check:$_pirate')) {
      if (DateTime.now().isAfter(deadline)) fail('the check never started');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final closing = model.close();
    File('${log.path}.release').writeAsStringSync('');
    await expectLater(
      opening,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Model is closed'),
        ),
      ),
    );
    await closing;
  });

  test('a missing adapter file is refused before the live legacy session is '
      'closed, and before anything reaches the worker', () async {
    final (model, log) = await loaded('missing-file');
    final live = await model.createSession();
    final missing = '${tmp.path}/missing.onnx_adapter';
    await expectLater(
      model.createSession(loraPath: missing),
      throwsA(
        isA<ArgumentError>().having((e) => '$e', 'message', contains(missing)),
      ),
    );
    expect(model.session, same(live));
    expect(_linesOf(log), isNot(contains('reset')));
    await expectLater(
      model.openSession(loraPath: missing),
      throwsArgumentError,
    );
    expect(_adapterLines(log), isEmpty);
  });

  test('a check that fails for a reason other than the adapter keeps its own '
      'error', () async {
    final (model, log) = await loaded(
      'check-oom',
      extra: {
        'adapterCheckFailure':
            'ORT-GenAI OgaGenerator_AppendTokens failed: std::bad_alloc',
      },
    );
    await expectLater(
      model.openSession(loraPath: _pirate),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('bad_alloc'),
        ),
      ),
    );
    expect(_linesOf(log), contains('adapter-unload:$_pirate'));
  });

  test('a load that fails for a reason other than the file keeps its own '
      'error', () async {
    final (model, _) = await loaded(
      'load-oom',
      extra: {
        'adapterLoadRefusal': 'ORT-GenAI OgaLoadAdapter failed: std::bad_alloc',
      },
    );
    await expectLater(
      model.openSession(loraPath: _pirate),
      throwsA(isA<StateError>()),
    );
  });

  test('a base whose LoRA inputs have no defaults fails its load probe '
      'saying why', () async {
    final client = GenAiFfiClient(workerEntry: fakeGenAiWorkerEntry);
    await expectLater(
      client.load(
        jsonEncode({
          'failLoadMessage':
              'ORT-GenAI OgaGenerator_AppendTokenSequences (probe on CPU) '
              'failed: Missing Input: '
              'model.layers.0.attn.k_proj.lora_A.MatMul.weight',
        }),
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('Missing Input'), contains('zero default')),
        ),
      ),
    );
    await client.shutdown();
  });
}
