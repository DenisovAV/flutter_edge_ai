// MediaPipe Image Embedder (flutter_edge_ai_mediapipe 2.0.0): MobileNetV3-small
// installed from the connector's catalog and run through core's embedding API
// on the calling isolate. Every line it measures starts with `[mp-img]`.
//
// What it holds the device to:
// - `installEmbedder().fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)`
//   then `getActiveEmbedder(supportImage: true)`: `activeBackend` cpu, 1024
//   dimensions, images only, unit-norm finite vectors;
// - the ten sample scenes: each scene's near-duplicate JPEG (75 %, q70) ranks
//   its own PNG first, and a PNG is its own nearest neighbour;
// - EXIF: the orientation-6 portrait and its upright twin agree (Google's own
//   loader reads the tag);
// - an explicit `gpu` is refused by name and leaves the loaded embedder
//   serving;
// - a JPEG that is only a signature fails that call with
//   `EmbeddingEngineException`, and the next call works (the task is closed
//   and created again).
//
// No setUp/setUpAll (Rule 6b): every body calls a guarded `_ensure()`, and the
// last test is a sentinel that fails unless every body above ran to its end
// (a suite that never reached them would otherwise read as green under
// `flutter drive` on the web).
//   flutter test integration_test/mediapipe_image_embedder_test.dart -d macos
//   (also -d <Android arm64 emulator or device> (not x86_64, which is not a
//   host), -d <iOS simulator>; the model, 4 MB, is downloaded from Hugging
//   Face on first run)

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_example/image_search/eg2_vision_samples.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

bool _initialized = false;

/// The bodies that ran to their last line; the sentinel checks it.
final _done = <String>{};

Future<EmbeddingModel> _ensure() async {
  if (!_initialized) {
    await FlutterEdgeAi.initialize(
      embeddingBackends: const [
        MediaPipeEmbeddingBackend(
          usageLogging: GoogleUsageLogging.acknowledged,
        ),
      ],
    );
    await FlutterEdgeAi.installEmbedder()
        .fromCatalog(MediaPipeEmbedders.mobilenetV3Small.generic)
        .install();
    _initialized = true;
  }
  return FlutterEdgeAi.getActiveEmbedder(supportImage: true);
}

Future<Uint8List> _asset(String key) async =>
    (await rootBundle.load(key)).buffer.asUint8List();

double _cos(List<double> a, List<double> b) {
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
    na += a[i] * a[i];
    nb += b[i] * b[i];
  }
  return dot / (math.sqrt(na) * math.sqrt(nb));
}

void _expectUnit(List<double> v) {
  expect(v.every((x) => x.isFinite), isTrue);
  expect(v.any((x) => x != 0), isTrue);
  final norm = math.sqrt(v.fold<double>(0, (s, x) => s + x * x));
  expect(norm, closeTo(1.0, 1e-3));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('loads from the catalog on the CPU: 1024 values, images only', (
    _,
  ) async {
    final model = await _ensure();
    expect(model.activeBackend, PreferredBackend.cpu);
    expect(model.dimension, 1024);
    expect(model.modalities, {EmbeddingModality.image});
    final v = await model.embed(
      EmbeddingInput.image(await _asset(eg2VisionSampleAsset('circle'))),
      taskType: TaskType.sentenceSimilarity,
    );
    expect(v, hasLength(1024));
    _expectUnit(v);
    // ignore: avoid_print
    print('[mp-img] dim=${v.length} backend=${model.activeBackend}');
    _done.add('load');
  });

  testWidgets('each scene\'s duplicate JPEG ranks its own PNG first', (
    _,
  ) async {
    final model = await _ensure();
    final scenes = eg2VisionSampleCaptions.keys.toList();
    final index = <String, List<double>>{};
    for (final s in scenes) {
      index[s] = await model.embed(
        EmbeddingInput.image(await _asset(eg2VisionSampleAsset(s))),
        taskType: TaskType.sentenceSimilarity,
      );
    }
    var hits = 0;
    for (final s in scenes) {
      final q = await model.embed(
        EmbeddingInput.image(await _asset(eg2VisionDuplicateAsset(s))),
        taskType: TaskType.sentenceSimilarity,
      );
      final ranked = scenes.toList()
        ..sort((a, b) => _cos(q, index[b]!).compareTo(_cos(q, index[a]!)));
      final own = _cos(q, index[s]!);
      // ignore: avoid_print
      print(
        '[mp-img] $s: top1=${ranked.first} own cos=${own.toStringAsFixed(4)}',
      );
      if (ranked.first == s) hits++;
    }
    expect(hits, scenes.length);
    _done.add('rank');
  });

  testWidgets('EXIF orientation is honoured by Google\'s loader', (_) async {
    final model = await _ensure();
    final rotated = await model.embed(
      EmbeddingInput.image(
        await _asset('assets/eg2_vision/portrait_exif6.jpg'),
      ),
      taskType: TaskType.sentenceSimilarity,
    );
    final upright = await model.embed(
      EmbeddingInput.image(
        await _asset('assets/eg2_vision/portrait_upright.jpg'),
      ),
      taskType: TaskType.sentenceSimilarity,
    );
    final c = _cos(rotated, upright);
    // ignore: avoid_print
    print('[mp-img] exif6 vs upright cos=${c.toStringAsFixed(4)}');
    expect(c, greaterThan(0.95));
    _done.add('exif');
  });

  testWidgets(
    'an explicit gpu is refused by name and the embedder keeps serving',
    (_) async {
      final model = await _ensure();
      await expectLater(
        FlutterEdgeAi.getActiveEmbedder(
          preferredBackend: PreferredBackend.gpu,
          supportImage: true,
        ),
        throwsA(
          isA<EmbeddingLoadException>().having(
            (e) => e.engine,
            'engine',
            'MediaPipe',
          ),
        ),
      );
      final v = await model.embed(
        EmbeddingInput.image(await _asset(eg2VisionSampleAsset('square'))),
        taskType: TaskType.sentenceSimilarity,
      );
      _expectUnit(v);
      _done.add('gpu');
    },
  );

  testWidgets('a failed call is reported, then the task is recreated', (
    _,
  ) async {
    final model = await _ensure();
    final good = await _asset(eg2VisionSampleAsset('stop_sign'));
    final before = await model.embed(
      EmbeddingInput.image(good),
      taskType: TaskType.sentenceSimilarity,
    );
    // A JPEG signature and nothing else: it passes core's format check and
    // fails in Google's loader.
    final broken = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0, 0, 0, 0, 0]);
    Object? error;
    try {
      await model.embed(
        EmbeddingInput.image(broken),
        taskType: TaskType.sentenceSimilarity,
      );
    } on Object catch (e) {
      error = e;
    }
    // ignore: avoid_print
    print('[mp-img] broken image: ${error.runtimeType}: $error');
    // Google's failure, as the pass reports it, reaches the caller as it is.
    expect(
      error,
      isA<EmbeddingEngineException>().having(
        (e) => e.engine,
        'engine',
        'MediaPipe',
      ),
    );
    final after = await model.embed(
      EmbeddingInput.image(good),
      taskType: TaskType.sentenceSimilarity,
    );
    expect(_cos(before, after), closeTo(1.0, 1e-4));
    _done.add('broken');
  });

  testWidgets('sentinel: every body above ran to its last line', (_) async {
    expect(_done, {'load', 'rank', 'exif', 'gpu', 'broken'});
  });
}
