// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart' hide Message;
import 'package:genkit/genkit.dart' as g show Message;
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:schemantic/schemantic.dart' show SchemanticType;

import 'src/fake_runtime.dart';

/// A decider that answers its first option (or abstains), and records what
/// it was asked.
final class _Decider extends Decider {
  _Decider({
    this.abstain = false,
    this.context = false,
    this.questionType = DeciderQuestionType.choice,
  });

  final bool abstain;
  final bool context;
  final DeciderQuestionType questionType;
  Completer<void>? gate;
  DeciderRequest? last;
  Object? throws;
  bool closeOnThrow = false;
  bool _closed = false;

  @override
  DeciderCapabilities get capabilities => DeciderCapabilities(
    modalities: const {EmbeddingModality.text, EmbeddingModality.image},
    calibratedProbabilities: false,
    supportsContext: context,
    questionType: questionType,
    supportsAmong: true,
    storable: false,
  );

  @override
  List<DeciderOption> get options => [
    for (final id
        in identical(questionType, DeciderQuestionType.noul)
            ? const ['yes', 'no']
            : identical(questionType, DeciderQuestionType.score)
            ? const ['0', '1', '2']
            : const ['billing', 'support'])
      DeciderOption(id, description: id),
  ];

  @override
  bool get isClosed => _closed;

  @override
  Future<DeciderAnswer> decide(DeciderRequest request) async =>
      lastAnswer = await _answer(request);

  /// The last answer [decide] gave.
  DeciderAnswer? lastAnswer;

  Future<DeciderAnswer> _answer(DeciderRequest request) async {
    last = request;
    if (gate case final g?) await g.future;
    request.cancelToken?.throwIfCancelled();
    if (throws case final e?) {
      // Closed as its choose runs, as a refit closes it.
      if (closeOnThrow) _closed = true;
      throw e;
    }
    if (identical(questionType, DeciderQuestionType.score)) {
      return DeciderAnswer(
        choice: '1',
        ranked: const [
          RankedOption(id: '1', score: 0.6, probability: 0.6),
          RankedOption(id: '2', score: 0.3, probability: 0.3),
          RankedOption(id: '0', score: 0.1, probability: 0.1),
        ],
        scoreKind: ScoreKind.probability,
        margin: 0.3,
        probabilities: const {'0': 0.1, '1': 0.6, '2': 0.3},
        legend: const {'0': 'low', '1': 'mid', '2': 'high'},
        questionType: DeciderQuestionType.score,
        provenance: const DeciderProvenance(
          method: DeciderMethod.centroid,
          calibration: 'crossFit',
          encodeTime: Duration.zero,
          scoreTime: Duration.zero,
        ),
      );
    }
    if (identical(questionType, DeciderQuestionType.noul)) {
      return DeciderAnswer(
        choice: 'yes',
        ranked: const [
          RankedOption(id: 'yes', score: 0.9, probability: 0.9),
          RankedOption(id: 'no', score: 0.1, probability: 0.1),
        ],
        scoreKind: ScoreKind.probability,
        margin: 0.8,
        probabilities: const {'yes': 0.9, 'no': 0.1},
        questionType: DeciderQuestionType.noul,
        provenance: const DeciderProvenance(
          method: DeciderMethod.centroid,
          calibration: 'crossFit',
          encodeTime: Duration.zero,
          scoreTime: Duration.zero,
        ),
      );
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

  // G4 / codex 5: a system message would be dropped: refused instead.
  test('a system message is INVALID_ARGUMENT, not dropped', () async {
    final decider = _Decider(context: true);
    final result = await genkit({'route': () async => decider}).generate(
      model: flutterEdgeAi.decider('route'),
      messages: [
        g.Message(
          role: Role.system,
          content: [TextPart(text: 'Be strict.')],
        ),
        g.Message(
          role: Role.user,
          content: [TextPart(text: 'x')],
        ),
      ],
    );
    expect(result.finishReason, FinishReason.failed);
    expect(result.error?.status, 'INVALID_ARGUMENT');
    expect(decider.last, isNull);
  });

  // m7: schema instructions are not part of what is classified.
  test('output instructions are not classified', () async {
    final decider = _Decider();
    await genkit({'route': () async => decider}).generate(
      model: flutterEdgeAi.decider('route'),
      messages: [
        g.Message(
          role: Role.user,
          content: [
            TextPart(text: 'My card was charged twice'),
            TextPart(
              text: 'Output should be in JSON format',
              metadata: {'purpose': 'output'},
            ),
          ],
        ),
      ],
    );
    expect(decider.last!.input.input.text, 'My card was charged twice');
  });

  // m6
  test('a decider that takes context gets the earlier messages', () async {
    final decider = _Decider(context: true);
    await genkit({'route': () async => decider}).generate(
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
    expect([for (final m in decider.last!.input.context) m.text], ['a', 'b']);
    expect(decider.last!.input.input.text, 'c');
  });

  test('an image is part of the input', () async {
    final decider = _Decider();
    await genkit({'route': () async => decider}).generate(
      model: flutterEdgeAi.decider('route'),
      messages: [
        g.Message(
          role: Role.user,
          content: [
            TextPart(text: 'what is this'),
            MediaPart(
              media: Media(
                url: 'data:image/png;base64,iVBORw0KGgo=',
                contentType: 'image/png',
              ),
            ),
          ],
        ),
      ],
    );
    expect(decider.last!.input.input.images, hasLength(1));
  });

  test('a Genkit cancel reaches choose as a cancel', () async {
    final decider = _Decider()..gate = Completer<void>();
    final plugin = FakeRuntime().plugin(
      deciders: {'route': () async => decider},
    );
    final model = plugin.resolve(ActionType.model, 'decider/route')! as Model;
    final controller = CancellationController();
    final call = model(
      ModelRequest(
        messages: [
          g.Message(
            role: Role.user,
            content: [TextPart(text: 'x')],
          ),
        ],
      ),
      cancel: controller.token,
    );
    await pumpEventQueue();
    controller.cancel('stop');
    decider.gate!.complete();
    await expectLater(call, throwsA(isA<CancelledException>()));
  });

  test('a noul decider replies Jev noul JSON', () async {
    final result = await genkit({
      'yes': () async => _Decider(questionType: DeciderQuestionType.noul),
    }).generate(model: flutterEdgeAi.decider('yes'), prompt: 'Is it late?');
    expect(
      result.finishReason,
      FinishReason.stop,
      reason: result.finishMessage,
    );
    expect(jsonDecode(result.text), {'type': 'noul', 'noul': 0.9});
  });

  // Decision 1: the reply is the answer's Jev JSON; an app parses it with a
  // schema of its own (the README's), and nothing of that schema reaches the
  // decider.
  test('a choice reply is the answer\'s Jev JSON, parsed by outputFormat '
      'json', () async {
    final decider = _Decider();
    final result = await genkit({'route': () async => decider}).generate(
      model: flutterEdgeAi.decider('route'),
      prompt: 'refund please',
      outputFormat: 'json',
    );
    expect(result.output, decider.lastAnswer!.toJevJson());
  });

  test('an app output schema parses the reply; no schema text reaches the '
      'decider', () async {
    final routeSchema = SchemanticType.from<Map<String, Object?>>(
      jsonSchema: {
        'type': 'object',
        'properties': {
          'type': {'const': 'choice'},
          'choice': {
            'type': ['string', 'null'],
            'enum': ['billing', 'support', null],
          },
        },
        'required': ['type', 'choice'],
      },
      parse: (json) => Map<String, Object?>.from(json as Map),
    );
    final decider = _Decider();
    final result = await genkit({'route': () async => decider}).generate(
      model: flutterEdgeAi.decider('route'),
      prompt: 'refund please',
      outputSchema: routeSchema,
    );
    expect(
      result.finishReason,
      FinishReason.stop,
      reason: result.finishMessage,
    );
    expect(result.output, {'type': 'choice', 'choice': 'billing'});
    expect(decider.last!.input.input.text, 'refund please');
  });

  test('a score decider replies Jev score JSON', () async {
    final decider = _Decider(questionType: DeciderQuestionType.score);
    final result = await genkit({
      'level': () async => decider,
    }).generate(model: flutterEdgeAi.decider('level'), prompt: 'How urgent?');
    expect(
      result.finishReason,
      FinishReason.stop,
      reason: result.finishMessage,
    );
    final json = jsonDecode(result.text) as Map;
    expect(json, decider.lastAnswer!.toJevJson());
    expect(json['type'], 'score');
    expect(json['legend'], {'0': 'low', '1': 'mid', '2': 'high'});
  });
}
