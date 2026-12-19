// `nvidia_npu: true`: the hook takes NVIDIA's TensorRT for RTX and CUDA
// runtimes out of NVIDIA's PyPI wheels, each wheel and each library checked
// against its pinned sha256, into a cache entry with the wheels' licences,
// and LiteRT's NVIDIA dispatch and compiler plugin out of the release's
// `litertlm-nvidia-<target>.tar.gz`. Fake wheels and archives here; NVIDIA's
// own wheels when LITERTLM_NVIDIA_WHEELS names a directory holding the four,
// and the release's archives when LITERTLM_NVIDIA_ARCHIVES names one holding
// the two.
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

/// The release's two NVIDIA archives, when this machine has them.
final _realArchives = Platform.environment['LITERTLM_NVIDIA_ARCHIVES'];

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

/// A fake wheel for [lib] of linux_x64 holding a library and a licence, and
/// the pin that matches it (with [fileSha256] as the library's pin when
/// given).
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
      wheel: name,
      wheelPath: 'packages/aa/bb/$name',
      wheelSha256: _sha(wheel),
      member: member,
      fileSha256: fileSha256 ?? _sha(bytes),
      licenseMember: licenseMember,
    ),
  );
}

/// A fake `litertlm-nvidia-linux_x86_64.tar.gz` in [dir] holding [files]
/// (name → content), and the pin that matches it (with [pinFiles] as the
/// pinned files when given).
NvidiaLiteRtArchive _fakeArchive(
  Directory dir,
  Map<String, String> files, {
  Map<String, String>? pinFiles,
}) {
  final src = Directory('${dir.path}/src')..createSync(recursive: true);
  for (final MapEntry(:key, :value) in files.entries) {
    File('${src.path}/$key').writeAsStringSync(value);
  }
  const name = 'litertlm-nvidia-linux_x86_64.tar.gz';
  final out = File('${dir.path}/$name');
  final result = Process.runSync('tar', [
    '-czf',
    out.path,
    '-C',
    src.path,
    ...files.keys.map((k) => './$k'),
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return (
    name: name,
    sha256: _sha(out.readAsBytesSync()),
    files:
        pinFiles ??
        {
          for (final MapEntry(:key, :value) in files.entries)
            key: _sha(utf8.encode(value)),
        },
  );
}

const _liteRtFiles = {
  'libLiteRtNvidiaDispatch.so': 'dispatch',
  'libLiteRtNvidiaCompiler.so': 'plugin',
};

void main() {
  final hook = File('hook/build.dart').readAsStringSync();
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('nvidia_runtime_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  /// The two fake wheels, written to [dir] under their pinned names.
  Map<String, NvidiaRuntimeFile> writeWheels(
    Directory dir, {
    String? trtFileSha256,
  }) {
    dir.createSync(recursive: true);
    final trt = _fakeWheel(nvidiaTensorRtLib, fileSha256: trtFileSha256);
    final cudart = _fakeWheel(nvidiaCudaRuntimeLib);
    for (final w in [trt, cudart]) {
      File('${dir.path}/${w.pin.wheel}').writeAsBytesSync(w.wheel);
    }
    return {nvidiaTensorRtLib: trt.pin, nvidiaCudaRuntimeLib: cudart.pin};
  }

  group('NVIDIA runtime (PyPI wheels)', () {
    test("the wheels are PyPI's, and a mirror may end with a slash", () {
      final trt = nvidiaRuntimePins['linux_x64']![nvidiaTensorRtLib]!;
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
      expect(nvidiaRuntimePins.keys.toSet(), {'linux_x64', 'windows_x64'});
      for (final abi in ['macos_arm64', 'linux_arm64', 'android_arm64']) {
        await expectLater(
          ensureNvidiaRuntimeCache(abi: abi, entryRoot: tmp),
          throwsArgumentError,
          reason: abi,
        );
      }
    });

    test('injected pins must be the two runtimes of the ABI, named as the '
        'dispatch imports them', () async {
      final pins = writeWheels(Directory('${tmp.path}/wheels'));
      // The Linux member names are not Windows' file names.
      expect(
        () => checkNvidiaRuntimePins('windows_x64', pins),
        throwsArgumentError,
      );
      expect(
        () => checkNvidiaRuntimePins('linux_x64', {
          nvidiaTensorRtLib: pins[nvidiaTensorRtLib]!,
        }),
        throwsArgumentError,
      );
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'windows_x64',
          entryRoot: Directory('${tmp.path}/cache'),
          localWheels: Directory('${tmp.path}/wheels'),
          pins: pins,
        ),
        throwsArgumentError,
      );
      expect(checkNvidiaRuntimePins('linux_x64', pins), pins);
    });

    test("from local wheels: both libraries, unmodified, with each wheel's "
        'licence and a marker; a second build reuses the entry', () async {
      final pins = writeWheels(Directory('${tmp.path}/wheels'));
      final entry = await ensureNvidiaRuntimeCache(
        abi: 'linux_x64',
        entryRoot: Directory('${tmp.path}/cache'),
        localWheels: Directory('${tmp.path}/wheels'),
        pins: pins,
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
        pins: pins,
        download: (_, _, _) => fail('no download for a complete entry'),
      );
      expect(again.path, entry.path);
    });

    test('a reused entry is checked against the pins: a licence gone, or a '
        'library recorded with other bytes, is refused with the directory '
        'to delete', () async {
      final pins = writeWheels(Directory('${tmp.path}/wheels'));
      final cache = Directory('${tmp.path}/cache');
      final entry = await ensureNvidiaRuntimeCache(
        abi: 'linux_x64',
        entryRoot: cache,
        localWheels: Directory('${tmp.path}/wheels'),
        pins: pins,
      );
      File('${entry.path}/$nvidiaCudaRuntimeLicenseFile').deleteSync();
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: cache,
          pins: pins,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(nvidiaCudaRuntimeLicenseFile), contains(entry.path)),
          ),
        ),
      );
      // The licence back, the library and its marker line rewritten
      // consistently with other bytes: complete by its own marker, not the
      // pinned library.
      File(
        '${entry.path}/$nvidiaCudaRuntimeLicenseFile',
      ).writeAsStringSync('x');
      final lib = File('${entry.path}/libcudart.so.12')
        ..writeAsStringSync('other');
      final marker = File('${entry.path}/$qnnCacheMarker');
      final recorded = jsonDecode(marker.readAsStringSync()) as Map;
      recorded['libcudart.so.12'] = {
        'size': lib.lengthSync(),
        'sha256': _sha(lib.readAsBytesSync()),
      };
      marker.writeAsStringSync(jsonEncode(recorded));
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: cache,
          pins: pins,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains('libcudart.so.12'), contains('Delete')),
          ),
        ),
      );
    });

    test('a local wheel that is not the pinned one is refused by name, and a '
        'missing one names the directory', () async {
      final pins = writeWheels(Directory('${tmp.path}/wheels'));
      final trtPin = pins[nvidiaTensorRtLib]!;
      final trt = File('${tmp.path}/wheels/${trtPin.wheel}');
      final bytes = trt.readAsBytesSync();
      bytes[0] ^= 0xff;
      trt.writeAsBytesSync(bytes);
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: Directory('${tmp.path}/cache'),
          localWheels: Directory('${tmp.path}/wheels'),
          pins: pins,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(trt.path), contains(trtPin.wheelSha256)),
          ),
        ),
      );
      trt.deleteSync();
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: Directory('${tmp.path}/cache'),
          localWheels: Directory('${tmp.path}/wheels'),
          pins: pins,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(nvidiaNpuWheelsUserDefine), contains(trtPin.wheel)),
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
          pins: pins,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains(pins[nvidiaTensorRtLib]!.member),
              contains('0' * 64),
            ),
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
        pins: pins,
        download: (url, dest, sha) async {
          asked.add((url, sha));
          File('${source.path}/${url.pathSegments.last}').copySync(dest.path);
        },
      );
      expect(asked, [
        for (final p in pins.values)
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

    test('a failed download says how to build offline; a mirror serving '
        'other bytes is named, without its credentials; neither leaves a '
        'temp directory', () async {
      final pins = writeWheels(Directory('${tmp.path}/source'));
      final cache = Directory('${tmp.path}/cache');
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: cache,
          pins: pins,
          download: (_, _, _) async => throw const HttpException('HTTP 404'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf([
              contains('HTTP 404'),
              contains('litertlm_dart.$nvidiaNpuWheelsUserDefine'),
              for (final p in pins.values)
                contains('files.pythonhosted.org/${p.wheelPath}'),
            ]),
          ),
        ),
      );
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: cache,
          pins: pins,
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

    test('a temp directory that cannot be deleted does not replace the '
        "fetch's own error", () async {
      final pins = writeWheels(Directory('${tmp.path}/source'));
      final cache = Directory('${tmp.path}/cache');
      await expectLater(
        ensureNvidiaRuntimeCache(
          abi: 'linux_x64',
          entryRoot: cache,
          pins: pins,
          download: (_, dest, _) async {
            // A file in the temp directory, then the directory read-only:
            // its delete fails.
            File('${dest.parent.path}/held').writeAsStringSync('x');
            Process.runSync('chmod', ['555', dest.parent.path]);
            throw const HttpException('HTTP 503');
          },
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('HTTP 503'),
          ),
        ),
      );
      for (final d in cache.listSync().whereType<Directory>()) {
        Process.runSync('chmod', ['755', d.path]);
      }
    }, skip: Platform.isWindows ? 'chmod has no say on Windows' : false);
  });

  group("LiteRT's NVIDIA libraries (the release's NVIDIA archive)", () {
    test('the pins name the two files the hook bundles, per ABI', () {
      expect(nvidiaLiteRtArchives.keys.toSet(), {'linux_x64', 'windows_x64'});
      for (final MapEntry(key: abi, value: a) in nvidiaLiteRtArchives.entries) {
        final os = nvidiaOsOf(abi);
        expect(a.files.keys.toSet(), {
          nvidiaRuntimeFileName(nvidiaDispatchLib, os),
          nvidiaRuntimeFileName(nvidiaCompilerPluginLib, os),
        }, reason: abi);
        expect(a.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
        for (final sha in a.files.values) {
          expect(sha, matches(RegExp(r'^[0-9a-f]{64}$')));
        }
      }
    });

    test('downloaded from the release, extracted, each file checked; a '
        'second build reuses the entry', () async {
      final pin = _fakeArchive(Directory('${tmp.path}/src'), _liteRtFiles);
      final asked = <Uri>[];
      final cache = Directory('${tmp.path}/cache');
      final entry = await ensureNvidiaLiteRtCache(
        abi: 'linux_x64',
        entryRoot: cache,
        releaseBase: 'https://example.com/releases/download/native-vX/',
        releaseTag: 'native-vX',
        archive: pin,
        download: (url, dest, sha) async {
          asked.add(url);
          expect(sha, pin.sha256);
          File('${tmp.path}/src/${pin.name}').copySync(dest.path);
        },
      );
      expect(asked, [
        Uri.parse(
          'https://example.com/releases/download/native-vX/${pin.name}',
        ),
      ]);
      expect(
        File('${entry.path}/libLiteRtNvidiaDispatch.so').readAsStringSync(),
        'dispatch',
      );
      expect(entry.path, contains('native-vX-linux_x64-'));
      expect(cache.listSync().whereType<Directory>().length, 1);
      final again = await ensureNvidiaLiteRtCache(
        abi: 'linux_x64',
        entryRoot: cache,
        releaseBase: 'unused',
        releaseTag: 'native-vX',
        archive: pin,
        download: (_, _, _) => fail('no download for a complete entry'),
      );
      expect(again.path, entry.path);
    });

    test('an archive holding another file, or a file of other bytes, is '
        'refused and leaves no entry', () async {
      final extra = _fakeArchive(
        Directory('${tmp.path}/a'),
        {..._liteRtFiles, 'libcudart.so.12': 'nvidia'},
        pinFiles: {
          for (final MapEntry(:key, :value) in _liteRtFiles.entries)
            key: _sha(utf8.encode(value)),
        },
      );
      final wrong = _fakeArchive(
        Directory('${tmp.path}/b'),
        _liteRtFiles,
        pinFiles: {for (final k in _liteRtFiles.keys) k: '0' * 64},
      );
      for (final (dir, pin, what) in [
        ('a', extra, 'libcudart.so.12'),
        ('b', wrong, '0' * 64),
      ]) {
        final cache = Directory('${tmp.path}/cache-$dir');
        await expectLater(
          ensureNvidiaLiteRtCache(
            abi: 'linux_x64',
            entryRoot: cache,
            releaseBase: 'unused',
            releaseTag: 'native-vX',
            archive: pin,
            localArchives: Directory('${tmp.path}/$dir'),
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains(what),
            ),
          ),
        );
        expect(cache.listSync().whereType<Directory>(), isEmpty, reason: dir);
      }
    });

    test('a local archive that is not the pinned one is refused by name; a '
        'failed download says how to build offline', () async {
      final pin = _fakeArchive(Directory('${tmp.path}/src'), _liteRtFiles);
      final local = Directory('${tmp.path}/local')..createSync();
      File('${local.path}/${pin.name}').writeAsStringSync('other');
      await expectLater(
        ensureNvidiaLiteRtCache(
          abi: 'linux_x64',
          entryRoot: Directory('${tmp.path}/cache'),
          releaseBase: 'unused',
          releaseTag: 'native-vX',
          archive: pin,
          localArchives: local,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(contains(pin.name), contains(pin.sha256)),
          ),
        ),
      );
      await expectLater(
        ensureNvidiaLiteRtCache(
          abi: 'linux_x64',
          entryRoot: Directory('${tmp.path}/cache'),
          releaseBase: 'https://example.com/r',
          releaseTag: 'native-vX',
          archive: pin,
          download: (_, _, _) async => throw const HttpException('HTTP 404'),
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('HTTP 404'),
              contains('https://example.com/r/${pin.name}'),
              contains('litertlm_dart.$nvidiaNpuArchivesUserDefine'),
            ),
          ),
        ),
      );
    });

    test(
      "the release's own archives: every pinned archive and file sha256 "
      'holds',
      () async {
        for (final abi in NpuStack.nvidiaTensorRtRtx.abis) {
          final entry = await ensureNvidiaLiteRtCache(
            abi: abi,
            entryRoot: Directory('${tmp.path}/cache'),
            releaseBase: 'unused',
            releaseTag: 'native-vX',
            localArchives: Directory(_realArchives!),
          );
          for (final MapEntry(key: name, value: sha)
              in nvidiaLiteRtArchives[abi]!.files.entries) {
            expect(
              _sha(File('${entry.path}/$name').readAsBytesSync()),
              sha,
              reason: '$abi $name',
            );
          }
        }
      },
      skip: _realArchives == null ? 'set LITERTLM_NVIDIA_ARCHIVES' : false,
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  group('what the hook registers and the defines it reads', () {
    test('nvidiaStackFiles: the four files of the stack, by CodeAsset name, '
        'from the two cache entries; a missing one is refused', () {
      for (final abi in ['linux_x64', 'windows_x64']) {
        final os = nvidiaOsOf(abi);
        final liteRt = Directory('${tmp.path}/$abi/litert')
          ..createSync(recursive: true);
        final runtime = Directory('${tmp.path}/$abi/runtime')
          ..createSync(recursive: true);
        for (final lib in [nvidiaDispatchLib, nvidiaCompilerPluginLib]) {
          File(
            '${liteRt.path}/${nvidiaRuntimeFileName(lib, os)}',
          ).writeAsStringSync(lib);
        }
        for (final lib in [nvidiaTensorRtLib, nvidiaCudaRuntimeLib]) {
          File(
            '${runtime.path}/${nvidiaRuntimeFileName(lib, os)}',
          ).writeAsStringSync(lib);
        }
        final files = nvidiaStackFiles(
          abi: abi,
          liteRtDir: liteRt,
          runtimeDir: runtime,
        );
        expect(
          files.keys.toSet(),
          npuStackLibs(NpuStack.nvidiaTensorRtRtx, os).toSet(),
        );
        for (final MapEntry(key: lib, value: file) in files.entries) {
          expect(File.fromUri(file).readAsStringSync(), lib, reason: abi);
          expect(file.pathSegments.last, nvidiaRuntimeFileName(lib, os));
        }
        File(
          '${runtime.path}/${nvidiaRuntimeFileName(nvidiaCudaRuntimeLib, os)}',
        ).deleteSync();
        expect(
          () => nvidiaStackFiles(
            abi: abi,
            liteRtDir: liteRt,
            runtimeDir: runtime,
          ),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains(nvidiaRuntimeFileName(nvidiaCudaRuntimeLib, os)),
            ),
          ),
        );
      }
    });

    test('nvidiaSources: the local directories as directory dependencies, '
        'PyPI by default, a mirror validated, wheels and mirror together '
        'said', () {
      final none = nvidiaSources();
      expect(none.localWheels, isNull);
      expect(none.localArchives, isNull);
      expect(none.filesBase, nvidiaDefaultPypiFilesBase);
      expect(none.dependencies, isEmpty);
      expect(none.notice, isNull);

      final local = nvidiaSources(
        wheels: 'wheels',
        wheelsPath: Uri.file('/app/wheels'),
        archives: 'archives',
        archivesPath: Uri.file('/app/archives'),
      );
      expect(local.localWheels!.path, '/app/wheels');
      expect(local.localArchives!.path, '/app/archives');
      expect(local.dependencies, [
        Uri.directory('/app/wheels'),
        Uri.directory('/app/archives'),
      ]);
      for (final d in local.dependencies) {
        expect(d.path, endsWith('/'));
      }

      final both = nvidiaSources(
        wheels: 'wheels',
        wheelsPath: Uri.file('/app/wheels'),
        mirror: 'https://mirror.example.com',
      );
      expect(both.notice, contains(nvidiaNpuPypiUrlUserDefine));
      expect(both.notice, contains('/app/wheels'));
      expect(
        nvidiaSources(mirror: 'https://mirror.example.com/pypi').filesBase,
        'https://mirror.example.com/pypi',
      );

      for (final bad in [
        'mirror.example.com',
        'ftp://m.example.com',
        'https://',
        3,
      ]) {
        expect(
          () => nvidiaSources(mirror: bad),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains(nvidiaNpuPypiUrlUserDefine),
            ),
          ),
          reason: '$bad',
        );
      }
      expect(
        () => nvidiaSources(wheels: true),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains(nvidiaNpuWheelsUserDefine),
          ),
        ),
      );
      expect(
        () => nvidiaSources(archives: 1),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains(nvidiaNpuArchivesUserDefine),
          ),
        ),
      );
    });

    test('the old define fails the build: moved when it asked for the stack, '
        'removed when it was false; unset says nothing', () {
      expect(nvidiaRenamedUserDefine, 'nvidia_tensorrt_rtx');
      expect(nvidiaRenamedUserDefineRefusal(null), isNull);
      for (final value in [true, 'true', 'yes']) {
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
      for (final value in [false, 'false']) {
        expect(
          nvidiaRenamedUserDefineRefusal(value),
          allOf(
            contains('nvidia_tensorrt_rtx is no longer read'),
            contains('remove it'),
            isNot(contains('nvidia_npu: true')),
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

    test('the hook registers the stack in its vendor loop from the NVIDIA '
        'archive and the NVIDIA runtime cache, through the functions '
        'above', () {
      expect(npuUserDefine(NpuStack.nvidiaTensorRtRtx), 'nvidia_npu');
      expect(NpuStack.nvidiaTensorRtRtx.abis, {'linux_x64', 'windows_x64'});
      expect(npuDispatchInNativeTarball(NpuStack.nvidiaTensorRtRtx), isFalse);
      expect(
        hook,
        contains(
          '      case NpuStack.nvidiaTensorRtRtx when os == OS.linux || '
          'os == OS.windows:\n'
          '        await _registerNvidiaNpu(',
        ),
      );
      for (final call in [
        'nvidiaSources(',
        'isCompleteQnnCache(',
        'sources.localArchives!.path',
        'sources.localWheels!.path',
        'ensureNvidiaLiteRtCache(',
        "_npuCacheRoot(input, 'nvidia_litert', targetAbi)",
        'releaseBase: bundle.releaseBase,',
        'ensureNvidiaRuntimeCache(',
        "_npuCacheRoot(input, 'nvidia', targetAbi)",
        'nvidiaStackFiles(',
      ]) {
        expect(hook, contains(call), reason: call);
      }
    });
  });

  group('with the real files', () {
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
          for (final MapEntry(key: lib, value: f)
              in nvidiaRuntimePins[abi]!.entries) {
            final name = nvidiaRuntimeFileOf(abi, lib);
            expect(
              _sha(File('${entry.path}/$name').readAsBytesSync()),
              f.fileSha256,
              reason: '$abi $name',
            );
            expect(
              File(
                '${entry.path}/${nvidiaLicenseFileOf(lib)}',
              ).readAsStringSync(),
              contains('NVIDIA'),
              reason: '$abi $lib',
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
          final pins = nvidiaRuntimePins['linux_x64']!;
          expect(served, [for (final f in pins.values) '/${f.wheelPath}']);
          for (final MapEntry(key: lib, value: f) in pins.entries) {
            expect(
              _sha(
                File(
                  '${entry.path}/${nvidiaRuntimeFileOf('linux_x64', lib)}',
                ).readAsBytesSync(),
              ),
              f.fileSha256,
            );
          }
          expect(
            cache
                .listSync(recursive: true)
                .where((e) => e.path.endsWith('.whl')),
            isEmpty,
          );
        } finally {
          await server.close(force: true);
        }
      },
      skip: _realWheels == null ? 'set LITERTLM_NVIDIA_WHEELS' : false,
      timeout: const Timeout(Duration(minutes: 5)),
    );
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
