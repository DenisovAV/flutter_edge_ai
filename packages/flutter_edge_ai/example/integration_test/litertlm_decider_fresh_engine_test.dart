// InferenceModel.createDecider on a LiteTune `fresh_engine` decision (LFM2,
// LFM2.5, Qwen 3.5: models whose state a rewind does not restore), on the real
// model: each option scored in a fresh session of its own on the loaded
// engine.
//
// The pack is private, so it is not in the repository. Stage a directory
// holding:
//   model.litertlm  a decision bundle whose litetune.decision section says
//                   "method": "fresh_engine"
//   rows.jsonl      LiteTune prepare rows: each row's `prompt` is the rendered
//                   decision prompt; the decider's input is the text before
//                   "\n\nQuestion:"
//   expected.json   optional: the most probable option's probability per row
//                   (for a Noul decision p(yes)), in row order, from the same
//                   native library scored with a session per option (e.g.
//                   litert-lm's Python API with this build's libLiteRtLm, or
//                   an engine per option); asserted to 1e-9
// as ~/models/decisions-fresh/<pack>/ (macOS, container Documents fallback),
// or name it with --dart-define=DECIDER_FRESH_PACK=<dir>. With no pack staged
// the suite is one skipped test that says so; a named pack that is not there
// fails.
//
// Against Google's litert-lm wheel the probabilities of a dynamic-int8 bundle
// differ by up to ~0.04 on this build (its CPU int8 arithmetic, not the
// decider: the same rows scored through Python with this build's library
// equal the decider's); a float32 twin agrees to ~1e-5. So expected.json must
// come from this build's library.
//
// Run (one model at a time):
//   flutter test integration_test/litertlm_decider_fresh_engine_test.dart -d macos
//
// openOptionScorer is @protected (core's decider calls it); this test calls
// it directly.
// ignore_for_file: experimental_member_use, invalid_use_of_protected_member
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'inference_test_helpers.dart' show registerTestEngines;
import 'local_model_file_io.dart' show macosStagedFilePath;

const _packDefine = String.fromEnvironment('DECIDER_FRESH_PACK');
const _rowsToRun = int.fromEnvironment('DECIDER_FRESH_N', defaultValue: 20);
const _questionMarker = '\n\nQuestion:';

/// The staged packs: each directory with a model.litertlm and rows.jsonl.
List<Directory> _packs() {
  final root = Directory(
    _packDefine.isNotEmpty
        ? _packDefine
        : macosStagedFilePath('decisions-fresh') ?? '',
  );
  if (_packDefine.isNotEmpty &&
      File('${root.path}/model.litertlm').existsSync()) {
    return [root];
  }
  if (!root.existsSync()) return const [];
  return [
    for (final d in root.listSync().whereType<Directory>())
      if (File('${d.path}/model.litertlm').existsSync() &&
          File('${d.path}/rows.jsonl').existsSync())
        d,
  ]..sort((a, b) => a.path.compareTo(b.path));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final packs = _packs();
  InferenceModel? active;

  tearDownAll(() async => active?.close());

  if (packs.isEmpty) {
    test(
      'a fresh_engine pack is staged',
      () => fail('no model.litertlm and rows.jsonl in $_packDefine'),
      skip: _packDefine.isEmpty
          ? 'no fresh_engine pack in ~/models/decisions-fresh/ (or the '
                'container\'s Documents/decisions-fresh/): stage one as the '
                'header of this file says'
          : null,
    );
  }

  for (final pack in packs) {
    final name = pack.uri.pathSegments.where((s) => s.isNotEmpty).last;
    test('$name: every row decided with a session per option', () async {
      await registerTestEngines();
      await FlutterEdgeAi.installModel(
        modelType: ModelType.general,
        fileType: ModelFileType.litertlm,
      ).fromFile('${pack.path}/model.litertlm').install();
      final model = active = await FlutterEdgeAi.getActiveModel(
        maxTokens: 1024,
        preferredBackend: PreferredBackend.cpu,
      );
      final section =
          jsonDecode((await model.readDecisionSection())!)
              as Map<String, Object?>;
      expect(section['method'], 'fresh_engine');
      final options = [
        for (final o in (section['options']! as List).cast<Map>())
          DeciderOption(o['id']! as String),
      ];

      // A rewind between options is refused on such a model, by name.
      final rewinding = await model.openOptionScorer();
      try {
        await expectLater(
          () async {
            await rewinding.prepare(const ['no', 'yes']);
            await rewinding.score('prompt', const ['no', 'yes']);
          }(),
          throwsA(
            isA<DeciderUnsupportedException>().having(
              (e) => e.message,
              'message',
              contains('linear attention state'),
            ),
          ),
        );
      } finally {
        await rewinding.close();
      }

      final created = Stopwatch()..start();
      final decider = await model.createDecider(
        question: section['question']! as String,
        options: options,
        calibration: const InferenceDeciderCalibration.fromModel(),
      );
      // ignore: avoid_print
      print(
        '[decider-fresh] $name createDecider ${created.elapsedMilliseconds} ms',
      );
      final expectedFile = File('${pack.path}/expected.json');
      final expected = expectedFile.existsSync()
          ? (jsonDecode(expectedFile.readAsStringSync()) as List).cast<num>()
          : null;
      final rows = File('${pack.path}/rows.jsonl')
          .readAsLinesSync()
          .where((l) => l.trim().isNotEmpty)
          .take(_rowsToRun)
          .toList();
      expect(rows, isNotEmpty, reason: 'rows.jsonl holds no row');
      if (expected != null) {
        expect(
          expected.length,
          greaterThanOrEqualTo(rows.length),
          reason: 'expected.json holds fewer rows than are decided',
        );
      }
      var largest = 0.0;
      var i = 0;
      try {
        for (final line in rows) {
          final prompt =
              (jsonDecode(line) as Map<String, Object?>)['prompt']! as String;
          final cut = prompt.indexOf(_questionMarker);
          expect(cut, greaterThan(0), reason: 'row $i has no question');
          final input = DeciderInput(
            EmbeddingInput.text(prompt.substring(0, cut)),
          );
          final watch = Stopwatch()..start();
          final answer = await decider.choose(input);
          final ms = watch.elapsedMilliseconds;
          final again = await decider.choose(input);
          expect(
            again.probabilities,
            answer.probabilities,
            reason: 'row $i: a repeated decision',
          );
          final p =
              answer.noul ?? answer.probabilities!.values.reduce(math.max);
          final want = expected?[i].toDouble();
          if (want != null) largest = math.max(largest, (p - want).abs());
          // ignore: avoid_print
          print(
            '[decider-fresh] $name row=$i p=$p'
            '${want == null ? '' : ' expected=$want'} ms=$ms',
          );
          i++;
        }
      } finally {
        await decider.close();
      }
      if (expected != null) {
        // ignore: avoid_print
        print('[decider-fresh] $name max |p - expected|=$largest');
        expect(largest, lessThanOrEqualTo(1e-9));
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  }
}
