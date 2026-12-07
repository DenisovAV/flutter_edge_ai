// NVIDIA TensorRT-RTX as an NPU vendor (NpuStack.nvidiaTensorRtRtx): the
// device probe and the directory LiteRT loads NVIDIA's dispatch from.
//
// The probe asks the CUDA driver itself, through the user's libcuda.so.1 /
// nvcuda.dll: the driver must be there (the TensorRT-RTX runtime does not even
// load without nvcuda.dll on Windows), report CUDA 12.9 or later (what the
// bundled runtime, CUDA 12.9.79, needs: driver 575.57.08 on Linux, 576.57 on
// Windows), and its device 0 (the one CUDA_VISIBLE_DEVICES selects) must have
// a compute capability LiteRT's NVIDIA kernels are built for: sm_86 and
// sm_120, with no PTX (measured in both of Google's dispatch binaries), so
// 8.6-8.9 and 12.x. A T4 (7.5), an A100 (8.0), an H100 (9.0) or a B200 (10.x)
// is refused by name.
//
// The dispatch directory is one of its own on both operating systems. The
// stack is bundled under names LiteRT's scan never matches
// (`nvidiaDispatchLib`, `nvidiaCompilerPluginLib`), so that on Windows x64 it
// never sits beside Intel's `LiteRtDispatch.dll` in the executable's directory,
// where LiteRT would load the first match in sorted order and LiteRT-LM would
// hand Intel loads NVIDIA's compiler plugin. At load the two are staged under
// LiteRT's names into a directory keyed by their size and modification time:
// symlinks on Linux, hard links on Windows when the volume allows, else
// copies. Before that the TensorRT-RTX and CUDA runtimes are loaded by full
// path from where the build put them: the dispatch imports them by name, and
// on Windows LiteRT loads it with LOAD_WITH_ALTERED_SEARCH_PATH, which searches
// the dispatch's own directory, not the executable's; on Linux Google's
// dispatch has no $ORIGIN RPATH. A loaded module satisfies the import by name.
//
// None of this has run on NVIDIA hardware yet. The stack is in the build only
// with nvidia_npu (lib/src/hook/nvidia_runtime.dart fetches the runtimes).
//
// Package-private.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../runtime/load_errors.dart' show NpuDispatchUnavailableException;
import '../runtime/npu_stacks.dart';
import 'npu_stack_manifest.dart' show nvidiaNpuNotEnabledReason;

/// The CUDA driver API version the bundled CUDA runtime (12.9.79) needs, as
/// `cuDriverGetVersion` reports it (1000 × major + 10 × minor).
const nvidiaMinCudaDriverVersion = 12090;

/// The driver releases that first report [nvidiaMinCudaDriverVersion]
/// (CUDA 12.9 Update 1 release notes).
const nvidiaMinDriverRelease = {'linux': '575.57.08', 'windows': '576.57'};

/// Whether LiteRT's NVIDIA kernels (sm_86 and sm_120, no PTX) run on a GPU of
/// compute capability [major].[minor]: a cubin runs on its own major version
/// at an equal or higher minor.
bool nvidiaComputeCapabilitySupported(int major, int minor) =>
    (major == 8 && minor >= 6) || major == 12;

/// What the CUDA driver reported, for [nvidiaDeviceRefusal].
typedef NvidiaDriverReport = ({
  /// `cuDriverGetVersion`.
  int driverVersion,

  /// `cuDeviceGetCount` after `cuInit(0)`.
  int deviceCount,

  /// Device 0's compute capability; null when there is no device.
  int? major,
  int? minor,

  /// Device 0's name; null when it could not be read.
  String? name,
});

/// Why the NVIDIA stack cannot run on a machine whose driver reported
/// [report], on [operatingSystem] (`linux` or `windows`), or null when it
/// can.
@visibleForTesting
String? nvidiaDeviceRefusal(NvidiaDriverReport report, String operatingSystem) {
  final version = report.driverVersion;
  if (version < nvidiaMinCudaDriverVersion) {
    final release = nvidiaMinDriverRelease[operatingSystem];
    return 'the NVIDIA driver supports CUDA ${_cudaVersion(version)}; the '
        'TensorRT-RTX stack needs CUDA ${_cudaVersion(nvidiaMinCudaDriverVersion)}'
        '${release == null ? '' : ' (driver $release or later)'}';
  }
  if (report.deviceCount < 1) {
    return 'the NVIDIA driver reports no CUDA device';
  }
  final (major, minor) = (report.major, report.minor);
  final device = 'device 0${report.name == null ? '' : ' (${report.name})'}';
  if (major == null || minor == null) {
    return 'the compute capability of CUDA $device could not be read';
  }
  if (!nvidiaComputeCapabilitySupported(major, minor)) {
    return 'CUDA $device has compute capability $major.$minor; LiteRT\'s '
        'NVIDIA kernels are built for sm_86 and sm_120 (no PTX), so they run '
        'on 8.6-8.9 (RTX 30, RTX 40, L4, L40) and 12.x (RTX 50) only';
  }
  return null;
}

String _cudaVersion(int v) => '${v ~/ 1000}.${(v % 1000) ~/ 10}';

/// The CUDA driver library on [operatingSystem]: the user's, from the
/// driver install (System32 on Windows).
String nvidiaDriverLibrary(String operatingSystem) => switch (operatingSystem) {
  'windows' =>
    '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}'
        r'\System32\nvcuda.dll',
  _ => 'libcuda.so.1',
};

typedef _CuIntOut = Int32 Function(Pointer<Int32>);
typedef _CuIntOutDart = int Function(Pointer<Int32>);

/// [nvidiaDeviceRefusal] for this process, asking the CUDA driver. Never
/// throws: a driver that does not load or answer is the refusal.
String? nvidiaHostRefusal(String operatingSystem) {
  final libPath = nvidiaDriverLibrary(operatingSystem);
  final DynamicLibrary cuda;
  try {
    cuda = DynamicLibrary.open(libPath);
  } on Object catch (e) {
    return 'NVIDIA TensorRT-RTX needs an NVIDIA GPU driver ($libPath did not '
        'load: $e)';
  }
  try {
    final cuInit = cuda
        .lookupFunction<Int32 Function(Uint32), int Function(int)>('cuInit');
    final cuDriverGetVersion = cuda.lookupFunction<_CuIntOut, _CuIntOutDart>(
      'cuDriverGetVersion',
    );
    final cuDeviceGetCount = cuda.lookupFunction<_CuIntOut, _CuIntOutDart>(
      'cuDeviceGetCount',
    );
    final cuDeviceGet = cuda
        .lookupFunction<
          Int32 Function(Pointer<Int32>, Int32),
          int Function(Pointer<Int32>, int)
        >('cuDeviceGet');
    final cuDeviceGetAttribute = cuda
        .lookupFunction<
          Int32 Function(Pointer<Int32>, Int32, Int32),
          int Function(Pointer<Int32>, int, int)
        >('cuDeviceGetAttribute');
    final cuDeviceGetName = cuda
        .lookupFunction<
          Int32 Function(Pointer<Uint8>, Int32, Int32),
          int Function(Pointer<Uint8>, int, int)
        >('cuDeviceGetName');
    return using((arena) {
      final out = arena<Int32>();
      var status = cuDriverGetVersion(out);
      if (status != 0) {
        return 'the NVIDIA driver did not report its CUDA version '
            '(cuDriverGetVersion returned $status)';
      }
      final driverVersion = out.value;
      if (driverVersion < nvidiaMinCudaDriverVersion) {
        return nvidiaDeviceRefusal((
          driverVersion: driverVersion,
          deviceCount: 0,
          major: null,
          minor: null,
          name: null,
        ), operatingSystem);
      }
      status = cuInit(0);
      if (status != 0) {
        return 'the NVIDIA driver did not initialize (cuInit returned '
            '$status)';
      }
      status = cuDeviceGetCount(out);
      final count = status == 0 ? out.value : 0;
      int? major;
      int? minor;
      String? name;
      if (count > 0 && cuDeviceGet(out, 0) == 0) {
        final device = out.value;
        // CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR / _MINOR.
        if (cuDeviceGetAttribute(out, 75, device) == 0) major = out.value;
        if (cuDeviceGetAttribute(out, 76, device) == 0) minor = out.value;
        final buffer = arena<Uint8>(256);
        if (cuDeviceGetName(buffer, 256, device) == 0) {
          name = buffer.cast<Utf8>().toDartString();
        }
      }
      return nvidiaDeviceRefusal((
        driverVersion: driverVersion,
        deviceCount: count,
        major: major,
        minor: minor,
        name: name,
      ), operatingSystem);
    });
  } on Object catch (e) {
    return 'the NVIDIA driver $libPath does not export the CUDA driver API '
        'this probe calls: $e';
  }
}

/// The directory NVIDIA's dispatch and compiler plugin are staged into for
/// sources of [key] (their sizes and modification times), always one of the
/// user's own: `%LOCALAPPDATA%\litertlm_dart\npu` on Windows,
/// `$XDG_CACHE_HOME/litertlm_dart/npu` (else `$HOME/.cache/…`) on Linux,
/// never the shared `/tmp`, where another user could plant a dispatch.
/// Throws [NpuDispatchUnavailableException] when [environment] (by default
/// the process's) names none of them.
String nvidiaStageDir(
  String operatingSystem,
  String key, {
  Map<String, String>? environment,
}) {
  final env = environment ?? Platform.environment;
  final String? base;
  if (operatingSystem == 'windows') {
    final local = env['LOCALAPPDATA'];
    base = local == null || local.isEmpty ? null : '$local\\litertlm_dart\\npu';
  } else {
    final xdg = env['XDG_CACHE_HOME'];
    final home = env['HOME'];
    base = xdg != null && xdg.startsWith('/')
        ? '$xdg/litertlm_dart/npu'
        : home != null && home.isNotEmpty
        ? '$home/.cache/litertlm_dart/npu'
        : null;
  }
  if (base == null) {
    throw NpuDispatchUnavailableException(
      'no per-user directory to stage the NVIDIA dispatch in ('
      '${operatingSystem == 'windows' ? 'LOCALAPPDATA' : 'XDG_CACHE_HOME and HOME'} '
      'unset)',
    );
  }
  final sep = operatingSystem == 'windows' ? r'\' : '/';
  return '$base${sep}nvidia-$key';
}

/// The `dispatch_lib_dir` for NVIDIA TensorRT-RTX, with the stack found in
/// [libDir] (where the build put the native libraries, `nativeLibraryDirOf`).
///
/// Checks that every library of the stack is there, loads the two runtimes by
/// full path ([open]; `DynamicLibrary.open` by default), stages the dispatch
/// and the compiler plugin under LiteRT's names into [stageDir] (by default
/// [nvidiaStageDir]) and returns it. Throws [NpuDispatchUnavailableException]
/// naming what is missing or did not load.
String prepareNvidiaDispatchDir(
  String libDir, {
  required String operatingSystem,
  String? stageDir,
  void Function(String path)? open,
}) {
  final sep = operatingSystem == 'windows' ? r'\' : '/';
  String bundled(String lib) =>
      '$libDir$sep${nvidiaRuntimeFileName(lib, operatingSystem)}';
  final missing = [
    for (final lib in nvidiaNpuLibs)
      if (!File(bundled(lib)).existsSync())
        nvidiaRuntimeFileName(lib, operatingSystem),
  ];
  if (missing.isNotEmpty) {
    throw NpuDispatchUnavailableException(
      'the NVIDIA TensorRT-RTX stack is not in $libDir (missing '
      '${missing.join(', ')}); $nvidiaNpuNotEnabledReason',
    );
  }
  final load = open ?? (String path) => DynamicLibrary.open(path);
  // The CUDA runtime first: TensorRT-RTX imports it too.
  for (final lib in [nvidiaCudaRuntimeLib, nvidiaTensorRtLib]) {
    final path = bundled(lib);
    try {
      load(path);
    } on Object catch (e) {
      throw NpuDispatchUnavailableException('$path did not load: $e');
    }
  }
  final sources = {
    _stagedFileName(nvidiaStagedDispatchName, operatingSystem): bundled(
      nvidiaDispatchLib,
    ),
    _stagedFileName(nvidiaStagedCompilerPluginName, operatingSystem): bundled(
      nvidiaCompilerPluginLib,
    ),
  };
  final key = [
    for (final source in sources.values)
      () {
        final stat = File(source).statSync();
        return '${stat.size.toRadixString(36)}'
            '${stat.modified.millisecondsSinceEpoch.toRadixString(36)}';
      }(),
  ].join('-');
  final dir = stageDir ?? nvidiaStageDir(operatingSystem, key);
  try {
    final directory = Directory(dir)..createSync(recursive: true);
    // Only the two staged files: LiteRT scans the directory for dispatch
    // libraries and compiler plugins and loads what it finds. A `*.tmp` is
    // another process's copy in flight (_stage on Windows), which LiteRT's
    // scan does not match; it is left alone.
    final separators = RegExp(operatingSystem == 'windows' ? r'[\\/]' : '/');
    for (final entry in directory.listSync(followLinks: false)) {
      final name = entry.path.split(separators).last;
      if (!sources.containsKey(name) && !name.endsWith('.tmp')) {
        entry.deleteSync(recursive: true);
      }
    }
    for (final MapEntry(key: name, value: source) in sources.entries) {
      _stage(source, '$dir$sep$name', operatingSystem);
    }
  } on FileSystemException catch (e) {
    throw NpuDispatchUnavailableException(
      'the NVIDIA dispatch directory $dir could not be prepared: $e',
    );
  }
  return dir;
}

/// LiteRT's file name for [name] on [operatingSystem]: `lib<name>.so` on
/// Linux, `lib<name>.dll` on Windows (LiteRT-LM's `HasNvidiaDispatchLibrary`
/// looks for exactly those two).
String _stagedFileName(String name, String operatingSystem) =>
    operatingSystem == 'windows' ? 'lib$name.dll' : 'lib$name.so';

/// Puts [source] at [dest]: a symlink on Linux (remade when it points
/// elsewhere); on Windows a file of the same size already there is kept, else
/// a hard link, else a copy written beside it and renamed into place.
void _stage(String source, String dest, String operatingSystem) {
  if (operatingSystem != 'windows') {
    final link = Link(dest);
    if (link.existsSync()) {
      if (link.targetSync() == source) return;
      link.deleteSync();
    } else if (File(dest).existsSync()) {
      File(dest).deleteSync();
    }
    link.createSync(source);
    return;
  }
  final existing = File(dest);
  if (existing.existsSync() &&
      existing.lengthSync() == File(source).lengthSync()) {
    return;
  }
  if (existing.existsSync()) existing.deleteSync();
  if (_createHardLink(dest, source)) return;
  final partial = '$dest.$pid.tmp';
  File(source).copySync(partial);
  File(partial).renameSync(dest);
}

/// `CreateHardLinkW` (Windows only): false when the volume or the policy does
/// not allow it, or the two paths are on different volumes.
bool _createHardLink(String link, String target) {
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final createHardLink = kernel32
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>),
          int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Void>)
        >('CreateHardLinkW');
    return using(
      (arena) =>
          createHardLink(
            link.toNativeUtf16(allocator: arena),
            target.toNativeUtf16(allocator: arena),
            nullptr,
          ) !=
          0,
    );
  } on Object {
    return false;
  }
}
