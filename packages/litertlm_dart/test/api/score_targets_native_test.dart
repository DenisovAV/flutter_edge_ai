// Engine.scoreTargets(sessionPerTarget: true) on a real model whose file
// declares linear attention state (LFM2, LFM2.5, Qwen 3.5), opt-in. What a
// LiteTune `fresh_engine` decision needs: each target scored in a fresh
// session on one engine scores as on an engine of its own, and as alone.
//
//   LITERTLM_SCORE_MODEL       the .litertlm (CPU)
//   LITERTLM_SCORE_ROWS        LiteTune prepare rows (.jsonl): each row's
//                              `prompt` is a decision prompt
//   LITERTLM_SCORE_N           rows to score (default 5)
//   LITERTLM_SCORE_ENGINE_ROWS of them, rows also scored on an engine per
//                              target (default 2)
//   LITERTLM_SCORE_TERMINATOR  what follows each option id (default
//                              `<|im_end|>`); a target is the first token of
//                              `no`/`yes` + it
//   LITERTLM_SCORE_EXPECTED    optional: a JSON object whose `rows` hold, per
//                              row, `rendered` and `scores` (one list per
//                              target), e.g. litert-lm's Python API on the
//                              same file; asserted within
//   LITERTLM_SCORE_TOL         nats per token (default 1e-9)
//   LITERTLM_SCORE_THREADS     the CPU thread count (default LiteRT-LM's)
//
// Prints what each row scored, for the record.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:litertlm_dart/internal_io.dart' show engineRenderUserMessage;
import 'package:litertlm_dart/litertlm_dart.dart';
import 'package:test/test.dart';

final _env = Platform.environment;

String? _file(String name) {
  final value = _env[name];
  return value != null && value.isNotEmpty && File(value).existsSync()
      ? value
      : null;
}

void _record(String line) =>
    // ignore: avoid_print
    print('RESULT score_targets_native $line');

void main() {
  final model = _file('LITERTLM_SCORE_MODEL');
  final rowsPath = _file('LITERTLM_SCORE_ROWS');
  final skip = model == null || rowsPath == null
      ? 'LITERTLM_SCORE_MODEL and LITERTLM_SCORE_ROWS'
      : null;
  final n = int.parse(_env['LITERTLM_SCORE_N'] ?? '5');
  final engineRows = int.parse(_env['LITERTLM_SCORE_ENGINE_ROWS'] ?? '2');
  final terminator = _env['LITERTLM_SCORE_TERMINATOR'] ?? '<|im_end|>';
  final expectedPath = _file('LITERTLM_SCORE_EXPECTED');
  final tol = double.parse(_env['LITERTLM_SCORE_TOL'] ?? '1e-9');
  final threads = int.tryParse(_env['LITERTLM_SCORE_THREADS'] ?? '');

  Future<Engine> engine() => Engine.create(
    EngineConfig(
      modelPath: model!,
      backend: Backend.cpu(threadCount: threads),
    ),
  );

  test(
    'a session per target scores as alone and as on an engine of its own; '
    'a rewind between targets is refused',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 20)),
    () async {
      final rows = [
        for (final line in File(rowsPath!).readAsLinesSync().take(n))
          if (line.trim().isNotEmpty)
            (jsonDecode(line) as Map<String, Object?>)['prompt']! as String,
      ];
      final expected = expectedPath == null
          ? null
          : ((jsonDecode(File(expectedPath).readAsStringSync())
                        as Map<String, Object?>)['rows']!
                    as List)
                .cast<Map<String, Object?>>();
      expect(rows, isNotEmpty, reason: '$rowsPath holds no row');
      if (expected != null) {
        expect(
          expected.length,
          greaterThanOrEqualTo(rows.length),
          reason: '$expectedPath holds fewer rows than are scored',
        );
      }
      final e = await engine();
      final rendered = <String>[];
      final scored = <List<double>>[];
      late final List<String> targets;
      try {
        targets = [
          for (final id in ['no', 'yes'])
            await e.detokenize([(await e.tokenize('$id$terminator')).first]),
        ];
        expect(
          () => e.scoreTargets('p', targets),
          throwsA(
            isA<UnsupportedError>().having(
              (x) => x.message,
              'message',
              contains('linear attention state'),
            ),
          ),
          reason: 'the model must declare linear attention state',
        );
        var largest = 0.0;
        for (var i = 0; i < rows.length; i++) {
          final prompt = await engineRenderUserMessage(e, rows[i]);
          rendered.add(prompt);
          List<double> firsts(ScoringRun run) => [
            for (final t in run.tokenScores) t.single,
          ];
          final run = firsts(
            await e.scoreTargets(prompt, targets, sessionPerTarget: true),
          );
          final reversed = firsts(
            await e.scoreTargets(
              prompt,
              targets.reversed.toList(),
              sessionPerTarget: true,
            ),
          ).reversed.toList();
          final alone = [
            for (final t in targets)
              firsts(
                await e.scoreTargets(prompt, [t], sessionPerTarget: true),
              ).single,
          ];
          expect(run, alone, reason: 'row $i: in one run vs alone');
          expect(reversed, alone, reason: 'row $i: reversed vs alone');
          scored.add(run);
          final want = expected?[i];
          if (want != null) {
            expect(prompt, want['rendered'], reason: 'row $i: rendering');
            final scores = (want['scores']! as List)
                .map((t) => ((t as List).single as num).toDouble())
                .toList();
            expect(scores, hasLength(run.length), reason: 'row $i: targets');
            for (var k = 0; k < run.length; k++) {
              largest = math.max(largest, (run[k] - scores[k]).abs());
            }
          }
          _record(
            'row=$i scores=$run${want == null ? '' : ' expected=${want['scores']}'}',
          );
        }
        if (expected != null) {
          _record('max |nats - expected|=$largest tol=$tol');
          expect(largest, lessThanOrEqualTo(tol));
        }
      } finally {
        await e.close();
      }
      // An engine per target, LiteTune's own `fresh_engine`.
      for (var i = 0; i < math.min(engineRows, rendered.length); i++) {
        final own = <double>[];
        for (final t in targets) {
          final fresh = await engine();
          try {
            own.add(
              (await fresh.scoreTargets(rendered[i], [
                t,
              ], sessionPerTarget: true)).tokenScores.single.single,
            );
          } finally {
            await fresh.close();
          }
        }
        _record(
          'row=$i engine-per-target=$own session-per-target=${scored[i]}',
        );
        expect(own, scored[i], reason: 'row $i: engine per target');
      }
    },
  );
}
