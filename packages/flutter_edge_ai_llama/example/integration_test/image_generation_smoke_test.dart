// Core's image generation role is experimental; its use draws the
// experimental_member_use warning.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:flutter_edge_ai_llama/flutter_edge_ai_llama.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

// The directory holding SD-Turbo's two files: `sd_turbo-f16-q8_0.gguf` from
// Green-Sky/SD-Turbo-GGUF and TAESD's `diffusion_pytorch_model.safetensors`
// (madebyollin/taesd) saved as `taesd.safetensors`. Without it the test runs
// only where llamadart's image runtime refuses the device, which needs no
// model: it refuses before it reads a file.
const _modelDir = String.fromEnvironment('IMAGE_MODEL_DIR');
const _requested = String.fromEnvironment(
  'IMAGE_BACKEND',
  defaultValue: 'auto',
);
// On a device llamadart's image runtime refuses (an Armv8.0 CPU, a build
// without the runtime): the text the refusal must name. Android x86_64 (the
// CI emulator), which has no image runtime, is refused without it.
const _expectedRefusalDefine = String.fromEnvironment(
  'IMAGE_EXPECT_UNSUPPORTED',
);

/// The text the refusal must name, or null where the runtime should load.
String? _expectedRefusal() {
  if (_expectedRefusalDefine.isNotEmpty) return _expectedRefusalDefine;
  if (Platform.isAndroid && Abi.current() == Abi.androidX64) {
    return 'not published for android-x64';
  }
  return null;
}

const _files = [
  ('sd_turbo-f16-q8_0.gguf', edge.ModelFileRole('checkpoint')),
  ('taesd.safetensors', edge.ModelFileRole('taesd')),
];

// SD-Turbo's settings: one step, guidance 1, 512 x 512.
const _defaults = edge.ImageGenConfig(
  width: 512,
  height: 512,
  steps: 1,
  guidanceScale: 1,
);

const _prompt = 'a red fox sitting in a snowy forest, photo';
const _pngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'SD-Turbo generates, repeats a seed exactly, batches, cancels and queues',
    (tester) async {
      final refusal = _expectedRefusal();
      expect(['cpu', 'gpu', 'auto'], contains(_requested));
      final backend = switch (_requested) {
        'cpu' => edge.PreferredBackend.cpu,
        'gpu' => edge.PreferredBackend.gpu,
        _ => null,
      };
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await edge.FlutterEdgeAi.initialize(
        imageGenerators: [const LlamaImageGeneratorProvider()],
      );
      // A refusal comes before any file is read: placeholders do without a
      // model (2 MiB: core refuses a model file under 1 MiB).
      final dir = _modelDir.isNotEmpty
          ? _modelDir
          : (await Directory.systemTemp.createTemp('image_refusal')).path;
      if (_modelDir.isEmpty) {
        for (final (name, _) in _files) {
          await File('$dir/$name').writeAsBytes(Uint8List(2 << 20));
        }
      }
      var builder = edge.FlutterEdgeAi.installImageGenerator();
      for (final (name, role) in _files) {
        builder = builder.fromFile('$dir/$name', role: role);
      }
      await builder.install();
      addTearDown(edge.FlutterEdgeAi.uninstallImageGenerator);

      if (refusal != null) {
        final error =
            await edge.FlutterEdgeAi.getActiveImageGenerator(
              preferredBackend: backend,
            ).then<Object?>((g) async {
              await g.close();
              return null;
            }, onError: (Object e) => e);
        expect(
          error,
          isA<edge.ImageGenUnsupportedException>().having(
            (e) => e.message,
            'message',
            contains(refusal),
          ),
        );
        debugPrint('IMAGE refused: $error');
        return;
      }

      final watch = Stopwatch()..start();
      final generator = await edge.FlutterEdgeAi.getActiveImageGenerator(
        preferredBackend: backend,
        defaults: _defaults,
      );
      final loadMs = watch.elapsedMilliseconds;
      if (backend != null) expect(generator.activeBackend, backend);
      debugPrint(
        'IMAGE load ${loadMs}ms on ${generator.activeBackend.name} '
        '(${generator.activeDevice}), ${_rss()}',
      );

      watch.reset();
      await generator.warmUp();
      debugPrint('IMAGE warmUp ${watch.elapsedMilliseconds}ms');

      Future<(edge.GeneratedImage, List<edge.ImageGenerationPhase>)> one(
        int seed,
      ) async {
        final task = generator.generate(
          edge.TextToImageRequest(prompt: _prompt, seed: seed),
        );
        final phases = <edge.ImageGenerationPhase>[];
        // Core also ends `progress` with the task's error; `result` reports it.
        task.progress.listen((p) => phases.add(p.phase), onError: (_) {});
        final [image] = await task.result;
        return (image, phases);
      }

      // One image at SD-Turbo's settings.
      final (first, phases) = await one(42);
      expect((first.width, first.height), (512, 512));
      expect(first.format, edge.ImagePixelFormat.rgb8);
      expect(first.seed, 42);
      expect(first.backend, generator.activeBackend);
      expect(phases, contains(edge.ImageGenerationPhase.sampling));
      final png = await compute((i) => i.toPng(), first);
      expect(png.take(8), _pngSignature);
      if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
        final out = File('${Directory.systemTemp.path}/image_gen_seed42.png');
        await out.writeAsBytes(png);
        debugPrint('IMAGE wrote ${out.path}');
      }
      debugPrint(
        'IMAGE first 512x512 ${first.elapsed.inMilliseconds}ms, ${_rss()}',
      );

      // The same seed on the same device and backend: the same pixels.
      final (again, _) = await one(42);
      expect(again.pixels, first.pixels);
      debugPrint('IMAGE warm 512x512 ${again.elapsed.inMilliseconds}ms');

      // A batch of two: image i is made with seed + i.
      final batch = await generator
          .generate(
            edge.TextToImageRequest(prompt: _prompt, seed: 42, count: 2),
          )
          .result;
      expect([for (final i in batch) i.seed], [42, 43]);
      expect(batch[0].pixels, first.pixels);
      final (seed43, _) = await one(43);
      expect(batch[1].pixels, seed43.pixels);

      // A cancel during sampling ends the task cancelled (on Linux and
      // Windows once the image finishes); the generator keeps working. Four
      // steps, so a fast GPU cannot finish before the cancel.
      final cancelled = generator.generate(
        edge.TextToImageRequest(prompt: _prompt, seed: 7, steps: 4),
      );
      await _sampling(cancelled);
      watch.reset();
      await cancelled.cancel();
      debugPrint('IMAGE cancel in sampling ${watch.elapsedMilliseconds}ms');
      await expectLater(
        cancelled.result,
        throwsA(isA<edge.ImageGenCancelledException>()),
      );
      final (afterCancel, _) = await one(42);
      expect(afterCancel.pixels, first.pixels);

      // Two asked for at once run one after the other.
      final a = generator.generate(
        edge.TextToImageRequest(prompt: _prompt, seed: 42),
      );
      final b = generator.generate(
        edge.TextToImageRequest(prompt: _prompt, seed: 43),
      );
      expect((await a.result).single.pixels, first.pixels);
      expect((await b.result).single.pixels, seed43.pixels);

      // A close during sampling ends the running task cancelled and frees
      // the model only after it (on Linux and Windows the image finishes
      // first: freeing it under a running image would abort the app).
      final running = generator.generate(
        edge.TextToImageRequest(prompt: _prompt, seed: 9, steps: 4),
      );
      await _sampling(running);
      watch.reset();
      await generator.close();
      expect(generator.isClosed, isTrue);
      await expectLater(
        running.result,
        throwsA(isA<edge.ImageGenCancelledException>()),
      );
      debugPrint(
        'IMAGE close in sampling ${watch.elapsedMilliseconds}ms, ${_rss()}',
      );
    },
    // A run that lost its IMAGE_MODEL_DIR define reports a skip, not a pass.
    skip: _modelDir.isEmpty && _expectedRefusal() == null,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}

/// Waits until [task] samples (or ends).
Future<void> _sampling(edge.ImageGenerationTask task) {
  final sampling = Completer<void>();
  task.progress.listen(
    (p) {
      if (p.phase == edge.ImageGenerationPhase.sampling &&
          !sampling.isCompleted) {
        sampling.complete();
      }
    },
    // A cancel or close ends `progress` with ImageGenCancelledException too.
    onError: (_) {},
    onDone: () {
      if (!sampling.isCompleted) sampling.complete();
    },
  );
  return sampling.future;
}

/// The process's resident memory, where /proc has it.
String _rss() {
  try {
    final status = File('/proc/self/status').readAsLinesSync();
    final line = status.firstWhere((l) => l.startsWith('VmRSS:'));
    return 'RSS ${line.substring(6).trim()}';
  } catch (_) {
    return 'RSS n/a';
  }
}
