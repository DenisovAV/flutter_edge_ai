// Opt-in GPU_ARTISAN library for hook/build.dart.
//
// LiteRT-LM's GPU artisan executor, the only one that runs a
// `tf_lite_artisan_text_decoder` model (Gemma 4 26B A4B's `-gpu` build), is
// not in LiteRT-LM's open source, so this package's own libLiteRtLm cannot
// carry it. Google ships it in the prebuilt C API library of each LiteRT-LM
// release, under Apache-2.0 with its third-party notices. An app that sets
// `gpu_artisan: true` gets that library at build time, from the release's
// `litert_lm_c_api-<C API version>.zip` (sha256-pinned as a whole, and each
// library again after unzipping), bundled beside this package's libraries
// under the name `LiteRtLmArtisan`; it reaches users only inside that app.
//
// The zip carries one library per target: Android arm64 and x86_64, Linux
// arm64 and x86_64, macOS arm64, Windows x86_64 (with its import library,
// which is not bundled). The Windows library needs the DirectX shader
// compiler (`dxil.dll`, `dxcompiler.dll`) beside it, which the zip lacks and
// this package's Windows archive already bundles (byte-identical to the copy
// in Google's Windows wheel). iOS comes from the release's
// `CLiteRTLM.xcframework.zip` (device and Apple-silicon simulator slices),
// relabelled to minos 13.0 as every iOS library this package bundles is
// (Flutter writes MinimumOSVersion 13 or 15 into the framework plist it makes,
// and a binary above it fails App Store validation, ITMS-90208); its real
// floor is the plugins' iOS 15.
//
// Everything here works on bytes and files with no hook types, so it can be
// unit-tested without running a build. It reuses the zip reader and the
// cache writer of the QNN runtime (qnn_runtime.dart).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:litertlm_dart/src/hook/download.dart';
import 'package:litertlm_dart/src/hook/macho_weak_privatize.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart';
import 'package:litertlm_dart/src/runtime/gpu_artisan.dart';
import 'package:litertlm_dart/src/runtime/macho.dart';

/// One release asset the libraries come from, and its SHA256 as published
/// on the LiteRT-LM v[gpuArtisanLiteRtLmVersion] release (GitHub reports the
/// same digest).
typedef GpuArtisanZip = ({String name, String sha256});

/// The C API zip: Android, Linux, macOS and Windows.
const GpuArtisanZip gpuArtisanCApiZip = (
  name: gpuArtisanZipName,
  sha256: '0868ebc7862bd75dba0199458b03f6cf8daeffb64024ecaef29c763ab1a5157d',
);

/// The iOS xcframework zip.
const GpuArtisanZip gpuArtisanIosZip = (
  name: gpuArtisanIosZipName,
  sha256: 'f7f688d9e76d3648a947f1fa750b4435798fedb6aa15d02df617ead4ef5c9d28',
);

/// Where [zip] is published.
Uri gpuArtisanZipUrlOf(GpuArtisanZip zip) => Uri.parse(
  'https://github.com/google-ai-edge/LiteRT-LM/releases/download/'
  'v$gpuArtisanLiteRtLmVersion/${zip.name}',
);

/// The minos every iOS library this package bundles is labelled with
/// (13.0, `LC_BUILD_VERSION`, encoded xxxx.yy.zz).
const gpuArtisanIosMinOs = 13 << 16;

/// Bumped whenever what this file writes into the cache changes for the same
/// zip, so an older cache is not reused.
/// 2: the iOS slices are also edited to keep their weak definitions private
/// ([privatizeWeakDefinitions]).
const gpuArtisanCacheFormat = 2;

/// One target's library: the zip it is in, its entry there, and the file
/// name it is bundled under. Its hashes are [gpuArtisanPublishedLibraries].
typedef GpuArtisanLibrary = ({
  GpuArtisanZip zip,
  String entry,
  String fileName,
});

const _iosFramework = 'CLiteRTLM.xcframework/ios-arm64/CLiteRTLM.framework';
const _iosSimFramework =
    'CLiteRTLM.xcframework/ios-arm64-simulator/CLiteRTLM.framework';

/// The library of each target the hook bundles, keyed by the target's `Abi`
/// spelling ([gpuArtisanAbis]); the iOS simulator is `ios_sim_arm64`, the
/// hook's own name for it. The hashes are [gpuArtisanPublishedLibraries].
const Map<String, GpuArtisanLibrary> gpuArtisanLibraries = {
  'ios_arm64': (
    zip: gpuArtisanIosZip,
    entry: '$_iosFramework/CLiteRTLM',
    fileName: 'lib$gpuArtisanLibName.dylib',
  ),
  'ios_sim_arm64': (
    zip: gpuArtisanIosZip,
    entry: '$_iosSimFramework/CLiteRTLM',
    fileName: 'lib$gpuArtisanLibName.dylib',
  ),
  'android_arm64': (
    zip: gpuArtisanCApiZip,
    entry: 'lib/android_arm64/liblitert-lm.so',
    fileName: 'lib$gpuArtisanLibName.so',
  ),
  'linux_arm64': (
    zip: gpuArtisanCApiZip,
    entry: 'lib/linux_arm64/liblitert-lm.so',
    fileName: 'lib$gpuArtisanLibName.so',
  ),
  'linux_x64': (
    zip: gpuArtisanCApiZip,
    entry: 'lib/linux_x86_64/liblitert-lm.so',
    fileName: 'lib$gpuArtisanLibName.so',
  ),
  'macos_arm64': (
    zip: gpuArtisanCApiZip,
    entry: 'lib/macos_arm64/liblitert-lm.dylib',
    fileName: 'lib$gpuArtisanLibName.dylib',
  ),
  'windows_x64': (
    zip: gpuArtisanCApiZip,
    entry: 'lib/windows_x86_64/bin/litert-lm.dll',
    fileName: '$gpuArtisanLibName.dll',
  ),
};

/// The licence the zip carries at its root.
const gpuArtisanLicenseEntry = 'LICENSE';

/// The directory of the third-party notices in the zip (221 files at
/// v0.20.1, `oss_licenses_index.txt` among them).
const gpuArtisanNoticesPrefix = 'licenses/';

/// Directory name of one immutable cache entry for [abi].
String gpuArtisanCacheEntryName(String abi) =>
    '$gpuArtisanLiteRtLmVersion-'
    '${gpuArtisanLibraries[abi]!.zip.sha256.substring(0, 8)}'
    '-$abi-p$gpuArtisanCacheFormat';

/// The library of [abi] after unzipping: refused unless its SHA256 is the
/// pinned one, and, on Android, unless every PT_LOAD is 16 KB-aligned (it is
/// at v0.20.1), since Google Play rejects an app bundling a library that is
/// not.
Uint8List prepareGpuArtisanLibrary(String abi, Uint8List bytes) {
  final pin = gpuArtisanLibraries[abi];
  final published = gpuArtisanPublishedLibraries[abi];
  if (pin == null || published == null) {
    throw ArgumentError.value(abi, 'abi', 'has no GPU_ARTISAN library');
  }
  final actual = sha256.convert(bytes).toString();
  if (actual != published.sha256) {
    throw FormatException(
      '${pin.entry} in ${pin.zip.name} has sha256 $actual, expected '
      '${published.sha256}',
    );
  }
  if (abi == 'android_arm64' &&
      !hasLoadAlignment16K(bytes, name: pin.fileName, machine: emAarch64)) {
    throw FormatException(
      '${pin.entry} in ${pin.zip.name} is not 16 KB-aligned; Google Play '
      'would reject every app bundling it',
    );
  }
  if (pin.zip == gpuArtisanIosZip) {
    // The minos relabel, then the weak definitions kept private: Google's
    // iOS framework exports its own Abseil under Abseil's unversioned names,
    // which dyld would otherwise coalesce with another Abseil in the app
    // (macho_weak_privatize.dart). The result is pinned too.
    final prepared = privatizeWeakDefinitions(
      relabelMachOMinOs(bytes, gpuArtisanIosMinOs),
    ).bytes;
    final preparedSha = sha256.convert(prepared).toString();
    // The edit is deterministic: another result means the editor changed.
    if (preparedSha != published.bundledSha256) {
      throw FormatException(
        '${pin.entry} prepared for $abi has sha256 $preparedSha, expected '
        '${published.bundledSha256}',
      );
    }
    return prepared;
  }
  return bytes;
}

/// A copy of the Mach-O [bytes] whose `LC_BUILD_VERSION` minos is [minOs]
/// (what `vtool -set-build-version … -replace` does to that field). Its code
/// signature no longer matches: the app's build signs the framework again.
/// Throws [FormatException] for a file without exactly one such command.
Uint8List relabelMachOMinOs(Uint8List bytes, int minOs) {
  const lcBuildVersion = 0x32;
  final commands = [
    for (final c in machOLoadCommands(bytes))
      if (c.cmd == lcBuildVersion) c,
  ];
  if (commands.length != 1) {
    throw FormatException(
      'expected one LC_BUILD_VERSION, found ${commands.length}',
    );
  }
  final out = Uint8List.fromList(bytes);
  // build_version_command: cmd, cmdsize, platform, minos, sdk, ntools.
  ByteData.sublistView(
    out,
  ).setUint32(commands.single.offset + 12, minOs, Endian.little);
  return out;
}

/// The `LC_BUILD_VERSION` minos of the Mach-O [bytes].
int machOMinOs(Uint8List bytes) {
  final c = machOLoadCommands(bytes).firstWhere(
    (c) => c.cmd == 0x32,
    orElse: () => throw const FormatException('no LC_BUILD_VERSION'),
  );
  return ByteData.sublistView(bytes).getUint32(c.offset + 12, Endian.little);
}

/// Writes [abi]'s library from the verified [zip] into a new directory under
/// [cacheRoot] and promotes it to the entry for this version, returning that
/// entry. Google's LICENSE and the `licenses/` notices travel with it.
Directory promoteGpuArtisanCache(Directory cacheRoot, File zip, String abi) {
  final pin = gpuArtisanLibraries[abi]!;
  return writeQnnCacheEntry(
    cacheRoot,
    gpuArtisanCacheEntryName(abi),
    [pin.fileName],
    () {
      final entries = extractZipEntriesFromFile(zip, {pin.entry});
      return {pin.fileName: prepareGpuArtisanLibrary(abi, entries[pin.entry]!)};
    },
    () => pin.zip == gpuArtisanIosZip
        ? _iosNotices(zip, pin.entry)
        : extractZipEntriesFromFile(zip, {
            gpuArtisanLicenseEntry,
            for (final name in zipEntryNamesFromFile(zip))
              // Directory entries end with '/'; a name climbing out of the cache
              // entry is never written, though the pinned zip has none.
              if (name.startsWith(gpuArtisanNoticesPrefix) &&
                  !name.endsWith('/') &&
                  !name.split('/').contains('..'))
                name,
          }),
  );
}

/// The iOS framework's LICENSE and its third-party notices
/// (`third_party_licenses.bundle/oss_licenses.zip`), beside the library of
/// [libraryEntry].
Map<String, Uint8List> _iosNotices(File zip, String libraryEntry) {
  final dir = libraryEntry.substring(0, libraryEntry.lastIndexOf('/'));
  final license = '$dir/LICENSE';
  final notices = '$dir/third_party_licenses.bundle/oss_licenses.zip';
  final entries = extractZipEntriesFromFile(zip, {license, notices});
  return {
    gpuArtisanLicenseEntry: entries[license]!,
    'oss_licenses.zip': entries[notices]!,
  };
}

/// Whether [file] is the pinned [zip] ([gpuArtisanCApiZip] by default).
Future<bool> isPinnedGpuArtisanZip(
  File file, [
  GpuArtisanZip zip = gpuArtisanCApiZip,
]) async => (await sha256.bind(file.openRead()).first).toString() == zip.sha256;

/// The cache entry holding [abi]'s library under [entryRoot], written when
/// missing from the pinned zip: [localZip] (the app's copy, refused unless
/// it is the pinned one), else the copy an earlier target's build kept in
/// [zipRoot], else a download, kept there for the next target.
Future<Directory> ensureGpuArtisanCache({
  required String abi,
  required Directory entryRoot,
  required Directory zipRoot,
  File? localZip,
  Future<void> Function(Uri url, File dest, String sha256) download =
      downloadVerified,
}) async {
  final entry = Directory('${entryRoot.path}/${gpuArtisanCacheEntryName(abi)}');
  final pin = gpuArtisanLibraries[abi]!;
  final fileName = pin.fileName;
  final source = pin.zip;
  final url = gpuArtisanZipUrlOf(source);
  if (isCompleteQnnCache(entry, fileNames: [fileName])) {
    return _checkBundled(entry, abi);
  }

  // The app's local copy is for the zip this target's library is in: the
  // C API zip ([gpuArtisanZipUserDefine]) or the iOS one
  // ([gpuArtisanIosZipUserDefine]).
  final define = source == gpuArtisanIosZip
      ? gpuArtisanIosZipUserDefine
      : gpuArtisanZipUserDefine;
  if (localZip != null) {
    if (!localZip.existsSync()) {
      throw StateError(
        '[litertlm_dart] $define points at ${localZip.path}, which does not '
        'exist.',
      );
    }
    if (!await isPinnedGpuArtisanZip(localZip, source)) {
      throw StateError(
        '[litertlm_dart] ${localZip.path} is not LiteRT-LM '
        '$gpuArtisanLiteRtLmVersion\'s ${source.name} (expected sha256 '
        '${source.sha256}).',
      );
    }
    return _checkBundled(promoteGpuArtisanCache(entryRoot, localZip, abi), abi);
  }

  // Keyed by the zip's own sha256: another release's zip of the same name
  // is another file.
  final kept = File(
    '${zipRoot.path}/${source.sha256.substring(0, 16)}-${source.name}',
  );
  if (kept.existsSync()) {
    if (await isPinnedGpuArtisanZip(kept, source)) {
      return _checkBundled(promoteGpuArtisanCache(entryRoot, kept, abi), abi);
    }
    // A damaged copy of our own cache: fetched again below.
    kept.deleteSync();
  }
  zipRoot.createSync(recursive: true);
  final temp = zipRoot.createTempSync(qnnDownloadTempPrefix);
  try {
    final zip = File('${temp.path}/${source.name}');
    try {
      await download(url, zip, source.sha256);
    } on Object catch (e) {
      final mismatch = '$e'.contains('checksum mismatch');
      throw StateError(
        mismatch
            ? '[litertlm_dart] $gpuArtisanUserDefine: $url did not serve '
                  'LiteRT-LM $gpuArtisanLiteRtLmVersion\'s ${source.name} '
                  '(a mirror or proxy serving other bytes): $e'
            : '[litertlm_dart] $gpuArtisanUserDefine is set, but '
                  '${source.name} could not be fetched: $e\nWithout network '
                  'access, download $url yourself and set '
                  'hooks.user_defines.litertlm_dart.$define to its path.',
      );
    }
    // Kept for the next target's build; another build may have put the same
    // pinned file there meanwhile.
    try {
      zip.renameSync(kept.path);
    } on FileSystemException {
      if (!kept.existsSync()) rethrow;
    }
    return _checkBundled(promoteGpuArtisanCache(entryRoot, kept, abi), abi);
  } finally {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  }
}

/// [entry], once its library is the bytes the hook bundles for [abi]
/// ([gpuArtisanPublishedLibraries]); a cache entry that holds others (written
/// by another release of this file, or changed since) is refused with the
/// directory to delete.
Directory _checkBundled(Directory entry, String abi) {
  final file = File('${entry.path}/${gpuArtisanLibraries[abi]!.fileName}');
  final actual = sha256.convert(file.readAsBytesSync()).toString();
  final expected = gpuArtisanPublishedLibraries[abi]!.bundledSha256;
  if (actual != expected) {
    throw StateError(
      '[litertlm_dart] $gpuArtisanUserDefine: the cached ${file.path} has '
      'sha256 $actual, not the $expected this release bundles. Delete '
      '${entry.path} and build again.',
    );
  }
  return entry;
}

/// The names of every entry in the zip [file], in central-directory order
/// (stored, under 4 GB, under 65535 entries, as [gpuArtisanZipName] is).
List<String> zipEntryNamesFromFile(File file) {
  final raf = file.openSync();
  try {
    final length = raf.lengthSync();
    Uint8List readAt(int offset, int n) {
      if (offset < 0 || offset + n > length) {
        throw const FormatException('read past the end of the archive');
      }
      raf.setPositionSync(offset);
      final bytes = raf.readSync(n);
      if (bytes.length != n) {
        throw const FormatException('short read from the archive');
      }
      return bytes;
    }

    final tailLength = length < 22 + 0xFFFF ? length : 22 + 0xFFFF;
    final tail = readAt(length - tailLength, tailLength);
    final t = ByteData.sublistView(tail);
    var eocd = -1;
    for (var i = tail.length - 22; i >= 0; i--) {
      if (t.getUint32(i, Endian.little) == 0x06054b50) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) throw const FormatException('not a zip archive (no EOCD)');
    final count = t.getUint16(eocd + 10, Endian.little);
    final size = t.getUint32(eocd + 12, Endian.little);
    final offset = t.getUint32(eocd + 16, Endian.little);
    if (count == 0xFFFF || offset == 0xFFFFFFFF || size == 0xFFFFFFFF) {
      throw const FormatException('zip64 archives are not supported');
    }
    final cd = readAt(offset, size);
    final c = ByteData.sublistView(cd);
    final names = <String>[];
    var p = 0;
    for (var i = 0; i < count; i++) {
      if (p + 46 > cd.length || c.getUint32(p, Endian.little) != 0x02014b50) {
        throw FormatException('corrupt zip central directory entry $i');
      }
      final nameLength = c.getUint16(p + 28, Endian.little);
      names.add(
        utf8.decode(Uint8List.sublistView(cd, p + 46, p + 46 + nameLength)),
      );
      p +=
          46 +
          nameLength +
          c.getUint16(p + 30, Endian.little) +
          c.getUint16(p + 32, Endian.little);
    }
    return names;
  } finally {
    raf.closeSync();
  }
}
