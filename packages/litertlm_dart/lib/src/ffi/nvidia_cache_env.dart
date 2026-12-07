// Where NVIDIA TensorRT-RTX keeps its engine caches: under the engine's
// cacheDir, never next to the model file.
//
// NVIDIA's compiler plugin and dispatch find their caches through process
// environment variables. LiteRT-LM (20a7fbbf,
// runtime/executor/nvidia_mtp_drafter_support.cc, SetDefaultNvidiaCacheLocations)
// sets them, for an NPU load on NVIDIA, to `litert_nvidia_tensorrt_aot_cache`
// and `litert_nvidia_dispatch_runtime_cache` in the model file's folder —
// unless the environment already names any of them (EnvironmentNamesCacheLocations,
// which also reads two older names), in which case it keeps the environment's.
// So an NPU load on NVIDIA with EngineConfig.cacheDir sets them first, here,
// to `<cacheDir>/nvidia/tensorrt_aot` and `<cacheDir>/nvidia/dispatch_runtime`,
// and the model file as the path that names a cached engine. No native change:
// LiteRT-LM only ever reads them.
//
// They are the process's: the last NVIDIA load's values hold for every later
// one (one NPU vendor per process already). Values the app set itself are
// kept and said; values this file set before are replaced.
//
// Windows: NVIDIA's libraries open these paths in the process's ANSI code
// page (LiteRT-LM refuses a model path outside ASCII for the same reason), so
// a path outside ASCII goes as its 8.3 short form. A cacheDir with no ASCII
// form keeps no engine cache (rebuilt at every load, said in release builds);
// the model path is still set when it has an ASCII form, because a variable
// the environment names is what keeps LiteRT-LM from falling back to the
// model's folder, and a model path alone enables no cache. With neither, nothing is
// set: LiteRT-LM then keeps no cache either (its own ASCII check on the model
// path). Either way nothing is written outside cacheDir.
//
// Package-private.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

import '../runtime/runtime_log.dart';
import 'nvidia_npu.dart' show windowsShortPathName;

/// The model file that names a cached engine (NVIDIA's compiler plugin).
const nvidiaAotModelPathVariable = 'LITERT_NVIDIA_TENSORRT_AOT_MODEL_PATH';

/// The compiler plugin's engine cache.
const nvidiaAotCacheDirVariable = 'LITERT_NVIDIA_TENSORRT_AOT_CACHE_DIR';

/// The dispatch's TensorRT-RTX runtime cache.
const nvidiaRuntimeCacheDirVariable =
    'LITERT_NVIDIA_DISPATCH_RUNTIME_CACHE_DIR';

/// The three variables this file sets.
const nvidiaCacheVariables = [
  nvidiaAotModelPathVariable,
  nvidiaAotCacheDirVariable,
  nvidiaRuntimeCacheDirVariable,
];

/// The older names NVIDIA's libraries and LiteRT-LM also read: an app that
/// set one has chosen its cache locations too.
const nvidiaOlderCacheVariables = [
  'G4MODEL',
  'LITERT_NVIDIA_TENSORRT_RUNTIME_CACHE_DIR',
];

/// What [setNvidiaCacheLocationsIn] did.
enum NvidiaCacheOutcome {
  /// The three variables name locations under cacheDir.
  set,

  /// The environment already named a location; left as it is.
  keptEnvironment,

  /// No engine cache: cacheDir could not be used (said as a warning).
  noCache,
}

/// The process environment, read and written as NVIDIA's libraries see it.
abstract interface class NvidiaProcessEnvironment {
  /// The value of [name], or null when it has none.
  String? operator [](String name);

  /// Gives [name] the value [value].
  void set(String name, String value);
}

/// The values this file set, by name: a variable that still holds one is
/// this package's, not the app's.
final _ours = <String, String>{};

/// Forgets which values this file set, for tests only.
@visibleForTesting
void debugResetNvidiaCacheLocations() => _ours.clear();

/// Replaces the process environment in tests.
@visibleForTesting
NvidiaProcessEnvironment? debugNvidiaProcessEnvironment;

/// Points NVIDIA's engine caches at [cacheDir] for an NPU load of
/// [modelPath] (see this file's header), in the real process environment.
NvidiaCacheOutcome setNvidiaCacheLocations({
  required String modelPath,
  required String cacheDir,
}) => setNvidiaCacheLocationsIn(
  debugNvidiaProcessEnvironment ?? _processEnvironment(),
  modelPath: modelPath,
  cacheDir: cacheDir,
  operatingSystem: Platform.operatingSystem,
  shortPath: windowsShortPathName,
  // A release build must hear that every load rebuilds the engines.
  // ignore: avoid_print
  warn: print,
  log: runtimeLog,
);

/// [setNvidiaCacheLocations] over [env], with the 8.3 short form of a path
/// from [shortPath] (Windows; empty when there is none), a release-visible
/// [warn] and a debug [log].
NvidiaCacheOutcome setNvidiaCacheLocationsIn(
  NvidiaProcessEnvironment env, {
  required String modelPath,
  required String cacheDir,
  required String operatingSystem,
  required String Function(String path) shortPath,
  required void Function(String message) warn,
  required void Function(String message) log,
}) {
  for (final name in [...nvidiaCacheVariables, ...nvidiaOlderCacheVariables]) {
    final value = env[name];
    if (value == null || value.isEmpty || _ours[name] == value) continue;
    log(
      '[litertlm_dart] NVIDIA TensorRT-RTX: the environment sets $name '
      '("$value"); its cache locations are kept, not $cacheDir.',
    );
    return NvidiaCacheOutcome.keptEnvironment;
  }
  final windows = operatingSystem == 'windows';
  final sep = windows ? r'\' : '/';
  final aot = '$cacheDir${sep}nvidia${sep}tensorrt_aot';
  final runtime = '$cacheDir${sep}nvidia${sep}dispatch_runtime';
  bool ascii(String s) => s.codeUnits.every((c) => c < 0x80);
  // The form NVIDIA's libraries can open: as it is, else (Windows, outside
  // ASCII) its short form, else null.
  String? usable(String path) {
    if (!windows || ascii(path)) return path;
    final short = shortPath(path);
    return short.isNotEmpty && ascii(short) ? short : null;
  }

  void setAll(Map<String, String> values) {
    for (final MapEntry(key: name, value: value) in values.entries) {
      env.set(name, value);
      _ours[name] = value;
    }
  }

  // Only the model path: it keeps LiteRT-LM from choosing the model's folder,
  // and alone it enables no cache.
  void modelOnly() {
    if (usable(modelPath) case final model?) {
      setAll({nvidiaAotModelPathVariable: model});
    }
  }

  try {
    Directory(aot).createSync(recursive: true);
    Directory(runtime).createSync(recursive: true);
  } on FileSystemException catch (e) {
    warn(
      '[litertlm_dart] WARNING: NVIDIA TensorRT-RTX keeps no engine cache: '
      '$cacheDir/nvidia could not be created ($e), so the engines are '
      'rebuilt at every load.',
    );
    modelOnly();
    return NvidiaCacheOutcome.noCache;
  }
  final aotDir = usable(aot);
  final runtimeDir = usable(runtime);
  if (aotDir == null || runtimeDir == null) {
    warn(
      '[litertlm_dart] WARNING: NVIDIA TensorRT-RTX keeps no engine cache: '
      'its libraries open paths in the ANSI code page, and $cacheDir has no '
      'form in it (no 8.3 short name), so the engines are rebuilt at every '
      'load. Give the engine a cacheDir whose path is ASCII.',
    );
    modelOnly();
    return NvidiaCacheOutcome.noCache;
  }
  setAll({
    nvidiaAotModelPathVariable: ?usable(modelPath),
    nvidiaAotCacheDirVariable: aotDir,
    nvidiaRuntimeCacheDirVariable: runtimeDir,
  });
  log(
    '[litertlm_dart] NVIDIA TensorRT-RTX keeps its engine caches in $aotDir '
    'and $runtimeDir.',
  );
  return NvidiaCacheOutcome.set;
}

NvidiaProcessEnvironment _processEnvironment() =>
    Platform.isWindows ? _WindowsEnvironment() : _PosixEnvironment();

/// libc's `getenv` / `setenv` (Linux): what NVIDIA's libraries read.
final class _PosixEnvironment implements NvidiaProcessEnvironment {
  final DynamicLibrary _libc = DynamicLibrary.process();

  @override
  String? operator [](String name) {
    final getenv = _libc
        .lookupFunction<
          Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)
        >('getenv');
    return using((arena) {
      final value = getenv(name.toNativeUtf8(allocator: arena));
      return value == nullptr ? null : value.toDartString();
    });
  }

  @override
  void set(String name, String value) {
    final setenv = _libc
        .lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Int32),
          int Function(Pointer<Utf8>, Pointer<Utf8>, int)
        >('setenv');
    using((arena) {
      if (setenv(
            name.toNativeUtf8(allocator: arena),
            value.toNativeUtf8(allocator: arena),
            1,
          ) !=
          0) {
        throw StateError('setenv($name) failed');
      }
    });
  }
}

/// The process environment block (`GetEnvironmentVariableW`,
/// `SetEnvironmentVariableW`) and the copy of the C runtime DLLs share
/// (ucrtbase.dll `_wputenv_s`), which NVIDIA's /MD libraries read — as
/// LiteRT-LM's own SetEnvironmentValue writes both.
final class _WindowsEnvironment implements NvidiaProcessEnvironment {
  final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

  @override
  String? operator [](String name) {
    final get = _kernel32
        .lookupFunction<
          Uint32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
          int Function(Pointer<Utf16>, Pointer<Utf16>, int)
        >('GetEnvironmentVariableW');
    return using((arena) {
      final wide = name.toNativeUtf16(allocator: arena);
      final size = get(wide, nullptr, 0);
      if (size == 0) return null;
      final buffer = arena<Uint16>(size).cast<Utf16>();
      final n = get(wide, buffer, size);
      return n == 0 ? null : buffer.toDartString(length: n);
    });
  }

  @override
  void set(String name, String value) {
    final setVariable = _kernel32
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
          int Function(Pointer<Utf16>, Pointer<Utf16>)
        >('SetEnvironmentVariableW');
    using((arena) {
      final wideName = name.toNativeUtf16(allocator: arena);
      final wideValue = value.toNativeUtf16(allocator: arena);
      if (setVariable(wideName, wideValue) == 0) {
        throw StateError('SetEnvironmentVariableW($name) failed');
      }
      final DynamicLibrary ucrt;
      try {
        ucrt = DynamicLibrary.open('ucrtbase.dll');
      } on ArgumentError {
        return;
      }
      final putenv = ucrt
          .lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
            int Function(Pointer<Utf16>, Pointer<Utf16>)
          >('_wputenv_s');
      if (putenv(wideName, wideValue) != 0) {
        throw StateError('_wputenv_s($name) failed');
      }
    });
  }
}
