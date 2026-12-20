import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:litertlm_dart/src/hook/gpu_artisan_runtime.dart';
import 'package:litertlm_dart/src/hook/macho_weak_privatize.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart'
    show extractZipEntriesFromFile, zipEntryNamesFromFile;
import 'package:litertlm_dart/src/runtime/gpu_artisan.dart';
import 'package:test/test.dart';

import 'zip_fixture.dart';

/// Google's zips, when this machine has them (LITERTLM_GPU_ARTISAN_ZIP,
/// LITERTLM_GPU_ARTISAN_IOS_ZIP): the cache is then written from the real
/// bytes.
final _realZip = Platform.environment['LITERTLM_GPU_ARTISAN_ZIP'];
final _realIosZip = Platform.environment['LITERTLM_GPU_ARTISAN_IOS_ZIP'];

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('gpu_artisan_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('the release gate pins the DXC Google\'s Windows library runs on', () {
    // verify_tarball_manifest.sh refuses a Windows archive whose dxil.dll or
    // dxcompiler.dll is not Google's copy; its list is this constant's.
    final script = File(
      'native/litert_lm/verify_tarball_manifest.sh',
    ).readAsStringSync();
    final block = RegExp(
      r'GPU_ARTISAN_DXC=\(\n(.*?)\n\)',
      dotAll: true,
    ).firstMatch(script)!.group(1)!;
    final pins = {
      for (final m in RegExp(r'"([^":]+):([0-9a-f]{64})"').allMatches(block))
        m.group(1)!: m.group(2)!,
    };
    expect(pins, gpuArtisanWindowsShaderCompiler);
  });

  test(
    'one pinned library per bundled target, named as the loader opens it',
    () {
      expect(gpuArtisanLibraries.keys.toSet(), {
        ...gpuArtisanAbis,
        'ios_sim_arm64',
      });
      for (final MapEntry(key: abi, value: pin)
          in gpuArtisanLibraries.entries) {
        expect(
          gpuArtisanPublishedLibraries[abi]!.sha256,
          matches(RegExp(r'^[0-9a-f]{64}$')),
          reason: abi,
        );
        final os = abi.split('_').first;
        expect(pin.fileName, switch (os) {
          'windows' => '$gpuArtisanLibName.dll',
          'macos' || 'ios' => 'lib$gpuArtisanLibName.dylib',
          _ => 'lib$gpuArtisanLibName.so',
        }, reason: abi);
        expect(
          pin.zip,
          os == 'ios' ? gpuArtisanIosZip : gpuArtisanCApiZip,
          reason: abi,
        );
        expect(gpuArtisanPublishedLibraries[abi]!.asset, pin.zip.name);
      }
      expect(
        gpuArtisanZipUrlOf(gpuArtisanCApiZip).toString(),
        endsWith('/v0.21.0/$gpuArtisanZipName'),
      );
    },
  );

  test('a library whose bytes are not the pinned ones is refused', () {
    expect(
      () => prepareGpuArtisanLibrary('macos_arm64', Uint8List.fromList([1])),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains(
            'expected ${gpuArtisanPublishedLibraries['macos_arm64']!.sha256}',
          ),
        ),
      ),
    );
    expect(
      () => prepareGpuArtisanLibrary('ios_x64', Uint8List(0)),
      throwsArgumentError,
    );
  });

  test('zipEntryNamesFromFile lists every entry, directories included', () {
    final zip = File('${tmp.path}/z.zip')
      ..writeAsBytesSync(
        buildZip({
          'LICENSE': [1],
          'licenses/': <int>[],
          'licenses/a.html': [2],
          'lib/macos_arm64/liblitert-lm.dylib': [3],
        }),
      );
    expect(zipEntryNamesFromFile(zip), [
      'LICENSE',
      'licenses/',
      'licenses/a.html',
      'lib/macos_arm64/liblitert-lm.dylib',
    ]);
  });

  test('a local zip that is not the pinned one is refused by name', () async {
    final zip = File('${tmp.path}/$gpuArtisanZipName')
      ..writeAsBytesSync(
        buildZip({
          'LICENSE': [1],
        }),
      );
    await expectLater(
      ensureGpuArtisanCache(
        abi: 'macos_arm64',
        entryRoot: Directory('${tmp.path}/entries'),
        zipRoot: Directory('${tmp.path}/zip'),
        localZip: zip,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains(zip.path), contains(gpuArtisanCApiZip.sha256)),
        ),
      ),
    );
    await expectLater(
      ensureGpuArtisanCache(
        abi: 'macos_arm64',
        entryRoot: Directory('${tmp.path}/entries'),
        zipRoot: Directory('${tmp.path}/zip'),
        localZip: File('${tmp.path}/missing.zip'),
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('a failed download says how to build offline, and leaves no temp '
      'directory', () async {
    final zipRoot = Directory('${tmp.path}/zip');
    await expectLater(
      ensureGpuArtisanCache(
        abi: 'linux_x64',
        entryRoot: Directory('${tmp.path}/entries'),
        zipRoot: zipRoot,
        download: (url, dest, sha) async =>
            throw const HttpException('HTTP 404'),
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('HTTP 404'),
            contains('litertlm_dart.$gpuArtisanZipUserDefine'),
            contains(gpuArtisanZipUrlOf(gpuArtisanCApiZip).toString()),
          ),
        ),
      ),
    );
    expect(zipRoot.listSync(), isEmpty);
  });

  test(
    'from the real zip: the library with its pinned bytes, the LICENSE and '
    'the third-party notices; the zip kept for the next target',
    () async {
      final real = File(_realZip!);
      final zipRoot = Directory('${tmp.path}/zip')..createSync();
      var downloads = 0;
      Future<void> fakeDownload(Uri url, File dest, String sha) async {
        downloads++;
        real.copySync(dest.path);
      }

      for (final abi in ['macos_arm64', 'android_arm64']) {
        final entry = await ensureGpuArtisanCache(
          abi: abi,
          entryRoot: Directory('${tmp.path}/entries/$abi'),
          zipRoot: zipRoot,
          download: fakeDownload,
        );
        final pin = gpuArtisanLibraries[abi]!;
        final lib = File('${entry.path}/${pin.fileName}');
        expect(
          sha256.convert(lib.readAsBytesSync()).toString(),
          gpuArtisanPublishedLibraries[abi]!.bundledSha256,
        );
        expect(File('${entry.path}/LICENSE').existsSync(), isTrue);
        expect(
          File('${entry.path}/licenses/oss_licenses_index.txt').existsSync(),
          isTrue,
        );
        expect(
          Directory('${entry.path}/licenses').listSync().length,
          greaterThan(150),
        );
      }
      expect(downloads, 1, reason: 'the second target reuses the kept zip');
      // A second build finds the entry complete.
      final again = await ensureGpuArtisanCache(
        abi: 'macos_arm64',
        entryRoot: Directory('${tmp.path}/entries/macos_arm64'),
        zipRoot: Directory('${tmp.path}/nowhere'),
        download: (_, _, _) => fail('no download for a complete entry'),
      );
      expect(again.path, endsWith(gpuArtisanCacheEntryName('macos_arm64')));
    },
    skip: _realZip == null ? 'set LITERTLM_GPU_ARTISAN_ZIP' : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'from the real iOS zip: each slice relabelled to minos 13.0 and its '
    'weak definitions kept private, as pinned; the LICENSE and the notices '
    'beside it',
    () async {
      for (final abi in ['ios_arm64', 'ios_sim_arm64']) {
        final entry = await ensureGpuArtisanCache(
          abi: abi,
          entryRoot: Directory('${tmp.path}/entries/$abi'),
          zipRoot: Directory('${tmp.path}/zip'),
          localZip: File(_realIosZip!),
        );
        final lib = File('${entry.path}/lib$gpuArtisanLibName.dylib');
        final bytes = lib.readAsBytesSync();
        expect(machOMinOs(bytes), 13 << 16, reason: abi);
        expect(
          sha256.convert(bytes).toString(),
          gpuArtisanPublishedLibraries[abi]!.bundledSha256,
          reason: abi,
        );
        // MH_WEAK_DEFINES cleared, MH_BINDS_TO_WEAK kept (libc++'s typeinfo
        // and operator delete are still looked up weakly).
        final flags = ByteData.sublistView(bytes).getUint32(24, Endian.little);
        expect(flags & 0x8000, 0, reason: abi);
        expect(flags & 0x10000, isNot(0), reason: abi);
        expect(File('${entry.path}/LICENSE').existsSync(), isTrue);
        expect(File('${entry.path}/oss_licenses.zip').existsSync(), isTrue);
      }
    },
    skip: _realIosZip == null ? 'set LITERTLM_GPU_ARTISAN_IOS_ZIP' : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('relabelMachOMinOs rewrites only the minos of LC_BUILD_VERSION', () {
    // mach_header_64 + one LC_BUILD_VERSION (platform 2, minos 15.0).
    final bytes = Uint8List(32 + 24);
    ByteData.sublistView(bytes)
      ..setUint32(0, 0xfeedfacf, Endian.little)
      ..setUint32(16, 1, Endian.little)
      ..setUint32(20, 24, Endian.little)
      ..setUint32(32, 0x32, Endian.little)
      ..setUint32(36, 24, Endian.little)
      ..setUint32(40, 2, Endian.little)
      ..setUint32(44, 15 << 16, Endian.little)
      ..setUint32(48, 26 << 16, Endian.little);
    final out = relabelMachOMinOs(bytes, 13 << 16);
    expect(machOMinOs(out), 13 << 16);
    expect(machOMinOs(bytes), 15 << 16, reason: 'the input is not changed');
    final changed = [
      for (var i = 0; i < out.length; i++)
        if (out[i] != bytes[i]) i,
    ];
    expect(changed, [46]);
  });

  group('privatizeWeakDefinitions', () {
    test('the real slices: own weak uses bound to self, the rest left, '
        'deterministic, and an edited slice refused', () {
      final zip = File(_realIosZip!);
      final entries = extractZipEntriesFromFile(zip, {
        gpuArtisanLibraries['ios_arm64']!.entry,
        gpuArtisanLibraries['ios_sim_arm64']!.entry,
      });
      final device = entries[gpuArtisanLibraries['ios_arm64']!.entry]!;
      final sim = entries[gpuArtisanLibraries['ios_sim_arm64']!.entry]!;
      // Chained fixups (v0.21.0): 1906 of the 1927 weak lookups are the
      // image's own.
      final d = privatizeWeakDefinitions(device);
      expect(
        (d.importsBoundToSelf, d.weakLookupsLeft, d.weakBindEntriesDropped),
        (1906, 21, 0),
      );
      // Opcode fixups (v0.21.0): 1847 of the 1868 weak-bind names are its own.
      final s = privatizeWeakDefinitions(sim);
      expect(
        (s.importsBoundToSelf, s.weakLookupsLeft, s.weakBindEntriesDropped),
        (0, 21, 1847),
      );
      expect(
        sha256.convert(privatizeWeakDefinitions(device).bytes),
        sha256.convert(d.bytes),
      );
      // Only the ordinals of the rewritten imports and the header flag move.
      var changed = 0;
      for (var i = 0; i < device.length; i++) {
        if (device[i] != d.bytes[i]) changed++;
      }
      expect(changed, 1907);
      expect(
        () => privatizeWeakDefinitions(d.bytes),
        throwsA(isA<FormatException>()),
        reason: 'an image without weak definitions is not this shape',
      );
    }, skip: _realIosZip == null ? 'set LITERTLM_GPU_ARTISAN_IOS_ZIP' : false);

    test('a Mach-O with neither fixup format is refused', () {
      final bytes = Uint8List(32);
      ByteData.sublistView(bytes).setUint32(0, 0xfeedfacf, Endian.little);
      expect(
        () => privatizeWeakDefinitions(bytes),
        throwsA(isA<FormatException>()),
      );
    });
  });

  test('a kept zip that is not the pinned one is replaced, not used', () async {
    final zipRoot = Directory('${tmp.path}/zip')..createSync();
    final kept = File(
      '${zipRoot.path}/${gpuArtisanCApiZip.sha256.substring(0, 16)}-'
      '${gpuArtisanCApiZip.name}',
    )..writeAsBytesSync([1, 2, 3]);
    var downloads = 0;
    await expectLater(
      ensureGpuArtisanCache(
        abi: 'linux_x64',
        entryRoot: Directory('${tmp.path}/entries'),
        zipRoot: zipRoot,
        download: (url, dest, sha) async {
          downloads++;
          throw StateError('checksum mismatch for $url: expected $sha');
        },
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('did not serve'),
        ),
      ),
    );
    expect(downloads, 1, reason: 'the damaged copy is fetched again');
    expect(kept.existsSync(), isFalse);
  });

  test('a cache entry whose library is not the bytes this release bundles '
      'is refused with the directory to delete', () async {
    final entryRoot = Directory('${tmp.path}/entries')..createSync();
    final entry = Directory(
      '${entryRoot.path}/${gpuArtisanCacheEntryName('linux_x64')}',
    )..createSync();
    final name = gpuArtisanLibraries['linux_x64']!.fileName;
    final bytes = [1, 2, 3];
    File('${entry.path}/$name').writeAsBytesSync(bytes);
    File('${entry.path}/.complete').writeAsStringSync(
      '{"$name": {"size": 3, "sha256": "${sha256.convert(bytes)}"}}',
    );
    await expectLater(
      ensureGpuArtisanCache(
        abi: 'linux_x64',
        entryRoot: entryRoot,
        zipRoot: Directory('${tmp.path}/zip'),
        download: (_, _, _) => fail('no download for a complete entry'),
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('Delete ${entry.path}'), contains('this release')),
        ),
      ),
    );
  });

  group('the weak-bind stream rewrite', () {
    List<int> sym(String n, int flags) => [0x40 | flags, ...n.codeUnits, 0];
    // own (exported): dropped. a: addend 5, then the same name with flag 1
    // at addend 0. b: relative to a's last address, addend left at 0.
    final stream = Uint8List.fromList([
      ...sym('own', 0), 0x51, 0x72, 0x10, 0x90, //
      ...sym('a', 0), 0x51, 0x60, 0x05, 0x72, 0x20, 0x90, //
      ...sym('a', 1), 0x60, 0x00, 0x80, 0x08, 0x90, //
      ...sym('b', 0), 0x80, 0x08, 0x90, //
      0x00, ...List.filled(8, 0),
    ]);

    test('keeps what dyld read for the names the image does not define: '
        'addends, back to 0 included, and the flags of a repeated name', () {
      final before = weakBindsForTest(
        stream,
        0,
        stream.length,
      ).where((b) => b.name != 'own').toList();
      final copy = Uint8List.fromList(stream);
      expect(rewriteWeakBindStreamForTest(copy, 0, copy.length, {'own'}), (
        1,
        2,
      ));
      expect(weakBindsForTest(copy, 0, copy.length), before);
      expect(before.map((b) => (b.name, b.flags, b.addend)), [
        ('a', 0, 5),
        ('a', 1, 0),
        ('b', 0, 0),
      ]);
    });

    test('an entry that declares a strong definition is refused', () {
      final strong = Uint8List.fromList([
        ...sym('a', 8), 0x51, 0x72, 0x10, 0x90, 0x00, //
      ]);
      expect(
        () => rewriteWeakBindStreamForTest(strong, 0, strong.length, {}),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
