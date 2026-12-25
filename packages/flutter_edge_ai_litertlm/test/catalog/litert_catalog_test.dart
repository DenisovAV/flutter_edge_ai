// The generated catalog: where each variant runs on each host, checked
// against the loader's own rules, and recorded for the website.
//
// model_registry/snapshots/flutter_edge_ai_litertlm.json is every variant's
// backendsHere on every host. A change to the NPU vendor table or to the
// registry shows up as a diff of it; write it with
//   UPDATE_GOLDENS=1 flutter test test/catalog/litert_catalog_test.dart

import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:litertlm_dart/internal_io.dart'
    show textBackendsAllowedForTesting;
import 'package:flutter_edge_ai_litertlm/src/catalog/litert_catalog.dart'
    show debugLiteRtCatalogHost;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_edge_ai_litertlm/src/adapter/runtime_mapping.dart';

/// Every host the website shows, `Abi.current()` spelling; null is the web.
const _hosts = <String, String?>{
  'android_arm64': 'android_arm64',
  'ios_arm64': 'ios_arm64',
  'macos_arm64': 'macos_arm64',
  'linux_x64': 'linux_x64',
  'linux_arm64': 'linux_arm64',
  'windows_x64': 'windows_x64',
  'web': null,
};

/// Backends a release withholds from a variant the loader would run.
const _withheld = <String, Set<PreferredBackend>>{
  'translategemma-4b-it/int4': {PreferredBackend.gpu},
  'translategemma-4b-it/int8': {PreferredBackend.gpu},
  'translategemma-4b-it/int4-multimodal': {PreferredBackend.gpu},
  // Unrelated text on both Linux GPUs on native-v0.20.1-a (the Intel ADL
  // GT2 in one of two probes), and on the vivo Adreno 616 on 0.20.0 (#865).
  // Not run on Metal or D3D12.
  'qwen3.5-0.8b/mixed48-h1024': {PreferredBackend.gpu},
  // No composite ops: its GPU programs never restore from the cache, and Mali
  // fails engine create (LiteRT-LM #4178); int8-composite-v0200 is the 2B's GPU
  // build.
  'qwen3.5-2b/int8': {PreferredBackend.gpu},
  'qwen3-0.6b/standard': {
    PreferredBackend.cpu,
    PreferredBackend.gpu,
    PreferredBackend.npu,
  },
  // LFM plain exports and LiteRT-LM 0.19 GPU composites: refused at GPU
  // engine create on 0.20, "the graph is not fully delegated" (measured on
  // Metal 2026-12-12 for LFM2.5-1.2B-Instruct int4 and LFM2-700M's composite;
  // the model cards say it of every plain export). The _v0200 builds run there.
  'lfm2-700m/int4-composite-v0190': {PreferredBackend.gpu},
  'lfm2.5-350m/int4-composite-v0190': {PreferredBackend.gpu},
  'lfm2.5-1.2b-instruct/int4': {PreferredBackend.gpu},
  'lfm2.5-1.2b-instruct/int8': {PreferredBackend.gpu},
  'lfm2.5-1.2b-thinking/int4': {PreferredBackend.gpu},
  'lfm2.5-1.2b-thinking/int8': {PreferredBackend.gpu},
  'lfm2.5-1.2b-jp/int4': {PreferredBackend.gpu},
  'lfm2.5-1.2b-jp/int8': {PreferredBackend.gpu},
  'lfm2.5-2.6b/int4': {PreferredBackend.gpu},
  'lfm2.5-2.6b/int8': {PreferredBackend.gpu},
  // Its chat template renders typed content as empty (measured 2026-11-29).
  'qwen3-0.6b/mixed-int4': {
    PreferredBackend.cpu,
    PreferredBackend.gpu,
    PreferredBackend.npu,
  },
};

const _registry = '../../model_registry';

T _on<T>(String? abi, T Function() read) {
  debugLiteRtCatalogHost = () => abi;
  try {
    return read();
  } finally {
    debugLiteRtCatalogHost = null;
  }
}

Set<PreferredBackend> _here(CatalogVariant v, String? abi) =>
    _on(abi, () => v.backendsHere);

const _cpu = {PreferredBackend.cpu};
const _npu = {PreferredBackend.npu};
const _gpu = {PreferredBackend.gpu};
const _none = <PreferredBackend>{};

void main() {
  // Core 2.9.0 pins a catalog install to the provider whose
  // modelCatalog.name is the variant's catalogName (design 13): the two
  // must agree for every variant the provider offers.
  test('every variant\'s catalogName is its provider\'s catalog name', () {
    for (final source in <ModelCatalogSource>[
      LiteRtLmEngine(),
      const LiteRtEmbeddingBackend(),
    ]) {
      final catalog = source.modelCatalog;
      for (final model in catalog.models) {
        for (final variant in model.variants) {
          expect(variant.catalogName, catalog.name, reason: variant.id);
        }
      }
    }
  });

  group('where an LLM runs', () {
    final gemma = LiteRtLmModels.gemma4E2bIt;

    test('a generic file runs natively on what its text model allows', () {
      expect(_here(gemma.generic, 'macos_arm64'), {
        PreferredBackend.gpu,
        PreferredBackend.cpu,
      });
      expect(_here(gemma.generic, null), _none);
    });

    test('a web bundle runs on the web only, on the GPU', () {
      expect(_here(gemma.webGpu, null), _gpu);
      expect(_here(gemma.webGpu, 'android_arm64'), _none);
    });

    test('a withheld web bundle runs nowhere, not even on the web', () {
      // ignore: deprecated_member_use_from_same_package
      expect(_here(gemma.web, null), _none);
    });

    test('an NPU build runs where its vendor\'s dispatch ships', () {
      expect(_here(gemma.npuSm8750, 'android_arm64'), _npu);
      expect(_here(gemma.npuSm8750, 'linux_arm64'), _npu);
      expect(_here(gemma.npuSm8750, 'windows_x64'), _none);
      expect(_here(gemma.npuTensorG6, 'android_arm64'), _npu);
      expect(_here(gemma.npuTensorG6, 'linux_arm64'), _none);
      expect(_here(gemma.npuPtl, 'windows_x64'), _npu);
      expect(_here(gemma.npuPtl, 'android_arm64'), _none);
    });

    test('a generic file also offers the NPU on Linux x64 and Windows x64, '
        'where NVIDIA TensorRT-RTX compiles it on the device (with '
        'nvidia_npu, known only at load, as for the other opt-in vendors)', () {
      for (final abi in ['linux_x64', 'windows_x64']) {
        expect(_here(gemma.generic, abi), {
          PreferredBackend.gpu,
          PreferredBackend.cpu,
          PreferredBackend.npu,
        }, reason: abi);
        // Not a GPU_ARTISAN build, not another vendor's NPU build.
        expect(_here(gemma.gpu, abi), _gpu, reason: abi);
        expect(_here(gemma.npuSm8750, abi), _none, reason: abi);
      }
      for (final abi in ['linux_arm64', 'android_arm64', 'macos_arm64']) {
        expect(
          _here(gemma.generic, abi),
          isNot(contains(PreferredBackend.npu)),
          reason: abi,
        );
      }
      // The web never offers it.
      expect(_here(gemma.generic, null), _none);
      expect(_here(gemma.webGpu, null), _gpu);
    });

    test('a GPU the registry withholds as broken offers no NPU either: the '
        'on-device compile is the GPU\'s', () {
      for (final variant in [
        LiteRtLmModels.translategemma4bIt.int4,
        LiteRtLmModels.translategemma4bIt.int8,
      ]) {
        for (final abi in ['linux_x64', 'windows_x64']) {
          expect(_here(variant, abi), _cpu, reason: '${variant.id} $abi');
        }
      }
    });

    test('an EmbeddingGemma 2 bundle on Linux x64 and Windows x64 runs '
        'exactly where its own rule says, never the LLM on-device compile', () {
      final text = LiteRtEmbedders.embeddinggemma2Text270m.generic;
      for (final abi in ['linux_x64', 'windows_x64']) {
        expect(_here(text, abi), {
          PreferredBackend.cpu,
          PreferredBackend.gpu,
        }, reason: abi);
      }
    });

    test('a MediaTek build runs on Android arm64 only', () {
      for (final MapEntry(key: host, value: abi) in _hosts.entries) {
        expect(
          _here(LiteRtLmModels.qwen3_0_6b.npuMt6993, abi),
          abi == 'android_arm64' ? _npu : _none,
          reason: host,
        );
      }
    });

    test('a withheld backend is not offered', () {
      expect(
        _here(LiteRtLmModels.translategemma4bIt.int4, 'macos_arm64'),
        _cpu,
      );
    });

    test('a withheld variant stays in the catalog and runs nowhere', () {
      expect(
        LiteRtLmModels.qwen3_0_6b.variants.map((v) => v.id),
        contains('qwen3-0.6b/standard'),
      );
      final standard = LiteRtLmModels.qwen3_0_6b.variants.firstWhere(
        (v) => v.id == 'qwen3-0.6b/standard',
      );
      for (final abi in _hosts.values) {
        expect(_here(standard, abi), _none, reason: '$abi');
      }
    });

    test('the Gemma 3 Qualcomm builds of LiteRT-LM#3508 are not in the '
        'catalog; the one that keeps its chunks is', () {
      final ids = [
        for (final m in [
          LiteRtLmModels.gemma3_1bIt,
          LiteRtLmModels.gemma3_270mIt,
        ])
          for (final v in m.variants) v.id,
      ];
      for (final gone in [
        'gemma-3-1b-it/npu-sm8550',
        'gemma-3-1b-it/npu-sm8650',
        'gemma-3-1b-it/npu-sm8750',
        'gemma-3-270m-it/npu-sm8550',
        'gemma-3-270m-it/npu-sm8650',
        'gemma-3-270m-it/npu-sm8750',
        'gemma-3-270m-it/npu-sm8850',
      ]) {
        expect(ids, isNot(contains(gone)));
      }
      expect(
        _here(LiteRtLmModels.gemma3_1bIt.npuSm8850, 'android_arm64'),
        _npu,
      );
    });
  });

  group('a host the native archive is not published for', () {
    for (final abi in ['windows_arm64', 'macos_x64', 'android_x64']) {
      test('$abi runs nothing', () {
        expect(_here(LiteRtLmModels.gemma4E2bIt.generic, abi), _none);
        expect(
          _here(LiteRtEmbedders.embeddinggemma2Text270m.generic, abi),
          _none,
        );
        expect(_here(LiteRtEmbedders.embeddinggemma300m.seq256, abi), _none);
      });
    }
  });

  group('where an embedder runs', () {
    final eg2 = LiteRtEmbedders.embeddinggemma2Text270m;
    final eg1 = LiteRtEmbedders.embeddinggemma300m;

    test('an EmbeddingGemma 2 bundle: CPU natively, WebGPU on the web', () {
      expect(_here(eg2.generic, 'android_arm64'), _cpu);
      // Where the loader honours the GPU for it (native-v0.19.0-a).
      for (final abi in ['linux_x64', 'windows_x64', 'macos_arm64']) {
        expect(_here(eg2.generic, abi), {
          PreferredBackend.cpu,
          PreferredBackend.gpu,
        }, reason: abi);
      }
      // Per bundle, as describe() refuses: the catalog offers the GPU only
      // where that bundle has run (liteRtLmEmbeddingGpuMeasured).
      final eg2v = LiteRtEmbedders.embeddinggemma2TextVision440m.generic;
      final eg2a = LiteRtEmbedders.embeddinggemma2_740m.generic;
      expect(_here(eg2v, 'linux_x64'), {
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      });
      expect(_here(eg2v, 'windows_x64'), _cpu);
      expect(_here(eg2v, 'macos_arm64'), _cpu);
      expect(_here(eg2a, 'linux_x64'), {
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      });
      expect(_here(eg2a, 'windows_x64'), _cpu);
      expect(_here(eg2a, 'macos_arm64'), {
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      });
      expect(_here(eg2.generic, null), _gpu);
      expect(_here(eg2.npuSm8850, 'android_arm64'), _npu);
      expect(_here(eg2.npuSm8850, null), _none);
      expect(_here(eg2.npuMt6991, 'android_arm64'), _npu);
      expect(_here(eg2.npuMt6991, 'linux_arm64'), _none);
    });

    test('a .tflite model: CPU natively, never an NPU build', () {
      expect(_here(eg1.seq256, 'android_arm64'), _cpu);
      expect(_here(eg1.seq256, null), {
        PreferredBackend.cpu,
        PreferredBackend.gpu,
      });
      expect(_here(eg1.seq256NpuSm8550, 'android_arm64'), _none);
    });
  });

  group('LiteRtLmNpuTarget names the vendor as core does', () {
    test('every stamp a published bundle carries', () {
      NpuVendor? of(String stamp) =>
          LiteRtLmNpuTarget(vendor: stamp, soc: 'x').npuVendor;
      expect(of('Qualcomm'), NpuVendor.qualcomm);
      expect(of('Google'), NpuVendor.googleTensor);
      expect(of('MediaTek'), NpuVendor.mediatek);
      expect(of('IntelOpenVINO'), NpuVendor.intel);
      expect(of('Acme'), isNull);
    });
  });

  group('variantFor on the generated catalog', () {
    final gemma = LiteRtLmModels.gemma4E2bIt;

    test('on the web a model whose web build is withheld has no variant', () {
      expect(_on(null, LiteRtLmModels.gemma4E4bIt.variantFor), isNull);
    });

    test('natively the generic file, on the web the web bundle', () {
      expect(_on('macos_arm64', gemma.variantFor), same(gemma.generic));
      expect(_on(null, gemma.variantFor), same(gemma.webGpu));
    });

    test('the NPU build for the device SoC', () {
      expect(
        _on(
          'android_arm64',
          () => gemma.variantFor(
            npu: const LiteRtLmNpuTarget(vendor: 'Google', soc: 'Tensor_G6'),
          ),
        ),
        same(gemma.npuTensorG6),
      );
    });

    test('Qwen3.5: the CPU gets the first build, a GPU request the build '
        'that runs on the GPU', () {
      final small = LiteRtLmModels.qwen3_5_0_8b;
      final large = LiteRtLmModels.qwen3_5_2b;
      for (final abi in ['android_arm64', 'linux_x64', 'macos_arm64']) {
        expect(
          _on(abi, () => small.variantFor(backend: PreferredBackend.cpu)),
          same(small.mixed48H1024),
          reason: abi,
        );
        // mixed48-h1024 is withheld on the GPU; vl-int8 is listed before
        // dynamic-wi8, which is broken on the vivo GPU.
        expect(
          _on(abi, () => small.variantFor(backend: PreferredBackend.gpu)),
          same(small.vlInt8),
          reason: abi,
        );
        // int8 is withheld on the GPU and stays the 2B's CPU build;
        // int8-composite-v0200 is listed before vl-int8, so the GPU gets it.
        expect(
          _on(abi, () => large.variantFor(backend: PreferredBackend.cpu)),
          same(large.int8),
          reason: abi,
        );
        expect(
          _on(abi, () => large.variantFor()),
          same(large.int8),
          reason: abi,
        );
        expect(
          _on(abi, () => large.variantFor(backend: PreferredBackend.gpu)),
          same(large.int8CompositeV0200),
          reason: abi,
        );
      }
    });
  });

  test('every variant agrees with the loader on its text backends', () {
    for (final model in LiteRtLmModels.all) {
      for (final v in model.variants) {
        if (v.isWebBundle) continue;
        final info = _bundleInfo(v.file.sha256);
        final loader = {
          for (final b in textBackendsAllowedForTesting(info.info)) b.toCore,
        };
        if (v.npuTarget == null) {
          expect(
            _here(v, 'macos_arm64'),
            loader.difference(_withheld[v.id] ?? const {}),
            reason: v.id,
          );
          // Where a vendor compiles a generic bundle on the device, the
          // loader's rule with that compile reachable.
          final onDevice = {
            for (final b in textBackendsAllowedForTesting(
              info.info,
              onDeviceCompile: true,
            ))
              b.toCore,
          };
          final withheld = _withheld[v.id] ?? const <PreferredBackend>{};
          for (final abi in ['linux_x64', 'windows_x64']) {
            expect(
              _here(v, abi),
              onDevice.difference({
                ...withheld,
                // A withheld GPU takes the on-device compile with it.
                if (withheld.contains(PreferredBackend.gpu))
                  PreferredBackend.npu,
              }),
              reason: '${v.id} on $abi',
            );
          }
        } else {
          expect(
            loader,
            _npu,
            reason: '${v.id}: the loader runs it on the NPU',
          );
        }
      }
    }
  });

  test('the snapshot of every variant on every host', () {
    final snapshot = <String, Object?>{
      for (final variant in [
        for (final m in LiteRtLmModels.all) ...m.variants,
        for (final m in LiteRtEmbedders.all) ...m.variants,
      ])
        variant.id: {
          for (final MapEntry(key: host, value: abi) in _hosts.entries)
            host: [
              for (final b in PreferredBackend.values)
                if (_here(variant, abi).contains(b)) b.name,
            ],
        },
    };
    final actual =
        '${const JsonEncoder.withIndent('  ').convert({'package': 'flutter_edge_ai_litertlm', 'backends_here': snapshot})}\n';
    final golden = File('$_registry/snapshots/flutter_edge_ai_litertlm.json');
    if (Platform.environment['UPDATE_GOLDENS'] == '1') {
      // A snapshot written on CI would pass whatever the change did to it.
      if ((Platform.environment['CI'] ?? '').isNotEmpty) {
        fail('UPDATE_GOLDENS=1 is refused while CI is set');
      }
      golden
        ..createSync(recursive: true)
        ..writeAsStringSync(actual);
      return;
    }
    expect(
      actual,
      golden.readAsStringSync(),
      reason:
          'Where a variant runs changed. If that is intended, write the '
          'snapshot with UPDATE_GOLDENS=1 and commit it with the change.',
    );
  });
}

/// The bundle as the loader would read it, from the facts
/// inspect_bundle_test.dart read from its bytes.
LiteRtLmBundleInfo _bundleInfo(String sha256) {
  final facts =
      jsonDecode(File('$_registry/derived/$sha256.json').readAsStringSync())
          as Map<String, Object?>;
  LiteRtLmNpuTarget? target(Object? stamp) {
    if (stamp is! String) return null;
    final slash = stamp.indexOf('/');
    return LiteRtLmNpuTarget(
      vendor: stamp.substring(0, slash),
      soc: stamp.substring(slash + 1),
    );
  }

  final sections = [
    for (final s in (facts['sections'] as List? ?? const []))
      if (s case final Map<String, Object?> section)
        LiteRtLmSection(
          dataType: section['data_type']! as String,
          begin: 0,
          end: section['length']! as int,
          items: {...(section['items'] as Map<String, Object?>? ?? const {})},
          npuTarget: target(section['npu_target']),
        ),
  ];
  return LiteRtLmBundleInfo(
    majorVersion: 1,
    minorVersion: 0,
    patchVersion: 0,
    systemMetadata: const {},
    sections: sections,
    fileLength: facts['size']! as int,
  );
}
