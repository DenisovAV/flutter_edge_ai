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
// (Apache-2.0, LiteRT's `litert/vendors/nvidia`): they are built from the
// LiteRT pin in CI and ship in this package's Linux x64 and Windows x64
// archives (`npuDispatchInNativeTarball`), bundled only with the define.
//
// Everything here works on bytes and files with no hook types, so it is
// unit-tested without running a build. The network fetch is injected. It
// reuses the zip reader and the cache writer of the QNN runtime
// (qnn_runtime.dart).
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
/// 2026-12-07), the member's path in the wheel, the extracted file's sha256
/// and name in the build, and the wheel's licence file and where it is
/// written in the cache entry.
typedef NvidiaRuntimeFile = ({
  String abi,
  String lib,
  String wheel,
  String wheelPath,
  String wheelSha256,
  String member,
  String fileName,
  String fileSha256,
  String licenseMember,
  String licenseFile,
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

/// The pinned NVIDIA runtime files, per target ABI (`Abi.current()`
/// spelling). Measured on the wheels downloaded 2026-12-07 (backend audit,
/// trtrtx-report.md section 1.3; the member and licence paths read from the
/// wheels' central directories).
const List<NvidiaRuntimeFile> nvidiaRuntimeFiles = [
  (
    abi: 'linux_x64',
    lib: nvidiaTensorRtLib,
    wheel:
        'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-manylinux_2_28_x86_64.whl',
    wheelPath:
        'packages/1b/a3/6837578774740a487e1943066037ebffaf535cc04998004058648d1cbc72/'
        'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-manylinux_2_28_x86_64.whl',
    wheelSha256:
        '68c2615fef1556e7721235682f460f3d78ab89df320a3f34a416367b144817a8',
    member: 'tensorrt_rtx_libs/libtensorrt_rtx.so.1',
    fileName: 'libtensorrt_rtx.so.1',
    fileSha256:
        'fa73b07d275bd89caee07110122c44702d7ab54a8c915c005e7732a66a6b776e',
    licenseMember:
        'tensorrt_rtx_cu12_libs-1.7.1.116.dist-info/licenses/LICENSE.txt',
    licenseFile: nvidiaTensorRtLicenseFile,
  ),
  (
    abi: 'linux_x64',
    lib: nvidiaCudaRuntimeLib,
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
    fileName: 'libcudart.so.12',
    fileSha256:
        '256e6409e4f06f618e1fb53d4844a6b81cdded1013afa8ade40c22f99eb133b7',
    licenseMember:
        'nvidia_cuda_runtime_cu12-12.9.79.dist-info/licenses/License.txt',
    licenseFile: nvidiaCudaRuntimeLicenseFile,
  ),
  (
    abi: 'windows_x64',
    lib: nvidiaTensorRtLib,
    wheel: 'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-win_amd64.whl',
    wheelPath:
        'packages/84/29/9b841a9a244444b39ea93e6f7575c4f90a0035b8eb486ff92a0eca653efc/'
        'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-win_amd64.whl',
    wheelSha256:
        '28defeb3aca647646308d00f9fe32e91da37920fb1b121f1c5adbd774cd52358',
    member: 'tensorrt_rtx_libs/tensorrt_rtx_1_7.dll',
    fileName: 'tensorrt_rtx_1_7.dll',
    fileSha256:
        '76fa47b594074bc5626244be1f4b6157f7d93474adb2192c7d4b91bd30b6e135',
    // Not under licenses/ in this wheel.
    licenseMember: 'tensorrt_rtx_cu12_libs-1.7.1.116.dist-info/LICENSE.txt',
    licenseFile: nvidiaTensorRtLicenseFile,
  ),
  (
    abi: 'windows_x64',
    lib: nvidiaCudaRuntimeLib,
    wheel: 'nvidia_cuda_runtime_cu12-12.9.79-py3-none-win_amd64.whl',
    wheelPath:
        'packages/59/df/e7c3a360be4f7b93cee39271b792669baeb3846c58a4df6dfcf187a7ffab/'
        'nvidia_cuda_runtime_cu12-12.9.79-py3-none-win_amd64.whl',
    wheelSha256:
        '8e018af8fa02363876860388bd10ccb89eb9ab8fb0aa749aaf58430a9f7c4891',
    member: 'nvidia/cuda_runtime/bin/cudart64_12.dll',
    fileName: 'cudart64_12.dll',
    fileSha256:
        '760c38928bbe5759f7b31ed6692599eb7ec83cedd5702e84c2b72028a89837e1',
    licenseMember:
        'nvidia_cuda_runtime_cu12-12.9.79.dist-info/licenses/License.txt',
    licenseFile: nvidiaCudaRuntimeLicenseFile,
  ),
];

/// The pinned files of [abi]; empty for an ABI the stack is not for.
List<NvidiaRuntimeFile> nvidiaRuntimeFilesFor(String abi) => [
  for (final f in nvidiaRuntimeFiles)
    if (f.abi == abi) f,
];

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
/// wheels, so an older cache is not reused.
const nvidiaCacheFormat = 1;

/// Directory name of one immutable cache entry for [abi]: both runtime
/// versions, a hash of the wheels' sha256s ([files], by default [abi]'s
/// pins) and the format.
String nvidiaCacheEntryName(String abi, [List<NvidiaRuntimeFile>? files]) {
  final pins = files ?? nvidiaRuntimeFilesFor(abi);
  final key = sha256
      .convert([for (final f in pins) ...f.wheelSha256.codeUnits])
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

/// Writes the library of each of [files] from its verified wheel ([wheels],
/// same order) into a new directory under [cacheRoot] and promotes it to the
/// entry for [abi], returning that entry. Each wheel's licence travels with
/// its library ([NvidiaRuntimeFile.licenseFile]).
Directory promoteNvidiaCache(
  Directory cacheRoot,
  String abi,
  List<NvidiaRuntimeFile> files,
  List<File> wheels,
) {
  if (files.length != wheels.length) {
    throw ArgumentError('${files.length} files, ${wheels.length} wheels');
  }
  Uint8List member(int i, String name) =>
      extractZipEntriesFromFile(wheels[i], {name})[name]!;
  return writeQnnCacheEntry(
    cacheRoot,
    nvidiaCacheEntryName(abi, files),
    [for (final f in files) f.fileName],
    () => {
      for (var i = 0; i < files.length; i++)
        files[i].fileName: checkNvidiaRuntimeLibrary(
          files[i],
          member(i, files[i].member),
        ),
    },
    () => {
      for (var i = 0; i < files.length; i++)
        files[i].licenseFile: member(i, files[i].licenseMember),
    },
  );
}

/// The cache entry holding [abi]'s NVIDIA runtime under [entryRoot], written
/// when missing from the pinned wheels ([files], by default [abi]'s pins):
/// from [localWheels] (a directory holding them under their PyPI names,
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
  List<NvidiaRuntimeFile>? files,
}) async {
  final pins = files ?? nvidiaRuntimeFilesFor(abi);
  if (pins.isEmpty) {
    throw ArgumentError.value(abi, 'abi', 'has no NVIDIA TensorRT-RTX runtime');
  }
  final entry = Directory(
    '${entryRoot.path}/${nvidiaCacheEntryName(abi, pins)}',
  );
  if (isCompleteQnnCache(
    entry,
    fileNames: [for (final f in pins) f.fileName],
  )) {
    return entry;
  }

  if (localWheels != null) {
    final wheels = <File>[];
    for (final f in pins) {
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
      wheels.add(wheel);
    }
    return promoteNvidiaCache(entryRoot, abi, pins, wheels);
  }

  entryRoot.createSync(recursive: true);
  // A fresh directory per download, not a pid-named file: two CI containers
  // sharing a mounted cache can have the same pid.
  final temp = entryRoot.createTempSync(qnnDownloadTempPrefix);
  try {
    final wheels = <File>[];
    for (final f in pins) {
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
                    'access, download ${pins.map((p) => redactUserInfo(nvidiaWheelUrl(p, filesBase))).join(' and ')} '
                    'yourself into one directory and set '
                    'hooks.user_defines.litertlm_dart.'
                    '$nvidiaNpuWheelsUserDefine to its path.',
        );
      }
      wheels.add(wheel);
    }
    return promoteNvidiaCache(entryRoot, abi, pins, wheels);
  } finally {
    // Only the prepared libraries are kept, not the 3-89 MB wheels.
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  }
}

/// The define [nvidiaNpuUserDefine] replaced: the 0.21.0-dev.20261205
/// pre-release documented it and refused it at build time.
const nvidiaRenamedUserDefine = 'nvidia_tensorrt_rtx';

/// Why the build stops when [value], the value of
/// `hooks.user_defines.litertlm_dart.`[nvidiaRenamedUserDefine], is set;
/// null when it is not. Read without it, an app that set it would build
/// without the stack and without a word.
String? nvidiaRenamedUserDefineRefusal(Object? value) => value == null
    ? null
    : '[litertlm_dart] hooks.user_defines.litertlm_dart.'
          '$nvidiaRenamedUserDefine is no longer read (litertlm_dart '
          '0.21.0-dev.20261205 refused it). Move it to '
          'hooks.user_defines.litertlm_dart.$nvidiaNpuUserDefine '
          '(litertlm_dart: $nvidiaNpuUserDefine: true) in the same '
          'pubspec.yaml.';
