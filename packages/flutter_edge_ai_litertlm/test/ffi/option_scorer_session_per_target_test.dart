// The LiteRT-LM option scorer of a decision litetune scored with method
// `fresh_engine`: after `useSessionPerTarget` every scoring run, the
// self-check's included, asks the engine for a session per target, and a
// rewind decision keeps one rewound session, refused on a model with linear
// attention state. Over a fake client; the native scoring itself is
// litertlm_dart's test/api/score_targets_native_test.dart.
// The decider SPI (OptionScorer, DeciderUnsupportedException) is
// @experimental; openOptionScorer is @protected (core's decider calls it).
// ignore_for_file: experimental_member_use, invalid_use_of_protected_member

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/ffi_inference_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:litertlm_dart/internal_io.dart'
    show CancelSignal, LiteRtLmFfiClient, ScoringRun, ScoringStops;

import 'ffi_test_support.dart';

/// Words, single white-space characters and single other characters, each
/// one token: the self-check's two prompts then differ in their
/// second-to-last token alone (`model` and `user`).
final _pieces = RegExp(r'\w+|\s|[^\w\s]');

/// A client that tokenises with [_pieces] and scores without a model. A
/// target's score depends on the prompt as the self-check needs: the pair
/// and the control prompt each score differently. [rewindShift] is what a
/// rewind adds to every target after the first, as LFM2's unrestored state
/// does; a session per target scores each as alone unless [sessionShift].
final class _Client extends LiteRtLmFfiClient {
  _Client({this.rewindShift = 0, this.sessionShift = 0});

  final double rewindShift;

  /// What a session per target adds to every target after the first, as an
  /// engine whose sessions carried state into the next would.
  final double sessionShift;
  final _ids = <String, int>{};
  final _texts = <int, String>{};

  /// `sessionPerTarget` of every scoring run, in order.
  final runs = <bool>[];

  int _id(String piece) => _ids.putIfAbsent(piece, () {
    final id = _ids.length + 1;
    _texts[id] = piece;
    return id;
  });

  @override
  Future<List<int>> tokenIds(String text) async => [
    for (final m in _pieces.allMatches(text)) _id(m[0]!),
  ];

  @override
  Future<String> detokenizeIds(List<int> ids) async =>
      ids.map((id) => _texts[id]!).join();

  static double alone(String prompt, String target) =>
      -1.0 -
      (prompt.endsWith('user\n') ? 0.3 : 0) -
      (prompt.contains('Reply') ? 0.2 : 0) -
      target.length * 0.01;

  @override
  Future<ScoringRun> scoreTargets(
    String prompt,
    List<String> targets, {
    CancelSignal? cancelSignal,
    ScoringStops? stops,
    bool sessionPerTarget = false,
  }) async {
    runs.add(sessionPerTarget);
    return ScoringRun(
      tokenScores: [
        for (var i = 0; i < targets.length; i++)
          [
            alone(prompt, targets[i]) -
                (i == 0
                    ? 0
                    : sessionPerTarget
                    ? sessionShift
                    : rewindShift),
          ],
      ],
      prefillTime: Duration.zero,
      scoreTime: Duration.zero,
    );
  }
}

/// A model over [client]; [linearAttentionState] as the model file says.
FfiInferenceModel _model(
  _Client client, {
  ModelType modelType = ModelType.general,
  bool? linearAttentionState = true,
}) => ffiModelForClient(
  ffiClient: client,
  maxTokens: 1024,
  modelType: modelType,
  activeBackend: PreferredBackend.cpu,
  linearAttentionState: linearAttentionState,
  onClose: () {},
);

void main() {
  const targets = ['no', 'yes'];
  const prompt =
      '<|im_start|>user\nA state.<|im_end|>\n<|im_start|>assistant\n';

  group('in a release build (no self-check)', () {
    setUp(() => liteRtLmScoringReleaseMode = true);
    tearDown(() => liteRtLmScoringReleaseMode = false);

    test('a scorer rewinds one session until asked otherwise', () async {
      final client = _Client();
      final scorer = await _model(
        client,
        linearAttentionState: false,
      ).openOptionScorer();
      await scorer.prepare(targets);
      await scorer.score(prompt, targets);
      expect(client.runs, [false]);
      await scorer.close();
    });

    test('after useSessionPerTarget every run scores a session per '
        'target', () async {
      final client = _Client();
      final scorer = await _model(client).openOptionScorer();
      await scorer.useSessionPerTarget();
      await scorer.prepare(targets);
      await scorer.score(prompt, targets);
      await scorer.score(prompt, targets);
      expect(client.runs, [true, true]);
      await scorer.close();
    });

    test('a Qwen 3.5 model scores a session per target', () async {
      final client = _Client();
      final scorer = await _model(
        client,
        modelType: ModelType.qwen35,
      ).openOptionScorer();
      await scorer.useSessionPerTarget();
      await scorer.prepare(targets);
      await scorer.score(prompt, targets);
      expect(client.runs, [true]);
      await scorer.close();
    });

    for (final (state, reason) in [
      (true, 'linear attention state, which a rewind cannot restore'),
      (null, 'could not be read'),
    ]) {
      test('prepare refuses a rewind decision with the reason, before '
          'anything native: linear attention state $state', () async {
        final client = _Client();
        final scorer = await _model(
          client,
          linearAttentionState: state,
        ).openOptionScorer();
        await expectLater(
          scorer.prepare(targets),
          throwsA(
            isA<DeciderUnsupportedException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains(reason),
                contains('re-export the decision with LiteTune'),
                contains('fresh_engine'),
                // litertlm_dart's parameter, which an app cannot set.
                isNot(contains('sessionPerTarget')),
              ),
            ),
          ),
        );
        expect(client.runs, isEmpty);
        await scorer.close();
      });
    }

    test('a model whose state could not be read scores a session per '
        'target', () async {
      final client = _Client();
      final scorer = await _model(
        client,
        linearAttentionState: null,
      ).openOptionScorer();
      await scorer.useSessionPerTarget();
      await scorer.prepare(targets);
      await scorer.score(prompt, targets);
      expect(client.runs, [true]);
      await scorer.close();
    });

    test('a closed scorer refuses it as closed', () async {
      final scorer = await _model(_Client()).openOptionScorer();
      await scorer.close();
      await expectLater(scorer.useSessionPerTarget(), throwsStateError);
    });
  });

  group('in a debug build (the self-check runs)', () {
    test('on a model with linear attention state the self-check of a rewind '
        'scorer is refused as unsupported, and nothing native ran', () async {
      final client = _Client();
      final scorer = await _model(client).openOptionScorer();
      await expectLater(
        scorer.prepare(targets),
        throwsA(
          isA<DeciderUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains('linear attention state'),
          ),
        ),
      );
      expect(client.runs, isEmpty);
      await scorer.close();
    });

    test('the self-check of a session-per-target scorer scores every run '
        'with a session per target, and passes where a rewind would '
        'not', () async {
      final client = _Client(rewindShift: 0.5);
      final model = _model(client);
      final scorer = await model.openOptionScorer();
      await scorer.useSessionPerTarget();
      await scorer.prepare(targets);
      expect(model.scoringChecked, isTrue);
      expect(client.runs, isNotEmpty);
      expect(client.runs, everyElement(isTrue));
      final run = await scorer.score(prompt, targets);
      expect(run.tokenScores, [
        [_Client.alone(prompt, 'no')],
        [_Client.alone(prompt, 'yes')],
      ]);
      await scorer.close();
    });

    test('on a model that rewinds wrongly a rewind scorer is refused by its '
        'own check, and the session-per-target check is not the rewind '
        'one', () async {
      final client = _Client(rewindShift: 0.5);
      final model = _model(client, linearAttentionState: false);
      final rewinding = await model.openOptionScorer();
      await expectLater(
        rewinding.prepare(targets),
        throwsA(
          isA<DeciderUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains('rewinding between targets changes their scores'),
          ),
        ),
      );
      await rewinding.close();
      final runsBefore = client.runs.length;
      final fresh = await model.openOptionScorer();
      await fresh.useSessionPerTarget();
      await fresh.prepare(targets);
      expect(client.runs.sublist(runsBefore), everyElement(isTrue));
      await fresh.close();
    });

    test('a session-per-target scorer whose sessions carry state into the '
        'next is refused by its check, which says so', () async {
      final client = _Client(sessionShift: 0.5);
      final scorer = await _model(client).openOptionScorer();
      await scorer.useSessionPerTarget();
      await expectLater(
        scorer.prepare(targets),
        throwsA(
          isA<DeciderUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains('the sessions before a target\'s own change its scores'),
          ),
        ),
      );
      await scorer.close();
    });

    test('a rewind check that passed is not taken for the session-per-target '
        'one: that one runs for itself', () async {
      final client = _Client();
      final model = _model(client, linearAttentionState: false);
      final rewinding = await model.openOptionScorer();
      await rewinding.prepare(targets);
      expect(client.runs, everyElement(isFalse));
      await rewinding.close();
      final runsBefore = client.runs.length;
      final fresh = await model.openOptionScorer();
      await fresh.useSessionPerTarget();
      await fresh.prepare(targets);
      expect(client.runs.sublist(runsBefore), isNotEmpty);
      expect(client.runs.sublist(runsBefore), everyElement(isTrue));
      await fresh.close();
    });

    test('each way keeps its own check: one that passed is not run again, and '
        'one that failed is', () async {
      Future<int> prepare(
        FfiInferenceModel model,
        _Client client, {
        required bool sessionPerTarget,
        required bool passes,
      }) async {
        final runsBefore = client.runs.length;
        final scorer = await model.openOptionScorer();
        if (sessionPerTarget) await scorer.useSessionPerTarget();
        await expectLater(
          scorer.prepare(targets),
          passes ? completes : throwsA(isA<DeciderUnsupportedException>()),
        );
        await scorer.close();
        return client.runs.length - runsBefore;
      }

      for (final failingPerTarget in [false, true]) {
        final client = failingPerTarget
            ? _Client(sessionShift: 0.5)
            : _Client(rewindShift: 0.5);
        final model = _model(client, linearAttentionState: false);
        // The way that passes: checked once, for that way only.
        Future<int> passing() => prepare(
          model,
          client,
          sessionPerTarget: !failingPerTarget,
          passes: true,
        );
        // The way that fails: checked, and refused, every time.
        Future<int> refused() => prepare(
          model,
          client,
          sessionPerTarget: failingPerTarget,
          passes: false,
        );
        expect(await passing(), greaterThan(0));
        expect(await passing(), 0, reason: 'the check that passed is kept');
        expect(await refused(), greaterThan(0));
        expect(await refused(), greaterThan(0), reason: 'it runs again');
        expect(await passing(), 0, reason: 'the other way\'s stays');
      }
    });
  });
}
