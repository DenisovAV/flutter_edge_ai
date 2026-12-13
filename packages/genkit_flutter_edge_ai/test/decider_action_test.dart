// ignore_for_file: experimental_member_use

import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart' hide Message;
import 'package:genkit/genkit.dart' as g show Message;
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

import 'src/fake_runtime.dart';

/// A decider that answers its first option (or abstains), and records what
/// it was asked.
final class _Decider extends Decider {
  _Decider({this.abstain = false});

  final bool abstain;
  DeciderRequest? last;
  Object? throws;
  bool closeOnThrow = false;
  bool _closed = false;

  @override
  DeciderCapabilities get capabilities => const DeciderCapabilities(
    modalities: {EmbeddingModality.text, EmbeddingModality.image},
    calibratedProbabilities: false,
    supportsContext: false,
    supportsAmong: true,
    storable: false,
  );

  @override
  List<DeciderOption> get options => [
    DeciderOption('billing', description: 'billing'),
    DeciderOption('support', description: 'support'),
  ];

  @override
  bool get isClosed => _closed;

  @override
  Future<DeciderAnswer> decide(DeciderRequest request) async {
    last = request;
    if (throws case final e?) {
      // Closed as its choose runs, as a refit closes it.
      if (closeOnThrow) _closed = true;
      throw e;
    }
    final id = request.candidates.first;
    return DeciderAnswer(
      choice: abstain ? null : id,
      abstainReason: abstain ? AbstainReason.noneOption : null,
      ranked: [RankedOption(id: id, score: 0.9)],
      scoreKind: ScoreKind.cosine,
      margin: 0.4,
      provenance: const DeciderProvenance(
        method: DeciderMethod.centroid,
        calibration: 'crossFit',
        encodeTime: Duration.zero,
        scoreTime: Duration.zero,
      ),
    );
  }

  @override
  Future<void> close() async => _closed = true;
}

void main() {
  Genkit genkit(Map<String, ModelLoader<Decider>> deciders) => Genkit(
    isDevEnv: false,
    promptDir: null,
    plugins: [FakeRuntime().plugin(deciders: deciders)],
  );

  test('the last user message is chosen on; the reply is Jev JSON', () async {
    final decider = _Decider();
    final result = await genkit({'route': () async => decider}).generate(
      model: flutterEdgeAi.decider('route'),
      prompt: 'My card was charged twice',
      config: FlutterEdgeAiDecideOptions(among: ['support'], topK: 1),
    );
    expect(result.finishReason, FinishReason.stop);
    expect(jsonDecode(result.text), {'type': 'choice', 'choice': 'support'});
    expect(decider.last!.input.input.text, 'My card was charged twice');
    expect(decider.last!.candidates, ['support']);
    expect(decider.last!.topK, 1);
  });

  test('output: json parses the answer', () async {
    final result = await genkit({'route': () async => _Decider()}).generate(
      model: flutterEdgeAi.decider('route'),
      prompt: 'hi',
      outputFormat: 'json',
    );
    expect((result.output as Map)['choice'], 'billing');
  });

  test('an abstain is an answer with choice null, not an error', () async {
    final result = await genkit({
      'route': () async => _Decider(abstain: true),
    }).generate(model: flutterEdgeAi.decider('route'), prompt: 'hmm');
    expect(
      result.finishReason,
      FinishReason.stop,
      reason: result.finishMessage,
    );
    expect(jsonDecode(result.text)['choice'], isNull);
  });

  test('a history is INVALID_ARGUMENT for a decider without context', () async {
    final result = await genkit({'route': () async => _Decider()}).generate(
      model: flutterEdgeAi.decider('route'),
      messages: [
        g.Message(
          role: Role.user,
          content: [TextPart(text: 'a')],
        ),
        g.Message(
          role: Role.model,
          content: [TextPart(text: 'b')],
        ),
        g.Message(
          role: Role.user,
          content: [TextPart(text: 'c')],
        ),
      ],
    );
    expect(result.finishReason, FinishReason.failed);
    expect(result.error?.status, 'INVALID_ARGUMENT');
  });

  test('the loader runs once; a closed decider is loaded again', () async {
    var loads = 0;
    final deciders = <_Decider>[];
    final ai = genkit({
      'route': () async {
        loads++;
        return (deciders..add(_Decider())).last;
      },
    });
    Future<void> ask() =>
        ai.generate(model: flutterEdgeAi.decider('route'), prompt: 'x');
    await ask();
    await ask();
    expect(loads, 1);
    await deciders.single.close();
    await ask();
    expect(loads, 2);
  });

  test('a decider closed under the request is loaded again once', () async {
    final first = _Decider()
      ..throws = StateError('closed')
      ..closeOnThrow = true;
    final served = [first, _Decider()];
    var loads = 0;
    final result = await genkit({
      'route': () async => served[loads++],
    }).generate(model: flutterEdgeAi.decider('route'), prompt: 'x');
    expect(result.finishReason, FinishReason.stop);
    expect(loads, 2);
  });

  test('a decider engine failure is INTERNAL', () async {
    final result = await genkit({
      'route': () async =>
          _Decider()..throws = const DeciderEngineException('engine down'),
    }).generate(model: flutterEdgeAi.decider('route'), prompt: 'x');
    expect(result.error?.status, 'INTERNAL');
  });
}
