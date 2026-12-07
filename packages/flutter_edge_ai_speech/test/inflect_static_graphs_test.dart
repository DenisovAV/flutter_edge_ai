// Inflect-Nano-v2 on the real graphs: the CPU runs the pair that takes any
// length, the GPU the fixed-length set (#923), and an install without that set
// keeps running on the CPU and is refused on the GPU.
//
// Needs a bundle directory: INFLECT_BUNDLE_DIR with the six files of the
// published bundle plus the five fixed-length graphs
// (InflectProfile.staticTextEncoderFiles, staticDecoderFile). Without it the
// tests skip. The GPU tests also need a GPU LiteRT reaches (macOS Metal here);
// set INFLECT_GPU=0 to skip them.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_edge_ai/engine.dart' show PreferredBackend;
import 'package:flutter_edge_ai_speech/src/litert/inflect_graph_plan.dart';
import 'package:flutter_edge_ai_speech/src/litert/inflect_tts_core.dart';
import 'package:flutter_edge_ai_speech/src/model/tts_model_profile.dart';
import 'package:flutter_edge_ai_speech/src/tts/inflect_text_frontend.dart';
import 'package:flutter_edge_ai_speech/src/tts/tts_text_normalizer.dart';
import 'package:flutter_test/flutter_test.dart';

const _sentences = [
  'Hello there, how can I help you today?',
  'The quick brown fox jumps over the lazy dog.',
  'On-device speech synthesis keeps your voice private and works without a '
      'network connection.',
  'Numbers like twenty seven, names like Berlin, and questions should all '
      'sound natural?',
  'Wow!',
  // One clause of more than 512 token ids (no punctuation): the GPU speaks
  // it in parts.
  'the list we need includes apples bananas cherries dates elderberries figs '
      'grapes honeydew kiwis lemons mangoes nectarines oranges papayas quinces '
      'raspberries strawberries tangerines watermelons and a few more things '
      'like bread butter cheese milk eggs flour sugar salt pepper rice beans '
      'and pasta for the whole week ahead',
];

const _profile = InflectProfile();

Map<String, String>? _bundle() {
  final dir = Platform.environment['INFLECT_BUNDLE_DIR'];
  if (dir == null) return null;
  if (!Directory(dir).existsSync()) {
    throw StateError('INFLECT_BUNDLE_DIR=$dir does not exist');
  }
  return {
    for (final f in Directory(dir).listSync().whereType<File>())
      f.uri.pathSegments.last: f.path,
  };
}

/// [paths] without the fixed-length set: an install made before it existed.
Map<String, String> _withoutStaticSet(Map<String, String> paths) => {
  for (final MapEntry(:key, :value) in paths.entries)
    if (!_profile.staticTextEncoderFiles.containsValue(key) &&
        key != _profile.staticDecoderFile)
      key: value,
};

/// Each sentence's clauses synthesized as the worker does, as one Int16 list
/// per sentence, and the median milliseconds per sentence.
Future<({List<Int16List> pcm, List<int> ms})> _speak(
  Map<String, String> paths,
  PreferredBackend backend,
) async {
  final core = await InflectTtsCore.load(
    profile: _profile,
    artifactPaths: paths,
    backend: backend,
  );
  try {
    final frontend = await InflectTextFrontend.load(
      _profile,
      paths,
      neuralG2p: core.neuralG2p,
    );
    final normalizer = TtsTextNormalizer.forLocale(_profile.locale, {});
    final pcm = <Int16List>[];
    final ms = <int>[];
    for (final sentence in _sentences) {
      final runs = <int>[];
      late Int16List out;
      for (var r = 0; r < 3; r++) {
        final sw = Stopwatch()..start();
        final parts = <int>[];
        for (final clause in normalizer.splitClauses(sentence)) {
          // As the worker does: on the GPU a clause longer than the encoder
          // takes is spoken in parts.
          for (final ids in inflectEncodeWithin(
            clause,
            frontend.encode,
            limit: core.maxTokenIds,
          )) {
            if (ids.isEmpty) continue;
            final bytes = core.synthesize(ids);
            parts.addAll(
              Int16List.view(
                bytes.buffer,
                bytes.offsetInBytes,
                bytes.length ~/ 2,
              ),
            );
          }
        }
        runs.add(sw.elapsedMilliseconds);
        out = Int16List.fromList(parts);
      }
      pcm.add(out);
      ms.add((runs..sort())[1]);
    }
    return (pcm: pcm, ms: ms);
  } finally {
    core.dispose();
  }
}

double _corr(Int16List a, Int16List b) {
  expect(a.length, b.length);
  double sa = 0, sb = 0, saa = 0, sbb = 0, sab = 0;
  final n = a.length;
  for (var i = 0; i < n; i++) {
    final x = a[i].toDouble(), y = b[i].toDouble();
    sa += x;
    sb += y;
    saa += x * x;
    sbb += y * y;
    sab += x * y;
  }
  final cov = sab / n - sa / n * (sb / n);
  return cov /
      math.sqrt(
        (saa / n - (sa / n) * (sa / n)) * (sbb / n - (sb / n) * (sb / n)),
      );
}

void main() {
  final paths = _bundle();
  final skip = paths == null ? 'INFLECT_BUNDLE_DIR is not set' : null;
  final gpuSkip =
      skip ??
      (Platform.environment['INFLECT_GPU'] == '0' ? 'INFLECT_GPU=0' : null);

  test(
    'the GPU speaks as the CPU does, from the fixed-length set',
    () async {
      final cpu = await _speak(paths!, PreferredBackend.cpu);
      final gpu = await _speak(paths, PreferredBackend.gpu);
      // The last sentence is one clause of more than 512 token ids: the GPU
      // speaks it in parts, the CPU whole, so its lengths differ and only its
      // length is compared.
      final whole = _sentences.length - 1;
      final corr = [
        for (var i = 0; i < whole; i++) _corr(gpu.pcm[i], cpu.pcm[i]),
      ];
      for (var i = 0; i < _sentences.length; i++) {
        // ignore: avoid_print
        print(
          'inflect s$i samples cpu=${cpu.pcm[i].length} '
          'gpu=${gpu.pcm[i].length} cpu=${cpu.ms[i]}ms gpu=${gpu.ms[i]}ms'
          '${i < whole ? ' corr=${corr[i].toStringAsFixed(5)}' : ''}',
        );
      }
      for (var i = 0; i < whole; i++) {
        expect(gpu.pcm[i].length, greaterThan(2400), reason: 'sentence $i');
        // The two runs differ in their fp16 text encoders, not in the GPU:
        // each export alone is 0.9985-0.9997 to PyTorch end to end (same
        // durations, same noise), and the fixed-length graphs give the same
        // audio on the CPU and the GPU (corr 1.00000; macOS Metal,
        // 2026-12-06).
        expect(corr[i], greaterThan(0.997), reason: 'sentence $i');
      }
      final ratio = gpu.pcm[whole].length / cpu.pcm[whole].length;
      expect(ratio, inInclusiveRange(0.9, 1.1), reason: 'the long clause');
    },
    skip: gpuSkip,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'an install without the fixed-length set runs on the CPU',
    () async {
      final out = await _speak(_withoutStaticSet(paths!), PreferredBackend.cpu);
      for (final pcm in out.pcm) {
        expect(pcm.length, greaterThan(2400));
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('an install without the fixed-length set is refused on the GPU', () {
    expect(
      () => InflectTtsCore.load(
        profile: _profile,
        artifactPaths: _withoutStaticSet(paths!),
        backend: PreferredBackend.gpu,
      ),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          inflectGpuNeedsStaticFiles([
            ..._profile.staticTextEncoderFiles.values,
            _profile.staticDecoderFile,
          ]),
        ),
      ),
    );
  }, skip: skip);
}
