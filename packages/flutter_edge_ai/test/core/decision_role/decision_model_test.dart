// DecisionModel.createDecider and the Decider core builds around an engine's
// DecisionSession (design 12.1).
import 'dart:async';
import 'dart:convert';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/decision/option_scoring_decider.dart'
    show DecisionSection, decisionContractVersion;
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
  const provenance = DeciderProvenance(
    method: DeciderMethod.crossEncoder,
    calibration: 'supplied',
    encodeTime: Duration.zero,
    scoreTime: Duration.zero,
  );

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

  group('the answer space of a noul and a score question', () {
    const all = {
      DeciderQuestionType.choice,
      DeciderQuestionType.noul,
      DeciderQuestionType.score,
    };
    final levels = [
      DeciderOption('0', description: 'Wrong'),
      DeciderOption('1', description: 'Partly right'),
      DeciderOption('2', description: 'Right'),
    ];

    DeciderAnswer noulAnswer() => DeciderAnswer(
      choice: 'yes',
      ranked: const [
        RankedOption(id: 'yes', score: 0.7, probability: 0.7),
        RankedOption(id: 'no', score: 0.3, probability: 0.3),
      ],
      scoreKind: ScoreKind.probability,
      margin: 0.4,
      provenance: provenance,
      probabilities: const {'yes': 0.7, 'no': 0.3},
      questionType: DeciderQuestionType.noul,
    );

    DeciderAnswer scoreAnswer(Map<String, String> legend) {
      final ids = legend.keys.toList();
      return DeciderAnswer(
        choice: ids.first,
        ranked: [
          for (var i = 0; i < ids.length; i++)
            RankedOption(
              id: ids[i],
              score: 1 - i / 10,
              probability: i == 0 ? 0.5 : 0.5 / (ids.length - 1),
            ),
        ],
        scoreKind: ScoreKind.probability,
        margin: 0.1,
        provenance: provenance,
        probabilities: {
          for (var i = 0; i < ids.length; i++)
            ids[i]: i == 0 ? 0.5 : 0.5 / (ids.length - 1),
        },
        questionType: DeciderQuestionType.score,
        legend: legend,
      );
    }

    final input = DeciderInput(EmbeddingInput.text('the answer'));

    test('a noul question takes no and yes, with or without texts', () async {
      for (final noul in [
        [DeciderOption('no'), DeciderOption('yes')],
        [
          DeciderOption('no', description: 'Not urgent'),
          DeciderOption('yes', description: 'Urgent'),
        ],
      ]) {
        final model = _FakeModel(spec, types: all);
        final decider = await model.createDecider(
          question: 'Urgent?',
          options: noul,
          questionType: DeciderQuestionType.noul,
        );
        model.sessions.single.reply = noulAnswer();
        expect(model.sessions.single.request.options.map((o) => o.id), [
          'no',
          'yes',
        ]);
        expect(decider.options.map((o) => o.id), ['no', 'yes']);
        expect((await decider.choose(input)).choice, 'yes');
      }
    });

    test('a noul question without options reaches the session with none, '
        'nothing added', () async {
      final model = _FakeModel(spec, types: all);
      final decider = await model.createDecider(
        question: 'Urgent?',
        questionType: DeciderQuestionType.noul,
      );
      model.sessions.single.reply = noulAnswer();
      expect(model.sessions.single.request.options, isEmpty);
      expect(decider.options, isEmpty);
      expect((await decider.choose(input)).choice, 'yes');
    });

    test('a score question takes its levels; the request carries them and '
        'the candidates are their ids', () async {
      final model = _FakeModel(spec, types: all);
      final decider = await model.createDecider(
        question: 'How helpful?',
        options: levels,
        questionType: DeciderQuestionType.score,
      );
      final session = model.sessions.single;
      expect(session.request.options.map((o) => o.description), [
        'Wrong',
        'Partly right',
        'Right',
      ]);
      session.reply = scoreAnswer({
        '0': 'Wrong',
        '1': 'Partly right',
        '2': 'Right',
      });
      final answer = await decider.choose(input);
      expect(answer.legend, {'0': 'Wrong', '1': 'Partly right', '2': 'Right'});
      expect(session.lastCandidates, ['0', '1', '2']);
    });

    test('a score level keeps its examples', () async {
      final model = _FakeModel(spec, types: all);
      await model.createDecider(
        question: 'How helpful?',
        options: [
          DeciderOption(
            '0',
            description: 'Wrong',
            examples: [EmbeddingInput.text('no')],
          ),
          DeciderOption('1', description: 'Right'),
        ],
        questionType: DeciderQuestionType.score,
      );
      expect(
        model.sessions.single.request.options.first.examples,
        hasLength(1),
      );
    });

    test('a score question without options is accepted: the provider\'s own '
        'levels, no legend check', () async {
      final model = _FakeModel(spec, types: all);
      final decider = await model.createDecider(
        question: 'How helpful?',
        questionType: DeciderQuestionType.score,
      );
      final session = model.sessions.single;
      expect(session.request.options, isEmpty);
      expect(decider.options, isEmpty);
      session.reply = scoreAnswer({'0': 'Bad', '1': 'Good'});
      expect((await decider.choose(input)).legend, {'0': 'Bad', '1': 'Good'});
      session.reply = scoreAnswer({'0': 'Wrong', '1': 'Right', '2': 'Great'});
      expect((await decider.choose(input)).legend, hasLength(3));
      expect(model.isClosed, isFalse);
    });

    group('maxLevels', () {
      test('bounds the levels when maxOptions is null', () async {
        final model = _FakeModel(
          spec,
          types: all,
          maxOptions: null,
          maxLevels: 2,
        );
        await expectLater(
          model.createDecider(
            question: 'How helpful?',
            options: levels,
            questionType: DeciderQuestionType.score,
          ),
          throwsArgumentError,
        );
        expect(model.opened, 0);
      });
    });

    group('the messages say what is wrong', () {
      Future<Object?> refusal(
        DeciderQuestionType type,
        List<DeciderOption> given,
      ) async {
        try {
          await _FakeModel(
            spec,
            types: all,
          ).createDecider(question: 'Q?', options: given, questionType: type);
        } on ArgumentError catch (e) {
          return e.message;
        }
        return null;
      }

      test(
        'a score level with another id names its index and both ids',
        () async {
          expect(
            await refusal(DeciderQuestionType.score, [
              DeciderOption('0', description: 'a'),
              DeciderOption('2', description: 'b'),
            ]),
            allOf(contains('options[1]'), contains('"2"'), contains('"1"')),
          );
        },
      );

      test('a score level without a text names its index', () async {
        expect(
          await refusal(DeciderQuestionType.score, [
            DeciderOption('0', description: 'a'),
            DeciderOption('1'),
          ]),
          allOf(contains('options[1]'), contains('description')),
        );
      });

      test('one score level says how many it got', () async {
        expect(
          await refusal(DeciderQuestionType.score, [
            DeciderOption('0', description: 'a'),
          ]),
          allOf(contains('at least two'), contains('1')),
        );
      });

      test('a noul says what it was given', () async {
        expect(
          await refusal(DeciderQuestionType.noul, [
            DeciderOption('yes'),
            DeciderOption('no'),
          ]),
          allOf(contains('[yes, no]'), contains('order')),
        );
      });
    });

    group('a description with a bound a score question cannot meet', () {
      for (final (why, maxOptions, maxLevels) in [
        ('maxLevels 1', 8, 1),
        ('maxOptions 1 and no maxLevels', 1, null),
      ]) {
        test('$why is refused when score is listed', () {
          expect(
            () => DecisionModelDescription(
              questionTypes: all,
              maxInputTokens: 256,
              backends: {PreferredBackend.cpu},
              maxOptions: maxOptions,
              maxLevels: maxLevels,
            ),
            throwsA(
              isA<ArgumentError>().having(
                (e) => e.message,
                'message',
                contains('two levels'),
              ),
            ),
          );
        });
      }

      test('maxOptions 1 is fine without score', () {
        DecisionModelDescription(
          questionTypes: {DeciderQuestionType.choice},
          maxInputTokens: 256,
          backends: {PreferredBackend.cpu},
          maxOptions: 1,
        );
      });

      test('a bound below 1 says which', () {
        expect(
          () => DecisionModelDescription(
            questionTypes: {DeciderQuestionType.choice},
            maxInputTokens: 256,
            backends: {PreferredBackend.cpu},
            maxOptions: 0,
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              isNotEmpty,
            ),
          ),
        );
      });
    });

    test('an empty-string description is refused by the option, and by the '
        'section parser as before', () {
      expect(() => DeciderOption('1', description: ''), throwsArgumentError);
      expect(
        () => DecisionSection.parse(
          jsonEncode({
            'contract_version': decisionContractVersion,
            'type': 'score',
            'question': 'Q?',
            'options': [
              {'id': '0', 'description': 'a'},
              {'id': '1', 'description': ''},
            ],
            'none_option': null,
            'scoring': 'unique_prefix',
            'terminator': '<end_of_turn>',
            'scored_lengths': [1, 1],
            'temperature': 1.0,
            'abstain_rule': null,
            'abstain_below': null,
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('non-empty string'),
          ),
        ),
      );
    });

    group('maxOptions', () {
      test('bounds the levels of a score question, saying so', () async {
        final model = _FakeModel(spec, types: all, maxOptions: 2);
        await expectLater(
          model.createDecider(
            question: 'How helpful?',
            options: levels,
            questionType: DeciderQuestionType.score,
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('levels'),
            ),
          ),
        );
        expect(model.opened, 0);
      });

      test('bounds the options of a choice question, as before', () async {
        final model = _FakeModel(spec, types: all, maxOptions: 2);
        await expectLater(
          model.createDecider(
            question: 'Who?',
            options: [for (var i = 0; i < 3; i++) DeciderOption('o$i')],
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('options Laya S256 takes'),
            ),
          ),
        );
      });

      test('maxLevels bounds the levels instead of maxOptions', () async {
        final tight = _FakeModel(
          spec,
          types: all,
          maxOptions: 10,
          maxLevels: 2,
        );
        await expectLater(
          tight.createDecider(
            question: 'How helpful?',
            options: levels,
            questionType: DeciderQuestionType.score,
          ),
          throwsA(
            isA<ArgumentError>().having(
              (e) => e.message,
              'message',
              contains('2 levels'),
            ),
          ),
        );
        final wide = _FakeModel(spec, types: all, maxOptions: 1, maxLevels: 3);
        await wide.createDecider(
          question: 'How helpful?',
          options: levels,
          questionType: DeciderQuestionType.score,
        );
        expect(wide.opened, 1);
      });

      test('maxLevels does not bound a choice question', () async {
        final model = _FakeModel(spec, types: all, maxOptions: 3, maxLevels: 2);
        await model.createDecider(
          question: 'Who?',
          options: [for (var i = 0; i < 3; i++) DeciderOption('o$i')],
        );
        expect(model.opened, 1);
      });

      test('a maxLevels below 1 is refused', () {
        for (final bad in [0, -1]) {
          expect(
            () => DecisionModelDescription(
              questionTypes: all,
              maxInputTokens: 256,
              backends: {PreferredBackend.cpu},
              maxLevels: bad,
            ),
            throwsArgumentError,
          );
        }
      });

      test('does not bound a noul question\'s two answers', () async {
        final model = _FakeModel(
          spec,
          types: {DeciderQuestionType.noul},
          maxOptions: 1,
        );
        await model.createDecider(
          question: 'Urgent?',
          options: [DeciderOption('no'), DeciderOption('yes')],
          questionType: DeciderQuestionType.noul,
        );
        expect(model.opened, 1);
      });
    });

    final refused = <String, (DeciderQuestionType, List<DeciderOption>)>{
      'a noul with yes before no': (
        DeciderQuestionType.noul,
        [DeciderOption('yes'), DeciderOption('no')],
      ),
      'a noul with one option': (
        DeciderQuestionType.noul,
        [DeciderOption('no')],
      ),
      'a noul with a third option': (
        DeciderQuestionType.noul,
        [DeciderOption('no'), DeciderOption('yes'), DeciderOption('maybe')],
      ),
      'a score whose levels skip one': (
        DeciderQuestionType.score,
        [
          DeciderOption('0', description: 'a'),
          DeciderOption('2', description: 'b'),
        ],
      ),
      'a score whose levels start at 1': (
        DeciderQuestionType.score,
        [
          DeciderOption('1', description: 'a'),
          DeciderOption('2', description: 'b'),
        ],
      ),
      'a score whose levels are not numbers': (
        DeciderQuestionType.score,
        [
          DeciderOption('a', description: 'a'),
          DeciderOption('b', description: 'b'),
        ],
      ),
      'a score whose levels are out of order': (
        DeciderQuestionType.score,
        [
          DeciderOption('1', description: 'b'),
          DeciderOption('0', description: 'a'),
        ],
      ),
      'a score level without a text': (
        DeciderQuestionType.score,
        [DeciderOption('0', description: 'a'), DeciderOption('1')],
      ),
      'a score with one level': (
        DeciderQuestionType.score,
        [DeciderOption('0', description: 'a')],
      ),
    };
    for (final MapEntry(key: why, value: (type, given)) in refused.entries) {
      test('$why is an ArgumentError, before any session', () async {
        final model = _FakeModel(spec, types: all);
        await expectLater(
          model.createDecider(
            question: 'Q?',
            options: given,
            questionType: type,
          ),
          throwsArgumentError,
        );
        expect(model.opened, 0);
      });
    }

    group('a score answer\'s legend is checked against the levels', () {
      final other = <String, Map<String, String>>{
        'another text': {'0': 'Wrong', '1': 'Mostly right', '2': 'Right'},
        'another count': {'0': 'Wrong', '1': 'Partly right'},
        'an extra level': {
          '0': 'Wrong',
          '1': 'Partly right',
          '2': 'Right',
          '3': 'Great',
        },
      };
      final says = <String, List<String>>{
        'another text': ['level "1"', 'Mostly right', 'Partly right'],
        'another count': ['2 levels', '3'],
        'an extra level': ['4 levels', '3'],
      };
      for (final MapEntry(key: why, value: legend) in other.entries) {
        test('$why is a StateError and the model stays open', () async {
          final model = _FakeModel(spec, types: all);
          final decider = await model.createDecider(
            question: 'How helpful?',
            options: levels,
            questionType: DeciderQuestionType.score,
          );
          model.sessions.single.reply = scoreAnswer(legend);
          await expectLater(
            decider.choose(input),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                allOf([
                  contains('Laya S256'),
                  for (final part in says[why]!) contains(part),
                ]),
              ),
            ),
          );
          expect(model.isClosed, isFalse);
          expect(decider.isClosed, isFalse);
          // Both still serve.
          model.sessions.single.reply = scoreAnswer({
            '0': 'Wrong',
            '1': 'Partly right',
            '2': 'Right',
          });
          expect((await decider.choose(input)).choice, '0');
          expect(
            await model.createDecider(
              question: 'Again?',
              options: levels,
              questionType: DeciderQuestionType.score,
            ),
            isA<Decider>(),
          );
        });
      }

      test(
        'a cancel during the answer wins over a mismatched legend',
        () async {
          final model = _FakeModel(spec, types: all);
          final decider = await model.createDecider(
            question: 'How helpful?',
            options: levels,
            questionType: DeciderQuestionType.score,
          );
          final token = CancelToken();
          final session = model.sessions.single;
          session.answerHook = () async {
            token.cancel();
          };
          session.reply = scoreAnswer({'0': 'Bad', '1': 'Good'});
          await expectLater(
            decider.choose(input, cancelToken: token),
            throwsA(isA<DeciderCancelledException>()),
          );
          expect(model.isClosed, isFalse);
        },
      );

      test('a provider that ignores the request\'s levels and answers with '
          'its own file\'s is refused when they differ, and passes when '
          'they are equal', () async {
        const file = {'0': 'Bad', '1': 'Good'};
        final differs = _FakeModel(spec, types: all);
        final decider = await differs.createDecider(
          question: 'How helpful?',
          options: levels,
          questionType: DeciderQuestionType.score,
        );
        differs.sessions.single.reply = scoreAnswer(file);
        await expectLater(decider.choose(input), throwsStateError);

        final same = _FakeModel(spec, types: all);
        final matching = await same.createDecider(
          question: 'How helpful?',
          options: [
            DeciderOption('0', description: 'Bad'),
            DeciderOption('1', description: 'Good'),
          ],
          questionType: DeciderQuestionType.score,
        );
        same.sessions.single.reply = scoreAnswer(file);
        expect((await matching.choose(input)).legend, file);
      });
    });

    test('createDecider\'s verdict on a section\'s options is the section '
        'parser\'s', () async {
      // The same option lists, as the role is given them and as a section
      // lists them: one answer space, one rule. (Empty options are outside
      // the parser: a section always lists its options.)
      final cases = <(DeciderQuestionType, List<(String, String?)>)>[
        (DeciderQuestionType.noul, [('no', null), ('yes', null)]),
        (DeciderQuestionType.noul, [('yes', null), ('no', null)]),
        (DeciderQuestionType.noul, [('no', null)]),
        (DeciderQuestionType.noul, [('no', 'n'), ('yes', 'y'), ('x', null)]),
        (DeciderQuestionType.score, [('0', 'a'), ('1', 'b')]),
        (DeciderQuestionType.score, [('0', 'a'), ('1', 'b'), ('2', 'c')]),
        (DeciderQuestionType.score, [('0', 'a')]),
        (DeciderQuestionType.score, [('0', null)]),
        (DeciderQuestionType.score, [('0', 'a'), ('1', null)]),
        (DeciderQuestionType.score, [('0', 'a'), ('2', 'c')]),
        (DeciderQuestionType.score, [('1', 'a'), ('2', 'c')]),
        (DeciderQuestionType.score, [('1', 'b'), ('0', 'a')]),
        (DeciderQuestionType.score, [('a', 'a'), ('b', 'b')]),
      ];
      var taken = 0;
      for (final (type, given) in cases) {
        DecisionSection section() => DecisionSection.parse(
          jsonEncode({
            'contract_version': decisionContractVersion,
            'type': type.name,
            'question': 'Q?',
            'options': [
              for (final (id, text) in given) {'id': id, 'description': ?text},
            ],
            'none_option': null,
            'scoring': 'unique_prefix',
            'terminator': '<end_of_turn>',
            'scored_lengths': List.filled(given.length, 1),
            'temperature': 1.0,
            'abstain_rule': null,
            'abstain_below': null,
          }),
        );
        var sectionTakes = true;
        try {
          section();
        } on FormatException {
          sectionTakes = false;
        }
        var roleTakes = true;
        try {
          await _FakeModel(spec, types: all).createDecider(
            question: 'Q?',
            options: [
              for (final (id, text) in given)
                DeciderOption(id, description: text),
            ],
            questionType: type,
          );
        } on ArgumentError {
          roleTakes = false;
        }
        expect(roleTakes, sectionTakes, reason: '${type.name} $given');
        if (sectionTakes) taken++;
      }
      // Not vacuous: some lists are taken, some are refused.
      expect(taken, 3);
    });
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
  _FakeModel(
    this.spec, {
    Set<DeciderQuestionType> types = const {DeciderQuestionType.choice},
    int? maxOptions = 8,
    int? maxLevels,
  }) : description = DecisionModelDescription(
         questionTypes: types,
         maxInputTokens: 256,
         backends: {PreferredBackend.cpu},
         maxOptions: maxOptions,
         maxLevels: maxLevels,
       );

  @override
  final DecisionModelSpec spec;

  @override
  final DecisionModelDescription description;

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

  /// The candidates of the last request answered.
  List<String>? lastCandidates;

  @override
  Future<DeciderAnswer> answer(
    DeciderRequest request, {
    CancelToken? cancelToken,
  }) async {
    lastCandidates = request.candidates;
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
