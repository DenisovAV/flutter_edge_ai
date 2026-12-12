// NVIDIA TensorRT-RTX (NpuStack.nvidiaTensorRtRtx): the device rule over
// what the CUDA driver reports, and the dispatch directory staged away from
// Intel's. No NVIDIA library is loaded here: the runtime loads are faked.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/src/ffi/npu_vendor_host.dart';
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
              contains('the NVIDIA TensorRT-RTX stack is not in'),
              contains('$nvidiaNpuUserDefine: true'),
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
          if (os == 'windows') ...nvidiaVcRuntimeDlls,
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

  group('prepareNvidiaDispatchDir, review fixes', () {
    late Directory root;
    late Directory lib;
    setUp(() {
      root = Directory.systemTemp.createTempSync('nvidia_stage');
      lib = Directory('${root.path}/lib')..createSync();
    });
    tearDown(() => root.deleteSync(recursive: true));

    void bundle(String os, {Set<String> skip = const {}}) {
      final sep = os == 'windows' ? r'\' : '/';
      for (final name in nvidiaNpuLibs) {
        if (skip.contains(name)) continue;
        File(
          '${lib.path}$sep${nvidiaRuntimeFileName(name, os)}',
        ).writeAsStringSync(name);
      }
    }

    test('part of the stack is named as such: what is missing, what is '
        'there, the opt-in only as one cause', () {
      bundle('linux', skip: {nvidiaCudaRuntimeLib});
      expect(
        () => prepareNvidiaDispatchDir(
          lib.path,
          operatingSystem: 'linux',
          stageDir: '${root.path}/stage',
          open: (_) => fail('nothing is loaded'),
        ),
        throwsA(
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('incomplete'),
              contains('libcudart.so.12 missing beside'),
              contains('libtensorrt_rtx.so.1'),
              contains('flutter clean'),
              isNot(contains('It is opt-in')),
            ),
          ),
        ),
      );
    });

    test('windows: the Visual C++ runtime is asked for first, and one that '
        'does not load is refused by name before anything of NVIDIA\'s', () {
      bundle('windows');
      final opened = <String>[];
      expect(
        () => prepareNvidiaDispatchDir(
          lib.path,
          operatingSystem: 'windows',
          stageDir: '${root.path}/stage',
          open: (path) {
            opened.add(path);
            if (path == 'VCRUNTIME140_1.dll') throw ArgumentError('126');
          },
        ),
        throwsA(
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('Visual C++ 2015-2022 runtime'),
              contains('VCRUNTIME140_1.dll'),
            ),
          ),
        ),
      );
      expect(opened, nvidiaVcRuntimeDlls);
    });

    test('windows: a loaded MSVCP140 older than 14.40 is refused, naming its '
        'path and version, before anything of NVIDIA\'s is loaded', () {
      bundle('windows');
      final opened = <String>[];
      expect(
        () => prepareNvidiaDispatchDir(
          lib.path,
          operatingSystem: 'windows',
          stageDir: '${root.path}/stage',
          open: opened.add,
          loadedModuleVersion: (dll) {
            expect(dll, 'MSVCP140.dll');
            return (
              path: r'C:\app\MSVCP140.dll',
              ms: (14 << 16) | 38,
              ls: (33135 << 16) | 0,
            );
          },
        ),
        throwsA(
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains(r'C:\app\MSVCP140.dll'),
              contains('14.38.33135.0'),
              contains('14.40 or later'),
              contains('beside the executable'),
            ),
          ),
        ),
      );
      expect(opened, nvidiaVcRuntimeDlls);
    });

    test('windows: an MSVCP140 whose version cannot be read is not refused, '
        'and says so', () {
      bundle('windows');
      final printed = <String>[];
      runZoned(
        () => prepareNvidiaDispatchDir(
          lib.path,
          operatingSystem: 'windows',
          stageDir: '${root.path}/stage',
          open: (_) {},
          loadedModuleVersion: (_) => null,
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printed.add(line),
        ),
      );
      expect(printed, contains(contains('MSVCP140.dll could not be read')));
    });

    test('nvidiaMsvcpRefusal: 14.40 and later pass, older is refused, an '
        'unreadable version is not', () {
      ({String path, int ms, int ls}) v(int major, int minor) =>
          (path: 'p', ms: (major << 16) | minor, ls: 0);
      expect(nvidiaMsvcpRefusal(v(14, 40)), isNull);
      expect(nvidiaMsvcpRefusal(v(14, 44)), isNull);
      expect(nvidiaMsvcpRefusal(v(15, 0)), isNull);
      expect(nvidiaMsvcpRefusal(v(14, 39)), contains('14.39.0.0'));
      expect(nvidiaMsvcpRefusal(v(13, 99)), isNotNull);
      expect(nvidiaMsvcpRefusal(null), isNull);
    });

    test('parseVsFixedFileInfo reads dwFileVersionMS/LS after the '
        'signature, and refuses anything else', () {
      final bytes = Uint8List(52);
      ByteData.sublistView(bytes)
        ..setUint32(0, 0xFEEF04BD, Endian.little)
        ..setUint32(4, 0x00010000, Endian.little)
        ..setUint32(8, (14 << 16) | 44, Endian.little)
        ..setUint32(12, (35211 << 16) | 0, Endian.little);
      final v = parseVsFixedFileInfo(bytes)!;
      expect(nvidiaFileVersionString(v.ms, v.ls), '14.44.35211.0');
      bytes[0] = 0;
      expect(parseVsFixedFileInfo(bytes), isNull);
      expect(parseVsFixedFileInfo(Uint8List(8)), isNull);
    });

    test('windows: a staged file of the same size but other bytes is '
        'replaced', () {
      bundle('windows');
      final stage = '${root.path}/stage';
      Directory(stage).createSync();
      final dest = File('$stage\\lib$nvidiaStagedDispatchName.dll')
        ..writeAsStringSync(
          String.fromCharCodes(List.filled(nvidiaDispatchLib.length, 0x78)),
        );
      prepareNvidiaDispatchDir(
        lib.path,
        operatingSystem: 'windows',
        stageDir: stage,
        open: (_) {},
      );
      expect(dest.readAsStringSync(), nvidiaDispatchLib);
    });

    test('nvidiaStagedFileIsCurrent: the same file (a hard link) or the '
        'same bytes, never only the same size', () {
      final source = File('${root.path}/source')..writeAsStringSync('abcd');
      final link = '${root.path}/link';
      expect(Process.runSync('ln', [source.path, link]).exitCode, 0);
      expect(nvidiaStagedFileIsCurrent(link, source.path), isTrue);
      final copy = File('${root.path}/copy')..writeAsStringSync('abcd');
      expect(nvidiaStagedFileIsCurrent(copy.path, source.path), isTrue);
      final other = File('${root.path}/other')..writeAsStringSync('abce');
      expect(nvidiaStagedFileIsCurrent(other.path, source.path), isFalse);
    }, skip: Platform.isWindows ? 'ln' : false);

    test('nvidiaAnsiDispatchDir: an ASCII path as it is, else its short form, '
        'else itself on a UTF-8 code page, else refused', () {
      const ascii = r'C:\Users\a\AppData\Local\litertlm_dart\npu\nvidia-k';
      const wide = r'C:\Users\Сергей\AppData\Local\litertlm_dart\npu\nvidia-k';
      const short = r'C:\Users\D0AB~1\AppData\Local\litertlm_dart\npu\nvidia-k';
      expect(
        nvidiaAnsiDispatchDir(
          ascii,
          shortPath: (_) => fail('not asked for an ASCII path'),
          ansiCodePage: () => 1252,
        ),
        ascii,
      );
      expect(
        nvidiaAnsiDispatchDir(
          wide,
          shortPath: (_) => short,
          ansiCodePage: () => 1252,
        ),
        short,
      );
      expect(
        nvidiaAnsiDispatchDir(
          wide,
          shortPath: (_) => '',
          ansiCodePage: () => 65001,
        ),
        wide,
      );
      expect(
        () => nvidiaAnsiDispatchDir(
          wide,
          shortPath: (p) => p,
          ansiCodePage: () => 1252,
        ),
        throwsA(
          isA<NpuDispatchUnavailableException>().having(
            (e) => e.message,
            'message',
            allOf(contains(wide), contains('LOCALAPPDATA')),
          ),
        ),
      );
    });
  });

  group('another vendor\'s dispatch loaded in the process', () {
    setUp(debugResetNpuVendorClaim);
    tearDown(() {
      debugResetNpuVendorClaim();
      debugNpuDispatchLoaded = null;
    });

    test('the names that rule a vendor out, per OS', () {
      expect(npuForeignDispatchNames(NpuStack.nvidiaTensorRtRtx, 'windows'), [
        'LiteRtDispatch.dll',
      ]);
      expect(npuForeignDispatchNames(NpuStack.intel, 'windows'), [
        'libLiteRtDispatch_Nvidia.dll',
        'LiteRtNvidiaDispatch.dll',
      ]);
      expect(npuForeignDispatchNames(NpuStack.qualcomm, 'linux'), [
        'libLiteRtDispatch_Nvidia.so',
        'libLiteRtNvidiaDispatch.so',
      ]);
      expect(npuForeignDispatchNames(NpuStack.qualcomm, 'android'), isEmpty);
    });

    test('refused when one is loaded, whichever isolate loaded it', () async {
      final loaded = <String>{'LiteRtDispatch.dll'};
      expect(
        npuForeignDispatchRefusal(
          NpuStack.nvidiaTensorRtRtx,
          'windows',
          loaded.contains,
        ),
        allOf(contains('LiteRtDispatch.dll'), contains('new process')),
      );
      expect(
        npuForeignDispatchRefusal(NpuStack.intel, 'windows', loaded.contains),
        isNull,
      );
      // Through the claim every preparation runs under, on this host's OS.
      debugNpuDispatchLoaded = (name) => npuForeignDispatchNames(
        NpuStack.nvidiaTensorRtRtx,
        Platform.operatingSystem,
      ).contains(name);
      if (npuForeignDispatchNames(
        NpuStack.nvidiaTensorRtRtx,
        Platform.operatingSystem,
      ).isNotEmpty) {
        await expectLater(
          claimNpuVendorWhile(NpuStack.nvidiaTensorRtRtx, () async => 'n'),
          throwsA(isA<NpuDispatchUnavailableException>()),
        );
      }
    });

    test('/proc/self/maps: a mapping of a file of that name', () {
      const maps =
          '7f00-7f10 r-xp 00000000 08:01 42 /opt/app/lib/libLiteRtNvidiaDispatch.so\n'
          '7f20-7f30 r--p 00000000 00:00 0 [heap]\n';
      expect(npuMapsHoldFile(maps, 'libLiteRtNvidiaDispatch.so'), isTrue);
      expect(npuMapsHoldFile(maps, 'libLiteRtDispatch_Nvidia.so'), isFalse);
      expect(npuMapsHoldFile(maps, 'heap]'), isFalse);
      expect(npuMapsHoldFile(maps, 'NvidiaDispatch.so'), isFalse);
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

  group('stageNvidiaFile', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('nvidia_stage'));
    tearDown(() => root.deleteSync(recursive: true));

    test('another stager making the same link at the same time is success, '
        'one to another file is not', () {
      final source = File('${root.path}/dispatch.so')..writeAsStringSync('d');
      final other = File('${root.path}/other.so')..writeAsStringSync('o');
      final dest = '${root.path}/libLiteRtDispatch_Nvidia.so';
      // Codex P2: the link appears between the check and the create (EEXIST).
      stageNvidiaFile(
        source.path,
        dest,
        'linux',
        beforeCreate: () => Link(dest).createSync(source.path),
      );
      expect(Link(dest).targetSync(), source.path);

      Link(dest).deleteSync();
      expect(
        () => stageNvidiaFile(
          source.path,
          dest,
          'linux',
          beforeCreate: () => Link(dest).createSync(other.path),
        ),
        throwsA(isA<FileSystemException>()),
      );
    });
  }, testOn: '!windows');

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
