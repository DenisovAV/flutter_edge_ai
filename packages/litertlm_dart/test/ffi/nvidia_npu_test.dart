// NVIDIA TensorRT-RTX (NpuStack.nvidiaTensorRtRtx): the device rule over
// what the CUDA driver reports, and the dispatch directory staged away from
// Intel's. No NVIDIA library is loaded here: the runtime loads are faked.
import 'dart:io';

import 'package:litertlm_dart/src/ffi/nvidia_npu.dart';
import 'package:litertlm_dart/src/runtime/load_errors.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:test/test.dart';

NvidiaDriverReport _report({
  int driverVersion = 12090,
  int deviceCount = 1,
  int? major = 8,
  int? minor = 9,
  String? name = 'NVIDIA L4',
}) => (
  driverVersion: driverVersion,
  deviceCount: deviceCount,
  major: major,
  minor: minor,
  name: name,
);

void main() {
  group('nvidiaDeviceRefusal', () {
    test(
      'CUDA 12.9 or later and compute capability 8.6-8.9 or 12.x run it',
      () {
        for (final (major, minor) in [
          (8, 6),
          (8, 7),
          (8, 9),
          (12, 0),
          (12, 1),
        ]) {
          expect(
            nvidiaDeviceRefusal(_report(major: major, minor: minor), 'linux'),
            isNull,
            reason: '$major.$minor',
          );
        }
        expect(
          nvidiaDeviceRefusal(_report(driverVersion: 13000), 'windows'),
          isNull,
        );
      },
    );

    test('a GPU LiteRT has no kernels for is refused by its capability', () {
      for (final (major, minor) in [(7, 5), (8, 0), (9, 0), (10, 0)]) {
        expect(
          nvidiaDeviceRefusal(
            _report(major: major, minor: minor, name: 'GPU'),
            'linux',
          ),
          allOf(
            contains('device 0 (GPU) has compute capability $major.$minor'),
            contains('sm_86 and sm_120'),
          ),
          reason: '$major.$minor',
        );
      }
    });

    test('an old driver is refused naming the release it needs', () {
      expect(
        nvidiaDeviceRefusal(_report(driverVersion: 12040), 'linux'),
        'the NVIDIA driver supports CUDA 12.4; the TensorRT-RTX stack needs '
        'CUDA 12.9 (driver 575.57.08 or later)',
      );
      expect(
        nvidiaDeviceRefusal(_report(driverVersion: 12080), 'windows'),
        contains('576.57'),
      );
    });

    test('no device, or an unreadable capability, is refused', () {
      expect(
        nvidiaDeviceRefusal(_report(deviceCount: 0), 'linux'),
        contains('no CUDA device'),
      );
      expect(
        nvidiaDeviceRefusal(_report(major: null), 'linux'),
        contains('could not be read'),
      );
    });
  });

  group('prepareNvidiaDispatchDir', () {
    late Directory root;
    late Directory lib;
    setUp(() {
      root = Directory.systemTemp.createTempSync('nvidia_stage');
      lib = Directory('${root.path}/lib')..createSync();
    });
    tearDown(() => root.deleteSync(recursive: true));

    // By the path the code builds: on a POSIX host the Windows separator is
    // part of the file name.
    void bundle(String os) {
      final sep = os == 'windows' ? r'\' : '/';
      for (final name in nvidiaNpuLibs) {
        File(
          '${lib.path}$sep${nvidiaRuntimeFileName(name, os)}',
        ).writeAsStringSync(name);
      }
    }

    test('a build without the stack is told to opt in, naming what is '
        'missing; nothing is loaded', () {
      final opened = <String>[];
      expect(
        () => prepareNvidiaDispatchDir(
          lib.path,
          operatingSystem: 'linux',
          stageDir: '${root.path}/stage',
          open: opened.add,
        ),
        throwsA(
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('libtensorrt_rtx.so.1'),
              contains('the build refuses $nvidiaTensorRtRtxUserDefine'),
            ),
          ),
        ),
      );
      expect(opened, isEmpty);
    });

    for (final os in ['linux', 'windows']) {
      test('$os: loads the CUDA runtime, then TensorRT-RTX, by full path, and '
          "stages the dispatch and the plugin under LiteRT's names only", () {
        bundle(os);
        final opened = <String>[];
        final sep = os == 'windows' ? r'\' : '/';
        final stage = '${root.path}/stage';
        expect(
          prepareNvidiaDispatchDir(
            lib.path,
            operatingSystem: os,
            stageDir: stage,
            open: opened.add,
          ),
          stage,
        );
        expect(opened, [
          '${lib.path}$sep${nvidiaRuntimeFileName(nvidiaCudaRuntimeLib, os)}',
          '${lib.path}$sep${nvidiaRuntimeFileName(nvidiaTensorRtLib, os)}',
        ]);
        final ext = os == 'windows' ? 'dll' : 'so';
        // On a POSIX host the Windows separator is part of the file name, so
        // the staged files are read back by the path the code built.
        final dispatch = File('$stage${sep}lib$nvidiaStagedDispatchName.$ext');
        final plugin = File(
          '$stage${sep}lib$nvidiaStagedCompilerPluginName.$ext',
        );
        expect(dispatch.readAsStringSync(), nvidiaDispatchLib);
        expect(plugin.readAsStringSync(), nvidiaCompilerPluginLib);
        // Staging again keeps them.
        prepareNvidiaDispatchDir(
          lib.path,
          operatingSystem: os,
          stageDir: stage,
          open: (_) {},
        );
        expect(dispatch.readAsStringSync(), nvidiaDispatchLib);
      });
    }

    test('linux: anything else in the stage directory is removed, so '
        'LiteRT\'s scan finds only the staged dispatch and plugin', () {
      bundle('linux');
      final stage = '${root.path}/stage';
      Directory(stage).createSync();
      File('$stage/libLiteRtDispatch_Planted.so').writeAsStringSync('x');
      File('$stage/libLiteRtCompilerPlugin_Planted.so').writeAsStringSync('x');
      // Another process's copy in flight stays.
      File(
        '$stage/libLiteRtDispatch_Nvidia.dll.4242.tmp',
      ).writeAsStringSync('');
      prepareNvidiaDispatchDir(
        lib.path,
        operatingSystem: 'linux',
        stageDir: stage,
        open: (_) {},
      );
      expect(
        Directory(stage)
            .listSync(followLinks: false)
            .map((e) => e.path.split('/').last)
            .toSet(),
        {
          'lib$nvidiaStagedDispatchName.so',
          'lib$nvidiaStagedCompilerPluginName.so',
          'libLiteRtDispatch_Nvidia.dll.4242.tmp',
        },
      );
    });

    test('a runtime that does not load is NpuDispatchUnavailableException '
        'naming it', () {
      bundle('linux');
      expect(
        () => prepareNvidiaDispatchDir(
          lib.path,
          operatingSystem: 'linux',
          stageDir: '${root.path}/stage',
          open: (path) => throw ArgumentError('no libcuda.so.1'),
        ),
        throwsA(
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            contains('libcudart.so.12 did not load'),
          ),
        ),
      );
    });
  });

  test('the bundled names never match LiteRT\'s dispatch or plugin scan; the '
      'staged names are exactly what LiteRT-LM looks for', () {
    for (final os in ['linux', 'windows']) {
      for (final lib in [nvidiaDispatchLib, nvidiaCompilerPluginLib]) {
        final file = nvidiaRuntimeFileName(lib, os);
        expect(file, isNot(contains('LiteRtDispatch')), reason: file);
        expect(file, isNot(contains('LiteRtCompilerPlugin')), reason: file);
      }
    }
    expect(nvidiaStagedDispatchName, 'LiteRtDispatch_Nvidia');
    expect(nvidiaStagedCompilerPluginName, 'LiteRtCompilerPlugin_Nvidia');
  });

  group('nvidiaStageDir is one of the user\'s own directories', () {
    test('linux: XDG_CACHE_HOME, else HOME/.cache, never /tmp', () {
      expect(
        nvidiaStageDir(
          'linux',
          'k',
          environment: {'XDG_CACHE_HOME': '/x/cache', 'HOME': '/home/u'},
        ),
        '/x/cache/litertlm_dart/npu/nvidia-k',
      );
      expect(
        nvidiaStageDir('linux', 'k', environment: {'HOME': '/home/u'}),
        '/home/u/.cache/litertlm_dart/npu/nvidia-k',
      );
      expect(
        nvidiaStageDir(
          'linux',
          'k',
          environment: {'XDG_CACHE_HOME': 'relative', 'HOME': '/home/u'},
        ),
        '/home/u/.cache/litertlm_dart/npu/nvidia-k',
      );
      expect(
        () => nvidiaStageDir('linux', 'k', environment: {}),
        throwsA(isA<NpuDispatchUnavailableException>()),
      );
    });

    test('windows: LOCALAPPDATA, else refused', () {
      expect(
        nvidiaStageDir(
          'windows',
          'k',
          environment: {'LOCALAPPDATA': r'C:\Users\u\AppData\Local'},
        ),
        r'C:\Users\u\AppData\Local\litertlm_dart\npu\nvidia-k',
      );
      expect(
        () => nvidiaStageDir('windows', 'k', environment: {}),
        throwsA(isA<NpuDispatchUnavailableException>()),
      );
    });
  });

  test('the driver library is the system one', () {
    expect(nvidiaDriverLibrary('linux'), 'libcuda.so.1');
    expect(nvidiaDriverLibrary('windows'), endsWith(r'\System32\nvcuda.dll'));
  });
}
