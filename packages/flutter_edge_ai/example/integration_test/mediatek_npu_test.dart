// MediaTek NPU on a real phone (`mediatek_npu: true`, which the example sets).
//
// Devices: run on any MediaTek phone or tablet. The MT6989 (Dimensity 8300
// Ultra) bundles the catalog ships — `gemma-3-1b-it/npu-mt6989`, the
// Parakeet/Moonshine STT builds — were measured on a Galaxy Tab S10+; the
// same bundles run on every other MT6989 device, e.g. the Xiaomi 14T
// (`ro.soc.manufacturer` Mediatek, `ro.soc.model` mt6989), and on any other
// Dimensity SoC Google publishes a bundle for. On the Xiaomi 14T the
// NeuroPilot adapters are exposed to apps as on the Tab S10+; nothing in
// this test is Samsung-specific.
//
// 1. The device: LiteRT's MediaTek rule, which NeuroPilot adapters open in
//    this app's linker namespace (the open question on an OEM image), and
//    whether this build carries the dispatch. Needs no model.
// 2. A MediaTek LLM bundle staged in /data/local/tmp/flutter_gemma_test/ and
//    named by MTK_MODEL: generates on the NPU when it is compiled for this
//    phone's SoC (the same greedy reply twice, and three non-empty turns in
//    a createChat and an openChat chat: LiteRT-LM #4256), else is refused
//    when the engine is created and nothing else is tried (the reason is LiteRT-LM's; NeuroPilot rejecting the other
//    SoC's graph is in logcat, not in what the test asserts); skipped
//    without it.
// 3. An EmbeddingGemma 2 MediaTek bundle named by MTK_EG2: embeds on the NPU
//    when it is compiled for this phone's SoC, else is refused with the
//    reason (LiteRT's dispatch loaded, the engine refused the other SoC's
//    graph); skipped without it.
// 4. With MTK_LONG_PROMPT=true and MTK_MODEL compiled for this SoC: the
//    prompt-length WARNING of #995 (LiteRT-LM #4256) is printed exactly once
//    per engine, for the first turn whose prompt is longer than one prefill
//    chunk, and never for short ones.
//
// No setUp/setUpAll: everything that can fail runs inside the test body.
//
// Run (DDP, see .claude/skills/ddp-device-test):
//   run_instrumented.sh mtk integration_test/mediatek_npu_test.dart \
//     MTK_MODEL=Gemma3-1B-IT_q4_ekv1280_mt6989.litertlm [MTK_LONG_PROMPT=true]
// MTK_CONTEXT sets maxTokens (default 1280, what the Gemma 3 1B bundles are
// compiled for); run_instrumented.sh refuses a define named *TOKEN*.
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
// ignore: implementation_imports — asks the MediaTek device rule and probe the engine asks
import 'package:litertlm_dart/src/ffi/backend_preference.dart'
    show mediaTekDeviceRefusal, platformNpuProbes;
// ignore: implementation_imports — reads whether this build bundled the MediaTek dispatch
import 'package:litertlm_dart/src/ffi/npu_stack_manifest.dart'
    show checkNpuStackInManifest;
// ignore: implementation_imports — the app's NativeAssetsManifest.json, as the engine reads it
import 'package:flutter_edge_ai_litertlm/src/flutter_npu_platform.dart'
    show FlutterNpuPlatform;
// ignore: implementation_imports — the NeuroPilot libraries the probe lists
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'inference_test_helpers.dart' show registerTestEngines;
import 'voice_test_helpers.dart' show stagedModelPath;

const _model = String.fromEnvironment('MTK_MODEL');
const _maxTokens = int.fromEnvironment('MTK_CONTEXT', defaultValue: 1280);
const _eg2 = String.fromEnvironment('MTK_EG2');
const _longPrompt = bool.fromEnvironment('MTK_LONG_PROMPT');

/// The start of the prompt-length WARNING (#995) a MediaTek NPU engine
/// prints once for a prompt longer than one prefill chunk.
const _longPromptWarning = 'MediaTek NPU, which prefills';

String? _prop(String key) {
  final r = Process.runSync('getprop', [key]);
  return r.exitCode == 0 ? '${r.stdout}'.trim() : null;
}

/// Whether [file] is compiled for this phone's SoC, from its name.
bool _forThisSoc(String file) {
  final soc = (_prop('ro.soc.model') ?? '').toLowerCase();
  expect(soc, isNotEmpty, reason: 'ro.soc.model is not readable');
  return file.toLowerCase().contains(soc);
}

/// One greedy turn on a fresh session of [model], its reply trimmed.
Future<String> _oneTurn(InferenceModel model, String text) async {
  final session = await model.createSession(topK: 1, maxOutputTokens: 48);
  try {
    await session.addQueryChunk(Message(text: text, isUser: true));
    final sw = Stopwatch()..start();
    Duration? first;
    final out = StringBuffer();
    await for (final chunk in session.getResponseAsync()) {
      first ??= sw.elapsed;
      out.write(chunk);
    }
    print(
      '[mtk] first token ${first?.inMilliseconds} ms, total '
      '${sw.elapsedMilliseconds} ms: ${out.toString().trim()}',
    );
    return out.toString().trim();
  } finally {
    await session.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the device runs the MediaTek NPU and this app can open '
      'NeuroPilot', (tester) async {
    for (final key in [
      'ro.product.model',
      'ro.build.version.sdk',
      'ro.build.id',
      'ro.soc.manufacturer',
      'ro.soc.model',
    ]) {
      print('[mtk] $key=${_prop(key)}');
    }
    for (final lib in mediatekAndroidSystemLibs) {
      try {
        DynamicLibrary.open(lib);
        print('[mtk] opens: $lib');
      } on Object catch (e) {
        print('[mtk] does not open: $lib (${'$e'.split('\n').first})');
      }
    }
    final stack = await checkNpuStackInManifest(
      NpuStack.mediatek,
      read: const FlutterNpuPlatform().readNativeAssetsManifest,
    );
    print('[mtk] stack bundled=${stack.bundled} ${stack.reason ?? ''}');
    final refusal = mediaTekDeviceRefusal(_prop);
    final probe = platformNpuProbes.androidMediaTekRuntime();
    print('[mtk] device rule: ${refusal ?? 'ok'}; probe: ${probe ?? 'ok'}');

    expect(stack.bundled, isTrue, reason: stack.reason);
    expect(refusal, isNull);
    expect(probe, isNull);
  });

  testWidgets('a MediaTek LLM bundle generates on the NPU on its SoC, or is '
      'refused at engine create on another', (tester) async {
    final path = await stagedModelPath(_model);
    expect(path, isNotNull, reason: 'stage $_model first');
    final same = _forThisSoc(_model);
    await FlutterEdgeAi.initialize(
      inferenceEngines: const [LiteRtLmEngine(backendFallback: false)],
    );
    await FlutterEdgeAi.installModel(
      modelType: ModelType.gemmaIt,
      fileType: ModelFileType.litertlm,
    ).fromFile(path!).install();

    final load = Stopwatch()..start();
    final InferenceModel model;
    try {
      model = await FlutterEdgeAi.getActiveModel(
        maxTokens: _maxTokens,
        preferredBackend: PreferredBackend.npu,
      );
    } on BackendInitException catch (e) {
      print('[mtk] refused after ${load.elapsedMilliseconds} ms: $e');
      expect(same, isFalse, reason: '$e');
      // Refused at engine create with nothing else tried, not by a missing
      // stack, adapter or dispatch directory before it.
      expect('$e', contains('Failed to create engine on npu'));
      expect('$e', contains('compiled for the MediaTek'));
      return;
    }
    expect(same, isTrue, reason: 'a bundle for another SoC loaded');
    try {
      print(
        '[mtk] loaded on ${model.activeBackend} in '
        '${load.elapsedMilliseconds} ms',
      );
      expect(model.activeBackend, PreferredBackend.npu);

      // Greedy twice on fresh sessions: the NPU decodes greedily whatever
      // is sent, so the two replies must match.
      final first = await _oneTurn(model, 'Name three colours of the rainbow.');
      final again = await _oneTurn(model, 'Name three colours of the rainbow.');
      print('[mtk] determinism: ${first == again}');
      expect(first, isNotEmpty);
      expect(again, first);

      // Three turns in one chat, on both chat paths. On MT6989 a native
      // conversation answers its second message empty (LiteRT-LM #4256), so
      // each turn runs in a fresh conversation that replays the history.
      for (final kind in ['createChat', 'openChat']) {
        final chat = kind == 'openChat'
            ? await model.openChat(topK: 1)
            : await model.createChat(topK: 1);
        final replies = <String>[];
        for (final text in [
          'My name is Zorblax. Reply with OK only.',
          'Name one colour of the sky.',
          'What is my name? Answer with the name only.',
        ]) {
          await chat.addQueryChunk(Message(text: text, isUser: true));
          final sw = Stopwatch()..start();
          final reply = await chat.generateChatResponse();
          final out = reply is TextResponse ? reply.token.trim() : '$reply';
          print(
            '[mtk] $kind turn ${replies.length + 1} '
            '${sw.elapsedMilliseconds} ms: $out',
          );
          replies.add(out);
        }
        print(
          '[mtk] $kind recalls the name: '
          '${replies.last.toLowerCase().contains('zorblax')}',
        );
        expect(replies, everyElement(isNotEmpty), reason: kind);
        // The fresh conversation of turn 3 holds turns 1 and 2 only through
        // the replayed history.
        expect(replies.last.toLowerCase(), contains('zorblax'), reason: kind);
      }
    } finally {
      await model.close();
    }
  }, skip: _model.isEmpty);

  testWidgets(
    'an EmbeddingGemma 2 MediaTek bundle embeds on this SoC, or is refused '
    'for another',
    (tester) async {
      final path = await stagedModelPath(_eg2);
      expect(path, isNotNull, reason: 'stage $_eg2 first');
      await registerTestEngines();
      await FlutterEdgeAi.installEmbedder().modelFromFile(path!).install();
      final same = _forThisSoc(_eg2);
      final load = Stopwatch()..start();
      final EmbeddingModel model;
      try {
        model = await FlutterEdgeAi.getActiveEmbedder(
          preferredBackend: PreferredBackend.npu,
        );
      } on EmbeddingLoadException catch (e) {
        print('[mtk] eg2 refused after ${load.elapsedMilliseconds} ms: $e');
        expect(same, isFalse, reason: '$e');
        // Refused at engine create, not by a missing stack, adapter or
        // dispatch directory before it.
        expect('$e', contains('could not create the embedding engine'));
        expect('$e', contains('on the MediaTek'));
        return;
      }
      try {
        print(
          '[mtk] eg2 loaded on ${model.activeBackend} in '
          '${load.elapsedMilliseconds} ms',
        );
        expect(same, isTrue, reason: 'a bundle for another SoC loaded');
        expect(model.activeBackend, PreferredBackend.npu);
        final sw = Stopwatch()..start();
        final v = await model.embed(
          EmbeddingInput.text('a red bicycle'),
          taskType: TaskType.retrievalQuery,
        );
        print('[mtk] eg2 embed ${sw.elapsedMilliseconds} ms, dim ${v.length}');
      } finally {
        await model.close();
      }
    },
    skip: _eg2.isEmpty,
  );

  testWidgets('a prompt longer than one prefill chunk prints the MediaTek '
      'WARNING once per engine, short prompts none', (tester) async {
    final path = await stagedModelPath(_model);
    expect(path, isNotNull, reason: 'stage $_model first');
    expect(
      _forThisSoc(_model),
      isTrue,
      reason: 'MTK_LONG_PROMPT needs a bundle compiled for this SoC',
    );
    // Everything that loads the engine and runs its turns stays in this zone,
    // so the client's prints after each turn are collected here.
    final printed = <String>[];
    int warnings() =>
        printed.where((l) => l.contains(_longPromptWarning)).length;
    await runZoned(
      () async {
        await FlutterEdgeAi.initialize(
          inferenceEngines: const [LiteRtLmEngine(backendFallback: false)],
        );
        await FlutterEdgeAi.installModel(
          modelType: ModelType.gemmaIt,
          fileType: ModelFileType.litertlm,
        ).fromFile(path!).install();
        final model = await FlutterEdgeAi.getActiveModel(
          maxTokens: _maxTokens,
          preferredBackend: PreferredBackend.npu,
        );
        try {
          expect(model.activeBackend, PreferredBackend.npu);
          await _oneTurn(model, 'Name three colours of the rainbow.');
          await _oneTurn(model, 'Name one colour of the sky.');
          print('[mtk] warnings after two short prompts: ${warnings()}');
          expect(warnings(), 0, reason: 'a short prompt printed the WARNING');

          // About 40 numbered lines of ~12 tokens each: several hundred
          // tokens, more than one prefill chunk and within MTK_CONTEXT.
          final long = StringBuffer('Read these notes, then answer.\n');
          for (var i = 1; i <= 40; i++) {
            long.writeln(
              'Note $i: the parcel for desk $i arrives on day '
              '${i % 7 + 1} of the week.',
            );
          }
          long.write('On which day does the parcel for desk 12 arrive?');
          await _oneTurn(model, '$long');
          await _oneTurn(model, '$long');
          print('[mtk] warnings after two long prompts: ${warnings()}');
          expect(
            warnings(),
            1,
            reason: 'the WARNING is printed once per engine',
          );
        } finally {
          await model.close();
        }
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) {
          printed.add(line);
          parent.print(zone, line);
        },
      ),
    );
  }, skip: _model.isEmpty || !_longPrompt);
}
