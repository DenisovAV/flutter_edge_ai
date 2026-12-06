/// Web: does `@litert-lm/core` keep the sampler of an engine's first
/// generation for every later conversation (google-ai-edge/LiteRT-LM#2080)?
///
/// The web counterpart of sampler_baking_2080_test.dart, on litertlm_dart's
/// web `Engine` itself: one engine over Gemma 4 E2B's GPU export, four
/// conversations on it with the same prompt, in order greedy (topK 1), seeded
/// (topK 40, temperature 1.0, seed 7), the same seeded config again, and
/// greedy again; then the same four on a second engine as low-level sessions
/// (`Engine.createSession`, raw text in, decode out).
///
///   FIXED   : the two seeded replies are equal, they differ from greedy, and
///             the two greedy replies are equal (each conversation got its own)
///   PRESENT : a seeded reply equals the first greedy one (the engine kept the
///             sampler of its first generation)
///
/// The two greedy replies being equal shows greedy took effect; the two
/// seeded ones being equal shows the seed did, so a seeded reply that differs
/// from greedy is its own sampler, not chance.
///
/// The engine reads the model from its URL: no copy of the 2.34 GB file goes
/// into the page's storage. Each test prints one `[LATCH] <kind> VERDICT:` line
/// before asserting, and passes only on FIXED.
///
/// Run from packages/flutter_edge_ai/example (one GPU workload at a time):
///   chromedriver --port=4444 &
///   flutter drive --driver=test_driver/integration_test.dart \
///     --target=integration_test/litertlm_web_sampler_latch_test.dart \
///     -d web-server --browser-name=chrome \
///     [--dart-define=LLM_MODEL_URL=http://<host>/gemma-4-E2B-it-gpu.litertlm]
///
/// Everything that can fail sits inside the test body: under `flutter drive` a
/// throwing setUp is reported as "All tests passed" (AGENTS.md rule 6b).
@TestOn('chrome')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:litertlm_dart/litertlm_dart.dart';

import 'inference_test_helpers.dart' show kWebGemma4E2bUrl;
import 'registry_evidence_web.dart' show webEvidenceKey;

const _modelUrl = String.fromEnvironment(
  'LLM_MODEL_URL',
  defaultValue: kWebGemma4E2bUrl,
);

const _prompt = 'Invent a name for a new fruit and describe its taste.';

/// The tests that started (Rule 6b).
final _started = <int>{};

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a later conversation on one web engine gets its own sampler '
      '(LiteRT-LM#2080)', (tester) async {
    _started.add(0);
    await _measure('conversation', (engine, sampler) async {
      final conversation = await engine.createConversation(
        ConversationConfig(samplerConfig: sampler, maxOutputTokens: 48),
      );
      try {
        final reply = await conversation.sendMessage(Message.user(_prompt));
        return reply.text;
      } finally {
        await conversation.close();
      }
    });
  }, timeout: const Timeout(Duration(minutes: 20)));

  testWidgets('a later session on one web engine gets its own sampler '
      '(LiteRT-LM#2080)', (tester) async {
    _started.add(1);
    await _measure(
      'session',
      (engine, sampler) async {
        final session = await engine.createSession(
          SessionConfig(samplerConfig: sampler),
        );
        try {
          return await session.generateContent([
            const InputData.text(_sessionPrompt),
          ]);
        } finally {
          await session.close();
        }
      },
      // A session decodes until the context is full: a small one keeps the
      // four decodes short.
      maxNumTokens: 256,
    );
  }, timeout: const Timeout(Duration(minutes: 20)));

  // Rule 6b: under flutter drive a test that never ran reads as a pass.
  testWidgets('every test above started', (tester) async {
    expect(_started, hasLength(2));
  });
}

/// Raw text for a session, which applies no chat template.
const _sessionPrompt = 'Here are ten invented names for new fruits:\n1.';

/// Runs greedy, seeded, seeded, greedy through [generate] on one engine,
/// records the four texts and asserts each got its own sampler.
Future<void> _measure(
  String kind,
  Future<String> Function(Engine engine, SamplerConfig sampler) generate, {
  int? maxNumTokens,
}) async {
  // The page's module script sets window.litertLmReady when it runs, which
  // can be after the test body starts, and Engine.create does not wait for a
  // promise that is not there yet (litertlm_dart's _awaitRuntime reads the
  // module at once): a page that loads a model at start-up meets the same.
  final deadline = DateTime.now().add(const Duration(seconds: 60));
  while (globalContext['litertLmReady'].isUndefinedOrNull) {
    expect(
      DateTime.now().isBefore(deadline),
      isTrue,
      reason: 'the page never set window.litertLmReady (web/index.html)',
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  final engine = await Engine.create(
    EngineConfig(
      modelPath: _modelUrl,
      backend: const Backend.gpu(),
      maxNumTokens: maxNumTokens,
    ),
  );
  final String g1, s1, s2, g2;
  try {
    final greedy = SamplerConfig(topK: 1, topP: 1.0, temperature: 1.0);
    final seeded = SamplerConfig(
      topK: 40,
      topP: 1.0,
      temperature: 1.0,
      seed: 7,
    );
    g1 = (await generate(engine, greedy)).trim();
    s1 = (await generate(engine, seeded)).trim();
    s2 = (await generate(engine, seeded)).trim();
    g2 = (await generate(engine, greedy)).trim();
  } finally {
    await engine.close();
  }

  final verdict = s1 == g1 || s2 == g1
      ? 'PRESENT'
      : (s1 == s2 && g1 == g2 ? 'FIXED' : 'INCONCLUSIVE');
  final lines = [
    '[LATCH] $kind G1 (greedy, first generation)="$g1"',
    '[LATCH] $kind S1 (topK 40 seed 7)="$s1"',
    '[LATCH] $kind S2 (topK 40 seed 7)="$s2"',
    '[LATCH] $kind G2 (greedy)="$g2"',
    '[LATCH] $kind VERDICT: $verdict',
  ];
  // The record: test_driver/integration_test.dart prints these on the host
  // (written before the assertions, so a failed run keeps them too).
  final data = IntegrationTestWidgetsFlutterBinding.instance.reportData ??=
      <String, dynamic>{};
  for (final line in lines) {
    // ignore: avoid_print
    print(line);
    ((data[webEvidenceKey] ??= <String>[]) as List).add(line);
  }
  for (final reply in [g1, s1, s2, g2]) {
    expect(reply, isNotEmpty);
  }
  expect(g2, g1, reason: 'greedy did not take effect');
  expect(s2, s1, reason: 'the seed did not take effect');
  expect(
    s1,
    isNot(g1),
    reason:
        'the seeded $kind gave the greedy text: the engine kept the sampler '
        'of its first generation, or this prompt cannot tell them apart',
  );
}
