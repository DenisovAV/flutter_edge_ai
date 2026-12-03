// On-device Matcha TTS e2e — installs Matcha-TTS from HuggingFace and
// synthesizes through the public API (initialize -> installTts ->
// getActiveTts -> synthesize), comparing the output sample by sample against
// a committed golden PCM (macOS arm64 CPU, 2026-07-28, fixed CFM seed).
//
// The comparison is numeric, not byte-exact. The pipeline is deterministic on
// one machine (two runs are bit-identical), but the CPU graphs' float32 sums
// are ordered differently per ISA and per LiteRT build, so the final
// float -> int16 rounding flips by one step on a few percent of samples:
// measured 2026-11-30 against this golden, macOS arm64 (M5 Pro) max 1 LSB on
// 672 samples, Windows x64 (Lunar Lake, Panther Lake) and Linux x64 max 2 LSB
// on 1053, error RMS at most 7.4e-6 (SNR 80 dB). The bounds below leave about
// 4x headroom; a wrong seed, mel normalization, model revision or fp16
// compute moves samples by hundreds of LSB, a truncation changes the length.
//
// Run: cd packages/flutter_edge_ai/example && \
//   flutter test integration_test/tts_matcha_test.dart -d macos
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show FlutterEdgeAi, TtsModelType;
import 'package:flutter_edge_ai_speech/flutter_edge_ai_speech.dart'
    show LiteRtTtsBackend, LiteRtSpeechModels;

import 'registry_evidence.dart';

final _modelUrl = pinnedRepoUrl(
  LiteRtSpeechModels.matchaTts.bundle.files.first,
);

/// Samples in the golden: 0.882 s at 22050 Hz.
const _goldenSamples = 19456;

/// Largest per-sample difference from the golden, in int16 steps.
const _maxAbsDiffLsb = 8;

/// Largest RMS of the difference from the golden, as a fraction of full
/// scale (about 1 LSB).
const _maxErrorRms = 3e-5;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Matcha synthesizes "Hello world." within $_maxAbsDiffLsb LSB of the '
    'golden PCM',
    (_) async {
      final speechBackend = speechBackendFromDefine();
      await FlutterEdgeAi.initialize(ttsBackends: const [LiteRtTtsBackend()]);

      await FlutterEdgeAi.installTts()
          .fromNetwork(_modelUrl)
          .ofType(TtsModelType.matcha)
          .install();

      final synth = await FlutterEdgeAi.getActiveTts(
        preferredBackend: speechBackend,
      );

      try {
        final pcm = await synth.synthesize('Hello world.');

        final golden = await rootBundle.load('assets/test/tts_golden.pcm');
        final goldenSamples = Int16List.sublistView(
          golden.buffer.asUint8List(golden.offsetInBytes, golden.lengthInBytes),
        );
        final samples = Int16List.sublistView(pcm);

        var sumSquares = 0.0;
        for (final s in samples) {
          sumSquares += (s / 32768.0) * (s / 32768.0);
        }
        final rms = samples.isEmpty
            ? 0.0
            : math.sqrt(sumSquares / samples.length);

        final n = math.min(samples.length, goldenSamples.length);
        var maxAbsDiff = 0;
        var maxAt = -1;
        var differing = 0;
        var errorSquares = 0.0;
        for (var i = 0; i < n; i++) {
          final d = samples[i] - goldenSamples[i];
          if (d != 0) differing++;
          if (d.abs() > maxAbsDiff) {
            maxAbsDiff = d.abs();
            maxAt = i;
          }
          errorSquares += (d / 32768.0) * (d / 32768.0);
        }
        final errorRms = n == 0 ? 0.0 : math.sqrt(errorSquares / n);

        debugPrint(
          'TTS-MATCHA-TEST<<<samples=${samples.length} '
          'goldenSamples=${goldenSamples.length} '
          'sampleRate=${synth.sampleRate} rms=$rms '
          'differing=$differing maxAbsDiffLsb=$maxAbsDiff@$maxAt '
          'errorRms=${errorRms.toStringAsExponential(3)}>>>',
        );

        expect(synth.sampleRate, 22050);
        expect(goldenSamples.length, _goldenSamples);
        expect(
          samples.length,
          _goldenSamples,
          reason: 'PCM length diverged from the golden',
        );
        expect(
          rms,
          greaterThan(0.005),
          reason: 'RMS too close to silence: $rms',
        );
        expect(
          maxAbsDiff,
          lessThanOrEqualTo(_maxAbsDiffLsb),
          reason: 'sample $maxAt differs from the golden by $maxAbsDiff LSB',
        );
        expect(
          errorRms,
          lessThanOrEqualTo(_maxErrorRms),
          reason: 'error RMS against the golden is $errorRms',
        );
        // Speech ran on SPEECH_BACKEND: it fails rather than fall back.
        await recordEvidence(
          path: await FlutterEdgeAi.getModelPath(
            'matcha__matcha_textenc_fp16.tflite',
          ),
          backend: speechBackend,
          check: 'synthesizes the golden pcm within $_maxAbsDiffLsb lsb',
          companions: await installedFilePaths(FlutterEdgeAi.activeTtsSpec),
        );
      } finally {
        await synth.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
