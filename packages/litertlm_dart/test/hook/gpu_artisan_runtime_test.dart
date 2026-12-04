import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:litertlm_dart/src/hook/gpu_artisan_runtime.dart';
import 'package:litertlm_dart/src/hook/macho_weak_privatize.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart'
    show extractZipEntriesFromFile;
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

  test(
    'one pinned library per bundled target, named as the loader opens it',
    () {
      expect(gpuArtisanLibraries.keys.toSet(), {
        ...gpuArtisanAbis,
        'ios_sim_arm64',
      });
      for (final MapEntry(key: abi, value: pin)
          in gpuArtisanLibraries.entries) {
        expect(pin.sha256, matches(RegExp(r'^[0-9a-f]{64}$')), reason: abi);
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
        gpuArtisanZipUrl.toString(),
        endsWith('/v0.20.1/$gpuArtisanZipName'),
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
          contains('expected ${gpuArtisanLibraries['macos_arm64']!.sha256}'),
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
          allOf(contains(zip.path), contains(gpuArtisanZipSha256)),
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
            contains(gpuArtisanZipUrl.toString()),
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
        expect(sha256.convert(lib.readAsBytesSync()).toString(), pin.sha256);
        expect(File('${entry.path}/LICENSE').existsSync(), isTrue);
        expect(
          File('${entry.path}/licenses/oss_licenses_index.txt').existsSync(),
          isTrue,
        );
        expect(
          Directory('${entry.path}/licenses').listSync().length,
          greaterThan(200),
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
          gpuArtisanIosPreparedSha256[abi],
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
      // Chained fixups: 2155 of the 2175 weak lookups are the image's own.
      final d = privatizeWeakDefinitions(device);
      expect(
        (d.importsBoundToSelf, d.weakLookupsLeft, d.weakBindEntriesDropped),
        (2155, 20, 0),
      );
      // Opcode fixups: 2131 of the 2151 weak-bind names are its own.
      final s = privatizeWeakDefinitions(sim);
      expect(
        (s.importsBoundToSelf, s.weakLookupsLeft, s.weakBindEntriesDropped),
        (0, 20, 2131),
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
      expect(changed, 2156);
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
}
