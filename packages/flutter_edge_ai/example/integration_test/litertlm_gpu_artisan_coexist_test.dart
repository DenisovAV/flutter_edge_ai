/// This package's LiteRT-LM and Google's prebuilt one (`gpu_artisan: true`)
/// in one process, both on the GPU: a generic Gemma 4 E2B bundle on ours and
/// Gemma 4 E2B's GPU_ARTISAN `-gpu` bundle on Google's. Each answers, both
/// answer at once, each takes a stopped turn and answers after it, and on
/// Adreno the GPU memory of the two is printed.
///
/// The example does not set the define: add `gpu_artisan: true` under its
/// pubspec's `hooks: user_defines: litertlm_dart:` for the run.
///
/// The models are staged (stagedModelPath: `/data/local/tmp/
/// flutter_gemma_test` on Android, the macOS staging directory, the app's
/// Documents elsewhere): `--dart-define=OWN_FILE=` (default
/// `gemma-4-E2B-it.litertlm`) and `--dart-define=ARTISAN_FILE=` (default
/// `gemma-4-E2B-it-gpu.litertlm`).
///
/// Everything that can fail is inside the test body (AGENTS.md Rule 6b).
library;

import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_diagnostics/flutter_edge_ai_diagnostics.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:litertlm_dart/litertlm_dart.dart' show readBundleInfo;

import 'voice_test_helpers.dart' show stagedModelPath;

const _ownFile = String.fromEnvironment(
  'OWN_FILE',
  defaultValue: 'gemma-4-E2B-it.litertlm',
);
const _artisanFile = String.fromEnvironment(
  'ARTISAN_FILE',
  defaultValue: 'gemma-4-E2B-it-gpu.litertlm',
);
const _artisanSection = 'tf_lite_artisan_text_decoder';

Future<String> _ask(InferenceModel model, String text) async {
  final session = await model.openSession(topK: 1, maxOutputTokens: 32);
  try {
    await session.addQueryChunk(Message(text: text, isUser: true));
    return await session.getResponse();
  } finally {
    await session.close();
  }
}

/// A turn stopped after a few chunks, then a turn in the same session.
Future<(int, String)> _stopThenAsk(InferenceModel model) async {
  final session = await model.openSession(topK: 1, maxOutputTokens: 256);
  try {
    await session.addQueryChunk(
      const Message(
        text: 'Count from 1 to 200, one number per line.',
        isUser: true,
      ),
    );
    var chunks = 0;
    final stopped = Completer<void>();
    final sub = session.getResponseAsync().listen(
      (_) {
        chunks++;
        if (chunks == 5) unawaited(session.stopGeneration());
      },
      onDone: () => stopped.complete(),
      onError: (Object e, StackTrace st) => stopped.completeError(e, st),
    );
    await stopped.future;
    await sub.cancel();
    await session.addQueryChunk(
      const Message(
        text: 'What is the capital of France? Answer with one word.',
        isUser: true,
      ),
    );
    return (chunks, await session.getResponse());
  } finally {
    await session.close();
  }
}

Future<String> _gpuMemory() async {
  // Experimental: KGSL (Adreno) only, null elsewhere.
  // ignore: experimental_member_use
  final gpu = await FlutterEdgeAiDiagnostics.gpuMemory();
  if (gpu == null) return 'n/a';
  final mib = (gpu.inAnonymousBytes + gpu.inFileBackedBytes) / (1 << 20);
  return '${mib.toStringAsFixed(0)} MiB';
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('our LiteRT-LM and Google\'s, both on the GPU, in one '
      'process', (tester) async {
    await FlutterEdgeAi.initialize(
      inferenceEngines: const [
        LiteRtLmEngine(
          backendFallback: false,
          nativeLogLevel: LiteRtLmLogLevel.warning,
        ),
      ],
    );
    final ownPath = await stagedModelPath(_ownFile);
    final artisanPath = await stagedModelPath(_artisanFile);
    expect(ownPath, isNotNull, reason: 'stage $_ownFile');
    expect(artisanPath, isNotNull, reason: 'stage $_artisanFile');
    expect(
      (await readBundleInfo(ownPath!)).sectionOf(_artisanSection),
      isNull,
      reason: '$_ownFile must be a generic bundle',
    );
    expect(
      (await readBundleInfo(artisanPath!)).sectionOf(_artisanSection),
      isNotNull,
      reason: '$_artisanFile must be a GPU_ARTISAN bundle',
    );

    Future<InferenceModel> open(String path) async {
      final spec = (await FlutterEdgeAi.installModel(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
      ).fromFile(path).install(activate: false)).spec;
      final sw = Stopwatch()..start();
      final model = await FlutterEdgeAi.openModel(
        spec,
        maxTokens: 4096,
        preferredBackend: PreferredBackend.gpu,
      );
      print(
        '[coexist] ${path.split('/').last} opened in '
        '${sw.elapsedMilliseconds} ms on ${model.activeBackend?.name}; '
        'GPU memory ${await _gpuMemory()}',
      );
      expect(model.activeBackend, PreferredBackend.gpu);
      return model;
    }

    print('[coexist] GPU memory before: ${await _gpuMemory()}');
    final own = await open(ownPath);
    InferenceModel? artisan;
    try {
      artisan = await open(artisanPath);
      const question = 'What is the capital of France? Answer with one word.';

      for (final (name, model) in [('own', own), ('artisan', artisan)]) {
        final reply = await _ask(model, question);
        print('[coexist] $name: ${reply.trim()}');
        expect(reply.toLowerCase(), contains('paris'));
      }

      final both = await Future.wait([
        _ask(own, question),
        _ask(artisan, question),
      ]);
      print('[coexist] at once: ${both.map((r) => r.trim()).toList()}');
      for (final reply in both) {
        expect(reply.toLowerCase(), contains('paris'));
      }

      for (final (name, model) in [('own', own), ('artisan', artisan)]) {
        final (chunks, reply) = await _stopThenAsk(model);
        print(
          '[coexist] $name stopped after $chunks chunks, then: '
          '${reply.trim()}',
        );
        expect(chunks, greaterThanOrEqualTo(5));
        expect(reply.toLowerCase(), contains('paris'));
      }
      print('[coexist] GPU memory after: ${await _gpuMemory()}');
    } finally {
      await artisan?.close();
      await own.close();
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}
