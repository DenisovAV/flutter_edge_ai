// NVIDIA TensorRT-RTX as an NPU vendor (NpuStack.nvidiaTensorRtRtx): the
// device probe and the directory LiteRT loads NVIDIA's dispatch from.
//
// The probe asks the CUDA driver itself, through the user's libcuda.so.1 /
// nvcuda.dll: the driver must be there (the TensorRT-RTX runtime does not even
// load without nvcuda.dll on Windows), report CUDA 12.9 or later (what the
// bundled runtime, CUDA 12.9.79, needs: driver 575.57.08 on Linux, 576.57 on
// Windows), and its device 0 (the one CUDA_VISIBLE_DEVICES selects) must have
// a compute capability LiteRT's NVIDIA kernels are built for: sm_86 and
// sm_120, with no PTX (measured in Google's dispatch binaries and ours), so
// 8.6-8.9 and 12.x. A T4 (7.5), an A100 (8.0), an H100 (9.0) or a B200 (10.x)
// is refused by name.
//
// The stack is bundled under names LiteRT's scan never matches
// (`nvidiaDispatchLib`, `nvidiaCompilerPluginLib`), because on Windows x64 it
// sits beside Intel's `LiteRtDispatch.dll` and LiteRT loads the first match.
// At load the dispatch and the compiler plugin are staged under LiteRT's names
// into one directory per installed app: symlinks on Linux, hard links on
// Windows, or copies where the volume allows none. The CUDA and TensorRT-RTX
// runtimes are loaded by full path first: the dispatch imports them by name,
// and nothing else would find them.
//
// Windows: LiteRT opens the dispatch in the ANSI code page, so a staging
// directory outside it goes as its 8.3 short form. The dispatch needs the
// Visual C++ 2015-2022 runtime, which is asked for first.
//
// Hardware runs: Gemma 4 E2B on an NVIDIA L4, Linux x64, with the native
// libraries of 0.21.0-dev.20261205.1. Later native builds, this package's cache
// locations (nvidia_cache_env.dart) and Windows have not run on a GPU.
//
// LiteRT-LM creates an NPU engine with the CPU allowed beside it, and LiteRT
// goes on without a compiler plugin that fails to apply. So a load can run on
// the CPU and still report the NPU; LiteRT-LM has no call that tells.
//
// Package-private.

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../runtime/load_errors.dart' show NpuDispatchUnavailableException;
import '../runtime/npu_stacks.dart';
import 'apple_coreai_npu.dart' show createDispatchLink, dispatchStageKey;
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

/// The directory the dispatch and compiler plugin of the app whose native
/// libraries are in [libDir] are staged into, always one of the user's own:
/// `%LOCALAPPDATA%\litertlm_dart\npu` on Windows,
/// `$XDG_CACHE_HOME/litertlm_dart/npu` (else `$HOME/.cache/…`) on Linux,
/// never the shared `/tmp`, where another user could plant a dispatch.
/// Throws [NpuDispatchUnavailableException] when [environment] (by default
/// the process's) names none of them.
String nvidiaStageDir(
  String operatingSystem,
  String libDir, {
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
  return '$base${sep}nvidia-${dispatchStageKey(libDir)}';
}

/// The Visual C++ runtime libraries LiteRT's NVIDIA dispatch and compiler
/// plugin import on Windows (a /MD build).
const nvidiaVcRuntimeDlls = [
  'MSVCP140.dll',
  'VCRUNTIME140.dll',
  'VCRUNTIME140_1.dll',
];

/// A module loaded in the process: its path and its file version
/// (`VS_FIXEDFILEINFO.dwFileVersionMS` / `dwFileVersionLS`).
typedef NvidiaModuleVersion = ({String path, int ms, int ls});

/// The oldest MSVCP140 the dispatch's STL runs on: 14.40 (Visual Studio 2022
/// 17.10). Older ones crash in `_Mtx_lock` under code built by 17.10 and
/// later; the dispatch and plugin are linked with MSVC 14.44.
const nvidiaMinMsvcpVersion = (major: 14, minor: 40);

/// `major.minor.build.revision` of a file version's two halves.
String nvidiaFileVersionString(int ms, int ls) =>
    '${ms >> 16}.${ms & 0xffff}.${ls >> 16}.${ls & 0xffff}';

/// The file version in a `VS_FIXEDFILEINFO` ([bytes], as `VerQueryValueW`
/// returns it for `\`), or null when it is not one (signature 0xFEEF04BD).
@visibleForTesting
({int ms, int ls})? parseVsFixedFileInfo(Uint8List bytes) {
  if (bytes.length < 16) return null;
  final data = ByteData.sublistView(bytes);
  if (data.getUint32(0, Endian.little) != 0xFEEF04BD) return null;
  return (
    ms: data.getUint32(8, Endian.little),
    ls: data.getUint32(12, Endian.little),
  );
}

/// Why the loaded MSVCP140 ([loaded]) cannot run LiteRT's NVIDIA dispatch,
/// or null when it can, or when its version could not be read (null).
@visibleForTesting
String? nvidiaMsvcpRefusal(NvidiaModuleVersion? loaded) {
  if (loaded == null) return null;
  final major = loaded.ms >> 16, minor = loaded.ms & 0xffff;
  final min = nvidiaMinMsvcpVersion;
  if (major > min.major || (major == min.major && minor >= min.minor)) {
    return null;
  }
  return "LiteRT's NVIDIA dispatch needs MSVCP140.dll from the Visual C++ "
      '2015-2022 redistributable 14.40 or later, and the one loaded in this '
      'process is ${loaded.path}, version '
      '${nvidiaFileVersionString(loaded.ms, loaded.ls)} (older ones crash '
      'in _Mtx_lock under code built with Visual Studio 17.10 and later). '
      'Install the current redistributable; an older MSVCP140.dll shipped '
      'beside the executable is loaded before the system one and is the '
      'likely cause: update or remove it';
}

/// The path and file version of the module [dll] loaded in this process
/// (`GetModuleHandleW`, `GetModuleFileNameW`, then version.dll's
/// `GetFileVersionInfoW` / `VerQueryValueW`), or null when any step fails.
NvidiaModuleVersion? _loadedModuleVersion(String dll) {
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final version = DynamicLibrary.open('version.dll');
    final getModuleHandle = kernel32
        .lookupFunction<
          Pointer<Void> Function(Pointer<Utf16>),
          Pointer<Void> Function(Pointer<Utf16>)
        >('GetModuleHandleW');
    final getModuleFileName = kernel32
        .lookupFunction<
          Uint32 Function(Pointer<Void>, Pointer<Utf16>, Uint32),
          int Function(Pointer<Void>, Pointer<Utf16>, int)
        >('GetModuleFileNameW');
    final getSize = version
        .lookupFunction<
          Uint32 Function(Pointer<Utf16>, Pointer<Uint32>),
          int Function(Pointer<Utf16>, Pointer<Uint32>)
        >('GetFileVersionInfoSizeW');
    final getInfo = version
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>),
          int Function(Pointer<Utf16>, int, int, Pointer<Void>)
        >('GetFileVersionInfoW');
    final query = version
        .lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Pointer<Utf16>,
            Pointer<Pointer<Void>>,
            Pointer<Uint32>,
          ),
          int Function(
            Pointer<Void>,
            Pointer<Utf16>,
            Pointer<Pointer<Void>>,
            Pointer<Uint32>,
          )
        >('VerQueryValueW');
    return using((arena) {
      final module = getModuleHandle(dll.toNativeUtf16(allocator: arena));
      if (module == nullptr) return null;
      final pathBuffer = arena<Uint16>(32768).cast<Utf16>();
      final n = getModuleFileName(module, pathBuffer, 32768);
      if (n == 0) return null;
      final path = pathBuffer.toDartString(length: n);
      final widePath = path.toNativeUtf16(allocator: arena);
      final size = getSize(widePath, arena<Uint32>());
      if (size == 0) return null;
      final block = arena<Uint8>(size).cast<Void>();
      if (getInfo(widePath, 0, size, block) == 0) return null;
      final value = arena<Pointer<Void>>();
      final length = arena<Uint32>();
      if (query(block, r'\'.toNativeUtf16(allocator: arena), value, length) ==
              0 ||
          length.value < 16) {
        return null;
      }
      final info = parseVsFixedFileInfo(
        Uint8List.fromList(value.value.cast<Uint8>().asTypedList(length.value)),
      );
      return info == null ? null : (path: path, ms: info.ms, ls: info.ls);
    });
  } on Object {
    return null;
  }
}

/// The Windows ANSI code page that is UTF-8 (`GetACP`).
const _cpUtf8 = 65001;

/// Why the NVIDIA stack found in [libDir] cannot be used, when [missing] (of
/// its [nvidiaNpuLibs] files) is not empty: none of it is a build without
/// `nvidia_npu`; part of it is a build or a packaging step that dropped
/// files.
@visibleForTesting
String nvidiaMissingStackReason(
  String libDir,
  List<String> missing,
  String operatingSystem,
) {
  if (missing.length == nvidiaNpuLibs.length) {
    return 'the NVIDIA TensorRT-RTX stack is not in $libDir; '
        '$nvidiaNpuNotEnabledReason';
  }
  final present = [
    for (final lib in nvidiaNpuLibs)
      if (!missing.contains(nvidiaRuntimeFileName(lib, operatingSystem)))
        nvidiaRuntimeFileName(lib, operatingSystem),
  ];
  return 'the NVIDIA TensorRT-RTX stack in $libDir is incomplete: '
      '${missing.join(', ')} missing beside ${present.join(', ')}. A build '
      'with $nvidiaNpuUserDefine: true bundles all four; a packaging step '
      'that drops or renames files, or one that copied part of an older '
      'build, leaves part of it. Rebuild the app (after turning '
      '$nvidiaNpuUserDefine off, run flutter clean) and package every file '
      'of its library directory';
}

/// The `dispatch_lib_dir` for NVIDIA TensorRT-RTX, with the stack found in
/// [libDir] (where the build put the native libraries, `nativeLibraryDirOf`).
///
/// Checks that every library of the stack is there; on Windows that the
/// Visual C++ runtime resolves ([nvidiaVcRuntimeDlls]); loads the two
/// runtimes by full path ([open]; `DynamicLibrary.open` by default); stages
/// the dispatch and the compiler plugin under LiteRT's names into [stageDir]
/// (by default [nvidiaStageDir]) and returns it, on Windows as its short
/// form ([shortPath], `GetShortPathNameW` by default) when the long one is
/// not ASCII, refused when that is still not ASCII and the ANSI code page
/// ([ansiCodePage], `GetACP` by default) is not UTF-8. Throws
/// [NpuDispatchUnavailableException] naming what is missing or did not load.
///
/// Blocks on library loads and, on Windows, possibly a copy of hundreds of
/// megabytes: call it off the UI isolate.
String prepareNvidiaDispatchDir(
  String libDir, {
  required String operatingSystem,
  String? stageDir,
  void Function(String path)? open,
  String Function(String path)? shortPath,
  int Function()? ansiCodePage,
  NvidiaModuleVersion? Function(String dll)? loadedModuleVersion,
}) {
  final windows = operatingSystem == 'windows';
  final sep = windows ? r'\' : '/';
  String bundled(String lib) =>
      '$libDir$sep${nvidiaRuntimeFileName(lib, operatingSystem)}';
  final missing = [
    for (final lib in nvidiaNpuLibs)
      if (!File(bundled(lib)).existsSync())
        nvidiaRuntimeFileName(lib, operatingSystem),
  ];
  if (missing.isNotEmpty) {
    throw NpuDispatchUnavailableException(
      nvidiaMissingStackReason(libDir, missing, operatingSystem),
    );
  }
  final load = open ?? (String path) => DynamicLibrary.open(path);
  if (windows) {
    // By name: the system's copy, or one the app ships beside its
    // executable, as for Intel's stack.
    for (final dll in nvidiaVcRuntimeDlls) {
      try {
        load(dll);
      } on Object catch (e) {
        throw NpuDispatchUnavailableException(
          "LiteRT's NVIDIA dispatch needs the Visual C++ 2015-2022 runtime "
          '(x64), and $dll did not load ($e). Install the Microsoft Visual '
          'C++ Redistributable or ship its DLLs beside the executable',
        );
      }
    }
    // Loaded is not enough: the dispatch is linked with MSVC 14.44, whose
    // STL (VS 17.10 and later) crashes in _Mtx_lock on an MSVCP140 older
    // than 14.40. The one already in the process is the one it gets.
    final msvcp = (loadedModuleVersion ?? _loadedModuleVersion)('MSVCP140.dll');
    if (msvcp == null) {
      // Not a refusal (the runtime may still be new enough), but never
      // silent: an old one crashes in _Mtx_lock with no message of ours.
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: the version of the loaded MSVCP140.dll '
        'could not be read; the NVIDIA dispatch needs 14.40 or later.',
      );
    }
    if (nvidiaMsvcpRefusal(msvcp) case final reason?) {
      throw NpuDispatchUnavailableException(reason);
    }
  }
  // The CUDA runtime first, then TensorRT-RTX (which does not import it):
  // the dispatch imports both.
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
  final dir = stageDir ?? nvidiaStageDir(operatingSystem, libDir);
  try {
    final directory = Directory(dir)..createSync(recursive: true);
    // Only the two staged files: LiteRT loads the first match it finds there.
    final separators = RegExp(windows ? r'[\\/]' : '/');
    for (final entry in directory.listSync(followLinks: false)) {
      final name = entry.path.split(separators).last;
      if (sources.containsKey(name) || _isCopyInFlight(name)) continue;
      try {
        entry.deleteSync(recursive: true);
      } on FileSystemException {
        // A stale copy another process deleted first, or still holds: LiteRT's
        // scan never matches it.
        if (!name.endsWith('.tmp')) rethrow;
      }
    }
    for (final MapEntry(key: name, value: source) in sources.entries) {
      stageNvidiaFile(source, '$dir$sep$name', operatingSystem);
    }
  } on FileSystemException catch (e) {
    throw NpuDispatchUnavailableException(
      'the NVIDIA dispatch directory $dir could not be prepared: $e',
    );
  }
  if (!windows || _isAscii(dir)) return dir;
  return nvidiaAnsiDispatchDir(
    dir,
    shortPath: shortPath ?? windowsShortPathName,
    ansiCodePage: ansiCodePage ?? _ansiCodePage,
  );
}

bool _isAscii(String s) => s.codeUnits.every((c) => c < 0x80);

/// [dir] in a form LiteRT's LoadLibraryExA can open on Windows: itself when
/// ASCII, else its 8.3 short form ([shortPath]) when that is ASCII, else
/// itself when the ANSI code page ([ansiCodePage]) is UTF-8. Throws
/// [NpuDispatchUnavailableException] otherwise.
@visibleForTesting
String nvidiaAnsiDispatchDir(
  String dir, {
  required String Function(String path) shortPath,
  required int Function() ansiCodePage,
}) {
  if (_isAscii(dir)) return dir;
  final short = shortPath(dir);
  if (short.isNotEmpty && _isAscii(short)) return short;
  if (ansiCodePage() == _cpUtf8) return dir;
  throw NpuDispatchUnavailableException(
    'the NVIDIA dispatch directory $dir is not in the ANSI code page, which '
    'LiteRT opens the dispatch through, and has no 8.3 short name '
    '(short names off on that volume). Set LOCALAPPDATA to a directory '
    'whose path is ASCII, or turn on UTF-8 as the system code page',
  );
}

/// `GetShortPathNameW` of [path], or an empty string when it fails.
String windowsShortPathName(String path) {
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final getShortPathName = kernel32
        .lookupFunction<
          Uint32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
          int Function(Pointer<Utf16>, Pointer<Utf16>, int)
        >('GetShortPathNameW');
    return using((arena) {
      final long = path.toNativeUtf16(allocator: arena);
      final size = getShortPathName(long, nullptr, 0);
      if (size == 0) return '';
      final buffer = arena<Uint16>(size).cast<Utf16>();
      final written = getShortPathName(long, buffer, size);
      return written == 0 || written >= size ? '' : buffer.toDartString();
    });
  } on Object {
    return '';
  }
}

/// `GetACP`: the Windows ANSI code page; 0 when it cannot be asked.
int _ansiCodePage() {
  try {
    return DynamicLibrary.open(
      'kernel32.dll',
    ).lookupFunction<Uint32 Function(), int Function()>('GetACP')();
  } on Object {
    return 0;
  }
}

/// LiteRT's file name for [name] on [operatingSystem]: `lib<name>.so` on
/// Linux, `lib<name>.dll` on Windows (LiteRT-LM's `HasNvidiaDispatchLibrary`
/// looks for exactly those two).
String _stagedFileName(String name, String operatingSystem) =>
    operatingSystem == 'windows' ? 'lib$name.dll' : 'lib$name.so';

/// Whether [name] is a copy [stageNvidiaFile] started within the last hour,
/// by the time in its name: a copy on Windows has its source's file time.
bool _isCopyInFlight(String name) {
  final started = RegExp(r'\.(\d{1,18})\.tmp$').firstMatch(name)?.group(1);
  if (started == null) return false;
  final now = DateTime.now().microsecondsSinceEpoch;
  return now - int.parse(started) < Duration.microsecondsPerHour;
}

/// Puts [source] at [dest]: a symlink on Linux; on Windows a hard link, or a
/// copy renamed into place. A staged file of [source]'s size and modification
/// time is kept, so a copy is made once per build of the app.
@visibleForTesting
void stageNvidiaFile(
  String source,
  String dest,
  String operatingSystem, {
  @visibleForTesting void Function()? beforeCreate,
}) {
  if (operatingSystem != 'windows') {
    final link = Link(dest);
    if (link.existsSync()) {
      if (link.targetSync() == source) return;
      link.deleteSync();
    } else if (File(dest).existsSync()) {
      File(dest).deleteSync();
    }
    beforeCreate?.call();
    createDispatchLink(link, source);
    return;
  }
  final want = File(source).statSync();
  // In whole seconds: what a modification time can be set to.
  bool current() {
    final have = File(dest).statSync();
    return have.type == FileSystemEntityType.file &&
        have.size == want.size &&
        have.modified.millisecondsSinceEpoch ~/ 1000 ==
            want.modified.millisecondsSinceEpoch ~/ 1000;
  }

  if (current()) return;
  beforeCreate?.call();
  final partial = File(
    '$dest.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  try {
    if (File(dest).existsSync()) File(dest).deleteSync();
    if (_createHardLink(dest, source)) return;
    File(source).copySync(partial.path);
    partial
      ..setLastModifiedSync(want.modified)
      ..renameSync(dest);
  } on FileSystemException {
    if (partial.existsSync()) partial.deleteSync();
    // Another load of this app staged it meanwhile, and may have it open.
    if (!current()) rethrow;
  }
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
