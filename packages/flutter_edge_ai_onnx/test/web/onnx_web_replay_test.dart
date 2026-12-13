// ONNX web: a replayed history reaches the pipeline by role, one message per
// turn (#1010). Over the JS fake of `window.transformers` the open-session
// suite uses. Run:
//   flutter test --platform chrome test/web/onnx_web_replay_test.dart
@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/src/web/onnx_web_inference_model.dart';
import 'package:flutter_edge_ai_onnx/src/web/transformers_web_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

const _fakeTransformers = r'''
(() => {
  const tf = { calls: [], gate: Promise.resolve(), pipelines: 0, failures: 0, disposes: 0, devices: [] };
  class TextStreamer {
    constructor(tokenizer, options) { this.cb = options.callback_function; }
  }
  class InterruptableStoppingCriteria {
    constructor() { this.interrupted = false; this.onInterrupt = null; }
    interrupt() {
      this.interrupted = true;
      if (this.onInterrupt) this.onInterrupt();
    }
    reset() { this.interrupted = false; }
  }
  const makePipe = () => {
    const pipe = function (messages, options) {
      return new Promise((resolve, reject) => {
        options.stopping_criteria.onInterrupt = () => tf.holdOnInterrupt
          ? undefined
          : tf.rejectOnInterrupt
          ? tf.calls.at(-1).reject(new Error('generate failed after the stop'))
          : tf.calls.at(-1).resolve();
        const call = { messages, options, settled: false };
        call.resolve = (v) => { call.settled = true; resolve(v); };
        call.reject = (e) => { call.settled = true; reject(e); };
        tf.calls.push(call);
      });
    };
    pipe.tokenizer = { encode: (text) => Array.from(text) };
    pipe.dispose = async () => {
      tf.disposes++;
      tf.disposedWithPendingCalls = tf.calls.some((c) => !c.settled);
      if (tf.failDispose) throw new Error('dispose failed');
    };
    return pipe;
  };
  window.transformers = {
    TextStreamer,
    InterruptableStoppingCriteria,
    env: {},
    pipeline: async (task, repo, options) => {
      tf.pipelines++;
      tf.devices.push(options.device);
      await tf.gate;
      if (tf.failures > 0) {
        tf.failures--;
        throw new Error('pipeline failed');
      }
      return makePipe();
    },
  };
  window.transformersReady = Promise.resolve();
  window.__tf = tf;
})();
''';

class _Resolver implements TransformersWebResolver {
  @override
  Future<String> resolveActiveRepoId() async => 'owner/repo';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

JSObject _options(JSObject call) => call['options']! as JSObject;

JSObject get _tf => globalContext['__tf']! as JSObject;

List<JSObject> get _calls => (_tf['calls']! as JSArray<JSObject>).toDart;

/// The [n]th pipeline call (1-based), once the model has made it.
Future<JSObject> _call(int n) async {
  for (var i = 0; i < 1000 && _calls.length < n; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(_calls.length, greaterThanOrEqualTo(n), reason: 'pipeline call $n');
  return _calls[n - 1];
}

void _emit(JSObject call, String text) =>
    (_options(call)['streamer']! as JSObject).callMethod('cb'.toJS, text.toJS);

void _finish(JSObject call) => call.callMethod('resolve'.toJS);

List<String> _contents(JSObject call) => [
  for (final m in (call['messages'].dartify()! as List<Object?>).cast<Map>())
    '${m['role']}:${m['content']}',
];

OnnxWebInferenceModel _model(ModelType modelType) => OnnxWebInferenceModel(
  resolver: _Resolver(),
  maxTokens: 1024,
  modelType: modelType,
  preferredBackend: null,
  backendFallback: true,
  maxConcurrentSessions: null,
  onClose: () {},
);

/// Gemma 3's template rule: a leading system message is taken out, then roles
/// must alternate user/assistant starting with the user, or it raises.
void _gemma3Render(List<String> messages) {
  final loop = messages.first.startsWith('system:')
      ? messages.sublist(1)
      : messages;
  for (var i = 0; i < loop.length; i++) {
    if (loop[i].startsWith('user:') != i.isEven) {
      throw StateError('Conversation roles must alternate user/assistant/...');
    }
  }
}

final _toolCall = Message.toolCall(
  text: '{"name": "get_weather", "parameters": {"city": "Paris"}}',
  calls: const [
    FunctionCallResponse(name: 'get_weather', args: {'city': 'Paris'}),
  ],
  narration: 'Let me check.',
);
final _result = Message.toolResponse(
  toolName: 'get_weather',
  response: {'temp_c': 18},
);

/// Stages [staged] on a new session, asks, and returns the messages the
/// pipeline got (and what was printed).
Future<({List<String> sent, List<String> printed})> _send(
  ModelType type,
  List<Message> staged,
) async {
  final printed = <String>[];
  late List<String> sent;
  await runZoned(
    () async {
      final model = _model(type);
      final session = await model.openSession();
      for (final m in staged) {
        await session.addQueryChunk(m);
      }
      // ignore: invalid_use_of_protected_member
      final turn = session.startTurn();
      final done = turn.text.drain<void>();
      final call = await _call(1);
      sent = _contents(call);
      _emit(call, 'ok');
      _finish(call);
      await done;
      await model.close();
    },
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) => printed.add(line),
    ),
  );
  return (sent: sent, printed: printed);
}

void main() {
  setUp(() {
    globalContext.callMethod('eval'.toJS, _fakeTransformers.toJS);
  });

  test('a replayed tool history: model turns are the assistant\'s, the '
      'narration before the call, the result in core\'s wrapper', () async {
    final r = await _send(ModelType.qwen, [
      const Message(text: "What's the weather?", isUser: true),
      _toolCall,
      _result,
      const Message(text: 'It is 18 degrees.'),
      const Message(text: 'And Rome?', isUser: true),
    ]);
    expect(r.sent.map((m) => m.split(':').first), [
      'user',
      'assistant',
      'user',
      'assistant',
      'user',
    ]);
    expect(r.sent[1], 'assistant:Let me check.\n${_toolCall.text}');
    expect(
      r.sent[2],
      startsWith('user:<tool_response>\nTool Name: get_weather'),
    );
    expect(r.sent.last, 'user:And Rome?');
    expect(() => _gemma3Render(r.sent), returnsNormally);
    expect(r.printed.where((l) => l.contains('WARNING')), isEmpty);
  });

  test('Gemma 4 leaves the narration out, as core does', () async {
    final r = await _send(ModelType.gemma4, [
      const Message(text: 'Weather?', isUser: true),
      _toolCall,
      _result,
      const Message(text: 'And Rome?', isUser: true),
    ]);
    expect(r.sent[1], 'assistant:${_toolCall.text}');
  });

  test('UI-only messages do not reach the model', () async {
    final r = await _send(ModelType.qwen, [
      const Message(text: 'Hi', isUser: true),
      Message.systemInfo(text: 'Calling get_weather'),
      Message.thinking(text: 'hmm'),
    ]);
    expect(r.sent, ['user:Hi']);
  });

  test('a history that starts with a reply is sent from the user turn: '
      'Gemma 3 does not throw, and a tool history says so', () async {
    final r = await _send(ModelType.gemmaIt, [
      const Message(text: 'An earlier answer.'),
      const Message(text: 'Weather?', isUser: true),
      _toolCall,
      _result,
      const Message(text: 'And Rome?', isUser: true),
    ]);
    expect(r.sent.first, startsWith('user:An earlier answer.\n\nWeather?'));
    expect(() => _gemma3Render(r.sent), returnsNormally);
    expect(r.printed.where((l) => l.contains('WARNING')), hasLength(1));
  });

  test('the notice is said once per session, not once per turn', () async {
    final printed = <String>[];
    await runZoned(
      () async {
        final model = _model(ModelType.gemmaIt);
        final session = await model.openSession();
        for (final m in [
          const Message(text: 'An earlier answer.'),
          const Message(text: 'Weather?', isUser: true),
          _toolCall,
          _result,
        ]) {
          await session.addQueryChunk(m);
        }
        // ignore: invalid_use_of_protected_member
        final first = session.startTurn().text.drain<void>();
        final call = await _call(1);
        _emit(call, 'ok');
        _finish(call);
        await first;
        await session.addQueryChunk(const Message(text: 'More', isUser: true));
        // ignore: invalid_use_of_protected_member
        final second = session.startTurn().text.drain<void>();
        final call2 = await _call(2);
        _emit(call2, 'ok');
        _finish(call2);
        await second;
        await model.close();
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => printed.add(line),
      ),
    );
    expect(printed.where((l) => l.contains('WARNING')), hasLength(1));
  });
}
