// The NPU vendor table every per-vendor answer switches over: which stamps a
// vendor owns, which hosts it runs on, and how a list of them reads.

import 'dart:ffi' show Abi;

import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart'
    show LiteRtLmNpuTarget;
import 'package:litertlm_dart/internal.dart' hide ActivationDataType;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('NpuStack.forStamp', () {
    test('matches the stamp LiteRT writes, in any case', () {
      expect(NpuStack.forStamp('Qualcomm'), NpuStack.qualcomm);
      expect(NpuStack.forStamp('QUALCOMM'), NpuStack.qualcomm);
      expect(NpuStack.forStamp('Google'), NpuStack.googleTensor);
      expect(NpuStack.forStamp('GOOGLE'), NpuStack.googleTensor);
      // Read from Google's embeddinggemma-2-text-270m_MediaTek_MT6991.litertlm:
      // vendor `MediaTek`, SoC `mt6991`.
      expect(NpuStack.forStamp('MediaTek'), NpuStack.mediatek);
      expect(NpuStack.forStamp('mediatek'), NpuStack.mediatek);
      expect(NpuStack.forStamp('IntelOpenVINO'), NpuStack.intel);
      expect(NpuStack.forStamp('intelopenvino'), NpuStack.intel);
      // Read from coreai's gemma-4-E2B-it_Apple_APPLE_SILICON.litertlm:
      // vendor `Apple`, SoC `APPLE_SILICON`.
      expect(NpuStack.forStamp('Apple'), NpuStack.appleCoreAi);
      expect(NpuStack.forStamp('APPLE'), NpuStack.appleCoreAi);
      // LiteRT's NVIDIA compiler plugin: kPluginManufacturer = "NVIDIA".
      expect(NpuStack.forStamp('NVIDIA'), NpuStack.nvidiaTensorRtRtx);
      expect(NpuStack.forStamp('nvidia'), NpuStack.nvidiaTensorRtRtx);
    });

    test('has no vendor for a stamp this package has no dispatch for', () {
      for (final stamp in ['Samsung', 'Intel', '']) {
        expect(NpuStack.forStamp(stamp), isNull, reason: stamp);
      }
    });

    test('a target names core\'s vendor for every stack core has a name for, '
        'by the one table', () {
      // Core's NpuVendor has no value for Apple Core AI or NVIDIA TensorRT-RTX
      // (adding one is a core API change), so exactly those two read null.
      const notInCore = {NpuStack.appleCoreAi, NpuStack.nvidiaTensorRtRtx};
      for (final stack in NpuStack.values) {
        final target = LiteRtLmNpuTarget(vendor: stack.stampVendor, soc: 'x');
        expect(
          target.npuVendor,
          notInCore.contains(stack) ? isNull : isNotNull,
          reason: stack.name,
        );
      }
      expect(
        const LiteRtLmNpuTarget(vendor: 'Unknown', soc: 'x').npuVendor,
        isNull,
      );
    });

    test('== is the stamp as written; sameSoc ignores case', () {
      const a = LiteRtLmNpuTarget(vendor: 'MediaTek', soc: 'MT6991');
      const b = LiteRtLmNpuTarget(vendor: 'mediatek', soc: 'mt6991');
      expect(a, isNot(b));
      expect(a, const LiteRtLmNpuTarget(vendor: 'MediaTek', soc: 'MT6991'));
      expect(a.sameSoc(b), isTrue);
    });

    test('npuVendorOf reads a target the same way', () {
      expect(
        npuVendorOf(const NpuStamp(vendor: 'Qualcomm', soc: 'SM8850')),
        NpuStack.qualcomm,
      );
      expect(
        npuVendorOf(const NpuStamp(vendor: 'Google', soc: 'Tensor_G5')),
        NpuStack.googleTensor,
      );
      expect(
        npuVendorOf(const NpuStamp(vendor: 'MediaTek', soc: 'mt6991')),
        NpuStack.mediatek,
      );
      expect(
        npuVendorOf(const NpuStamp(vendor: 'Samsung', soc: 'E9955')),
        isNull,
      );
    });
  });

  group('NpuStack.forAbi', () {
    test('Qualcomm, Google and MediaTek on Android, Qualcomm on Linux arm64, '
        'Apple Core AI on macOS arm64, NVIDIA on Linux x64, Intel then NVIDIA '
        'on Windows x64', () {
      expect(NpuStack.forAbi('android_arm64'), [
        NpuStack.qualcomm,
        NpuStack.googleTensor,
        NpuStack.mediatek,
      ]);
      expect(NpuStack.forAbi('linux_arm64'), [NpuStack.qualcomm]);
      expect(NpuStack.forAbi('macos_arm64'), [NpuStack.appleCoreAi]);
      expect(NpuStack.forAbi('linux_x64'), [NpuStack.nvidiaTensorRtRtx]);
      expect(NpuStack.forAbi('windows_x64'), [
        NpuStack.intel,
        NpuStack.nvidiaTensorRtRtx,
      ]);
    });

    test('nothing elsewhere', () {
      for (final abi in [
        'android_x64',
        'windows_arm64',
        'macos_x64',
        'ios_arm64',
      ]) {
        expect(NpuStack.forAbi(abi), isEmpty, reason: abi);
      }
    });
  });

  test('the table itself: every ABI is one Dart knows, every stamp lower '
      'case and owned by one vendor', () {
    // Guards a vendor added later without repeating its strings: a typo in an
    // ABI would silently drop that host, a mixed-case stamp would never match.
    final abiNames = {for (final abi in Abi.values) '$abi'};
    for (final vendor in NpuStack.values) {
      expect(abiNames, containsAll(vendor.abis), reason: vendor.name);
      expect(vendor.abis, isNotEmpty, reason: vendor.name);
      expect(
        vendor.stampVendor,
        vendor.stampVendor.toLowerCase(),
        reason: vendor.name,
      );
    }
    expect(
      NpuStack.values.map((v) => v.stampVendor).toSet(),
      hasLength(NpuStack.values.length),
    );
  });

  test('npuSentenceList reads like a sentence', () {
    expect(npuSentenceList(const []), '');
    expect(npuSentenceList(const ['A']), 'A');
    expect(npuSentenceList(const ['A', 'B']), 'A and B');
    expect(npuSentenceList(const ['A', 'B', 'C']), 'A, B and C');
  });
}
