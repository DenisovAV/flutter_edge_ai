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
// in Google's Windows wheel). iOS is a separate `CLiteRTLM.xcframework`, not
// bundled by this release.
//
// Everything here works on bytes and files with no hook types, so it can be
// unit-tested without running a build. It reuses the zip reader and the
// cache writer of the QNN runtime (qnn_runtime.dart).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:litertlm_dart/src/hook/download.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart';
import 'package:litertlm_dart/src/runtime/gpu_artisan.dart';

/// SHA256 of [gpuArtisanZipName] as published on the LiteRT-LM
/// v[gpuArtisanLiteRtLmVersion] release (GitHub reports the same digest).
const gpuArtisanZipSha256 =
    '0868ebc7862bd75dba0199458b03f6cf8daeffb64024ecaef29c763ab1a5157d';

/// Where [gpuArtisanZipName] is published.
final gpuArtisanZipUrl = Uri.parse(
  'https://github.com/google-ai-edge/LiteRT-LM/releases/download/'
  'v$gpuArtisanLiteRtLmVersion/$gpuArtisanZipName',
);

/// Bumped whenever what this file writes into the cache changes for the same
/// zip, so an older cache is not reused.
const gpuArtisanCacheFormat = 1;

/// One target's library in the zip: its entry, its SHA256 after unzipping,
/// and the file name it is bundled under.
typedef GpuArtisanLibrary = ({String entry, String sha256, String fileName});

/// The library of each target the hook bundles ([gpuArtisanAbis]), keyed by
/// the target's `Abi` spelling. The hashes were read from the unzipped
/// v0.20.1 zip on 2026-12-04.
const Map<String, GpuArtisanLibrary> gpuArtisanLibraries = {
  'android_arm64': (
    entry: 'lib/android_arm64/liblitert-lm.so',
    sha256: '82d1dca88a2564247e9808b6e564223b2a2b2985482660ef1b036d62fb7e8b81',
    fileName: 'lib$gpuArtisanLibName.so',
  ),
  'linux_arm64': (
    entry: 'lib/linux_arm64/liblitert-lm.so',
    sha256: '57f2c9b38f081a033fc89c6f957c6f87bbc20d7939e39680667e295d6bb68b94',
    fileName: 'lib$gpuArtisanLibName.so',
  ),
  'linux_x64': (
    entry: 'lib/linux_x86_64/liblitert-lm.so',
    sha256: '1eaa28dce3cb2c7df6d6c779382a7bd82c6ab7d10a7290b1ee674479bdc65268',
    fileName: 'lib$gpuArtisanLibName.so',
  ),
  'macos_arm64': (
    entry: 'lib/macos_arm64/liblitert-lm.dylib',
    sha256: '46607735b1f0f4955515cb2b73a2dec3e8476e7fa2d9418fa588292209d7ae81',
    fileName: 'lib$gpuArtisanLibName.dylib',
  ),
  'windows_x64': (
    entry: 'lib/windows_x86_64/bin/litert-lm.dll',
    sha256: '1b4ae1fd12da5389e5781090d21e808764987f6ac773b6daf4d4997ba2efced1',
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
    '$gpuArtisanLiteRtLmVersion-${gpuArtisanZipSha256.substring(0, 8)}'
    '-$abi-p$gpuArtisanCacheFormat';

/// The library of [abi] after unzipping: refused unless its SHA256 is the
/// pinned one, and, on Android, unless every PT_LOAD is 16 KB-aligned (it is
/// at v0.20.1), since Google Play rejects an app bundling a library that is
/// not.
Uint8List prepareGpuArtisanLibrary(String abi, Uint8List bytes) {
  final pin = gpuArtisanLibraries[abi];
  if (pin == null) {
    throw ArgumentError.value(abi, 'abi', 'has no GPU_ARTISAN library');
  }
  final actual = sha256.convert(bytes).toString();
  if (actual != pin.sha256) {
    throw FormatException(
      '${pin.entry} in $gpuArtisanZipName has sha256 $actual, expected '
      '${pin.sha256}',
    );
  }
  if (abi == 'android_arm64' &&
      !hasLoadAlignment16K(bytes, name: pin.fileName, machine: emAarch64)) {
    throw FormatException(
      '${pin.entry} in $gpuArtisanZipName is not 16 KB-aligned; Google Play '
      'would reject every app bundling it',
    );
  }
  return bytes;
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
    () => extractZipEntriesFromFile(zip, {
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

/// Whether [zip] is the pinned [gpuArtisanZipName].
Future<bool> isPinnedGpuArtisanZip(File zip) async =>
    (await sha256.bind(zip.openRead()).first).toString() == gpuArtisanZipSha256;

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
  final fileName = gpuArtisanLibraries[abi]!.fileName;
  if (isCompleteQnnCache(entry, fileNames: [fileName])) return entry;

  if (localZip != null) {
    if (!localZip.existsSync()) {
      throw StateError(
        '[litertlm_dart] $gpuArtisanZipUserDefine points at '
        '${localZip.path}, which does not exist.',
      );
    }
    if (!await isPinnedGpuArtisanZip(localZip)) {
      throw StateError(
        '[litertlm_dart] ${localZip.path} is not LiteRT-LM '
        '$gpuArtisanLiteRtLmVersion\'s $gpuArtisanZipName (expected sha256 '
        '$gpuArtisanZipSha256).',
      );
    }
    return promoteGpuArtisanCache(entryRoot, localZip, abi);
  }

  final kept = File('${zipRoot.path}/$gpuArtisanZipName');
  if (kept.existsSync() && await isPinnedGpuArtisanZip(kept)) {
    return promoteGpuArtisanCache(entryRoot, kept, abi);
  }
  zipRoot.createSync(recursive: true);
  final temp = zipRoot.createTempSync(qnnDownloadTempPrefix);
  try {
    final zip = File('${temp.path}/$gpuArtisanZipName');
    try {
      await download(gpuArtisanZipUrl, zip, gpuArtisanZipSha256);
    } on Object catch (e) {
      throw StateError(
        '[litertlm_dart] $gpuArtisanUserDefine is set, but $gpuArtisanZipName '
        'could not be fetched: $e\nWithout network access, download '
        '$gpuArtisanZipUrl yourself and set '
        'hooks.user_defines.litertlm_dart.$gpuArtisanZipUserDefine to its '
        'path.',
      );
    }
    // Kept for the next target's build; another build may have put the same
    // pinned file there meanwhile.
    try {
      zip.renameSync(kept.path);
    } on FileSystemException {
      if (!kept.existsSync()) rethrow;
    }
    return promoteGpuArtisanCache(entryRoot, kept, abi);
  } finally {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  }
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
