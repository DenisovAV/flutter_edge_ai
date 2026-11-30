/// Web integration test for the LiteRT-LM `.litertlm` inference path
/// (added in flutter_gemma 0.16.2, via `@litert-lm/core`).
///
/// Run with:
///   chromedriver --port=4444 &
///   cd example
///   flutter drive \
///     --driver=test_driver/integration_test.dart \
///     --target=integration_test/litertlm_web_test.dart \
///     -d web-server
///
/// `-d web-server`, not `-d chrome`: on Flutter 3.47.2 + Chrome 152 the chrome
/// device hangs on "Waiting for connection from debug service on Chrome" and
/// never reaches a test body. web-server is not a lesser mode here — the tests
/// run identically; only the debug attach differs. Verified by mutation: an
/// `expect(1, 2)` planted in the first test does turn the run red, so a green
/// result under web-server is a real one.
///
/// Nothing in CI runs this file (`.github/workflows/` has no web drive step),
/// so it can rot silently — re-run it by hand whenever the `@litert-lm/core`
/// pin in `example/web/index.html` moves.
///
/// Prerequisites:
///   * Chrome with WebGPU enabled (`chrome://flags/#enable-unsafe-webgpu`)
///   * ~2.4 GB free disk + network bandwidth for `gemma-4-E2B-it-gpu.litertlm`
///     (installed with `WebStorageMode.streaming`: it is over 2 GiB)
///   * Optional `HUGGINGFACE_TOKEN` if the upstream model becomes gated
///     (`--dart-define=HUGGINGFACE_TOKEN=hf_...`)
///
/// Why these tests and not the full 18 from `litertlm_ffi_test.dart`:
///   * Images and audio have their own suite, `web_multimodal_test.dart`, and
///     thinking `web_thinking_test.dart`.
///   * CPU/GPU/NPU is a single WebGPU/WASM backend (no choice to assert).
///   * LoRA throws UnsupportedError, exercised in the unit smoke
///     (`test/web/litert_lm_web_test.dart`).
///   * The storage-path check (`getWriteTargetPath`) is filesystem-only (no
///     path_provider on web).
@TestOn('chrome')
library;

import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtLmModels;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'inference_test_helpers.dart' show kWebGemma4E2bUrl, registerTestEngines;
import 'registry_evidence_web.dart';
import 'web_fresh_install.dart';

// A local copy keeps back-to-back runs off the network, e.g.
// --dart-define=WEB_MODEL_URL=http://127.0.0.1:8765/gemma-4-E2B-it-gpu.litertlm
const _webModelUrl = String.fromEnvironment(
  'WEB_MODEL_URL',
  defaultValue: kWebGemma4E2bUrl,
);

const _hfToken = String.fromEnvironment('HUGGINGFACE_TOKEN');

InferenceModel? _model;

/// Guards [registerTestEngines] so it can be called from every test body.
bool _enginesRegistered = false;

/// Every session here decodes greedily, as all of them did before
/// flutter_edge_ai 2.2 made the model's own sampler the default (#572). The
/// suite shares one engine, and LiteRT-LM keeps the sampler of an engine's
/// first generation (google-ai-edge/LiteRT-LM#2080), so pinning only some
/// sessions would pin nothing. Sampling on web is covered by
/// litertlm_web_sampling_test.dart.
const _topK = 1;

Future<InferenceModel> _ensureModel() async {
  // Engine registration lives HERE, not in a setUpAll, and that is not style.
  //
  // Under `flutter drive` a setUp/setUpAll that THROWS is reported as "All
  // tests passed": package:integration_test only ever writes a result from
  // inside `runTest`, and a failed setUp means `runTest` never runs, so the
  // test is absent from the report rather than failed — and an absent test
  // reads as no failure. Measured; `flutter test -d <device>` does NOT have
  // this problem (package:test's own reporter sees the error), which is why the
  // 42 native suites here can keep their setUp.
  //
  // This suite is the one that runs under drive, so anything that can fail has
  // to fail inside a test body.
  if (!_enginesRegistered) {
    await registerTestEngines();
    _enginesRegistered = true;
  }

  if (_model != null) return _model!;

  // `WebStorageMode.cacheApi` (default) puts the blob into the Cache API, so
  // later runs are instant. The default URL is the registry's web-gpu build,
  // installed from the catalog so a passing check is evidence; a
  // WEB_MODEL_URL of another file installs that file and records nothing.
  final token = _hfToken.isEmpty ? null : _hfToken;
  if (_webModelUrl == _webGpu.files.first.url) {
    // Downloaded by this run, or its checks record nothing.
    await clearForFreshWebInstall(_webGpu);
    await FlutterEdgeAi.installModelFromCatalog(
      _webGpu,
      token: token,
    ).install();
    await confirmFreshWebInstall(_webGpu);
  } else {
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemma4,
      fileType: ModelFileType.litertlm,
    ).fromNetwork(_webModelUrl, token: token).install();
  }

  final model = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
  _model = model;
  return model;
}

Future<void> _disposeModel() async {
  await _model?.close();
  _model = null;
}

/// The registry's web build of Gemma 4 E2B, what [kWebGemma4E2bUrl] names.
final _webGpu = LiteRtLmModels.gemma4E2bIt.webGpu;

/// The tests that started (Rule 6b).
final _started = <int>{};

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('LiteRT-LM web (.litertlm via @litert-lm/core)', () {
    tearDownAll(_disposeModel);

    testWidgets('text generation produces a non-empty response', (
      tester,
    ) async {
      _started.add(0);
      final model = await _ensureModel();
      final session = await model.openSession(topK: _topK);
      try {
        await session.addQueryChunk(
          const Message(text: 'Say hello in one word.', isUser: true),
        );
        final response = await session.getResponse();
        expect(response, isNotEmpty);
      } finally {
        await session.close();
      }
    });

    testWidgets('maxOutputTokens caps the generated response', (tester) async {
      _started.add(1);
      // The web path accepted `maxOutputTokens` and logged that it ignored it
      // until this was wired; `SessionConfig` has carried the field since 0.14.0.
      //
      // Asserted as a comparison, not an absolute token count: the cap is in
      // TOKENS and `getResponse` returns TEXT, so any fixed character bound
      // would be a guess about this model's tokenizer. Two prompts identical
      // except for the cap make the difference attributable to the cap alone.
      final model = await _ensureModel();
      const prompt =
          'List every planet in the solar system with a sentence '
          'about each.';

      final capped = await model.openSession(topK: _topK, maxOutputTokens: 16);
      final String cappedText;
      try {
        await capped.addQueryChunk(const Message(text: prompt, isUser: true));
        cappedText = await capped.getResponse();
      } finally {
        await capped.close();
      }

      final uncapped = await model.openSession(topK: _topK);
      final String uncappedText;
      try {
        await uncapped.addQueryChunk(const Message(text: prompt, isUser: true));
        uncappedText = await uncapped.getResponse();
      } finally {
        await uncapped.close();
      }

      expect(cappedText, isNotEmpty, reason: 'the cap must not silence output');
      expect(
        cappedText.length,
        lessThan(uncappedText.length),
        reason:
            'a 16-token cap on the same prompt must produce less text than no '
            'cap; equal lengths mean the field never reached the engine',
      );
    });

    testWidgets('streaming yields at least one chunk', (tester) async {
      _started.add(2);
      final model = await _ensureModel();
      final session = await model.openSession(topK: _topK);
      try {
        await session.addQueryChunk(
          const Message(text: 'Count from one to three.', isUser: true),
        );
        var chunkCount = 0;
        final buf = StringBuffer();
        await for (final chunk in session.getResponseAsync()) {
          chunkCount++;
          buf.write(chunk);
        }
        expect(chunkCount, greaterThan(0));
        expect(buf.toString(), isNotEmpty);
      } finally {
        await session.close();
      }
    });

    testWidgets('chat: multi-turn conversation retains history', (
      tester,
    ) async {
      _started.add(3);
      final model = await _ensureModel();
      final chat = await model.openChat(
        topK: _topK,
        modelType: ModelType.gemma4,
      );
      try {
        await chat.addQueryChunk(
          const Message(text: 'My favourite color is blue.', isUser: true),
        );
        await chat.generateChatResponse();

        await chat.addQueryChunk(
          const Message(text: 'What is my favourite color?', isUser: true),
        );
        final response = await chat.generateChatResponse();
        expect(response.toString().toLowerCase(), contains('blue'));
        await recordWebCatalogEvidence(
          _webGpu,
          installed: FlutterEdgeAi.activeModelSpec,
          backend: model.activeBackend,
          check: 'text',
        );
      } finally {
        await chat.close();
      }
    });

    testWidgets('chat: clearHistory wipes context', (tester) async {
      _started.add(4);
      final model = await _ensureModel();
      final chat = await model.openChat(
        topK: _topK,
        modelType: ModelType.gemma4,
      );
      try {
        await chat.addQueryChunk(
          const Message(text: 'Remember the number 42.', isUser: true),
        );
        await chat.generateChatResponse();

        await chat.clearHistory();

        await chat.addQueryChunk(
          const Message(
            text: 'What number did I ask you to remember?',
            isUser: true,
          ),
        );
        final response = (await chat.generateChatResponse())
            .toString()
            .toLowerCase();
        // After clearHistory the assistant should NOT recall "42" verbatim.
        expect(
          response.contains('42'),
          isFalse,
          reason: 'clearHistory should drop the prior context.',
        );
      } finally {
        await chat.close();
      }
    });

    testWidgets('session: sizeInTokens returns a non-negative integer', (
      tester,
    ) async {
      _started.add(5);
      final model = await _ensureModel();
      final session = await model.openSession(topK: _topK);
      try {
        final n = await session.sizeInTokens('Hello world');
        expect(n, greaterThan(0));
      } finally {
        await session.close();
      }
    });

    testWidgets('multiple openSession calls on the same model', (tester) async {
      _started.add(6);
      final model = await _ensureModel();
      final s1 = await model.openSession(topK: _topK);
      await s1.close();
      final s2 = await model.openSession(topK: _topK);
      await s2.addQueryChunk(const Message(text: 'Hi.', isUser: true));
      final r = await s2.getResponse();
      expect(r, isNotEmpty);
      await s2.close();
    });

    // PROBE (#226): does @litert-lm/core (the same LiteRT-LM C++ core compiled
    // to WASM) enforce the "one conversation at a time" limit that the native
    // FFI engine does? Two openSession() dialogues should keep isolated
    // history. If the engine rejects the second conversation (or histories
    // bleed), web needs the same virtual-session multiplexer the FFI path uses
    // — and this test will fail loudly, telling us so.
    testWidgets('PROBE: two openSession dialogues keep isolated history', (
      tester,
    ) async {
      _started.add(7);
      final model = await _ensureModel();
      final a = await model.openSession(temperature: 0.0, topK: 1);
      final b = await model.openSession(temperature: 0.0, topK: 1);
      try {
        expect(
          model.sessions.length,
          greaterThanOrEqualTo(2),
          reason: 'both sessions should be live concurrently',
        );

        await a.addQueryChunk(
          const Message(text: 'My name is Alice. Remember it.', isUser: true),
        );
        await a.getResponse();
        await b.addQueryChunk(
          const Message(text: 'My name is Bob. Remember it.', isUser: true),
        );
        await b.getResponse();

        await a.addQueryChunk(
          const Message(text: 'What is my name? One word.', isUser: true),
        );
        final ra = (await a.getResponse()).toLowerCase();
        await b.addQueryChunk(
          const Message(text: 'What is my name? One word.', isUser: true),
        );
        final rb = (await b.getResponse()).toLowerCase();
        // ignore: avoid_print
        print('[web-probe] A="$ra"  B="$rb"');

        expect(ra, contains('alice'), reason: 'A should recall Alice');
        expect(ra, isNot(contains('bob')), reason: 'A must not see B history');
        expect(rb, contains('bob'), reason: 'B should recall Bob');
        expect(
          rb,
          isNot(contains('alice')),
          reason: 'B must not see A history',
        );
      } finally {
        await a.close();
        await b.close();
      }
    });
    // On 0.18.0 and 0.19.0 the runtime refuses every send on a conversation
    // after cancel() ("Task cancelled", web_litertlm_runtime_probe_test.dart,
    // 2026-11-23); litertlm_dart rebuilds it from its history. Here on the
    // real runtime: a reply stopped after its first chunk keeps that chunk,
    // the next one answers and still knows the turn before the stop; then the
    // same for a consumer that just stops listening.
    testWidgets('a stopped reply keeps what arrived; the next one answers and '
        'remembers the earlier turn', (tester) async {
      _started.add(8);
      final model = await _ensureModel();
      final session = await model.openSession(temperature: 0.0, topK: 1);
      try {
        await session.addQueryChunk(
          const Message(text: 'My name is Carol. Remember it.', isUser: true),
        );
        await session.getResponse();
        await session.addQueryChunk(
          const Message(
            text: 'Count from 1 to 300, one number per line.',
            isUser: true,
          ),
        );
        final chunks = <String>[];
        final first = Completer<void>();
        final done = session.getResponseAsync().forEach((chunk) {
          chunks.add(chunk);
          if (!first.isCompleted) first.complete();
        });
        await first.future;
        await session.stopGeneration();
        await done;
        expect(chunks, isNotEmpty);

        await session.addQueryChunk(
          const Message(text: 'What is my name? One word.', isUser: true),
        );
        final answer = (await session.getResponse()).toLowerCase();
        // ignore: avoid_print
        print('[web-stop] after the stop: "$answer"');
        expect(answer, contains('carol'));

        await session.addQueryChunk(
          const Message(
            text: 'Count from 1 to 300, one number per line.',
            isUser: true,
          ),
        );
        final left = Completer<void>();
        late final StreamSubscription<String> sub;
        sub = session.getResponseAsync().listen((_) {
          if (!left.isCompleted) left.complete();
        });
        await left.future;
        await sub.cancel();
        await session.addQueryChunk(
          const Message(text: 'Say yes.', isUser: true),
        );
        expect(await session.getResponse(), isNotEmpty);
      } finally {
        await session.close();
      }
    });
  });

  // Rule 6b: under flutter drive a test that never ran reads as a pass.
  testWidgets('every test above started', (tester) async {
    expect(_started, hasLength(9));
  });
}
