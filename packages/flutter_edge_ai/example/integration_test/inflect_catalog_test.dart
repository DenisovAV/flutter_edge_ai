// On-device (macOS/desktop): Inflect-Nano-v2 installed FROM THE CATALOG
// (`installTts().fromCatalog`, core 2.9.0: exactly the variant's files) runs
// on the CPU from the any-length pair and on the GPU from the fixed-length
// set the same bundle carries; after an app restart the restored voice still
// has every file and runs on both.
//
// Two runs, the second a real restart of the app (same container):
//   flutter test integration_test/inflect_catalog_test.dart -d macos \
//     --dart-define=INFLECT_PHASE=install
//   flutter test integration_test/inflect_catalog_test.dart -d macos \
//     --dart-define=INFLECT_PHASE=restore
// INFLECT_PHASE=clear uninstalls the active voice; =upgrade installs the
// catalog bundle over an active Inflect voice 2.8 installed.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_edge_ai/engine.dart' show TtsModelTypeManifest;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'registry_evidence.dart';

const _phase = String.fromEnvironment('INFLECT_PHASE', defaultValue: 'install');

const _sentences = [
  'Hello there.',
  'This is flutter edge AI speaking from the catalog install.',
  'The quick brown fox jumps over the lazy dog, twice, without stopping.',
  'Quizzaciously, the zorbleflux recalibrated its thermo-spline.',
  'On-device speech synthesis keeps every word on the phone: nothing is '
      'sent to a server, the model runs where the user is, and the voice '
      'answers even without a network connection at all.',
];

List<double> _samples(Uint8List pcm) {
  final bd = ByteData.sublistView(pcm);
  return [
    for (var i = 0; i < pcm.length ~/ 2; i++)
      bd.getInt16(i * 2, Endian.little).toDouble(),
  ];
}

double _corr(List<double> a, List<double> b) {
  final n = math.min(a.length, b.length);
  var ma = 0.0, mb = 0.0;
  for (var i = 0; i < n; i++) {
    ma += a[i];
    mb += b[i];
  }
  ma /= n;
  mb /= n;
  var sab = 0.0, saa = 0.0, sbb = 0.0;
  for (var i = 0; i < n; i++) {
    final x = a[i] - ma, y = b[i] - mb;
    sab += x * y;
    saa += x * x;
    sbb += y * y;
  }
  return sab / math.sqrt(saa * sbb);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Inflect from the catalog: CPU and GPU ($_phase)', (
    tester,
  ) async {
    await FlutterEdgeAi.initialize(
      ttsBackends: const [LiteRtTtsBackend()],
      inferenceEngines: const [LiteRtLmEngine()],
    );
    final variant = LiteRtSpeechModels.inflectNanoV2.bundle;
    switch (_phase) {
      case 'clear':
        if (FlutterEdgeAi.activeTtsSpec != null) {
          await FlutterEdgeAi.uninstallTts();
        }
        expect(FlutterEdgeAi.activeTtsSpec, isNull);
        return;
      case 'install-network':
        // The 6 files of the type's manifest, from the model's repository at
        // the old pin: an install storage v2 voice made by fromNetwork.
        if (FlutterEdgeAi.activeTtsSpec != null) {
          await FlutterEdgeAi.uninstallTts();
        }
        await FlutterEdgeAi.installTts()
            .fromNetwork(pinnedRepoUrl(variant.files.first))
            .ofType(TtsModelType.inflect)
            .install();
        expect([
          for (final f in FlutterEdgeAi.activeTtsSpec!.files) f.prefsKey,
        ], TtsModelType.inflect.manifest);
        return;
      case 'install':
        if (FlutterEdgeAi.activeTtsSpec != null) {
          await FlutterEdgeAi.uninstallTts();
        }
        await FlutterEdgeAi.installTts().fromCatalog(variant).install();
      case 'upgrade':
        // The voice an app on 2.8 installed (fromNetwork, the type's
        // manifest) is active; the catalog bundle is installed over it.
        final before = FlutterEdgeAi.activeTtsSpec!;
        expect(before.ttsModelType, TtsModelType.inflect);
        expect([
          for (final f in before.files) f.prefsKey,
        ], TtsModelType.inflect.manifest);
        debugPrint(
          '[inflect-catalog] upgrade: active before ${before.files.length} '
          'files',
        );
        await FlutterEdgeAi.installTts().fromCatalog(variant).install();
      case 'upgrade-cleared':
        // The same, with the 2.8 voice no longer active (its files stay).
        final before = FlutterEdgeAi.activeTtsSpec!;
        expect([
          for (final f in before.files) f.prefsKey,
        ], TtsModelType.inflect.manifest);
        await FlutterEdgeAi.clearActiveTtsIdentity();
        await FlutterEdgeAi.installTts().fromCatalog(variant).install();
      case 'restore':
        break;
      default:
        fail('INFLECT_PHASE=$_phase');
    }

    final spec = FlutterEdgeAi.activeTtsSpec!;
    expect(spec.ttsModelType, TtsModelType.inflect);
    expect(
      [for (final f in spec.files) f.prefsKey],
      [for (final f in variant.files) f.installFilename],
      reason: 'the active voice has every file of the variant',
    );
    debugPrint('[inflect-catalog] $_phase: ${spec.files.length} files');

    final pcm = <PreferredBackend, List<Uint8List>>{};
    final ms = <PreferredBackend, List<int>>{};
    final rate = <PreferredBackend, int>{};
    for (final backend in [PreferredBackend.cpu, PreferredBackend.gpu]) {
      final synth = await FlutterEdgeAi.getActiveTts(preferredBackend: backend);
      try {
        rate[backend] = synth.sampleRate;
        for (final s in _sentences) {
          final watch = Stopwatch()..start();
          final out = await synth.synthesize(s);
          (ms[backend] ??= []).add(watch.elapsedMilliseconds);
          (pcm[backend] ??= []).add(out);
        }
      } finally {
        await synth.close();
      }
    }
    final files = await installedFilePaths(spec);
    Future<void> record(PreferredBackend backend) async => recordEvidence(
      path: await FlutterEdgeAi.getModelPath(
        'inflect__inflect_text_encoder_fp16.tflite',
      ),
      backend: backend,
      check: 'synthesizes non-silent audio',
      companions: files,
    );

    // The CPU on its own: every sentence is audio, not silence, and at least
    // a fifth of a second long. Its evidence only once that holds.
    for (var i = 0; i < _sentences.length; i++) {
      final cpu = _samples(pcm[PreferredBackend.cpu]![i]);
      final nonZero = cpu.where((x) => x != 0).length;
      expect(nonZero, greaterThan(cpu.length ~/ 4), reason: 'CPU silence $i');
      expect(
        cpu.length,
        greaterThan(rate[PreferredBackend.cpu]! ~/ 5),
        reason: 'CPU sentence $i length',
      );
    }
    await record(PreferredBackend.cpu);

    // The GPU against the CPU: the same length and waveform. Its evidence
    // only once that holds.
    for (var i = 0; i < _sentences.length; i++) {
      final cpu = _samples(pcm[PreferredBackend.cpu]![i]);
      final gpu = _samples(pcm[PreferredBackend.gpu]![i]);
      final corr = _corr(cpu, gpu);
      final ratio = gpu.length / cpu.length;
      debugPrint(
        '[inflect-catalog] $_phase sentence $i: cpu ${cpu.length} samples '
        '${ms[PreferredBackend.cpu]![i]} ms, gpu ${gpu.length} samples '
        '${ms[PreferredBackend.gpu]![i]} ms, corr ${corr.toStringAsFixed(5)}, '
        'length ratio ${ratio.toStringAsFixed(4)}',
      );
      final nonZero = gpu.where((x) => x != 0).length;
      expect(nonZero, greaterThan(gpu.length ~/ 4), reason: 'GPU silence $i');
      expect((ratio - 1).abs(), lessThan(0.02), reason: 'sentence $i length');
      expect(corr, greaterThan(0.99), reason: 'sentence $i correlation');
    }
    await record(PreferredBackend.gpu);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
