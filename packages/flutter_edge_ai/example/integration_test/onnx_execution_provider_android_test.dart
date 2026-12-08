// ONNX execution providers on Android arm64 (#945): `OnnxEngine` with
// `preferredBackend` cpu and gpu, and the fallback of a model the WebGPU
// execution provider refuses. The Android AAR the hook bundles has WebGPU
// built in (Dawn over Vulkan). By default both outcomes of a GPU load are
// accepted — WebGPU, or the CPU with a warning — and what is checked is that
// `activeBackend` follows and the answer is right: that is the plumbing on an
// emulator. On a phone that is evidence for WebGPU, pass
// `--dart-define=ONNX_EXPECT_WEBGPU=true`, which requires `gpu`.
//
// The second model is refused by WebGPU on macOS (GroupQueryAttention with a
// sliding-window cache, which ORT's WebGPU kernel does not implement); on
// Android the same kernel should refuse it, but that is not measured.
//
// Models are read from /data/local/tmp (the app reads them as another user):
//   adb shell mkdir -p /data/local/tmp/flutter_gemma_test/onnx_ep/{webgpu_ok,webgpu_refused}
//   adb push <Qwen2.5-0.5B-Instruct int4 export>/. /data/local/tmp/flutter_gemma_test/onnx_ep/webgpu_ok/
//   adb push <gemma-3-270m-it int4 CPU export>/. /data/local/tmp/flutter_gemma_test/onnx_ep/webgpu_refused/
//   adb shell chmod -R a+rX /data/local/tmp/flutter_gemma_test/onnx_ep
//
//   flutter test integration_test/onnx_execution_provider_android_test.dart -d <device>
import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_onnx/flutter_edge_ai_onnx.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _root = '/data/local/tmp/flutter_gemma_test/onnx_ep';
const _expectWebGpu = bool.fromEnvironment('ONNX_EXPECT_WEBGPU');

Future<({InferenceModel model, List<String> printed})> _create(
  OnnxEngine engine,
  String dir,
  PreferredBackend backend,
) async {
  final printed = <String>[];
  final model = await runZoned(
    () => engine.createModel(
      InferenceModelSpec(
        name: 'onnx-ep-android',
        modelSource: FileSource('$dir/genai_config.json'),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
      ),
      RuntimeConfig(
        maxTokens: 1024,
        modelPath: '$dir/genai_config.json',
        preferredBackend: backend,
      ),
    ),
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        printed.add(line);
        parent.print(zone, line);
      },
    ),
  );
  return (model: model, printed: printed);
}

Future<String> _answer(InferenceModel model) async {
  final session = await model.openSession(
    maxOutputTokens: 32,
    temperature: 0,
    topK: 1,
  );
  try {
    await session.addQueryChunk(
      const Message(text: 'What is the capital of France?', isUser: true),
    );
    final text = await session.getResponse();
    final stats = session.getSessionMetrics();
    // ignore: avoid_print
    print(
      '[onnx ep android] ${model.activeBackend?.name}: '
      '${stats.outputTokens} tokens, ${stats.tokensPerSecond} tok/s: '
      '${text.trim()}',
    );
    return text;
  } finally {
    await session.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final skip = !Platform.isAndroid;

  testWidgets('cpu: the model runs on the CPU and reports cpu', (t) async {
    await t.runAsync(() async {
      final (:model, :printed) = await _create(
        const OnnxEngine(),
        '$_root/webgpu_ok',
        PreferredBackend.cpu,
      );
      try {
        expect(model.activeBackend, PreferredBackend.cpu);
        expect(
          printed.where((l) => l.contains('WARNING: [OnnxEngine]')),
          isEmpty,
        );
        expect(
          printed.where((l) => l.contains('may still be resident')),
          isEmpty,
        );
        expect(await _answer(model), contains('Paris'));
      } finally {
        await model.close();
      }
    });
  }, skip: skip);

  testWidgets('gpu: WebGPU, or the CPU with a warning, and activeBackend '
      'says which', (t) async {
    await t.runAsync(() async {
      final (:model, :printed) = await _create(
        const OnnxEngine(),
        '$_root/webgpu_ok',
        PreferredBackend.gpu,
      );
      try {
        // A failed WebGPU load, or a model WebGPU loaded that ORT-GenAI
        // reports on another device: both are said, and both are cpu here.
        final warned = printed.any(
          (l) =>
              l.contains('WARNING: [OnnxEngine] gpu backend failed') ||
              l.contains('WARNING: [OnnxEngine] gpu was requested, but'),
        );
        expect(
          printed.where((l) => l.contains('may still be resident')),
          isEmpty,
        );
        // ignore: avoid_print
        print('[onnx ep android] gpu request -> ${model.activeBackend}');
        expect(
          model.activeBackend,
          warned ? PreferredBackend.cpu : PreferredBackend.gpu,
        );
        if (_expectWebGpu) {
          expect(model.activeBackend, PreferredBackend.gpu);
          expect(warned, isFalse);
        }
        expect(await _answer(model), contains('Paris'));
      } finally {
        await model.close();
      }
    });
  }, skip: skip);

  testWidgets('gpu: a model WebGPU refuses falls back to the CPU with a '
      'warning; with backendFallback: false it is refused', (t) async {
    await t.runAsync(() async {
      final (:model, :printed) = await _create(
        const OnnxEngine(),
        '$_root/webgpu_refused',
        PreferredBackend.gpu,
      );
      try {
        expect(model.activeBackend, PreferredBackend.cpu);
        expect(
          printed.where(
            (l) => l.contains('WARNING: [OnnxEngine] gpu backend failed'),
          ),
          hasLength(1),
        );
        expect(
          printed.where((l) => l.contains('may still be resident')),
          isEmpty,
        );
        expect(await _answer(model), contains('Paris'));
      } finally {
        await model.close();
      }

      await expectLater(
        _create(
          const OnnxEngine(backendFallback: false),
          '$_root/webgpu_refused',
          PreferredBackend.gpu,
        ),
        throwsA(
          isA<BackendInitException>().having(
            (e) => e.attempts.single.backend,
            'backend',
            PreferredBackend.gpu,
          ),
        ),
      );
    });
  }, skip: skip);
}
