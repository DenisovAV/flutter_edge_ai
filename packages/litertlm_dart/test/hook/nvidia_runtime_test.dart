// `nvidia_tensorrt_rtx: true` in this pre-release: the hook refuses it before
// anything is fetched (NVIDIA's licence terms are under review), and the
// pinned runtime files it would fetch agree with the stack the runtime loads.
import 'dart:io';

import 'package:litertlm_dart/src/hook/nvidia_runtime.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:test/test.dart';

void main() {
  final hook = File('hook/build.dart').readAsStringSync();

  test('the define is refused, naming the licence review and how to build', () {
    expect(
      () => refuseNvidiaTensorRtRtx('linux_x64'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains(
              "NVIDIA's licence terms are under review; fetching the "
              'TensorRT-RTX runtime is not enabled in this pre-release',
            ),
            contains('Remove $nvidiaTensorRtRtxUserDefine'),
            contains('linux_x64'),
          ),
        ),
      ),
    );
  });

  test('the hook refuses it in its vendor loop, for the ABIs the stack is '
      'for, and fetches nothing', () {
    expect(
      hook,
      contains(
        '      case NpuStack.nvidiaTensorRtRtx:\n'
        '        refuseNvidiaTensorRtRtx(targetAbi);',
      ),
    );
    // The vendor loop asks the define first and skips other ABIs with a
    // notice, so the refusal is reached only with the define set and on
    // linux_x64 or windows_x64.
    expect(npuUserDefine(NpuStack.nvidiaTensorRtRtx), 'nvidia_tensorrt_rtx');
    expect(NpuStack.nvidiaTensorRtRtx.abis, {'linux_x64', 'windows_x64'});
    expect(hook, isNot(contains('nvidiaRuntimeFiles')));
  });

  test('every pinned file is one of the stack\'s runtimes, under the name the '
      'runtime loads it by, once per ABI', () {
    for (final abi in NpuStack.nvidiaTensorRtRtx.abis) {
      final os = abi.split('_').first;
      final files = [
        for (final f in nvidiaRuntimeFiles)
          if (f.abi == abi) f,
      ];
      expect(files.map((f) => f.lib).toSet(), {
        nvidiaTensorRtLib,
        nvidiaCudaRuntimeLib,
      }, reason: abi);
      for (final f in files) {
        expect(f.fileName, nvidiaRuntimeFileName(f.lib, os), reason: f.wheel);
        expect(f.member, endsWith('/${f.fileName}'), reason: f.wheel);
        expect(f.wheelUrl, endsWith('/${f.wheel}'), reason: f.wheel);
        expect(f.wheelUrl, startsWith('https://files.pythonhosted.org/'));
        expect(f.wheelSha256, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(f.fileSha256, matches(RegExp(r'^[0-9a-f]{64}$')));
      }
    }
    expect(nvidiaRuntimeFiles, hasLength(4));
  });

  test("LiteRT's NVIDIA libraries have no source yet (TODO), and are not "
      'in the native tarball', () {
    expect(nvidiaLiteRtLibsSource, isNull);
    expect(npuDispatchInNativeTarball(NpuStack.nvidiaTensorRtRtx), isFalse);
  });

  test('the Core AI dispatch is registered on macOS from the archive', () {
    expect(
      hook,
      contains(
        '      case NpuStack.appleCoreAi when os == OS.macOS:\n'
        '        _registerAppleCoreAiDispatch(',
      ),
    );
    expect(npuUserDefine(NpuStack.appleCoreAi), isNull);
    expect(npuStackLibs(NpuStack.appleCoreAi, 'macos'), [
      appleCoreAiDispatchLib,
    ]);
  });
}
