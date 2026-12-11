// The prefill length LiteRT-LM's NPU executor runs a bundle with
// (`DetectPrefillSize`, v0.20.2), read in Dart to size the MediaTek warning
// (LiteRT-LM #4256). The real-bundle case is opt-in: MEDIATEK_GEMMA3_LITERTLM,
// Gemma3-1B-IT_q4_ekv1280_mt6989.litertlm.
@TestOn('vm')
library;

import 'dart:io';

import 'package:litertlm_dart/src/bundle/litertlm_bundle_reader.dart';
import 'package:test/test.dart';

void main() {
  test('the first bare prefill_<N>, in the model\'s order', () {
    expect(liteRtLmNpuPrefillSize(['decode', 'prefill_128']), 128);
    expect(liteRtLmNpuPrefillSize(['prefill_256', 'prefill_128']), 256);
    expect(liteRtLmNpuPrefillSize(['prefill_128_cache_1280']), 128);
  });

  test('auxiliary signatures and other names are skipped', () {
    expect(
      liteRtLmNpuPrefillSize([
        'prefill_mask_64',
        'prefill_rope_64',
        'prefill_cache_update_64',
        'prefill_embedder_64',
        'prefill_per_layer_embedder_64',
        'decode_prefill_64',
        'decode__64',
        'prefill',
        'prefill_x64',
        'prefill_0',
        'prefill_512',
      ]),
      512,
    );
    expect(liteRtLmNpuPrefillSize(['decode', 'prefill_mask_128']), isNull);
    expect(liteRtLmNpuPrefillSize([]), isNull);
  });

  test('selected signatures: only those count; empty selects all', () {
    const keys = ['decode', 'prefill_256', 'prefill_128'];
    expect(
      liteRtLmNpuPrefillSize(keys, selected: ['decode', 'prefill_128']),
      128,
    );
    expect(liteRtLmNpuPrefillSize(keys, selected: ['decode']), isNull);
    expect(liteRtLmNpuPrefillSize(keys, selected: []), 256);
  });

  test('the MT6989 Gemma 3 1B bundle prefills 128 at a time', () async {
    final path = Platform.environment['MEDIATEK_GEMMA3_LITERTLM'];
    if (path == null || !File(path).existsSync()) {
      markTestSkipped('MEDIATEK_GEMMA3_LITERTLM not set');
      return;
    }
    final info = await readBundleInfo(path);
    expect(await readLiteRtLmNpuPrefillSize(path, info), 128);
  });
}
