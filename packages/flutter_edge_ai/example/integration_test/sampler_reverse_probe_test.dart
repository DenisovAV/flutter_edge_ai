/// LiteRT-LM #2080 retest from the other side: a stochastic first generation
/// must not fix the sampler of an engine either.
///
/// sampler_baking_2080_test.dart starts each engine greedy and checks that a
/// later stochastic session is not greedy. This starts stochastic:
///
///   Engine D, FIRST session STOCHASTIC (topK 64, temp 1.5, seed 7)  -> S
///   Engine D, the same request again                               -> S2
///   Engine D, LATER session GREEDY     (topK 1,  temp 0.8, seed 7)  -> Gd
///   a fresh engine, greedy first (topK 1, temp 0.8, seed 1)         -> G
///
///   each session its own sampler : S2 == S and Gd == G
///   fixed by the first generation: S2 != S (the random state carried on)
///                                  and Gd != G (still sampling)
///
/// Native `.litertlm`, CPU, from LiteRT-LM 0.20 (native-v0.20.0, C API 1.1).
///
/// Run: cd example && flutter test integration_test/sampler_reverse_probe_test.dart -d macos
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';

import 'inference_test_helpers.dart' show registerTestEngines;
import 'local_model_file_io.dart' show macosStagedFilePath;

String get _model => macosStagedFilePath('gemma-4-E2B-it.litertlm')!;

const _prompt =
    'Invent a name for a cosy coffee shop. Answer with the name only.';

Future<String> _gen(
  InferenceModel model, {
  required int topK,
  required double temperature,
  required int randomSeed,
}) async {
  final session = await model.openSession(
    temperature: temperature,
    topK: topK,
    randomSeed: randomSeed,
  );
  try {
    await session.addQueryChunk(const Message(text: _prompt, isUser: true));
    return (await session.getResponse()).trim();
  } finally {
    await session.close();
  }
}

Future<InferenceModel> _engine() => FlutterEdgeAi.getActiveModel(
  maxTokens: 1024,
  preferredBackend: PreferredBackend.cpu,
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await registerTestEngines();
    expect(
      File(_model).existsSync(),
      isTrue,
      reason: 'model missing at $_model',
    );
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.litertlm,
    ).fromFile(_model).install();
  });

  testWidgets('#2080 — a stochastic first generation fixes no later sampler', (
    _,
  ) async {
    final String g, s, gd;

    // Reference: what greedy looks like on an engine that starts greedy.
    final refEngine = await _engine();
    try {
      g = await _gen(refEngine, topK: 1, temperature: 0.8, randomSeed: 1);
    } finally {
      await refEngine.close();
    }

    // Stochastic first, greedy later, same engine. Every session on engine D
    // uses seed 7, so the only thing that changes is topK/temperature.
    final engineD = await _engine();
    String s2;
    try {
      s = await _gen(engineD, topK: 64, temperature: 1.5, randomSeed: 7);
      // Identical request to S: equal only when the session seeds its own
      // sampler.
      s2 = await _gen(engineD, topK: 64, temperature: 1.5, randomSeed: 7);
      gd = await _gen(engineD, topK: 1, temperature: 0.8, randomSeed: 7);
    } finally {
      await engineD.close();
    }
    // ignore: avoid_print
    print(
      '[probe] G  (greedy on a greedy-first engine) ="$g"\n'
      '[probe] S  (stochastic, engine D first)      ="$s"\n'
      '[probe] S2 (identical request to S)          ="$s2"\n'
      '[probe] Gd (greedy, engine D later)          ="$gd"',
    );

    // Control: if stochastic and greedy coincide on this prompt, nothing
    // below can be told apart.
    expect(
      s,
      isNot(equals(g)),
      reason:
          'INCONCLUSIVE: stochastic and greedy produced the same text on a '
          'fresh engine, so the two outcomes are indistinguishable here',
    );

    // An identical request on the same engine reproduces when each session
    // seeds its own sampler; under #2080 the random state carried on.
    expect(
      s2,
      equals(s),
      reason:
          'the same seeded request on engine D gave other text: the sampler '
          "of the engine's first generation carried its random state on "
          '(LiteRT-LM #2080)',
    );

    // Greedy is argmax: deterministic and seed independent. A later greedy
    // session that does not give the greedy answer did not get its sampler.
    expect(
      gd,
      equals(g),
      reason:
          'the greedy request on engine D did not decode greedily: the '
          "engine kept its first generation's stochastic sampler "
          '(LiteRT-LM #2080)',
    );
  }, timeout: const Timeout(Duration(minutes: 15)));
}
