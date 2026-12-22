// Where NVIDIA TensorRT-RTX keeps its engine caches.
//
// NVIDIA's compiler plugin and dispatch read the locations from process
// environment variables. LiteRT-LM chooses the model's folder when none is
// set (runtime/executor/nvidia_mtp_drafter_support.cc). This file sets all
// three before every NVIDIA load, so LiteRT-LM never chooses:
//
// - EngineConfig.cacheDir: `<cacheDir>/nvidia/…`;
// - no cacheDir: LiteRT-LM's default, its two folders beside the model;
// - ':nocache', ':memory', or a folder that cannot be used: the model path
//   alone, which enables no cache.
//
// Variables the app set before its first NVIDIA load are the app's and stay.
// [_ownerVariable] says whose they are, for every isolate of the process. A
// child process inherits it with the variables, so an app that sets them for a
// child that loads on the NPU takes it out of the child's environment.
// NVIDIA loads in several isolates at once are not serialised: the last one
// sets the locations.
//
// On Windows NVIDIA's libraries open these paths in the ANSI code page, so a
// path outside ASCII goes as its 8.3 short form. A model path without one is
// not set: LiteRT-LM then keeps no cache itself.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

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

/// Older names NVIDIA's libraries also read: an app that set one has chosen
/// its cache locations too.
const nvidiaOlderCacheVariables = [
  'G4MODEL',
  'LITERT_NVIDIA_TENSORRT_RUNTIME_CACHE_DIR',
];

/// `package` once this file set the variables, `app` once the app's own were
/// found and said.
const _ownerVariable = 'LITERTLM_DART_NVIDIA_CACHE_OWNER';

/// The process environment, as NVIDIA's libraries see it.
abstract interface class NvidiaProcessEnvironment {
  /// The value of [name], or null when it has none.
  String? operator [](String name);

  /// Gives [name] the value [value], or takes it out for null; returns null
  /// when done, else why not.
  String? write(String name, String? value);
}

/// Sets where NVIDIA keeps its engine caches for an NPU load of [modelPath]
/// with the engine's [cacheDir], in the process environment.
void setNvidiaCacheLocations({
  required String modelPath,
  required String? cacheDir,
}) => setNvidiaCacheLocationsIn(
  Platform.isWindows ? _WindowsEnvironment() : _PosixEnvironment(),
  modelPath: modelPath,
  cacheDir: cacheDir,
  operatingSystem: Platform.operatingSystem,
  shortPath: windowsShortPathName,
  // Release builds must hear when the caches are not under cacheDir.
  // ignore: avoid_print
  warn: print,
  log: runtimeLog,
);

/// [setNvidiaCacheLocations] over [env]; [shortPath] gives the 8.3 short form
/// of a path, or an empty string.
void setNvidiaCacheLocationsIn(
  NvidiaProcessEnvironment env, {
  required String modelPath,
  required String? cacheDir,
  required String operatingSystem,
  required String Function(String path) shortPath,
  required void Function(String message) warn,
  required void Function(String message) log,
}) {
  void write(String name, String? value) {
    if (env.write(name, value) case final error?) {
      warn(
        '[litertlm_dart] WARNING: NVIDIA TensorRT-RTX: could not change '
        '$name: $error',
      );
    }
  }

  final apps = [
    for (final name in [...nvidiaCacheVariables, ...nvidiaOlderCacheVariables])
      if (env[name]?.isNotEmpty ?? false) name,
  ];
  // Read after the variables: another isolate sets it before them.
  final owner = env[_ownerVariable];
  if (owner != 'package') {
    write(_ownerVariable, apps.isEmpty ? 'package' : 'app');
    if (apps.isNotEmpty) {
      if (owner == null) {
        warn(
          '[litertlm_dart] NVIDIA TensorRT-RTX: the environment sets '
          '${apps.join(', ')}, so its engine caches go where the app said, '
          "not under the engine's cacheDir.",
        );
      }
      return;
    }
  }

  final windows = operatingSystem == 'windows';
  final sep = windows ? r'\' : '/';
  bool ascii(String s) => s.codeUnits.every((c) => c < 0x80);
  // The form NVIDIA's libraries can open, or null.
  String? usable(String path) {
    if (!windows || ascii(path)) return path;
    final short = shortPath(path);
    return short.isNotEmpty && ascii(short) ? short : null;
  }

  void warnNoCache(Object why) => warn(
    '[litertlm_dart] WARNING: NVIDIA TensorRT-RTX keeps no engine cache, '
    'so its engines are rebuilt at every load: $why',
  );

  final model = usable(modelPath);
  String? aot, runtime;
  if (cacheDir != ':nocache' && cacheDir != ':memory') {
    final (aotDir, runtimeDir) = cacheDir == null
        ? (
            '${File(modelPath).parent.path}${sep}litert_nvidia_tensorrt_aot_cache',
            '${File(modelPath).parent.path}${sep}litert_nvidia_dispatch_runtime_cache',
          )
        : (
            '$cacheDir${sep}nvidia${sep}tensorrt_aot',
            '$cacheDir${sep}nvidia${sep}dispatch_runtime',
          );
    try {
      for (final dir in [aotDir, runtimeDir]) {
        Directory(dir)
          ..createSync(recursive: true)
          ..createTempSync('write_test').deleteSync();
      }
      aot = usable(aotDir);
      runtime = usable(runtimeDir);
      if (aot == null || runtime == null) {
        throw FileSystemException('no ASCII form (8.3 short name)', aotDir);
      }
    } on FileSystemException catch (e) {
      aot = runtime = null;
      warnNoCache(e);
    }
  }
  if (model == null && aot != null) {
    aot = runtime = null;
    warnNoCache('the model path $modelPath has no ASCII form (8.3 short name)');
  }

  final values = {
    nvidiaAotModelPathVariable: model,
    nvidiaAotCacheDirVariable: aot,
    nvidiaRuntimeCacheDirVariable: runtime,
  };
  values.forEach(write);
  log('[litertlm_dart] NVIDIA TensorRT-RTX engine caches: $values');
}

typedef _Str = Pointer<Utf8>;
typedef _WStr = Pointer<Utf16>;

/// libc's environment (Linux).
final class _PosixEnvironment implements NvidiaProcessEnvironment {
  static final _libc = DynamicLibrary.process();
  static final _getenv = _libc
      .lookupFunction<_Str Function(_Str), _Str Function(_Str)>('getenv');
  static final _setenv = _libc
      .lookupFunction<
        Int32 Function(_Str, _Str, Int32),
        int Function(_Str, _Str, int)
      >('setenv');
  static final _unsetenv = _libc
      .lookupFunction<Int32 Function(_Str), int Function(_Str)>('unsetenv');

  @override
  String? operator [](String name) => using((arena) {
    final value = _getenv(name.toNativeUtf8(allocator: arena));
    return value == nullptr ? null : value.toDartString();
  });

  @override
  String? write(String name, String? value) => using((arena) {
    final key = name.toNativeUtf8(allocator: arena);
    final result = value == null
        ? _unsetenv(key)
        : _setenv(key, value.toNativeUtf8(allocator: arena), 1);
    return result == 0
        ? null
        : '${value == null ? 'unsetenv' : 'setenv'} failed';
  });
}

/// The process environment block and the copy ucrtbase.dll keeps, which
/// NVIDIA's libraries read (Windows).
final class _WindowsEnvironment implements NvidiaProcessEnvironment {
  static final _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final _get = _kernel32
      .lookupFunction<
        Uint32 Function(_WStr, _WStr, Uint32),
        int Function(_WStr, _WStr, int)
      >('GetEnvironmentVariableW');
  static final _set = _kernel32
      .lookupFunction<Int32 Function(_WStr, _WStr), int Function(_WStr, _WStr)>(
        'SetEnvironmentVariableW',
      );

  @override
  String? operator [](String name) => using((arena) {
    final key = name.toNativeUtf16(allocator: arena);
    final size = _get(key, nullptr, 0);
    if (size == 0) return null;
    final buffer = arena<Uint16>(size).cast<Utf16>();
    final length = _get(key, buffer, size);
    return length < size ? buffer.toDartString(length: length) : null;
  });

  @override
  String? write(String name, String? value) => using((arena) {
    final key = name.toNativeUtf16(allocator: arena);
    // An empty value takes the variable out of the C runtime's copy.
    final text = (value ?? '').toNativeUtf16(allocator: arena);
    try {
      final putenv = DynamicLibrary.open('ucrtbase.dll')
          .lookupFunction<
            Int32 Function(_WStr, _WStr),
            int Function(_WStr, _WStr)
          >('_wputenv_s');
      if (putenv(key, text) != 0) return '_wputenv_s failed';
    } on ArgumentError catch (e) {
      return '$e';
    }
    // Taking out a variable the block does not have fails, harmlessly.
    return _set(key, value == null ? nullptr : text) != 0 || value == null
        ? null
        : 'SetEnvironmentVariableW failed';
  });
}
