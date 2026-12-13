// ignore_for_file: experimental_member_use

import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genkit/genkit.dart' hide Message, ModelResponse;
import 'package:genkit/genkit.dart' as g show Message, ModelResponse;
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';
import 'package:genkit_hybrid/genkit_hybrid.dart';

/// A decider whose answer and failure each test sets.
final class _FakeDecider extends Decider {
  _FakeDecider({this.answer, this.questionType = DeciderQuestionType.choice});

  DeciderAnswer Function(DeciderRequest request)? answer;
  final DeciderQuestionType questionType;
  Object? throws;
  bool closeOnChoose = false;

  /// Closes the decider as it throws [throws], as a close mid-choose does.
  bool closeOnThrow = false;

  /// Throws [throws] on the first choose only.
  bool throwOnce = false;
  int calls = 0;
  DeciderRequest? lastRequest;
  Completer<void>? gate;
  bool _closed = false;

  @override
  DeciderCapabilities get capabilities => DeciderCapabilities(
    modalities: const {EmbeddingModality.text},
    calibratedProbabilities: false,
    supportsContext: false,
    supportsAmong: false,
    storable: false,
    questionType: questionType,
  );

  /// Every label the tests here answer with: a decider answers one of its
  /// own options.
  @override
  List<DeciderOption> get options => [
    for (final id in const ['easy', 'hard', 'slow', 'fast'])
      DeciderOption(id, description: id),
  ];

  @override
  bool get isClosed => _closed;

  @override
  Future<DeciderAnswer> decide(DeciderRequest request) async {
    calls++;
    lastRequest = request;
    if (gate case final g?) await g.future;
    if (closeOnChoose) {
      _closed = true;
      throw const DeciderCancelledException('The decider was closed.');
    }
    if (throws case final e?) {
      if (closeOnThrow) _closed = true;
      if (throwOnce) throws = null;
      throw e;
    }
    return answer!(request);
  }

  @override
  Future<void> close() async => _closed = true;
}

DeciderAnswer _chose(String id, {double signal = 0.8, double margin = 0.3}) =>
    DeciderAnswer(
      choice: id,
      ranked: [
        RankedOption(id: id, score: -0.2),
        // The decider's other option.
        RankedOption(id: id == 'easy' ? 'hard' : 'easy', score: -1.5),
      ],
      scoreKind: ScoreKind.logprob,
      margin: margin,
      provenance: DeciderProvenance(
        method: DeciderMethod.centroid,
        calibration: 'crossFit',
        spaceId: 'eg2-270m-cpu',
        encodeTime: const Duration(milliseconds: 12),
        scoreTime: const Duration(microseconds: 300),
        threshold: 0.5,
        abstainSignal: signal,
        abstainSignalKind: AbstainSignalKind.topCosine,
      ),
    );

DeciderAnswer _abstained() => DeciderAnswer(
  choice: null,
  abstainReason: AbstainReason.belowThreshold,
  ranked: const [RankedOption(id: 'easy', score: 0.1)],
  scoreKind: ScoreKind.cosine,
  margin: 0.01,
  provenance: const DeciderProvenance(
    method: DeciderMethod.centroid,
    calibration: 'crossFit',
    spaceId: 'eg2-270m-cpu',
    encodeTime: Duration.zero,
    scoreTime: Duration.zero,
    threshold: 0.5,
    abstainSignal: 0.1,
    abstainSignalKind: AbstainSignalKind.topCosine,
  ),
);

RouteRequest _request(String? text) => RouteRequest(
  GenerateActionOptions(
    messages: [
      if (text != null)
        g.Message(
          role: Role.user,
          content: [TextPart(text: text)],
        ),
    ],
  ),
);

void main() {
  test('a choice is a label scored by the abstain signal', () async {
    final decider = _FakeDecider(answer: (_) => _chose('hard'));
    final verdict = await deciderRouteClassifier(
      () => decider,
    ).classify(_request('Write a sonnet'));
    expect(verdict, isA<LabelVerdict>());
    verdict as LabelVerdict;
    expect(verdict.label, 'hard');
    expect(verdict.score, 0.8);
    expect(verdict.margin, 0.3);
    expect(verdict.details['spaceId'], 'eg2-270m-cpu');
    expect(verdict.details['topScore'], -0.2);
    expect(
      (decider.lastRequest!.input.input).text,
      'Write a sonnet',
      reason: 'the last user message is classified',
    );
  });

  test('an infinite margin (one option) becomes null', () async {
    final verdict =
        await deciderRouteClassifier(
              () => _FakeDecider(
                answer: (_) => _chose('easy', margin: double.infinity),
              ),
            ).classify(_request('hi'))
            as LabelVerdict;
    expect(verdict.margin, isNull);
  });

  test('an abstain is an abstain verdict', () async {
    final verdict = await deciderRouteClassifier(
      () => _FakeDecider(answer: (_) => _abstained()),
    ).classify(_request('hi'));
    expect(verdict, isA<AbstainVerdict>());
    expect((verdict as AbstainVerdict).reason, 'belowThreshold');
  });

  test('no text abstains without asking the decider', () async {
    var asked = 0;
    final classifier = deciderRouteClassifier(() {
      asked++;
      return null;
    });
    expect(await classifier.classify(_request(null)), isA<AbstainVerdict>());
    expect(await classifier.classify(_request('  ')), isA<AbstainVerdict>());
    expect(asked, 0);
  });

  test('a null provider is unavailable', () {
    expect(
      deciderRouteClassifier(() => null).classify(_request('hi')),
      throwsA(isA<RouteClassifierUnavailableException>()),
    );
  });

  test('a pending decider is waited for', () async {
    final loading = Completer<Decider?>();
    final result = deciderRouteClassifier(
      () => loading.future,
    ).classify(_request('hi'));
    loading.complete(_FakeDecider(answer: (_) => _chose('easy')));
    expect(await result, isA<LabelVerdict>());
  });

  test('a Genkit cancel ends the wait for a pending decider', () async {
    final controller = CancellationController();
    final result = deciderRouteClassifier(
      () => Completer<Decider?>().future,
    ).classify(_request('hi'), cancel: controller.token);
    controller.cancel('stop');
    await expectLater(result, throwsA(isA<CancelledException>()));
  });

  test('a Genkit cancel reaches the decider and is not unavailable', () async {
    final decider = _FakeDecider(answer: (_) => _chose('easy'))
      ..gate = Completer<void>();
    final controller = CancellationController();
    final result = deciderRouteClassifier(
      () => decider,
    ).classify(_request('hi'), cancel: controller.token);
    for (var i = 0; decider.lastRequest == null && i < 100; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    controller.cancel('stop');
    expect(decider.lastRequest!.cancelToken!.isCancelled, isTrue);
    decider.gate!.complete();
    await expectLater(result, throwsA(isA<DeciderCancelledException>()));
  });

  test('a closed decider asks the provider once more', () async {
    final old = _FakeDecider(answer: (_) => _chose('easy'));
    await old.close();
    final fresh = _FakeDecider(answer: (_) => _chose('hard'));
    var asked = 0;
    final verdict =
        await deciderRouteClassifier(
              () => ++asked == 1 ? old : fresh,
            ).classify(_request('hi'))
            as LabelVerdict;
    expect(verdict.label, 'hard');
    expect(asked, 2);
  });

  test('the same closed decider twice is unavailable', () async {
    final old = _FakeDecider(answer: (_) => _chose('easy'));
    await old.close();
    expect(
      deciderRouteClassifier(() => old).classify(_request('hi')),
      throwsA(isA<RouteClassifierUnavailableException>()),
    );
  });

  test('closed mid-choose without a Genkit cancel is unavailable', () {
    final decider = _FakeDecider(answer: (_) => _chose('easy'))
      ..closeOnChoose = true;
    expect(
      deciderRouteClassifier(() => decider).classify(_request('hi')),
      throwsA(isA<RouteClassifierUnavailableException>()),
    );
  });

  for (final (name, error) in <(String, Object)>[
    ('a StateError', StateError('closed')),
    ('an EmbedderClosedException', const EmbedderClosedException('closed')),
  ]) {
    test('$name from a decider closed mid-choose is unavailable', () {
      final decider = _FakeDecider(answer: (_) => _chose('easy'))
        ..throws = error
        ..closeOnThrow = true;
      expect(
        deciderRouteClassifier(() => decider).classify(_request('hi')),
        throwsA(isA<RouteClassifierUnavailableException>()),
      );
    });
  }

  test('an open decider whose embedder closed once answers on the next '
      'choose', () async {
    final decider = _FakeDecider(answer: (_) => _chose('easy'))
      ..throws = const EmbedderClosedException('replaced')
      ..throwOnce = true;
    final verdict = await deciderRouteClassifier(
      () => decider,
    ).classify(_request('hi'));
    expect(verdict, isA<LabelVerdict>());
    expect(decider.calls, 2);
  });

  test('an open decider whose embedder stays closed is unavailable, and '
      'says so', () {
    final decider = _FakeDecider(answer: (_) => _chose('easy'))
      ..throws = const EmbedderClosedException('closed');
    expect(
      deciderRouteClassifier(() => decider).classify(_request('hi')),
      throwsA(
        isA<RouteClassifierUnavailableException>().having(
          (e) => e.message,
          'message',
          "The decider's embedder was closed.",
        ),
      ),
    );
  });

  test('a provider whose load failed fails the call with its error', () {
    expect(
      deciderRouteClassifier(
        () => Future<Decider?>.error(StateError('load failed')),
      ).classify(_request('hi')),
      throwsA(isA<StateError>()),
    );
  });

  test('a provider whose load failed fails a call with a cancel token '
      'too', () {
    final controller = CancellationController();
    expect(
      deciderRouteClassifier(
            () => Future<Decider?>.error(StateError('load failed')),
          )
          .classify(_request('hi'), cancel: controller.token)
          .timeout(const Duration(seconds: 5)),
      throwsA(isA<StateError>()),
    );
  });

  test('text picks what is classified', () async {
    final decider = _FakeDecider(answer: (_) => _chose('easy'));
    await deciderRouteClassifier(
      () => decider,
      text: (request) => 'picked: ${request.lastUserText}',
    ).classify(_request('hi'));
    expect(decider.lastRequest!.input.input.text, 'picked: hi');
  });

  test('any other error propagates, never an abstain', () {
    final decider = _FakeDecider(answer: (_) => _chose('easy'))
      ..throws = const EmbeddingInputTooLongException(
        'too long',
        maxInputTokens: 1024,
        actualTokens: 2000,
      );
    expect(
      deciderRouteClassifier(() => decider).classify(_request('hi')),
      throwsA(isA<EmbeddingInputTooLongException>()),
    );
    final broken = _FakeDecider(answer: (_) => _chose('easy'))
      ..throws = StateError('a bug');
    expect(
      deciderRouteClassifier(() => broken).classify(_request('hi')),
      throwsA(isA<StateError>()),
    );
  });

  for (final (name, error) in <(String, Object)>[
    (
      'an over-long input (DeciderInputTooLongException)',
      const DeciderInputTooLongException(
        'too long',
        maxInputTokens: 512,
        actualTokens: 900,
      ),
    ),
    (
      'a failed engine (DeciderEngineException)',
      const DeciderEngineException('engine failed'),
    ),
  ]) {
    test('$name from an open decider fails the call', () {
      final decider = _FakeDecider(answer: (_) => _chose('easy'))
        ..throws = error;
      expect(
        deciderRouteClassifier(() => decider).classify(_request('hi')),
        throwsA(same(error)),
      );
    });
  }

  test('an answer outside the decider\'s options fails the call, not '
      'unavailable', () {
    // Core's choose refuses it (StateError) on an open decider.
    final decider = _FakeDecider(answer: (_) => _chose('elsewhere'));
    expect(
      deciderRouteClassifier(() => decider).classify(_request('hi')),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('not one of the request\'s candidates'),
        ),
      ),
    );
  });

  test('a decider that is not a choice is refused as the app\'s '
      'mistake', () {
    final noul = _FakeDecider(questionType: DeciderQuestionType.noul);
    expect(
      deciderRouteClassifier(() => noul).classify(_request('hi')),
      throwsStateError,
    );
  });

  group('warmUp', () {
    test('waits for the provider\'s decider', () async {
      final pending = Completer<Decider?>();
      var warmed = false;
      final classifier = deciderRouteClassifier(() => pending.future);
      final warming = classifier.warmUp().then((_) => warmed = true);
      await pumpEventQueue();
      expect(warmed, isFalse);
      pending.complete(_FakeDecider(answer: (_) => _chose('easy')));
      await warming;
      expect(warmed, isTrue);
    });

    test('a decider that is not a choice fails the warm-up', () {
      final noul = _FakeDecider(questionType: DeciderQuestionType.noul);
      expect(deciderRouteClassifier(() => noul).warmUp(), throwsStateError);
    });
  });

  group('DeciderRouteClassifier.load', () {
    test('starts loading when created and keeps the decider', () async {
      var loads = 0;
      final decider = _FakeDecider(answer: (_) => _chose('easy'));
      final classifier = DeciderRouteClassifier.load(() async {
        loads++;
        return decider;
      });
      expect(loads, 1, reason: 'loading starts at once');
      await classifier.classify(_request('a'));
      await classifier.classify(_request('b'));
      expect(loads, 1);
      expect(decider.calls, 2);
    });

    test('warmUp waits for the load', () async {
      final gate = Completer<void>();
      var warmed = false;
      final classifier = DeciderRouteClassifier.load(() async {
        await gate.future;
        return _FakeDecider(answer: (_) => _chose('easy'));
      });
      final warming = classifier.warmUp().then((_) => warmed = true);
      await pumpEventQueue();
      expect(warmed, isFalse);
      gate.complete();
      await warming;
      expect(warmed, isTrue);
    });

    test('a failed load fails the requests waiting for it, and the next one '
        'loads again', () async {
      var loads = 0;
      final classifier = DeciderRouteClassifier.load(() async {
        loads++;
        if (loads == 1) throw StateError('no embedder yet');
        return _FakeDecider(answer: (_) => _chose('easy'));
      });
      await expectLater(classifier.classify(_request('a')), throwsStateError);
      expect(await classifier.classify(_request('b')), isA<LabelVerdict>());
      expect(loads, 2);
    });

    test('reload swaps in the new decider and closes the old one once the '
        'new one is ready', () async {
      final first = _FakeDecider(answer: (_) => _chose('easy'));
      final second = _FakeDecider(answer: (_) => _chose('hard'));
      final gate = Completer<void>();
      var loads = 0;
      final classifier = DeciderRouteClassifier.load(() async {
        loads++;
        if (loads == 1) return first;
        await gate.future;
        return second;
      });
      await classifier.warmUp();
      final reloading = classifier.reload();
      final before = await classifier.classify(_request('a'));
      expect((before as LabelVerdict).label, 'easy');
      expect(first.isClosed, isFalse);
      gate.complete();
      await reloading;
      final after = await classifier.classify(_request('b'));
      expect((after as LabelVerdict).label, 'hard');
      expect(first.isClosed, isTrue);
      expect(second.isClosed, isFalse);
    });

    test('a failed reload keeps the current decider', () async {
      final first = _FakeDecider(answer: (_) => _chose('easy'));
      var loads = 0;
      final classifier = DeciderRouteClassifier.load(() async {
        loads++;
        if (loads == 1) return first;
        throw StateError('refit failed');
      });
      await classifier.warmUp();
      await expectLater(classifier.reload(), throwsStateError);
      final verdict = await classifier.classify(_request('a'));
      expect((verdict as LabelVerdict).label, 'easy');
      expect(first.isClosed, isFalse);
    });

    test('of two reloads the later one wins, and the other decider is '
        'closed', () async {
      final first = _FakeDecider(answer: (_) => _chose('easy'));
      final slow = _FakeDecider(answer: (_) => _chose('slow'));
      final fast = _FakeDecider(answer: (_) => _chose('fast'));
      final slowGate = Completer<void>();
      var loads = 0;
      final classifier = DeciderRouteClassifier.load(() async {
        loads++;
        if (loads == 1) return first;
        if (loads == 2) {
          await slowGate.future;
          return slow;
        }
        return fast;
      });
      await classifier.warmUp();
      final a = classifier.reload();
      final b = classifier.reload();
      await b;
      slowGate.complete();
      await a;
      final verdict = await classifier.classify(_request('x'));
      expect((verdict as LabelVerdict).label, 'fast');
      expect(first.isClosed, isTrue);
      expect(slow.isClosed, isTrue);
      expect(fast.isClosed, isFalse);
    });

    test('close closes the decider; the classifier is then '
        'unavailable', () async {
      final first = _FakeDecider(answer: (_) => _chose('easy'));
      var loads = 0;
      final classifier = DeciderRouteClassifier.load(() async {
        loads++;
        return loads == 1 ? first : _FakeDecider(answer: (_) => _chose('easy'));
      });
      await classifier.warmUp();
      await classifier.close();
      expect(first.isClosed, isTrue);
      await expectLater(
        classifier.classify(_request('a')),
        throwsA(
          isA<RouteClassifierUnavailableException>().having(
            (e) => e.message,
            'message',
            'The classifier was closed.',
          ),
        ),
      );
      expect(loads, 1, reason: 'a closed classifier loads nothing');
    });
  });

  test('routes a hybrid router call end to end', () async {
    final ai = Genkit(isDevEnv: false, promptDir: null);
    addTearDown(ai.shutdown);
    ai.defineModel(
      name: 'local',
      fn: (req, _) async => g.ModelResponse(
        finishReason: FinishReason.stop,
        message: g.Message(
          role: Role.model,
          content: [TextPart(text: 'local')],
        ),
      ),
    );
    final router = defineHybridRouter(
      ai,
      targets: {kOnDevice: HybridTarget.onDevice(modelRef('local'))},
      policies: {
        'smart': RoutePolicy(
          classifier: deciderRouteClassifier(
            () => _FakeDecider(answer: (_) => _chose('easy')),
          ),
          labels: const {'easy': RouteDecision.only(kOnDevice)},
        ),
      },
      defaultPolicy: 'smart',
    );
    final r = await router.generate(prompt: 'hello');
    expect(r.text, 'local');
    expect(r.route!.label, 'easy');
    expect(r.route!.classifier, 'flutter-edge-ai/decider');
  });
}
