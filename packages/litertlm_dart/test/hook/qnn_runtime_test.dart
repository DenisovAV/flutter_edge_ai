import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:litertlm_dart/src/runtime/native_release.dart';
import 'package:test/test.dart';

import 'package:litertlm_dart/src/hook/qnn_runtime.dart';

import 'zip_fixture.dart';

/// An ELF with a program-header table of entries given as
/// (offset, vaddr, align). Nothing but the headers is meaningful.
Uint8List _elf({
  required bool is64,
  required List<(int, int, int)> loads,
  int machine = emHexagon,
  int type = 1,
  int data = 1,
  int? cls,
  int? phentsize,
}) {
  final phoff = is64 ? 0x40 : 0x34;
  final entsize = phentsize ?? (is64 ? 0x38 : 0x20);
  final bytes = Uint8List(phoff + entsize * loads.length + 0x10);
  final d = ByteData.sublistView(bytes);
  bytes.setAll(0, [0x7f, 0x45, 0x4c, 0x46, cls ?? (is64 ? 2 : 1), data]);
  d.setUint16(0x12, machine, Endian.little);
  if (is64) {
    d
      ..setUint64(0x20, phoff, Endian.little)
      ..setUint16(0x36, entsize, Endian.little)
      ..setUint16(0x38, loads.length, Endian.little);
  } else {
    d
      ..setUint32(0x1C, phoff, Endian.little)
      ..setUint16(0x2A, entsize, Endian.little)
      ..setUint16(0x2C, loads.length, Endian.little);
  }
  for (var i = 0; i < loads.length; i++) {
    final o = phoff + i * entsize;
    final (off, va, al) = loads[i];
    d.setUint32(o, type, Endian.little);
    if (is64) {
      d
        ..setUint64(o + 0x08, off, Endian.little)
        ..setUint64(o + 0x10, va, Endian.little)
        ..setUint64(o + 0x30, al, Endian.little);
    } else {
      d
        ..setUint32(o + 0x04, off, Endian.little)
        ..setUint32(o + 0x08, va, Endian.little)
        ..setUint32(o + 0x1C, al, Endian.little);
    }
  }
  return bytes;
}

int _align(Uint8List elf, int index, {required bool is64}) {
  final d = ByteData.sublistView(elf);
  final o = (is64 ? 0x40 : 0x34) + index * (is64 ? 0x38 : 0x20);
  return is64
      ? d.getUint64(o + 0x30, Endian.little)
      : d.getUint32(o + 0x1C, Endian.little);
}

/// A synthetic qnn-runtime AAR: 4 KB-aligned Hexagon Skels, 16 KB-aligned
/// arm64 everything else, plus Qualcomm's notice files.
Uint8List _fakeAar() => buildZip({
  for (final name in qnnRuntimeLibs)
    'jni/arm64-v8a/${androidLibFileName(name)}': name.endsWith('Skel')
        ? _elf(
            is64: false,
            loads: [(0x0, 0x0, 0x1000), (0x8000, 0x10000, 0x1000)],
          )
        : _elf(is64: true, machine: emAarch64, loads: [(0x0, 0x0, 0x4000)]),
  'jni/arm64-v8a/libQnnHtpPrepare.so': List.filled(64, 7),
  'LICENSE.pdf': utf8.encode('%PDF licence'),
  'NOTICE.txt': utf8.encode('notices'),
});

void main() {
  group('readBoolUserDefine', () {
    test('a bad value names the user_defines key it came from', () {
      expect(
        () => readBoolUserDefine(
          'yes',
          'qualcomm_npu',
          package: 'flutter_edge_ai_litertlm',
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains(
              'hooks.user_defines.flutter_edge_ai_litertlm.qualcomm_npu',
            ),
          ),
        ),
      );
    });

    test('absent is off', () {
      expect(readBoolUserDefine(null, 'qualcomm_npu'), isFalse);
    });

    test('pubspec bools and command-line strings', () {
      expect(readBoolUserDefine(true, 'qualcomm_npu'), isTrue);
      expect(readBoolUserDefine(false, 'qualcomm_npu'), isFalse);
      expect(readBoolUserDefine('true', 'qualcomm_npu'), isTrue);
      expect(readBoolUserDefine('false', 'qualcomm_npu'), isFalse);
    });

    test('a typo fails instead of quietly meaning off', () {
      expect(
        () => readBoolUserDefine('yes', 'qualcomm_npu'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('litertlm_dart.qualcomm_npu'),
          ),
        ),
      );
      expect(
        () => readBoolUserDefine(1, 'qualcomm_npu'),
        throwsFormatException,
      );
    });
  });

  test('AAR URL tolerates a trailing slash on the mirror', () {
    const want =
        'https://mirror.example/m2/com/qualcomm/qti/qnn-runtime/'
        '$qnnRuntimeVersion/qnn-runtime-$qnnRuntimeVersion.aar';
    expect(qnnRuntimeAarUrl('https://mirror.example/m2').toString(), want);
    expect(qnnRuntimeAarUrl('https://mirror.example/m2/').toString(), want);
  });

  group('zip reader', () {
    final a = List<int>.generate(5000, (i) => i % 251);
    final b = 'hexagon'.codeUnits;

    for (final deflate in [true, false]) {
      test(
        'returns the wanted entries (${deflate ? 'deflate' : 'stored'})',
        () {
          final zip = buildZip({
            'jni/arm64-v8a/libA.so': a,
            'jni/arm64-v8a/libB.so': b,
            'classes.jar': [1, 2, 3],
          }, deflate: deflate);
          final got = extractZipEntries(zip, {
            'jni/arm64-v8a/libA.so',
            'jni/arm64-v8a/libB.so',
          });
          expect(got.keys, hasLength(2));
          expect(got['jni/arm64-v8a/libA.so'], a);
          expect(got['jni/arm64-v8a/libB.so'], b);
        },
      );
    }

    test('reads the same entries from a file', () {
      final dir = Directory.systemTemp.createTempSync('qnn_zip_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/x.aar')
        ..writeAsBytesSync(buildZip({'a': a, 'b': b}));
      final got = extractZipEntriesFromFile(f, {'a', 'b'});
      expect(got['a'], a);
      expect(got['b'], b);
    });

    test('a missing entry throws rather than returning a partial map', () {
      expect(
        () => extractZipEntries(buildZip({'a': a}), {'a', 'libQnnHtp.so'}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('libQnnHtp.so'),
          ),
        ),
      );
    });

    test('not a zip', () {
      expect(
        () => extractZipEntries(Uint8List(100), {'x'}),
        throwsFormatException,
      );
    });
  });

  group('raiseLoadAlignmentTo16K', () {
    for (final is64 in [false, true]) {
      final kind = is64 ? 'ELF64' : 'ELF32';

      test('$kind: 4 KB loads are raised to 16 KB', () {
        final elf = _elf(
          is64: is64,
          loads: [(0x0, 0x0, 0x1000), (0x8000, 0x10000, 0x1000)],
        );
        expect(raiseLoadAlignmentTo16K(elf), isTrue);
        expect(_align(elf, 0, is64: is64), 0x4000);
        expect(_align(elf, 1, is64: is64), 0x4000);
      });

      test('$kind: already 16 KB is left alone', () {
        final elf = _elf(is64: is64, loads: [(0x0, 0x0, 0x4000)]);
        final before = Uint8List.fromList(elf);
        expect(raiseLoadAlignmentTo16K(elf), isFalse);
        expect(elf, before);
      });

      test(
        '$kind: offset/vaddr not congruent mod 16K is refused untouched',
        () {
          final elf = _elf(is64: is64, loads: [(0x1000, 0x2000, 0x1000)]);
          final before = Uint8List.fromList(elf);
          expect(() => raiseLoadAlignmentTo16K(elf), throwsFormatException);
          expect(elf, before);
        },
      );
    }

    final refusals = <String, Uint8List>{
      'not an ELF': Uint8List(0x80),
      'unknown class': _elf(is64: false, cls: 3, loads: [(0, 0, 0x1000)]),
      'big-endian': _elf(is64: false, data: 2, loads: [(0, 0, 0x1000)]),
      'wrong machine': _elf(
        is64: false,
        machine: emAarch64,
        loads: [(0, 0, 0x1000)],
      ),
      'short program-header entries': _elf(
        is64: false,
        phentsize: 0x10,
        loads: [(0, 0, 0x1000)],
      ),
      'no PT_LOAD': _elf(is64: false, type: 2, loads: [(0, 0, 0x1000)]),
      'non-power-of-two align': _elf(is64: false, loads: [(0, 0, 0x3000)]),
    };
    refusals.forEach((what, elf) {
      test('refuses: $what', () {
        final before = Uint8List.fromList(elf);
        expect(() => raiseLoadAlignmentTo16K(elf), throwsFormatException);
        expect(elf, before);
      });
    });

    test('a program-header table past the end of the file is refused', () {
      final elf = _elf(is64: false, loads: [(0, 0, 0x1000)]);
      ByteData.sublistView(elf).setUint16(0x2C, 500, Endian.little);
      expect(() => raiseLoadAlignmentTo16K(elf), throwsFormatException);
    });

    // An e_phoff of 2^63 or more reads as a negative int: added to the
    // table's size it stays inside the file, and the walk would read before
    // the file's start (B156).
    // An ELF32 offset is read unsigned: past the file, refused the same way.
    for (final (is64, phoff, hex) in [
      (true, -0x38, 'ffffffffffffffc8'),
      (true, -0x8000000000000000, '8000000000000000'),
      (false, 0xffffffc8, 'ffffffc8'),
    ]) {
      test('an ELF${is64 ? 64 : 32} program-header offset of 0x$hex is '
          'refused', () {
        final elf = _elf(is64: is64, loads: [(0, 0, 0x1000)]);
        final header = ByteData.sublistView(elf);
        if (is64) {
          header.setInt64(0x20, phoff, Endian.little);
        } else {
          header.setUint32(0x1C, phoff, Endian.little);
        }
        final before = Uint8List.fromList(elf);
        expect(
          () => raiseLoadAlignmentTo16K(elf),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              allOf(
                startsWith('[litertlm_dart] qualcomm_npu: '),
                contains('runs past the file'),
              ),
            ),
          ),
        );
        expect(elf, before);
      });
    }
  });

  group('prepareQnnLibrary', () {
    test('patches a Skel', () {
      final out = prepareQnnLibrary(
        'libQnnHtpV79Skel.so',
        _elf(is64: false, loads: [(0x0, 0x0, 0x1000)]),
      );
      expect(_align(out, 0, is64: false), 0x4000);
    });

    test('never patches an arm64 library: 4 KB fails the build', () {
      expect(
        () => prepareQnnLibrary(
          'libQnnHtp.so',
          _elf(is64: true, machine: emAarch64, loads: [(0x0, 0x0, 0x1000)]),
        ),
        throwsFormatException,
      );
    });

    test('an arm64 library already at 16 KB passes unchanged', () {
      final elf = _elf(is64: true, machine: emAarch64, loads: [(0, 0, 0x4000)]);
      expect(prepareQnnLibrary('libQnnSystem.so', elf), elf);
    });
  });

  test(
    'the hook fetches the QNN runtime the bundled dispatch was built for',
    () {
      // The dispatch inside a native-v* archive is immutable, while
      // qnnRuntimeVersion is a constant any plugin release can move. Moving
      // either side alone pairs a dispatch with a runtime it negotiates another
      // API version with — a failure that shows only on Snapdragon hardware.
      // build_qualcomm_dispatch.sh refuses the mismatch when the dispatch is
      // built; this holds the pair together afterwards.
      const builtAgainst = {
        '0.18.0': '2.50.0',
        '0.18.0-a': '2.50.0',
        '0.18.0-b': '2.50.0',
        '0.18.0-c': '2.50.0',
        '0.18.0-d': '2.50.0',
        '0.18.0-e': '2.50.0',
        '0.18.0-f': '2.50.0',
        // Android archive byte-identical to 0.18.0-f.
        '0.18.0-g': '2.50.0',
        // Android archive byte-identical to 0.18.0-g.
        '0.18.0-h': '2.50.0',
        // Built at LiteRT dcb657e8, whose third_party/qairt pins 2.50.0.260828
        // (the Qualcomm NPU runs of 2026-11-04 on a Galaxy S25 Ultra).
        '0.19.0-a': '2.50.0',
        // Same LiteRT pin; the Qualcomm dispatch is byte-identical to 0.19.0-a
        // (QAIRT 2.50.0, checked by build_qualcomm_dispatch.sh).
        '0.19.1-a': '2.50.0',
        // Android archive byte-identical to 0.19.1-a.
        '0.19.1-b': '2.50.0',
        // 0.19.1-b's Android archive plus the MediaTek adapter; the Qualcomm
        // dispatch is byte-identical.
        '0.19.1-c': '2.50.0',
        // LiteRT-LM v0.20.0 (LiteRT bf49eb62): the Qualcomm dispatch is built
        // against QAIRT 2.52.0.
        '0.20.0': '2.52.0',
        // The Android archive changes in libLiteRtLm.so alone; its Qualcomm
        // dispatch is 0.20.0's file, carried over unchanged (QAIRT 2.52.0).
        '0.20.0-a': '2.52.0',
        // LiteRT-LM v0.20.1 (LiteRT 28e1e805): the Qualcomm dispatch is built
        // against QAIRT 2.52.0.261104, the release of the Maven 2.52.0 runtime
        // the hook fetches.
        '0.20.1': '2.52.0',
        // The 0.20.1 pins rebuilt (sections 39 and 40, Android work-group
        // retry): libLiteRtDispatch_Qualcomm.so is byte-identical to
        // 0.20.1's (sha256 c3863c96...).
        '0.20.1-a': '2.52.0',
        // LiteRT-LM v0.20.2 keeps v0.20.1's LiteRT pin 28e1e805, and section
        // 42 (LiteRT-LM's CPU context switch) changes no LiteRT code: the
        // Qualcomm dispatch rebuilt from the same pins is byte-identical to
        // 0.20.1-a's (Android and Linux arm64).
        '0.20.2': '2.52.0',
        // The Android archive changes in libLiteRtLm.so alone (section 43);
        // its Qualcomm dispatch is 0.20.2's file, carried over unchanged.
        '0.20.2-a': '2.52.0',
        // LiteRT-LM main 20a7fbbf (LiteRT a5d835ce pins QAIRT 2.52.1.261105,
        // which Maven does not publish as qnn-runtime): the Qualcomm dispatch
        // is built against the QAIRT 2.52.0.261104 SDK (LITERT_QAIRT_SDK), the
        // release of the Maven 2.52.0 runtime the hook fetches.
        '0.21.0-dev.20261205': '2.52.0',
        '0.21.0-dev.20261205-a': '2.52.0',
        // LiteRT-LM 9fb36391 keeps LiteRT a5d835ce: the Qualcomm dispatch is
        // built against the same QAIRT 2.52.0.261104 SDK as 20261205's.
        '0.21.0-dev.20261211': '2.52.0',
        // LiteRT-LM d5077e4e moves LiteRT to 5d111371, which pins QAIRT
        // 2.53.0.261127; Maven publishes qnn-runtime 2.53.0, so the hook
        // fetches it and the dispatch is built against that release.
        '0.21.0-dev.20261214': '2.53.0',
        // LiteRT-LM v0.21.0 (a38b9962) pins LiteRT e12b78b3, which keeps
        // QAIRT 2.53.0.261127.
        '0.21.0': '2.53.0',
      };
      const bundle = liteRtLmNativeVersion;
      expect(
        builtAgainst,
        contains(bundle),
        reason:
            'native-v$bundle: add the QAIRT release build_qualcomm_dispatch.sh '
            'built its dispatch against',
      );
      expect(qnnRuntimeVersion, builtAgainst[bundle]);
    },
  );

  group('cache', () {
    late Directory root;
    late File aar;

    setUp(() {
      root = Directory.systemTemp.createTempSync('qnn_cache_');
      aar = File('${root.path}/in.aar')..writeAsBytesSync(_fakeAar());
    });
    tearDown(() => root.deleteSync(recursive: true));

    test('promotes the ten libraries, patched, with notices and a marker', () {
      final cacheRoot = Directory('${root.path}/cache');
      final entry = promoteQnnCache(cacheRoot, aar);
      expect(entry.path, endsWith(qnnCacheEntryName()));
      expect(isCompleteQnnCache(entry, fileNames: qnnLibFileNames), isTrue);
      for (final f in qnnLibFileNames) {
        expect(File('${entry.path}/$f').existsSync(), isTrue, reason: f);
      }
      final skel = File('${entry.path}/libQnnHtpV75Skel.so').readAsBytesSync();
      expect(_align(skel, 0, is64: false), 0x4000);
      expect(File('${entry.path}/libQnnHtpPrepare.so').existsSync(), isFalse);
      // Registered as hook dependencies: written during this build, they must
      // still not read as "modified during build" to hooks_runner.
      final buildStart = DateTime.now().subtract(const Duration(minutes: 1));
      for (final f in qnnLibFileNames) {
        expect(
          File('${entry.path}/$f').lastModifiedSync().isBefore(buildStart),
          isTrue,
          reason: f,
        );
      }
      expect(File('${entry.path}/NOTICE.txt').readAsStringSync(), 'notices');
      expect(File('${entry.path}/LICENSE.pdf').existsSync(), isTrue);
      expect(
        cacheRoot.listSync().where((e) => e.path.contains('.tmp-')),
        isEmpty,
        reason: 'no temp directory may be left behind',
      );
    });

    test('a second promotion reuses the complete entry', () {
      final cacheRoot = Directory('${root.path}/cache');
      final first = promoteQnnCache(cacheRoot, aar);
      final stamp = File('${first.path}/libQnnHtp.so').lastModifiedSync();
      final second = promoteQnnCache(cacheRoot, aar);
      expect(second.path, first.path);
      expect(File('${second.path}/libQnnHtp.so').lastModifiedSync(), stamp);
    });

    test('the time of a cached file follows its content: an update of the '
        'same size is seen by an install step that compares times', () {
      DateTime timeOf(String entry, List<int> bytes) {
        final dir = writeQnnCacheEntry(
          Directory('${root.path}/cache'),
          entry,
          ['a.dll'],
          () => {'a.dll': Uint8List.fromList(bytes)},
          () => {},
        );
        return File('${dir.path}/a.dll').lastModifiedSync();
      }

      final first = timeOf('1', [1, 2, 3]);
      expect(timeOf('2', [1, 2, 4]), isNot(first));
      expect(timeOf('3', [1, 2, 3]), first);
    });

    test('an incomplete entry (a crash mid-write) is replaced', () {
      final cacheRoot = Directory('${root.path}/cache');
      final stale = Directory('${cacheRoot.path}/${qnnCacheEntryName()}')
        ..createSync(recursive: true);
      File('${stale.path}/libQnnHtp.so').writeAsBytesSync([1, 2, 3]);
      expect(isCompleteQnnCache(stale, fileNames: qnnLibFileNames), isFalse);
      final entry = promoteQnnCache(cacheRoot, aar);
      expect(isCompleteQnnCache(entry, fileNames: qnnLibFileNames), isTrue);
    });

    test('a same-length change invalidates the entry', () {
      final entry = promoteQnnCache(Directory('${root.path}/cache'), aar);
      final f = File('${entry.path}/libQnnHtp.so');
      final bytes = f.readAsBytesSync();
      bytes[bytes.length - 1] ^= 0xff;
      f.writeAsBytesSync(bytes);
      expect(f.lengthSync(), bytes.length);
      expect(isCompleteQnnCache(entry, fileNames: qnnLibFileNames), isFalse);
    });

    test('an entry from the previous cache format is not reused', () {
      // p1 markers recorded sizes only; their shape must read as incomplete.
      final entry = promoteQnnCache(Directory('${root.path}/cache'), aar);
      File('${entry.path}/$qnnCacheMarker').writeAsStringSync(
        jsonEncode({
          for (final n in qnnLibFileNames)
            n: File('${entry.path}/$n').lengthSync(),
        }),
      );
      expect(isCompleteQnnCache(entry, fileNames: qnnLibFileNames), isFalse);
    });

    test('a truncated file invalidates the entry', () {
      final entry = promoteQnnCache(Directory('${root.path}/cache'), aar);
      File('${entry.path}/libQnnSystem.so').writeAsBytesSync([0]);
      expect(isCompleteQnnCache(entry, fileNames: qnnLibFileNames), isFalse);
    });

    test('temp dirs of a killed build go once old; young ones stay', () {
      final cacheRoot = Directory('${root.path}/cache')..createSync();
      final download = cacheRoot.createTempSync(qnnDownloadTempPrefix);
      final prepare = cacheRoot.createTempSync(qnnPrepareTempPrefix);
      final entry = Directory('${cacheRoot.path}/${qnnCacheEntryName()}')
        ..createSync();

      removeStaleQnnTemps(cacheRoot);
      expect(download.existsSync(), isTrue, reason: 'may be in progress');
      expect(prepare.existsSync(), isTrue, reason: 'may be in progress');

      removeStaleQnnTemps(
        cacheRoot,
        now: DateTime.now().add(qnnStaleTempAge * 2),
      );
      expect(download.existsSync(), isFalse);
      expect(prepare.existsSync(), isFalse);
      expect(entry.existsSync(), isTrue, reason: 'entries are never swept');
    });
  });
}
