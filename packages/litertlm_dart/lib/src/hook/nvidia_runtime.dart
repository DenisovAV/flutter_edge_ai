// Opt-in NVIDIA TensorRT-RTX stack for hook/build.dart (`nvidia_npu: true`),
// Linux x64 and Windows x64.
//
// NVIDIA's TensorRT for RTX runtime and its CUDA runtime are NVIDIA's code.
// The TensorRT-RTX SLA (§1.1) lets an application carry them "as incorporated
// into a software application" whose distributable portions "shall only be
// accessed by your application", "only for use in systems with NVIDIA GPU";
// the CUDA EULA's Attachment A lists the CUDA runtime as distributable with an
// application, and its §2.3 lets Linux object files be redistributed only
// "not modified in any way". So, like Qualcomm's QNN runtime, this package
// does not carry them in its own native release. An app that sets
// `nvidia_npu: true` gets them at build time from NVIDIA's own publication on
// PyPI (immutable, anonymous URLs; the source Google's
// `ai-edge-litert-sdk-nvidia` sdist depends on), and they reach users only
// inside that app. Only the library is taken out of each wheel, checked
// against the wheel's sha256 and then its own, and never modified; the
// wheel's licence file travels with it in the cache.
//
// LiteRT's NVIDIA dispatch and compiler plugin are not NVIDIA's code
// (Apache-2.0, LiteRT's `litert/vendors/nvidia`, built from the LiteRT pin
// in CI). They are about 170 MB per target and useless without NVIDIA's
// runtimes, so, as GPU_ARTISAN's library is, they are a separate asset of
// this package's native release, `litertlm-nvidia-<target>.tar.gz`
// ([nvidiaLiteRtArchives]), fetched only with the define; the base archives
// every build downloads do not carry them.
//
// Everything here works on bytes and files with no hook types, so it is
// unit-tested without running a build. The network fetch is injected. It
// reuses the zip reader and the cache writer of the QNN runtime
// (qnn_runtime.dart).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:litertlm_dart/src/hook/download.dart';
import 'package:litertlm_dart/src/hook/qnn_runtime.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';

/// The TensorRT for RTX release the LiteRT pin builds its NVIDIA dispatch
/// against (`third_party/nvidia_sdk/repositories.bzl` at LiteRT a5d835ce).
const nvidiaTensorRtRtxVersion = '1.7.1.116';

/// The CUDA runtime release of the same pin (CUDA 12.9: cudart 12.9.79).
const nvidiaCudaRuntimeVersion = '12.9.79';

/// One library the hook takes out of an NVIDIA wheel: the wheel's path under
/// the PyPI file host and its sha256 (PyPI's, checked on download
/// 2026-12-07), the member's path in the wheel, the extracted file's sha256,
/// and the wheel's licence file. The file's name in the build is not here:
/// it is [nvidiaRuntimeFileName]'s, the name the dispatch imports it by
/// ([nvidiaRuntimeFileOf]).
typedef NvidiaRuntimeFile = ({
  String wheel,
  String wheelPath,
  String wheelSha256,
  String member,
  String fileSha256,
  String licenseMember,
});

/// The PyPI file host the wheels come from unless the app names a mirror
/// ([nvidiaNpuPypiUrlUserDefine]).
const nvidiaDefaultPypiFilesBase = 'https://files.pythonhosted.org';

/// Where the TensorRT-RTX wheel's licence is written in a cache entry.
const nvidiaTensorRtLicenseFile = 'tensorrt_rtx/LICENSE.txt';

/// Where the CUDA runtime wheel's licence (the CUDA EULA) is written in a
/// cache entry. In a directory of its own: `LICENSE.txt` and `License.txt`
/// are one name on Windows and macOS.
const nvidiaCudaRuntimeLicenseFile = 'cuda_runtime/License.txt';

/// The pinned NVIDIA runtime of each target ABI (`Abi.current()` spelling),
/// by library ([nvidiaTensorRtLib], [nvidiaCudaRuntimeLib]). Measured on the
/// wheels downloaded 2026-12-07 (backend audit, trtrtx-report.md section
/// 1.3; the member and licence paths read from the wheels' central
/// directories).
const Map<String, Map<String, NvidiaRuntimeFile>> nvidiaRuntimePins = {
  'linux_x64': {
    nvidiaTensorRtLib: (
      wheel:
          'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-manylinux_2_28_x86_64.whl',
      wheelPath:
          'packages/1b/a3/6837578774740a487e1943066037ebffaf535cc04998004058648d1cbc72/'
          'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-manylinux_2_28_x86_64.whl',
      wheelSha256:
          '68c2615fef1556e7721235682f460f3d78ab89df320a3f34a416367b144817a8',
      member: 'tensorrt_rtx_libs/libtensorrt_rtx.so.1',
      fileSha256:
          'fa73b07d275bd89caee07110122c44702d7ab54a8c915c005e7732a66a6b776e',
      licenseMember:
          'tensorrt_rtx_cu12_libs-1.7.1.116.dist-info/licenses/LICENSE.txt',
    ),
    nvidiaCudaRuntimeLib: (
      wheel:
          'nvidia_cuda_runtime_cu12-12.9.79-py3-none-manylinux2014_x86_64.'
          'manylinux_2_17_x86_64.whl',
      wheelPath:
          'packages/bc/46/a92db19b8309581092a3add7e6fceb4c301a3fd233969856a8cbf042cd3c/'
          'nvidia_cuda_runtime_cu12-12.9.79-py3-none-manylinux2014_x86_64.'
          'manylinux_2_17_x86_64.whl',
      wheelSha256:
          '25bba2dfb01d48a9b59ca474a1ac43c6ebf7011f1b0b8cc44f54eb6ac48a96c3',
      member: 'nvidia/cuda_runtime/lib/libcudart.so.12',
      fileSha256:
          '256e6409e4f06f618e1fb53d4844a6b81cdded1013afa8ade40c22f99eb133b7',
      licenseMember:
          'nvidia_cuda_runtime_cu12-12.9.79.dist-info/licenses/License.txt',
    ),
  },
  'windows_x64': {
    nvidiaTensorRtLib: (
      wheel: 'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-win_amd64.whl',
      wheelPath:
          'packages/84/29/9b841a9a244444b39ea93e6f7575c4f90a0035b8eb486ff92a0eca653efc/'
          'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-win_amd64.whl',
      wheelSha256:
          '28defeb3aca647646308d00f9fe32e91da37920fb1b121f1c5adbd774cd52358',
      member: 'tensorrt_rtx_libs/tensorrt_rtx_1_7.dll',
      fileSha256:
          '76fa47b594074bc5626244be1f4b6157f7d93474adb2192c7d4b91bd30b6e135',
      // Not under licenses/ in this wheel.
      licenseMember: 'tensorrt_rtx_cu12_libs-1.7.1.116.dist-info/LICENSE.txt',
    ),
    nvidiaCudaRuntimeLib: (
      wheel: 'nvidia_cuda_runtime_cu12-12.9.79-py3-none-win_amd64.whl',
      wheelPath:
          'packages/59/df/e7c3a360be4f7b93cee39271b792669baeb3846c58a4df6dfcf187a7ffab/'
          'nvidia_cuda_runtime_cu12-12.9.79-py3-none-win_amd64.whl',
      wheelSha256:
          '8e018af8fa02363876860388bd10ccb89eb9ab8fb0aa749aaf58430a9f7c4891',
      member: 'nvidia/cuda_runtime/bin/cudart64_12.dll',
      fileSha256:
          '760c38928bbe5759f7b31ed6692599eb7ec83cedd5702e84c2b72028a89837e1',
      licenseMember:
          'nvidia_cuda_runtime_cu12-12.9.79.dist-info/licenses/License.txt',
    ),
  },
};

/// The operating system of [abi] (`linux_x64` → `linux`).
String nvidiaOsOf(String abi) => abi.split('_').first;

/// The name [lib] is bundled under for [abi]: [nvidiaRuntimeFileName]'s.
String nvidiaRuntimeFileOf(String abi, String lib) =>
    nvidiaRuntimeFileName(lib, nvidiaOsOf(abi));

/// Where [lib]'s wheel licence is written in a cache entry.
String nvidiaLicenseFileOf(String lib) => switch (lib) {
  nvidiaTensorRtLib => nvidiaTensorRtLicenseFile,
  nvidiaCudaRuntimeLib => nvidiaCudaRuntimeLicenseFile,
  _ => throw ArgumentError.value(lib, 'lib', 'is not an NVIDIA runtime'),
};

/// [pins] once they are a runtime of [abi]: exactly the TensorRT-RTX and
/// CUDA runtimes, each member named as the dispatch imports it. Throws
/// [ArgumentError] otherwise, so injected pins cannot name another file.
Map<String, NvidiaRuntimeFile> checkNvidiaRuntimePins(
  String abi,
  Map<String, NvidiaRuntimeFile> pins,
) {
  const libs = {nvidiaTensorRtLib, nvidiaCudaRuntimeLib};
  if (pins.length != libs.length || !libs.every(pins.containsKey)) {
    throw ArgumentError.value(
      pins.keys.toList(),
      'pins',
      'must be exactly $libs for $abi',
    );
  }
  for (final MapEntry(key: lib, value: pin) in pins.entries) {
    final name = nvidiaRuntimeFileOf(abi, lib);
    if (!pin.member.endsWith('/$name')) {
      throw ArgumentError.value(
        pin.member,
        'pins[$lib].member',
        'is not $name, the name $abi loads it by',
      );
    }
  }
  return pins;
}

/// URL of [file]'s wheel under the PyPI file host [filesBase] (a mirror of
/// files.pythonhosted.org keeps its `packages/…` paths), which may end with
/// a slash.
Uri nvidiaWheelUrl(NvidiaRuntimeFile file, String filesBase) {
  final base = filesBase.endsWith('/')
      ? filesBase.substring(0, filesBase.length - 1)
      : filesBase;
  return Uri.parse('$base/${file.wheelPath}');
}

/// Bumped whenever what this file writes into the cache changes for the same
/// wheels or archive, so an older cache is not reused.
const nvidiaCacheFormat = 1;

/// Directory name of one immutable runtime cache entry for [abi]: both
/// runtime versions, a hash of the wheels' sha256s ([pins], by default
/// [abi]'s) and the format.
String nvidiaCacheEntryName(
  String abi, [
  Map<String, NvidiaRuntimeFile>? pins,
]) {
  final files = (pins ?? nvidiaRuntimePins[abi] ?? const {}).values;
  final key = sha256
      .convert([for (final f in files) ...f.wheelSha256.codeUnits])
      .toString()
      .substring(0, 8);
  return '$nvidiaTensorRtRtxVersion-$nvidiaCudaRuntimeVersion-$abi-$key'
      '-p$nvidiaCacheFormat';
}

/// [bytes], [file]'s member taken out of its wheel, once its sha256 is the
/// pinned one. Never modified: the CUDA EULA (§2.3) lets Linux object files
/// be redistributed only unmodified.
Uint8List checkNvidiaRuntimeLibrary(NvidiaRuntimeFile file, Uint8List bytes) {
  final actual = sha256.convert(bytes).toString();
  if (actual != file.fileSha256) {
    throw FormatException(
      '${file.member} in ${file.wheel} has sha256 $actual, expected '
      '${file.fileSha256}',
    );
  }
  return bytes;
}

/// Whether [wheel] is [file]'s pinned wheel.
Future<bool> isPinnedNvidiaWheel(File wheel, NvidiaRuntimeFile file) async =>
    (await sha256.bind(wheel.openRead()).first).toString() == file.wheelSha256;

/// Writes the library of each of [pins] from its verified wheel ([wheels],
/// by library) into a new directory under [cacheRoot] and promotes it to
/// the entry for [abi], returning that entry. Each wheel's licence travels
/// with its library ([nvidiaLicenseFileOf]).
Directory promoteNvidiaCache(
  Directory cacheRoot,
  String abi,
  Map<String, NvidiaRuntimeFile> pins,
  Map<String, File> wheels,
) {
  checkNvidiaRuntimePins(abi, pins);
  Uint8List member(String lib, String name) =>
      extractZipEntriesFromFile(wheels[lib]!, {name})[name]!;
  return writeQnnCacheEntry(
    cacheRoot,
    nvidiaCacheEntryName(abi, pins),
    [for (final lib in pins.keys) nvidiaRuntimeFileOf(abi, lib)],
    () => {
      for (final MapEntry(key: lib, value: pin) in pins.entries)
        nvidiaRuntimeFileOf(abi, lib): checkNvidiaRuntimeLibrary(
          pin,
          member(lib, pin.member),
        ),
    },
    () => {
      for (final MapEntry(key: lib, value: pin) in pins.entries)
        nvidiaLicenseFileOf(lib): member(lib, pin.licenseMember),
    },
  );
}

/// The sha256 each file of a complete cache entry [entry] was recorded with
/// (its `.complete` marker), or an empty map when it cannot be read.
Map<String, String> _recordedSha256(Directory entry) {
  try {
    final marker = jsonDecode(
      File('${entry.path}/$qnnCacheMarker').readAsStringSync(),
    );
    return {
      for (final MapEntry(:key, :value) in (marker as Map).entries)
        if (value case {'sha256': final String sha}) '$key': sha,
    };
  } on Object {
    return const {};
  }
}

/// [entry], a complete cache entry, once each of [expected] (file name →
/// sha256) was recorded with its pinned sha256 (the marker's hashes are
/// checked against the files by `isCompleteQnnCache`) and each of
/// [requiredFiles] is there; refused otherwise with the directory to delete:
/// an entry written by another release of this file, or changed since.
Directory checkNvidiaCacheEntry(
  Directory entry,
  Map<String, String> expected, {
  List<String> requiredFiles = const [],
}) {
  final recorded = _recordedSha256(entry);
  final wrong = [
    for (final MapEntry(key: name, value: sha) in expected.entries)
      if (recorded[name] != sha) name,
    for (final name in requiredFiles)
      if (!File('${entry.path}/$name').existsSync()) name,
  ];
  if (wrong.isNotEmpty) {
    throw StateError(
      '[litertlm_dart] $nvidiaNpuUserDefine: the cache entry ${entry.path} '
      'does not hold the pinned ${wrong.join(', ')}. Delete ${entry.path} '
      'and build again.',
    );
  }
  return entry;
}

/// Deletes [dir] after a fetch; a failure is said, never thrown, so it
/// cannot replace the error the fetch itself ended with.
void _deleteTemp(Directory dir) {
  try {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  } on FileSystemException catch (e) {
    stderr.writeln(
      '[litertlm_dart] $nvidiaNpuUserDefine: could not delete ${dir.path} '
      '($e); delete it yourself.',
    );
  }
}

/// The cache entry holding [abi]'s NVIDIA runtime under [entryRoot], written
/// when missing from the pinned wheels ([pins], by default [abi]'s): from
/// [localWheels] (a directory holding them under their PyPI names,
/// [nvidiaNpuWheelsUserDefine]; each refused unless it is the pinned one),
/// else downloaded from [filesBase] (files.pythonhosted.org or the app's
/// mirror) into a temporary directory deleted afterwards: only the libraries
/// and the licences are kept.
Future<Directory> ensureNvidiaRuntimeCache({
  required String abi,
  required Directory entryRoot,
  Directory? localWheels,
  String filesBase = nvidiaDefaultPypiFilesBase,
  Future<void> Function(Uri url, File dest, String sha256) download =
      downloadVerified,
  Map<String, NvidiaRuntimeFile>? pins,
}) async {
  final pinned = pins ?? nvidiaRuntimePins[abi];
  if (pinned == null) {
    throw ArgumentError.value(abi, 'abi', 'has no NVIDIA TensorRT-RTX runtime');
  }
  checkNvidiaRuntimePins(abi, pinned);
  final entry = Directory(
    '${entryRoot.path}/${nvidiaCacheEntryName(abi, pinned)}',
  );
  Directory checked(Directory entry) => checkNvidiaCacheEntry(
    entry,
    {
      for (final MapEntry(key: lib, value: pin) in pinned.entries)
        nvidiaRuntimeFileOf(abi, lib): pin.fileSha256,
    },
    requiredFiles: [for (final lib in pinned.keys) nvidiaLicenseFileOf(lib)],
  );
  if (isCompleteQnnCache(
    entry,
    fileNames: [for (final lib in pinned.keys) nvidiaRuntimeFileOf(abi, lib)],
  )) {
    return checked(entry);
  }

  if (localWheels != null) {
    final wheels = <String, File>{};
    for (final MapEntry(key: lib, value: f) in pinned.entries) {
      final wheel = File('${localWheels.path}/${f.wheel}');
      if (!wheel.existsSync()) {
        throw StateError(
          '[litertlm_dart] $nvidiaNpuWheelsUserDefine points at '
          '${localWheels.path}, which does not hold ${f.wheel}.',
        );
      }
      if (!await isPinnedNvidiaWheel(wheel, f)) {
        throw StateError(
          "[litertlm_dart] ${wheel.path} is not NVIDIA's ${f.wheel} "
          '(expected sha256 ${f.wheelSha256}).',
        );
      }
      wheels[lib] = wheel;
    }
    return checked(promoteNvidiaCache(entryRoot, abi, pinned, wheels));
  }

  entryRoot.createSync(recursive: true);
  // A fresh directory per download, not a pid-named file: two CI containers
  // sharing a mounted cache can have the same pid.
  final temp = entryRoot.createTempSync(qnnDownloadTempPrefix);
  try {
    final wheels = <String, File>{};
    for (final MapEntry(key: lib, value: f) in pinned.entries) {
      final url = nvidiaWheelUrl(f, filesBase);
      final wheel = File('${temp.path}/${f.wheel}');
      try {
        await download(url, wheel, f.wheelSha256);
      } on Object catch (e) {
        final shown = redactUserInfo(url);
        final error = redactUserInfoIn('$e', url);
        throw StateError(
          error.contains('checksum mismatch')
              ? '[litertlm_dart] $nvidiaNpuUserDefine: $shown did not serve '
                    "NVIDIA's ${f.wheel} (a mirror or proxy serving other "
                    'bytes): $error'
              : '[litertlm_dart] $nvidiaNpuUserDefine is set, but '
                    '${f.wheel} could not be fetched: $error\nWithout network '
                    'access, download ${pinned.values.map((p) => redactUserInfo(nvidiaWheelUrl(p, filesBase))).join(' and ')} '
                    'yourself into one directory and set '
                    'hooks.user_defines.litertlm_dart.'
                    '$nvidiaNpuWheelsUserDefine to its path.',
        );
      }
      wheels[lib] = wheel;
    }
    return checked(promoteNvidiaCache(entryRoot, abi, pinned, wheels));
  } finally {
    // Only the prepared libraries are kept, not the 3-89 MB wheels.
    _deleteTemp(temp);
  }
}

// ---------------------------------------------------------------------------
// LiteRT's NVIDIA dispatch and compiler plugin: a separate release asset
// ---------------------------------------------------------------------------

/// One `litertlm-nvidia-<target>.tar.gz` of the native release: its name,
/// its sha256 and the sha256 of each file in it (the archive holds exactly
/// these, under the names the hook bundles them by).
typedef NvidiaLiteRtArchive = ({
  String name,
  String sha256,
  Map<String, String> files,
});

/// The LiteRT NVIDIA archive of each target ABI on the native release
/// (`liteRtLmNativeReleaseTag`; first on native-v0.21.0-dev.20261205-a): the
/// dispatch and compiler plugin of CI run 47759249449 (LiteRT a5d835ce in
/// the LiteRT-LM 20a7fbbf tree; 9fb36391 kept that LiteRT pin, so the same
/// files were attached to native-v0.21.0-dev.20261211).
/// TODO(native-v0.21.0-dev.20261214): d5077e4e moves LiteRT to 5d111371, so
/// both archives are rebuilt from it and these checksums replaced. Renamed to
/// [nvidiaDispatchLib] and
/// [nvidiaCompilerPluginLib]; on Linux with their Bazel RPATH removed
/// (`patchelf --remove-rpath`: the runtime loads their dependencies by full
/// path first, and a build-tree RPATH would search directories of the build
/// machine).
const Map<String, NvidiaLiteRtArchive> nvidiaLiteRtArchives = {
  'linux_x64': (
    name: 'litertlm-nvidia-linux_x86_64.tar.gz',
    sha256: '16df35ac5a746bbd926b257bc70607ee825c6215652c402c1bdad9c6dc2bf549',
    files: {
      'libLiteRtNvidiaDispatch.so':
          'e4f0d3955fc9498c2abf783b329e6e25fff7cb31fda426e25722e4233ef55ace',
      'libLiteRtNvidiaCompiler.so':
          '1477768d9f79fa869634c81649559484293c3c49a69f2e0aab01633f2bf3bb13',
    },
  ),
  'windows_x64': (
    name: 'litertlm-nvidia-windows_x86_64.tar.gz',
    sha256: '93a4803e4b569133db197022720ad8d556c68fb6170f5dab93fe4a0ff5b98430',
    files: {
      'LiteRtNvidiaDispatch.dll':
          'f64e39b3796da1f265ce429cb4dd297d719b012346eb0359f1d5c943a1f67c39',
      'LiteRtNvidiaCompiler.dll':
          'c9c52dfb06eaa9f28881735924d459b14c0f87839b1001a1fe99480124dcf7bd',
    },
  ),
};

/// Directory name of the cache entry holding [archive] of [releaseTag] for
/// [abi].
String nvidiaLiteRtCacheEntryName(
  String releaseTag,
  String abi,
  NvidiaLiteRtArchive archive,
) => '$releaseTag-$abi-${archive.sha256.substring(0, 8)}-p$nvidiaCacheFormat';

/// The files of the verified [archive] file [tarGz], extracted with `tar`
/// into a temporary directory under [scratch]: exactly [pin]'s files, each
/// with its pinned sha256, or a [FormatException] naming what differs.
Map<String, Uint8List> extractNvidiaLiteRtArchive(
  File tarGz,
  NvidiaLiteRtArchive pin,
  Directory scratch,
) {
  scratch.createSync(recursive: true);
  final dir = scratch.createTempSync(qnnPrepareTempPrefix);
  try {
    final result = Process.runSync('tar', ['-xzf', tarGz.path, '-C', dir.path]);
    if (result.exitCode != 0) {
      throw FormatException(
        '${pin.name} did not extract (tar exited ${result.exitCode}): '
        '${result.stderr}',
      );
    }
    final found = {
      for (final f in dir.listSync(recursive: true).whereType<File>())
        f.path.substring(dir.path.length + 1).replaceAll(r'\', '/'): f,
    };
    final extra = found.keys.toSet().difference(pin.files.keys.toSet());
    final missing = pin.files.keys.toSet().difference(found.keys.toSet());
    if (extra.isNotEmpty || missing.isNotEmpty) {
      throw FormatException(
        '${pin.name} holds ${found.keys.join(', ')}, expected exactly '
        '${pin.files.keys.join(', ')}',
      );
    }
    return {
      for (final MapEntry(key: name, value: sha) in pin.files.entries)
        name: () {
          final bytes = found[name]!.readAsBytesSync();
          final actual = sha256.convert(bytes).toString();
          if (actual != sha) {
            throw FormatException(
              '$name in ${pin.name} has sha256 $actual, expected $sha',
            );
          }
          return bytes;
        }(),
    };
  } finally {
    _deleteTemp(dir);
  }
}

/// Whether [file] is [archive].
Future<bool> isPinnedNvidiaLiteRtArchive(
  File file,
  NvidiaLiteRtArchive archive,
) async =>
    (await sha256.bind(file.openRead()).first).toString() == archive.sha256;

/// The cache entry holding LiteRT's NVIDIA dispatch and compiler plugin for
/// [abi] under [entryRoot], written when missing from the pinned archive
/// ([archive], by default [abi]'s [nvidiaLiteRtArchives]): from
/// [localArchives] (a directory holding it under its release name,
/// [nvidiaNpuArchivesUserDefine]; refused unless it is the pinned one), else
/// downloaded from [releaseBase] (this package's native release) into a
/// temporary directory deleted afterwards.
Future<Directory> ensureNvidiaLiteRtCache({
  required String abi,
  required Directory entryRoot,
  required String releaseBase,
  required String releaseTag,
  Directory? localArchives,
  Future<void> Function(Uri url, File dest, String sha256) download =
      downloadVerified,
  NvidiaLiteRtArchive? archive,
}) async {
  final pin = archive ?? nvidiaLiteRtArchives[abi];
  if (pin == null) {
    throw ArgumentError.value(abi, 'abi', 'has no NVIDIA LiteRT archive');
  }
  final names = pin.files.keys.toList();
  final entry = Directory(
    '${entryRoot.path}/${nvidiaLiteRtCacheEntryName(releaseTag, abi, pin)}',
  );
  if (isCompleteQnnCache(entry, fileNames: names)) {
    return checkNvidiaCacheEntry(entry, pin.files);
  }
  Directory promote(File tarGz) => checkNvidiaCacheEntry(
    writeQnnCacheEntry(
      entryRoot,
      nvidiaLiteRtCacheEntryName(releaseTag, abi, pin),
      names,
      () => extractNvidiaLiteRtArchive(tarGz, pin, entryRoot),
      () => const {},
    ),
    pin.files,
  );

  if (localArchives != null) {
    final local = File('${localArchives.path}/${pin.name}');
    if (!local.existsSync()) {
      throw StateError(
        '[litertlm_dart] $nvidiaNpuArchivesUserDefine points at '
        '${localArchives.path}, which does not hold ${pin.name}.',
      );
    }
    if (!await isPinnedNvidiaLiteRtArchive(local, pin)) {
      throw StateError(
        '[litertlm_dart] ${local.path} is not $releaseTag\'s ${pin.name} '
        '(expected sha256 ${pin.sha256}).',
      );
    }
    return promote(local);
  }

  entryRoot.createSync(recursive: true);
  final temp = entryRoot.createTempSync(qnnDownloadTempPrefix);
  try {
    final base = releaseBase.endsWith('/')
        ? releaseBase.substring(0, releaseBase.length - 1)
        : releaseBase;
    final url = Uri.parse('$base/${pin.name}');
    final tarGz = File('${temp.path}/${pin.name}');
    try {
      await download(url, tarGz, pin.sha256);
    } on Object catch (e) {
      throw StateError(
        '$e'.contains('checksum mismatch')
            ? '[litertlm_dart] $nvidiaNpuUserDefine: $url did not serve '
                  "$releaseTag's ${pin.name}: $e"
            : '[litertlm_dart] $nvidiaNpuUserDefine is set, but ${pin.name} '
                  'could not be fetched: $e\nWithout network access, '
                  'download $url yourself into a directory and set '
                  'hooks.user_defines.litertlm_dart.'
                  '$nvidiaNpuArchivesUserDefine to its path.',
      );
    }
    return promote(tarGz);
  } finally {
    _deleteTemp(temp);
  }
}

// ---------------------------------------------------------------------------
// What the hook registers, and the defines it reads
// ---------------------------------------------------------------------------

/// The four files of the NVIDIA stack for [abi], by CodeAsset name
/// ([npuStackLibs]): LiteRT's two from [liteRtDir], NVIDIA's two from
/// [runtimeDir], each under the name the runtime loads it by. Throws
/// [StateError] when one is missing, so the build never registers part of
/// the stack.
Map<String, Uri> nvidiaStackFiles({
  required String abi,
  required Directory liteRtDir,
  required Directory runtimeDir,
}) {
  final os = nvidiaOsOf(abi);
  final files = {
    for (final lib in npuStackLibs(NpuStack.nvidiaTensorRtRtx, os))
      lib:
          (lib == nvidiaDispatchLib || lib == nvidiaCompilerPluginLib
                  ? liteRtDir
                  : runtimeDir)
              .uri
              .resolve(nvidiaRuntimeFileName(lib, os)),
  };
  final missing = [
    for (final file in files.values)
      if (!File.fromUri(file).existsSync()) file.toFilePath(),
  ];
  if (missing.isNotEmpty) {
    throw StateError(
      '[litertlm_dart] $nvidiaNpuUserDefine: ${missing.join(', ')} '
      'missing from the cache; delete the directory and build again.',
    );
  }
  return files;
}

/// Where the hook takes the NVIDIA files from, read from the defines:
/// [localWheels] ([nvidiaNpuWheelsUserDefine]), [localArchives]
/// ([nvidiaNpuArchivesUserDefine]), [filesBase] ([nvidiaNpuPypiUrlUserDefine]
/// or PyPI's), the directories to record as build dependencies (directory
/// URIs, ending with `/`), and a [notice] to print, or null.
typedef NvidiaSources = ({
  Directory? localWheels,
  Directory? localArchives,
  String filesBase,
  List<Uri> dependencies,
  String? notice,
});

/// [NvidiaSources] from the raw define values ([wheels], [archives],
/// [mirror]) and the paths the hook resolved for the two directories
/// ([wheelsPath], [archivesPath]). A value of the wrong type, or a mirror
/// that is not an http(s) URL with a host, is a [FormatException] naming
/// its define.
NvidiaSources nvidiaSources({
  Object? wheels,
  Uri? wheelsPath,
  Object? archives,
  Uri? archivesPath,
  Object? mirror,
}) {
  String define(String key) => 'hooks.user_defines.litertlm_dart.$key';
  if (wheels != null && wheels is! String) {
    throw FormatException(
      '${define(nvidiaNpuWheelsUserDefine)} must be a path string',
    );
  }
  if (archives != null && archives is! String) {
    throw FormatException(
      '${define(nvidiaNpuArchivesUserDefine)} must be a path string',
    );
  }
  var filesBase = nvidiaDefaultPypiFilesBase;
  if (mirror != null) {
    final uri = mirror is String ? Uri.tryParse(mirror) : null;
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty) {
      throw FormatException(
        '${define(nvidiaNpuPypiUrlUserDefine)} must be an http(s) URL of a '
        'mirror of files.pythonhosted.org, got ${mirror.runtimeType} '
        '"$mirror"',
      );
    }
    filesBase = mirror as String;
  }
  final localWheels = wheels == null || wheelsPath == null
      ? null
      : Directory.fromUri(wheelsPath);
  final localArchives = archives == null || archivesPath == null
      ? null
      : Directory.fromUri(archivesPath);
  return (
    localWheels: localWheels,
    localArchives: localArchives,
    filesBase: filesBase,
    dependencies: [
      for (final dir in [localWheels, localArchives])
        if (dir != null) Directory(dir.path).uri,
    ],
    notice: localWheels != null && mirror != null
        ? '[litertlm_dart] ${define(nvidiaNpuPypiUrlUserDefine)} is not used: '
              '${define(nvidiaNpuWheelsUserDefine)} is set, and the wheels '
              'are taken from ${localWheels.path}.'
        : null,
  );
}

/// The define [nvidiaNpuUserDefine] replaced: the 0.21.0-dev.20261205
/// pre-release documented it and refused it at build time.
const nvidiaRenamedUserDefine = 'nvidia_tensorrt_rtx';

/// Why the build stops when [value], the value of
/// `hooks.user_defines.litertlm_dart.`[nvidiaRenamedUserDefine], is set;
/// null when it is not. Read without it, an app that set it would build
/// without the stack and without a word. Set to false it asked for nothing:
/// it is to be removed, not moved.
String? nvidiaRenamedUserDefineRefusal(Object? value) {
  if (value == null) return null;
  const old = 'hooks.user_defines.litertlm_dart.$nvidiaRenamedUserDefine';
  if (value == false || value == 'false') {
    return '[litertlm_dart] $old is no longer read (litertlm_dart '
        '0.21.0-dev.20261205 refused it). It is false, so it asks for '
        'nothing: remove it from pubspec.yaml.';
  }
  return '[litertlm_dart] $old is no longer read (litertlm_dart '
      '0.21.0-dev.20261205 refused it). Move it to '
      'hooks.user_defines.litertlm_dart.$nvidiaNpuUserDefine '
      '(litertlm_dart: $nvidiaNpuUserDefine: true) in the same pubspec.yaml.';
}
