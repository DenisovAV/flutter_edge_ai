// DecisionModel.createDecider and the Decider core builds around an engine's
// DecisionSession (design 12.1).
import 'dart:async';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model.dart'
    show closeDecisionModel;
import 'package:flutter_edge_ai/src/lifecycle/core_closer.dart'
    show debugCoreCloseLimit;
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

  test('a spec names exactly one file', () {
    final file = DecisionModelFile(
      source: ModelSource.network('https://example.com/a.task'),
    );
    expect(
      () => DecisionModelSpec(name: 'two', files: [file, file]),
      throwsArgumentError,
    );
  });

  test('a decision file\'s role is its model; an empty or "auto" role is '
      'refused', () {
    DecisionModelFile file(String role) => DecisionModelFile(
      source: ModelSource.network('https://example.com/a.task'),
      role: ModelFileRole(role),
    );
    for (final role in ['', 'auto', 'tokenizer']) {
      expect(
        () => DecisionModelSpec(name: 'one', files: [file(role)]),
        throwsA(anyOf(isA<ArgumentError>(), isA<AssertionError>())),
        reason: role,
      );
    }
    expect(
      DecisionModelSpec(name: 'one', files: [file('model')]).files,
      hasLength(1),
    );
  });

  group('closeDecisionModel, core\'s teardown', () {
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

  test(
    'close is core\'s: sessions first, awaited, then the engine\'s '
    'closeModel once, then the listeners; a second close is the same',
    () async {
      final model = _FakeModel(spec);
      await model.createDecider(question: 'Who?', options: options);
      final slow = Completer<void>();
      model.sessions.single.closeGate = slow.future;
      final order = <String>[];
      model.addCloseListener(() => order.add('listener'));

      final first = model.close();
      final second = model.close();
      await pumpEventQueue();
      expect(model.closeModelCalls, 0, reason: 'a session is still closing');
      expect(model.isClosed, isFalse);
      slow.complete();
      await Future.wait([first, second]);

      expect(model.closeModelCalls, 1);
      expect(model.isClosed, isTrue);
      expect(order, ['listener']);
      model.addCloseListener(() => order.add('late'));
      expect(order, ['listener', 'late']);
    },
  );

  test('a close while a createDecider is opening its session waits for it '
      'and closes that session before the engine\'s model', () async {
    final model = _FakeModel(spec);
    final gate = Completer<void>();
    model.openGate = gate.future;
    final creating = model.createDecider(question: 'Who?', options: options);
    await pumpEventQueue();

    final closing = model.close();
    await pumpEventQueue();
    expect(model.closeModelCalls, 0, reason: 'a session is still opening');
    gate.complete();
    await expectLater(creating, throwsStateError);
    await closing;

    expect(model.closeModelCalls, 1);
    expect(model.sessionsClosedAtCloseModel, isTrue);
  });

  test('a close stuck on a session that never opens fails the call after '
      'the limit, and ends when the session does', () async {
    debugCoreCloseLimit = const Duration(milliseconds: 50);
    addTearDown(() => debugCoreCloseLimit = null);
    final model = _FakeModel(spec);
    final gate = Completer<void>();
    model.openGate = gate.future;
    final creating = model.createDecider(question: 'Who?', options: options);
    await pumpEventQueue();

    await expectLater(model.close(), throwsA(isA<TimeoutException>()));
    expect(model.closeModelCalls, 0);

    gate.complete();
    await expectLater(creating, throwsStateError);
    await model.close();
    expect(model.closeModelCalls, 1);
    expect(model.sessionsClosedAtCloseModel, isTrue);
  });

  test(
    'an openSession that closes its own model does not wait on itself',
    () async {
      debugCoreCloseLimit = const Duration(seconds: 2);
      addTearDown(() => debugCoreCloseLimit = null);
      final model = _FakeModel(spec)..closeWhileOpening = StateError('fatal');

      final clock = Stopwatch()..start();
      await expectLater(
        model.createDecider(question: 'Who?', options: options),
        throwsA(
          isA<DeciderEngineException>().having(
            (e) => e.cause,
            'cause',
            isA<StateError>(),
          ),
        ),
      );

      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      expect(model.isClosed, isTrue);
      expect(model.closeModelCalls, 1);
    },
  );

  test('a session whose close closes its model joins that close, which '
      'calls closeModel once', () async {
    final model = _FakeModel(spec);
    await model.createDecider(question: 'Who?', options: options);
    model.sessions.single.closeHook = model.close;

    final clock = Stopwatch()..start();
    await model.close();

    expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
    expect(model.closeModelCalls, 1);
  });

  test('a model close awaits a decider close the app started: closeModel '
      'runs after that session has closed', () async {
    final model = _FakeModel(spec);
    final decider = await model.createDecider(
      question: 'Who?',
      options: options,
    );
    final gate = Completer<void>();
    model.sessions.single.closeGate = gate.future;

    final deciderClosing = decider.close();
    final modelClosing = model.close();
    await pumpEventQueue();
    expect(model.closeModelCalls, 0, reason: 'its session is still closing');
    gate.complete();
    await Future.wait([deciderClosing, modelClosing]);

    expect(model.closeModelCalls, 1);
    expect(model.sessionsClosedAtCloseModel, isTrue);
  });

  test('an engine request that closes its model joins the close', () async {
    final model = _FakeModel(spec);
    final decider = await model.createDecider(
      question: 'Who?',
      options: options,
    );
    model.sessions.single.answerHook = model.close;
    final clock = Stopwatch()..start();

    await expectLater(
      decider.choose(DeciderInput(EmbeddingInput.text('x'))),
      throwsA(isA<DeciderCancelledException>()),
    );
    await pumpEventQueue();

    expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
    expect((model.isClosed, model.closeModelCalls), (true, 1));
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

    test('a cancelled choose the engine ends in its own words closes '
        'nothing; another decider still answers', () async {
      final model = _FakeModel(spec);
      final decider = await model.createDecider(
        question: 'Who?',
        options: options,
      );
      final sibling = await model.createDecider(
        question: 'Who else?',
        options: options,
      );
      final gate = Completer<void>();
      model.sessions.first
        ..gate = gate.future
        ..failure = const FormatException('aborted');
      final token = CancelToken();
      final choosing = decider.choose(
        DeciderInput(EmbeddingInput.text('x')),
        cancelToken: token,
      );

      token.cancel();
      gate.complete();

      await expectLater(choosing, throwsA(isA<DeciderCancelledException>()));
      expect(model.isClosed, isFalse);
      final answer = await sibling.choose(
        DeciderInput(EmbeddingInput.text('y')),
      );
      expect(answer.choice, 'billing');
    });

    test('an engine Error is a DeciderEngineException with its cause, and '
        'closes the model', () async {
      final model = _FakeModel(spec);
      final decider = await model.createDecider(
        question: 'Who?',
        options: options,
      );
      final cause = StateError('engine crashed');
      model.sessions.single.failure = cause;

      await expectLater(
        decider.choose(DeciderInput(EmbeddingInput.text('x'))),
        throwsA(
          isA<DeciderEngineException>().having((e) => e.cause, 'cause', cause),
        ),
      );
      expect(model.isClosed, isTrue);
    });

    test('a choose failing after a sibling\'s engine failure closed the '
        'model reports the engine failure, not a cancel', () async {
      final model = _FakeModel(spec);
      final first = await model.createDecider(
        question: 'Who?',
        options: options,
      );
      final second = await model.createDecider(
        question: 'Who else?',
        options: options,
      );
      final gate = Completer<void>();
      model.sessions.last
        ..gate = gate.future
        ..failure = const FormatException('worker died');
      final waiting = second.choose(DeciderInput(EmbeddingInput.text('y')));
      model.sessions.first.failure = const FormatException('worker died');

      await expectLater(
        first.choose(DeciderInput(EmbeddingInput.text('x'))),
        throwsA(isA<DeciderEngineException>()),
      );
      gate.complete();

      await expectLater(waiting, throwsA(isA<DeciderEngineException>()));
    });

    test('an answer naming an option that is not a candidate is a '
        'StateError', () async {
      final model = _FakeModel(spec);
      final decider = await model.createDecider(
        question: 'Who?',
        options: options,
      );
      model.sessions.single.reply = DeciderAnswer(
        choice: 'sales',
        ranked: const [RankedOption(id: 'sales', score: 1, probability: 1)],
        scoreKind: ScoreKind.probability,
        margin: 1,
        provenance: const DeciderProvenance(
          method: DeciderMethod.crossEncoder,
          calibration: 'supplied',
          encodeTime: Duration.zero,
          scoreTime: Duration.zero,
        ),
        probabilities: const {'sales': 1},
      );

      await expectLater(
        decider.choose(DeciderInput(EmbeddingInput.text('x'))),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('"sales"'),
          ),
        ),
      );
    });

    test('the decider and its session keep the options given, whatever the '
        'caller does to its list', () async {
      final model = _FakeModel(spec);
      final given = [DeciderOption('billing'), DeciderOption('support')];
      final decider = await model.createDecider(
        question: 'Who?',
        options: given,
      );

      given.add(DeciderOption('sales'));

      expect(decider.options.map((o) => o.id), ['billing', 'support']);
      expect(model.sessions.single.request.options, hasLength(2));
      expect(() => decider.options.add(DeciderOption('x')), throwsA(anything));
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
      // Its contract: the model is closed; get it again.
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

  var closeModelCalls = 0;
  var opened = 0;
  final sessions = <_FakeSession>[];

  /// Whether every session was closed when [closeModel] ran.
  bool? sessionsClosedAtCloseModel;

  /// Awaited by [openSession] before it opens, when set.
  Future<void>? openGate;

  /// When set, [openSession] closes this model and fails with it, as an
  /// engine that gives up on its model does.
  Object? closeWhileOpening;

  @override
  Future<void> closeModel() async {
    closeModelCalls++;
    sessionsClosedAtCloseModel = sessions.every((s) => s.closed);
  }

  @override
  Future<DecisionSession> openSession(DecisionSessionRequest request) async {
    await openGate;
    if (closeWhileOpening case final fatal?) {
      await close();
      throw fatal;
    }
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
  Object? failure;

  /// Called first by [answer], when set (an engine that closes its model
  /// from inside a request).
  Future<void> Function()? answerHook;

  /// Answered instead of the usual one, when set.
  DeciderAnswer? reply;

  @override
  Future<DeciderAnswer> answer(
    DeciderRequest request, {
    CancelToken? cancelToken,
  }) async {
    await gate;
    await answerHook?.call();
    if (failure case final f?) throw f;
    if (reply case final r?) return r;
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

  /// Called first by [close], when set (an engine whose session closes its
  /// model).
  Future<void> Function()? closeHook;

  @override
  Future<void> close() async {
    await closeHook?.call();
    await closeGate;
    if (closeError case final e?) throw e;
    closed = true;
  }
}
