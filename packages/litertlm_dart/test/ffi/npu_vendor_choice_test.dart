// Which vendor a load runs on for Apple Core AI and NVIDIA TensorRT-RTX
// (chooseNpuVendor), over a fake host: the stamp decides for a compiled
// bundle, only a vendor that compiles on the device takes a generic one, and
// NVIDIA never shares a process with another vendor's dispatch.
import 'dart:async';

import 'package:litertlm_dart/src/bundle/litertlm_bundle_info.dart';
import 'package:litertlm_dart/src/ffi/npu_stack_manifest.dart';
import 'package:litertlm_dart/src/ffi/npu_vendor_host.dart';
import 'package:litertlm_dart/src/runtime/load_errors.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:test/test.dart';

final class _Host implements LiteRtLmNpuHost {
  _Host(
    this.abi, {
    this.missing = const {},
    this.unreachableVendors = const {},
  });

  @override
  final String abi;
  final Set<NpuStack> missing;
  final Set<NpuStack> unreachableVendors;
  final asked = <NpuStack>[];

  @override
  String get operatingSystem => abi.split('_').first;

  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async {
    asked.add(vendor);
    return missing.contains(vendor)
        ? NpuStackCheck.missing('${vendor.label} not bundled')
        : const NpuStackCheck.bundled();
  }

  @override
  String? unreachable(NpuStack vendor) => unreachableVendors.contains(vendor)
      ? '${vendor.label} unreachable'
      : null;

  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async => '/dispatch';
}

const _apple = NpuStamp(vendor: 'Apple', soc: 'APPLE_SILICON');
const _nvidia = NpuStamp(vendor: 'NVIDIA', soc: 'tensorrt-rtx');

void main() {
  test('the stamps name the new vendors, in any case', () {
    expect(NpuStack.forStamp('Apple'), NpuStack.appleCoreAi);
    expect(NpuStack.forStamp('NVIDIA'), NpuStack.nvidiaTensorRtRtx);
    expect(NpuStack.forStamp('nvidia'), NpuStack.nvidiaTensorRtRtx);
    expect(NpuStack.forAbi('macos_arm64'), [NpuStack.appleCoreAi]);
    expect(NpuStack.forAbi('ios_arm64'), isEmpty);
    expect(NpuStack.forAbi('linux_x64'), [NpuStack.nvidiaTensorRtRtx]);
    expect(NpuStack.forAbi('windows_x64'), [
      NpuStack.intel,
      NpuStack.nvidiaTensorRtRtx,
    ]);
    expect(
      [
        for (final v in NpuStack.values)
          if (v.compilesGenericBundles) v,
      ],
      [NpuStack.nvidiaTensorRtRtx],
    );
  });

  test('a Core AI bundle runs on Core AI on an Apple silicon Mac', () async {
    final host = _Host('macos_arm64');
    final choice = await chooseNpuVendor(target: _apple, host: host);
    expect((choice as NpuChosen).vendor, NpuStack.appleCoreAi);
  });

  test('a Core AI bundle on a Mac that cannot run it is refused with the '
      "probe's reason", () async {
    final host = _Host(
      'macos_arm64',
      unreachableVendors: {NpuStack.appleCoreAi},
    );
    final choice = await chooseNpuVendor(target: _apple, host: host);
    expect((choice as NpuRefused).reason, 'Apple Core AI unreachable');
  });

  test('a file that could not be read is never tried on Core AI: it has no '
      'compiler plugin, and LiteRT would run it on the CPU', () async {
    final host = _Host('macos_arm64');
    final choice = await chooseNpuVendor(target: null, host: host);
    expect(
      (choice as NpuRefused).reason,
      'the NPU of macos_arm64 (Apple Core AI) runs only bundles compiled for '
      'it, and this file could not be read to tell',
    );
    expect(host.asked, isEmpty);
    final generic = await chooseNpuVendor(
      target: null,
      host: host,
      genericBundle: true,
    );
    expect(
      (generic as NpuRefused).reason,
      startsWith(
        'no NPU stack for macos_arm64 compiles a bundle on the device',
      ),
    );
  });

  test('a Core AI bundle elsewhere is refused for its vendor', () async {
    for (final abi in ['linux_x64', 'windows_x64', 'ios_arm64']) {
      final choice = await chooseNpuVendor(target: _apple, host: _Host(abi));
      expect(
        (choice as NpuRefused).reason,
        'no Apple Core AI NPU dispatch stack ships for $abi',
        reason: abi,
      );
    }
  });

  group('Windows x64, where Intel and NVIDIA share the ABI', () {
    test('a generic bundle is offered to NVIDIA only: on Intel LiteRT would '
        'run it on the CPU and report the NPU', () async {
      final host = _Host('windows_x64');
      final choice = await chooseNpuVendor(
        target: null,
        host: host,
        genericBundle: true,
      );
      expect((choice as NpuChosen).vendor, NpuStack.nvidiaTensorRtRtx);
      expect(host.asked, [NpuStack.nvidiaTensorRtRtx]);
    });

    test('a generic bundle without the NVIDIA stack is refused with its '
        'reason, never given to Intel', () async {
      final host = _Host('windows_x64', missing: {NpuStack.nvidiaTensorRtRtx});
      final choice = await chooseNpuVendor(
        target: null,
        host: host,
        genericBundle: true,
      );
      expect((choice as NpuRefused).reason, 'NVIDIA TensorRT-RTX not bundled');
      expect(host.asked, [NpuStack.nvidiaTensorRtRtx]);
    });

    test('an unread file keeps the declaration order: Intel first', () async {
      final host = _Host('windows_x64');
      final choice = await chooseNpuVendor(target: null, host: host);
      expect((choice as NpuChosen).vendor, NpuStack.intel);
    });

    test(
      'an Intel bundle goes to Intel, an NVIDIA-stamped one to NVIDIA',
      () async {
        final intel = await chooseNpuVendor(
          target: const NpuStamp(vendor: 'IntelOpenVINO', soc: 'PTL'),
          host: _Host('windows_x64'),
        );
        expect((intel as NpuChosen).vendor, NpuStack.intel);
        final nvidia = await chooseNpuVendor(
          target: _nvidia,
          host: _Host('windows_x64'),
        );
        expect((nvidia as NpuChosen).vendor, NpuStack.nvidiaTensorRtRtx);
      },
    );
  });

  test('a generic bundle where no vendor compiles on the device is refused '
      'naming where one does', () async {
    final choice = await chooseNpuVendor(
      target: null,
      host: _Host('android_arm64'),
      genericBundle: true,
    );
    expect(
      (choice as NpuRefused).reason,
      'no NPU stack for android_arm64 compiles a bundle on the device (only '
      'NVIDIA TensorRT-RTX does, on linux_x64 and windows_x64)',
    );
  });

  test('NVIDIA never shares a process with another vendor\'s dispatch', () {
    expect(npuOtherVendorRefusal(null, NpuStack.nvidiaTensorRtRtx), isNull);
    expect(
      npuOtherVendorRefusal(
        NpuStack.nvidiaTensorRtRtx,
        NpuStack.nvidiaTensorRtRtx,
      ),
      isNull,
    );
    expect(
      npuOtherVendorRefusal(NpuStack.intel, NpuStack.nvidiaTensorRtRtx),
      contains('already prepared the Intel NPU dispatch'),
    );
    expect(
      npuOtherVendorRefusal(NpuStack.nvidiaTensorRtRtx, NpuStack.intel),
      contains('one process uses one NPU vendor'),
    );
    // The vendors that predate it keep LiteRT's behaviour.
    expect(npuOtherVendorRefusal(NpuStack.qualcomm, NpuStack.mediatek), isNull);
  });

  group('the vendor claim', () {
    setUp(debugResetNpuVendorClaim);
    tearDown(debugResetNpuVendorClaim);

    test(
      'is taken before the preparation\'s await: a concurrent load of '
      'NVIDIA is refused while Intel\'s directory is being prepared',
      () async {
        final intelDone = Completer<String>();
        final intel = claimNpuVendorWhile(
          NpuStack.intel,
          () => intelDone.future,
        );
        await expectLater(
          claimNpuVendorWhile(NpuStack.nvidiaTensorRtRtx, () async => 'n'),
          throwsA(isA<NpuDispatchUnavailableException>()),
        );
        intelDone.complete('i');
        expect(await intel, 'i');
        await expectLater(
          claimNpuVendorWhile(NpuStack.nvidiaTensorRtRtx, () async => 'n'),
          throwsA(isA<NpuDispatchUnavailableException>()),
        );
      },
    );

    test('a claim whose preparation failed is released', () async {
      await expectLater(
        claimNpuVendorWhile(
          NpuStack.nvidiaTensorRtRtx,
          () async => throw const NpuDispatchUnavailableException('no stack'),
        ),
        throwsA(isA<NpuDispatchUnavailableException>()),
      );
      expect(await claimNpuVendorWhile(NpuStack.intel, () async => 'i'), 'i');
    });

    test('a directory the caller prepared is under the same guard, and is '
        'refused for NVIDIA', () async {
      final host = npuHostWithDispatchDir(_Host('windows_x64'), '/d');
      expect(await host.prepareDispatchDir(NpuStack.intel), '/d');
      expect(
        () => host.prepareDispatchDir(NpuStack.nvidiaTensorRtRtx),
        throwsA(
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            contains('dispatchDir'),
          ),
        ),
      );
      await expectLater(
        claimNpuVendorWhile(NpuStack.nvidiaTensorRtRtx, () async => 'n'),
        throwsA(isA<NpuDispatchUnavailableException>()),
      );
    });
  });

  test('the new vendors leave the NPU executor mask to LiteRT-LM and stage '
      'no weight banks', () async {
    for (final vendor in [NpuStack.appleCoreAi, NpuStack.nvidiaTensorRtRtx]) {
      expect(await npuHwMasking(vendor, null, path: 'm.litertlm'), isNull);
      expect(npuStagesWeightBanks(vendor), isFalse);
    }
  });
}
