// Hexagon NPU device check (Android arm64, Qualcomm). Run on the phone:
//   flutter test integration_test/hexagon_npu_smoke_test.dart -d <id> \
//     --dart-define=GGUF_MODEL_PATH=/data/local/tmp/model.gguf \
//     --dart-define=TOKEN_EMBD_MIB=<size of token_embd.weight in MiB>
// or, on DDP, as app + androidTest APKs under am instrument.
//
// activeBackend npu is the HTP0 route llamadart took, not where each tensor
// runs: llama.cpp puts what HTP0 cannot take on the CPU and only warns. So
// this test turns llamadart's native logging on and captures the process's
// stderr (where llama.cpp prints it on Android) before the first load, prints
// every model buffer llama.cpp reports, and fails on any tensor moved off HTP0
// and on a CPU model buffer larger than the token embedding (which llama.cpp
// keeps on the CPU), measured per model with gguf-dump into TOKEN_EMBD_MIB.
//
// Those model buffers show where the weights are, not where each operation
// runs. With --dart-define=HEXAGON_OP_PROFILE=true (off by default) the test
// also sets GGML_HEXAGON_PROFILE=1 before the first NPU load (llama.cpp reads
// it once, when the Hexagon backend registers), logs at debug level, and fails
// unless the first reply printed profile-op lines with cycles above zero.
// Profiling slows the DSP: keep such a run apart from speed measurements.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart';
import 'package:flutter_edge_ai_llama_demo/hexagon_assets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:llamadart/llamadart.dart' as llama;
import 'package:material_ui/material_ui.dart';

import 'hexagon_smoke_checks.dart';
import 'native_stderr_capture.dart';

const _modelPath = String.fromEnvironment('GGUF_MODEL_PATH');
const _tokenEmbdMib = String.fromEnvironment('TOKEN_EMBD_MIB');
const _opProfile = bool.fromEnvironment('HEXAGON_OP_PROFILE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Hexagon NPU chats, stops, closes mid-reply and reloads', (
    tester,
  ) async {
    expect(
      defaultTargetPlatform,
      TargetPlatform.android,
      reason: 'The Hexagon NPU path is Android only.',
    );
    expect(
      _modelPath,
      isNotEmpty,
      reason: 'Supply GGUF_MODEL_PATH on the device. This check never skips.',
    );
    final tokenEmbdMib = double.tryParse(_tokenEmbdMib);
    expect(
      tokenEmbdMib,
      isNotNull,
      reason: 'Supply TOKEN_EMBD_MIB (token_embd.weight of this model, MiB).',
    );
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('Hexagon NPU'))),
    );
    await tester.runAsync(() async {
      final clock = Stopwatch()..start();
      void log(String stage) =>
          debugPrint('HEXAGON_SMOKE: ms=${clock.elapsedMilliseconds} $stage');

      // llama.cpp prints its load log to stderr, which Android drops and
      // llamadart does not hand to the logging handler: capture fd 2.
      final stderrLog = NativeStderrCapture.start(Directory.systemTemp);
      if (_opProfile) setNativeEnvironment('GGML_HEXAGON_PROFILE', '1');
      final nativeLog = <String>[];
      await llama.LlamaLogging.configure(
        level: _opProfile
            ? llama.LlamaLogLevel.debug
            : llama.LlamaLogLevel.info,
        handler: (record) => nativeLog.addAll(record.message.split('\n')),
      );

      await edge.FlutterEdgeAi.initialize(
        inferenceEngines: const [
          // ignore: experimental_member_use
          LlamaEngineProvider(hexagonAssetsDir: prepareHexagonAssets),
        ],
      );
      await edge.FlutterEdgeAi.installModel(
        modelType: edge.ModelType.general,
        fileType: edge.ModelFileType.gguf,
      ).fromFile(_modelPath).install();

      for (var cycle = 0; cycle < 2; cycle++) {
        log('cycle=$cycle stage=load');
        final model = await edge.FlutterEdgeAi.getActiveModel(
          maxTokens: 2048,
          preferredBackend: edge.PreferredBackend.npu,
          maxConcurrentSessions: 2,
        );
        expect(model.activeBackend, edge.PreferredBackend.npu);
        _checkPlacement(
          [...nativeLog, ...stderrLog.takeLines()],
          tokenEmbdMib!,
          log,
          cycle,
        );
        nativeLog.clear();
        await expectLater(
          model.openSession(loraPath: '/data/local/tmp/none.gguf'),
          throwsA(isA<UnsupportedError>()),
        );

        log('cycle=$cycle stage=multi-turn');
        final chat = await model.openChat(
          systemInstruction: 'Follow instructions. Keep your answers short.',
          temperature: 0,
          maxOutputTokens: 64,
        );
        await chat.addQuery(
          edge.Message.text(
            text: 'Remember this secret word: orchid. Reply with OK.',
            isUser: true,
          ),
        );
        final decode = Stopwatch()..start();
        final ack = await chat.generateChatResponse() as edge.TextResponse;
        final metrics = chat.lastTurnMetrics;
        log(
          'cycle=$cycle reply="${ack.token.trim()}" ms=${decode.elapsedMilliseconds} '
          'out=${metrics?.outputTokens}',
        );
        expect(ack.token.trim(), isNotEmpty);
        if (_opProfile && cycle == 0) {
          final ops = profiledDspOps([...nativeLog, ...stderrLog.takeLines()]);
          log('cycle=$cycle profiled-dsp-ops=${ops.length}');
          for (final line in ops.take(5)) {
            log('cycle=$cycle $line');
          }
          expect(
            ops,
            isNotEmpty,
            reason: 'No profile-op line with cycles > 0.',
          );
        }
        await chat.addQuery(
          edge.Message.text(
            text: 'What is the secret word? Answer with only that word.',
            isUser: true,
          ),
        );
        expect(
          (await chat.generateChatResponse() as edge.TextResponse).token
              .toLowerCase(),
          contains('orchid'),
        );
        await chat.close();

        log('cycle=$cycle stage=two-sessions');
        final a = await model.openSession(temperature: 0, maxOutputTokens: 16);
        final b = await model.openSession(temperature: 0, maxOutputTokens: 512);
        for (final session in [a, b]) {
          await session.addQueryChunk(
            edge.Message.text(text: 'Say hello.', isUser: true),
          );
          expect((await session.getResponse()).trim(), isNotEmpty);
        }
        await a.close();

        log('cycle=$cycle stage=stop-continue');
        await b.addQueryChunk(
          edge.Message.text(
            text: 'Write a long story about an ocean voyage.',
            isUser: true,
          ),
        );
        final stopped = await _firstChunkThen(b, () => b.stopGeneration());
        log('cycle=$cycle stopped after chunks=$stopped');
        expect(stopped, lessThan(256), reason: 'The stop must end the reply.');
        await b.addQueryChunk(
          edge.Message.text(text: 'Say hello.', isUser: true),
        );
        expect((await b.getResponse()).trim(), isNotEmpty);

        if (cycle == 0) {
          log('cycle=$cycle stage=close-mid-reply');
          await b.addQueryChunk(
            edge.Message.text(
              text: 'Write a long story about a mountain.',
              isUser: true,
            ),
          );
          await _firstChunkThen(b, () => model.close(), closesModel: true);
        } else {
          await b.close();
          await model.close();
        }
        log('cycle=$cycle stage=closed');
      }
      log('completed');
    });
  }, timeout: const Timeout(Duration(minutes: 15)));
}

/// Prints every model buffer llama.cpp reported for the load in [lines] and
/// fails on any problem [placementProblems] finds.
void _checkPlacement(
  List<String> lines,
  double tokenEmbdMib,
  void Function(String) log,
  int cycle,
) {
  final placement = HexagonPlacement.read(lines);
  log(
    'cycle=$cycle buffers=${placement.buffers} moved=${placement.moved.length}',
  );
  for (final line in placement.moved) {
    log('cycle=$cycle moved-off-HTP0: $line');
  }
  expect(placementProblems(placement, tokenEmbdMib), isEmpty);
}

/// Streams [session]'s reply, runs [action] after its first chunk and returns
/// the number of chunks. The reply must still be running when [action]
/// starts, and must end within 30 s after it: cleanly, or, when [closesModel],
/// with the error of a turn its model closed ([isClosedDuringGeneration]);
/// any other error fails.
Future<int> _firstChunkThen(
  edge.InferenceModelSession session,
  Future<void> Function() action, {
  bool closesModel = false,
}) async {
  var chunks = 0;
  var acting = false;
  final first = Completer<void>();
  final done = Completer<void>();
  // Awaited below; without these an early failure is reported as unhandled.
  first.future.ignore();
  done.future.ignore();
  final subscription = session.getResponseAsync().listen(
    (_) {
      chunks++;
      if (!first.isCompleted) first.complete();
    },
    onError: (Object error, StackTrace stack) {
      if (!first.isCompleted) first.completeError(error, stack);
      if (done.isCompleted) return;
      if (acting && closesModel && isClosedDuringGeneration(error)) {
        done.complete();
      } else {
        done.completeError(error, stack);
      }
    },
    onDone: () {
      if (!first.isCompleted) {
        first.completeError(StateError('The reply ended before any chunk.'));
      }
      if (done.isCompleted) return;
      if (acting) {
        done.complete();
      } else {
        done.completeError(StateError('The reply ended before the action.'));
      }
    },
  );
  try {
    await first.future.timeout(const Duration(seconds: 120));
    if (done.isCompleted) {
      await done.future;
      fail('The reply ended before the action.');
    }
    acting = true;
    await action().timeout(const Duration(seconds: 60));
    await done.future.timeout(const Duration(seconds: 30));
  } finally {
    await subscription.cancel();
  }
  return chunks;
}
