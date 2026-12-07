// `nvidia_npu: true`: the hook takes NVIDIA's TensorRT for RTX and CUDA
// runtimes out of NVIDIA's PyPI wheels, each wheel and each library checked
// against its pinned sha256, into a cache entry with the wheels' licences.
// Fake wheels here; NVIDIA's own when LITERTLM_NVIDIA_WHEELS names a
// directory holding the four.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:litertlm_dart/src/hook/nvidia_runtime.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart' show qnnCacheMarker;
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:test/test.dart';

import 'zip_fixture.dart';

/// NVIDIA's four wheels, when this machine has them.
final _realWheels = Platform.environment['LITERTLM_NVIDIA_WHEELS'];

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

/// A fake wheel for [lib] holding a library and a licence, and the pin that
/// matches it (with [fileSha256] as the library's pin when given).
({Uint8List wheel, NvidiaRuntimeFile pin}) _fakeWheel(
  String lib, {
  String? fileSha256,
}) {
  final isTrt = lib == nvidiaTensorRtLib;
  final member = isTrt
      ? 'tensorrt_rtx_libs/libtensorrt_rtx.so.1'
      : 'nvidia/cuda_runtime/lib/libcudart.so.12';
  final licenseMember = isTrt
      ? 'fake.dist-info/licenses/LICENSE.txt'
      : 'fake.dist-info/licenses/License.txt';
  final bytes = utf8.encode('$lib library');
  final wheel = buildZip({
    member: bytes,
    licenseMember: utf8.encode('$lib licence'),
    'other/ignored.so': [1, 2, 3],
  });
  final name = isTrt ? 'trt-fake.whl' : 'cudart-fake.whl';
  return (
    wheel: wheel,
    pin: (
      abi: 'linux_x64',
      lib: lib,
      wheel: name,
      wheelPath: 'packages/aa/bb/$name',
      wheelSha256: _sha(wheel),
      member: member,
      fileName: member.split('/').last,
      fileSha256: fileSha256 ?? _sha(bytes),
      licenseMember: licenseMember,
      licenseFile: isTrt
          ? nvidiaTensorRtLicenseFile
          : nvidiaCudaRuntimeLicenseFile,
    ),
  );
}

void main() {
  final hook = File('hook/build.dart').readAsStringSync();
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('nvidia_runtime_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  /// The two fake wheels, written to [dir] under their pinned names.
  List<NvidiaRuntimeFile> writeWheels(Directory dir, {String? trtFileSha256}) {
    dir.createSync(recursive: true);
    final trt = _fakeWheel(nvidiaTensorRtLib, fileSha256: trtFileSha256);
    final cudart = _fakeWheel(nvidiaCudaRuntimeLib);
    for (final w in [trt, cudart]) {
      File('${dir.path}/${w.pin.wheel}').writeAsBytesSync(w.wheel);
    }
    return [trt.pin, cudart.pin];
  }

  test("the wheels are PyPI's, and a mirror may end with a slash", () {
    final trt = nvidiaRuntimeFilesFor('linux_x64').first;
    expect(
      nvidiaWheelUrl(trt, nvidiaDefaultPypiFilesBase).toString(),
      'https://files.pythonhosted.org/packages/1b/a3/'
      '6837578774740a487e1943066037ebffaf535cc04998004058648d1cbc72/'
      'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-manylinux_2_28_x86_64.whl',
    );
    expect(
      nvidiaWheelUrl(trt, 'https://mirror.example.com/pypi/'),
      nvidiaWheelUrl(trt, 'https://mirror.example.com/pypi'),
    );
  });

  test('only Linux x64 and Windows x64 have a runtime', () async {
    expect(
      {for (final f in nvidiaRuntimeFiles) f.abi},
      {'linux_x64', 'windows_x64'},
    );
    for (final abi in ['macos_arm64', 'linux_arm64', 'android_arm64']) {
      expect(nvidiaRuntimeFilesFor(abi), isEmpty, reason: abi);
      await expectLater(
        ensureNvidiaRuntimeCache(abi: abi, entryRoot: tmp),
        throwsArgumentError,
      );
    }
  });

  test("from local wheels: both libraries, unmodified, with each wheel's "
      'licence and a marker; a second build reuses the entry', () async {
    final pins = writeWheels(Directory('${tmp.path}/wheels'));
    final entry = await ensureNvidiaRuntimeCache(
      abi: 'linux_x64',
      entryRoot: Directory('${tmp.path}/cache'),
      localWheels: Directory('${tmp.path}/wheels'),
      files: pins,
      download: (_, _, _) => fail('no download with local wheels'),
    );
    expect(entry.path, endsWith(nvidiaCacheEntryName('linux_x64', pins)));
    expect(
      File('${entry.path}/libtensorrt_rtx.so.1').readAsStringSync(),
      'tensorrt_rtx library',
    );
    expect(
      File('${entry.path}/libcudart.so.12').readAsStringSync(),
      'cudart library',
    );
    expect(
      File('${entry.path}/$nvidiaTensorRtLicenseFile').readAsStringSync(),
      'tensorrt_rtx licence',
    );
    expect(
      File('${entry.path}/$nvidiaCudaRuntimeLicenseFile').readAsStringSync(),
      'cudart licence',
    );
    expect(File('${entry.path}/$qnnCacheMarker').existsSync(), isTrue);
    expect(File('${entry.path}/ignored.so').existsSync(), isFalse);

    // The wheels gone, nothing to download: the complete entry answers.
    Directory('${tmp.path}/wheels').deleteSync(recursive: true);
    final again = await ensureNvidiaRuntimeCache(
      abi: 'linux_x64',
      entryRoot: Directory('${tmp.path}/cache'),
      files: pins,
      download: (_, _, _) => fail('no download for a complete entry'),
    );
    expect(again.path, entry.path);
  });

  test('a local wheel that is not the pinned one is refused by name, and a '
      'missing one names the directory', () async {
    final pins = writeWheels(Directory('${tmp.path}/wheels'));
    final trt = File('${tmp.path}/wheels/${pins.first.wheel}');
    final bytes = trt.readAsBytesSync();
    bytes[0] ^= 0xff;
    trt.writeAsBytesSync(bytes);
    await expectLater(
      ensureNvidiaRuntimeCache(
        abi: 'linux_x64',
        entryRoot: Directory('${tmp.path}/cache'),
        localWheels: Directory('${tmp.path}/wheels'),
        files: pins,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains(trt.path), contains(pins.first.wheelSha256)),
        ),
      ),
    );
    trt.deleteSync();
    await expectLater(
      ensureNvidiaRuntimeCache(
        abi: 'linux_x64',
        entryRoot: Directory('${tmp.path}/cache'),
        localWheels: Directory('${tmp.path}/wheels'),
        files: pins,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains(nvidiaNpuWheelsUserDefine),
            contains(pins.first.wheel),
          ),
        ),
      ),
    );
  });

  test('a library whose bytes are not the pinned ones is refused, and no '
      'entry is left', () async {
    final pins = writeWheels(
      Directory('${tmp.path}/wheels'),
      trtFileSha256: '0' * 64,
    );
    final cache = Directory('${tmp.path}/cache');
    await expectLater(
      ensureNvidiaRuntimeCache(
        abi: 'linux_x64',
        entryRoot: cache,
        localWheels: Directory('${tmp.path}/wheels'),
        files: pins,
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          allOf(contains(pins.first.member), contains('0' * 64)),
        ),
      ),
    );
    expect(
      Directory(
        '${cache.path}/${nvidiaCacheEntryName('linux_x64', pins)}',
      ).existsSync(),
      isFalse,
    );
  });

  test("downloaded: each wheel from the mirror's URL with its pinned sha, "
      'then deleted; only the libraries and licences are kept', () async {
    final source = Directory('${tmp.path}/source');
    final pins = writeWheels(source);
    final asked = <(Uri, String)>[];
    final cache = Directory('${tmp.path}/cache');
    final entry = await ensureNvidiaRuntimeCache(
      abi: 'linux_x64',
      entryRoot: cache,
      filesBase: 'https://mirror.example.com/pypi/',
      files: pins,
      download: (url, dest, sha) async {
        asked.add((url, sha));
        File('${source.path}/${url.pathSegments.last}').copySync(dest.path);
      },
    );
    expect(asked, [
      for (final p in pins)
        (
          Uri.parse('https://mirror.example.com/pypi/${p.wheelPath}'),
          p.wheelSha256,
        ),
    ]);
    String last(FileSystemEntity e) =>
        e.uri.pathSegments.where((s) => s.isNotEmpty).last;
    expect([for (final e in cache.listSync()) last(e)]..remove('.lock'), [
      last(entry),
    ]);
    expect(
      entry
          .listSync(recursive: true)
          .whereType<File>()
          .map(
            (f) =>
                f.path.substring(entry.path.length + 1).replaceAll(r'\', '/'),
          ),
      unorderedEquals([
        'libtensorrt_rtx.so.1',
        'libcudart.so.12',
        nvidiaTensorRtLicenseFile,
        nvidiaCudaRuntimeLicenseFile,
        qnnCacheMarker,
      ]),
    );
  });

  test('a failed download says how to build offline; a mirror serving other '
      'bytes is named, without its credentials; neither leaves a temp '
      'directory', () async {
    final pins = writeWheels(Directory('${tmp.path}/source'));
    final cache = Directory('${tmp.path}/cache');
    await expectLater(
      ensureNvidiaRuntimeCache(
        abi: 'linux_x64',
        entryRoot: cache,
        files: pins,
        download: (_, _, _) async => throw const HttpException('HTTP 404'),
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('HTTP 404'),
            contains('litertlm_dart.$nvidiaNpuWheelsUserDefine'),
            contains('files.pythonhosted.org/${pins.first.wheelPath}'),
            contains('files.pythonhosted.org/${pins.last.wheelPath}'),
          ),
        ),
      ),
    );
    await expectLater(
      ensureNvidiaRuntimeCache(
        abi: 'linux_x64',
        entryRoot: cache,
        files: pins,
        filesBase: 'https://user:secret@mirror.example.com',
        download: (url, _, _) async =>
            throw StateError('checksum mismatch for $url'),
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('did not serve'),
            contains('mirror.example.com'),
            isNot(contains('secret')),
          ),
        ),
      ),
    );
    expect(
      cache.listSync().whereType<Directory>(),
      isEmpty,
      reason: 'temp directories are deleted',
    );
  });

  test('the old define fails the build naming nvidia_npu; unset says '
      'nothing', () {
    expect(nvidiaRenamedUserDefine, 'nvidia_tensorrt_rtx');
    expect(nvidiaRenamedUserDefineRefusal(null), isNull);
    for (final value in [true, false, 'true']) {
      expect(
        nvidiaRenamedUserDefineRefusal(value),
        allOf(
          contains(
            'hooks.user_defines.litertlm_dart.nvidia_tensorrt_rtx is no '
            'longer read',
          ),
          contains('litertlm_dart: nvidia_npu: true'),
        ),
        reason: '$value',
      );
    }
    // The hook asks it right after it reads its defines.
    expect(
      hook,
      contains(
        '    final renamed = nvidiaRenamedUserDefineRefusal(\n'
        '      _defines[nvidiaRenamedUserDefine],\n'
        '    );\n'
        '    if (renamed != null) throw StateError(renamed);',
      ),
    );
  });

  test('the hook registers the stack in its vendor loop, for the ABIs the '
      'stack is for, from the native bundle and the NVIDIA cache', () {
    expect(npuUserDefine(NpuStack.nvidiaTensorRtRtx), 'nvidia_npu');
    expect(NpuStack.nvidiaTensorRtRtx.abis, {'linux_x64', 'windows_x64'});
    expect(npuDispatchInNativeTarball(NpuStack.nvidiaTensorRtRtx), isTrue);
    expect(
      hook,
      contains(
        '      case NpuStack.nvidiaTensorRtRtx when os == OS.linux || '
        'os == OS.windows:\n'
        '        await _registerNvidiaNpu(',
      ),
    );
    expect(hook, contains("_npuCacheRoot(input, 'nvidia', abi)"));
    expect(hook, contains('nvidiaRuntimeFilesFor(targetAbi)'));
  });

  test(
    "from NVIDIA's wheels: every pinned wheel and library sha256 holds, and "
    "each licence is the wheel's own",
    () async {
      for (final abi in NpuStack.nvidiaTensorRtRtx.abis) {
        final entry = await ensureNvidiaRuntimeCache(
          abi: abi,
          entryRoot: Directory('${tmp.path}/cache'),
          localWheels: Directory(_realWheels!),
          download: (_, _, _) => fail('no download with local wheels'),
        );
        for (final f in nvidiaRuntimeFilesFor(abi)) {
          expect(
            _sha(File('${entry.path}/${f.fileName}').readAsBytesSync()),
            f.fileSha256,
            reason: '$abi ${f.fileName}',
          );
          expect(
            File('${entry.path}/${f.licenseFile}').readAsStringSync(),
            contains('NVIDIA'),
            reason: '$abi ${f.licenseFile}',
          );
        }
      }
    },
    skip: _realWheels == null ? 'set LITERTLM_NVIDIA_WHEELS' : false,
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    "NVIDIA's wheels over HTTP (a local server standing in for PyPI), "
    'through the real download: verified, extracted, the wheels not kept',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final served = <String>[];
      server.listen((request) async {
        final name = request.uri.pathSegments.last;
        served.add(request.uri.path);
        final file = File('$_realWheels/$name');
        if (!file.existsSync()) {
          request.response.statusCode = 404;
        } else {
          request.response.contentLength = file.lengthSync();
          await request.response.addStream(file.openRead());
        }
        await request.response.close();
      });
      try {
        final cache = Directory('${tmp.path}/cache');
        final entry = await ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: cache,
          filesBase: 'http://127.0.0.1:${server.port}/',
        );
        expect(served, [
          for (final f in nvidiaRuntimeFilesFor('linux_x64')) '/${f.wheelPath}',
        ]);
        for (final f in nvidiaRuntimeFilesFor('linux_x64')) {
          expect(
            _sha(File('${entry.path}/${f.fileName}').readAsBytesSync()),
            f.fileSha256,
          );
        }
        expect(
          cache.listSync(recursive: true).where((e) => e.path.endsWith('.whl')),
          isEmpty,
        );
      } finally {
        await server.close(force: true);
      }
    },
    skip: _realWheels == null ? 'set LITERTLM_NVIDIA_WHEELS' : false,
    timeout: const Timeout(Duration(minutes: 5)),
  );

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
