// DecisionModel.createDecider and the Decider core builds around an engine's
// DecisionSession (install storage v2, PR 10; design 12.1).
import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model.dart'
    show closeDecisionModel;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final spec = DecisionModelSpec(
    name: 'Laya S256',
    files: [
      DecisionModelFile(
        source: ModelSource.network('https://example.com/laya.task'),
      ),
    ],
  );
  final options = [DeciderOption('billing'), DeciderOption('support')];

  group('createDecider checks its arguments against the description', () {
    test('a question type the model does not answer is unsupported', () async {
      final model = _FakeModel(spec);
      await expectLater(
        model.createDecider(
          question: 'Is it urgent?',
          questionType: DeciderQuestionType.noul,
        ),
        throwsA(isA<DeciderUnsupportedException>()),
      );
      expect(model.opened, 0);
    });

    for (final (why, call) in [
      (
        'an empty question',
        (_FakeModel m) => m.createDecider(question: ' ', options: options),
      ),
      (
        'a choice with no options',
        (_FakeModel m) => m.createDecider(question: 'Who?'),
      ),
      (
        'a repeated option id',
        (_FakeModel m) => m.createDecider(
          question: 'Who?',
          options: [DeciderOption('a'), DeciderOption('a')],
        ),
      ),
      (
        'more options than the model takes',
        (_FakeModel m) => m.createDecider(
          question: 'Who?',
          options: [for (var i = 0; i < 9; i++) DeciderOption('o$i')],
        ),
      ),
    ]) {
      test('$why is an ArgumentError, before any session', () async {
        final model = _FakeModel(spec);
        await expectLater(call(model), throwsArgumentError);
        expect(model.opened, 0);
      });
    }

    test(
      'a closed model is a StateError; a cancelled token a cancel',
      () async {
        final closed = _FakeModel(spec);
        await closed.close();
        await expectLater(
          closed.createDecider(question: 'Who?', options: options),
          throwsStateError,
        );
        final token = CancelToken()..cancel();
        await expectLater(
          _FakeModel(spec).createDecider(
            question: 'Who?',
            options: options,
            cancelToken: token,
          ),
          throwsA(isA<DeciderCancelledException>()),
        );
      },
    );
  });

  test('a spec names exactly one file (codex on PR 10)', () {
    final file = DecisionModelFile(
      source: ModelSource.network('https://example.com/a.task'),
    );
    expect(
      () => DecisionModelSpec(name: 'two', files: [file, file]),
      throwsArgumentError,
    );
  });

  group('closeDecisionModel, core\'s teardown (codex on PR 10)', () {
    test('a createDecider during a slow teardown is refused, and the model '
        'is closed when it ends', () async {
      final model = _FakeModel(spec);
      await model.createDecider(question: 'Who?', options: options);
      final slow = Completer<void>();
      model.sessions.single.closeGate = slow.future;

      final closing = closeDecisionModel(model);
      await expectLater(
        model.createDecider(question: 'Who?', options: options),
        throwsStateError,
      );
      slow.complete();
      await closing;

      expect(model.isClosed, isTrue);
      expect(model.sessions, hasLength(1));
    });

    test(
      'a session close that fails with an Error still closes the model',
      () async {
        final model = _FakeModel(spec);
        await model.createDecider(question: 'Who?', options: options);
        model.sessions.single.closeError = StateError('engine gone');

        await closeDecisionModel(model);

        expect(model.isClosed, isTrue);
      },
    );
  });

  group('the decider over a session', () {
    test(
      'answers through the session, with its options and question type',
      () async {
        final model = _FakeModel(spec);
        final decider = await model.createDecider(
          question: 'Who answers?',
          options: options,
        );

        final answer = await decider.choose(
          DeciderInput(EmbeddingInput.text('my invoice is wrong')),
        );

        expect(answer.choice, 'billing');
        expect(model.sessions.single.request.question, 'Who answers?');
        expect(
          model.sessions.single.request.calibration,
          isA<ModelDecisionCalibration>(),
        );
        expect(decider.options.map((o) => o.id), ['billing', 'support']);
        expect(decider.capabilities.calibratedProbabilities, isTrue);
      },
    );

    test('closing the model closes its deciders and their sessions', () async {
      final model = _FakeModel(spec);
      final decider = await model.createDecider(
        question: 'Who?',
        options: options,
      );

      await model.close();

      expect(decider.isClosed, isTrue);
      expect(model.sessions.single.closed, isTrue);
      await expectLater(
        decider.choose(DeciderInput(EmbeddingInput.text('x'))),
        throwsStateError,
      );
    });

    test('a close while a choose runs fails it with a cancel', () async {
      final model = _FakeModel(spec);
      final decider = await model.createDecider(
        question: 'Who?',
        options: options,
      );
      final gate = Completer<void>();
      model.sessions.single.gate = gate.future;
      final choosing = decider.choose(DeciderInput(EmbeddingInput.text('x')));

      await decider.close();
      gate.complete();

      await expectLater(choosing, throwsA(isA<DeciderCancelledException>()));
    });

    test('an engine exception is a DeciderEngineException with its cause; '
        'K7 passes through', () async {
      final model = _FakeModel(spec);
      final decider = await model.createDecider(
        question: 'Who?',
        options: options,
      );
      final session = model.sessions.single;
      final cause = const FormatException('worker died');
      session.failure = cause;
      await expectLater(
        decider.choose(DeciderInput(EmbeddingInput.text('x'))),
        throwsA(
          isA<DeciderEngineException>().having((e) => e.cause, 'cause', cause),
        ),
      );
      // Its contract: the model is closed; get it again (codex on PR 10).
      expect(model.isClosed, isTrue);
      final fresh = _FakeModel(spec);
      final next = await fresh.createDecider(
        question: 'Who?',
        options: options,
      );
      fresh.sessions.single.failure = const DeciderInputTooLongException(
        'too long',
        maxInputTokens: 256,
        actualTokens: 300,
      );
      await expectLater(
        next.choose(DeciderInput(EmbeddingInput.text('x'))),
        throwsA(isA<DeciderInputTooLongException>()),
      );
      expect(
        fresh.isClosed,
        isFalse,
        reason: 'K7 is the request\'s, not the engine\'s',
      );
    });
  });
}

final class _FakeModel extends DecisionModel {
  _FakeModel(this.spec);

  @override
  final DecisionModelSpec spec;

  @override
  final description = DecisionModelDescription(
    questionTypes: {DeciderQuestionType.choice},
    maxInputTokens: 256,
    backends: {PreferredBackend.cpu},
    maxOptions: 8,
  );

  @override
  PreferredBackend get activeBackend => PreferredBackend.cpu;

  var _closed = false;
  final _listeners = <VoidCallback>[];
  var opened = 0;
  final sessions = <_FakeSession>[];

  @override
  bool get isClosed => _closed;

  @override
  void addCloseListener(VoidCallback listener) => _listeners.add(listener);

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final l in _listeners) {
      l();
    }
  }

  @override
  Future<DecisionSession> openSession(DecisionSessionRequest request) async {
    opened++;
    final session = _FakeSession(request);
    sessions.add(session);
    return session;
  }
}

final class _FakeSession implements DecisionSession {
  _FakeSession(this.request);

  final DecisionSessionRequest request;
  var closed = false;
  Future<void>? gate;
  Exception? failure;

  @override
  Future<DeciderAnswer> answer(
    DeciderRequest request, {
    CancelToken? cancelToken,
  }) async {
    await gate;
    if (failure case final f?) throw f;
    final ids = request.candidates;
    return DeciderAnswer(
      choice: ids.first,
      ranked: [
        RankedOption(id: ids[0], score: 0.8, probability: 0.8),
        RankedOption(id: ids[1], score: 0.2, probability: 0.2),
      ],
      scoreKind: ScoreKind.probability,
      margin: 0.6,
      provenance: const DeciderProvenance(
        method: DeciderMethod.crossEncoder,
        calibration: 'supplied',
        encodeTime: Duration.zero,
        scoreTime: Duration.zero,
      ),
      probabilities: {ids[0]: 0.8, ids[1]: 0.2},
    );
  }

  Future<void>? closeGate;
  Object? closeError;

  @override
  Future<void> close() async {
    await closeGate;
    if (closeError case final e?) throw e;
    closed = true;
  }
}
