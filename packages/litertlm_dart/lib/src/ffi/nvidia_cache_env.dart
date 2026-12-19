// Where NVIDIA TensorRT-RTX keeps its engine caches: under the engine's
// cacheDir, never next to the model file.
//
// NVIDIA's compiler plugin and dispatch find their caches through process
// environment variables. LiteRT-LM (20a7fbbf,
// runtime/executor/nvidia_mtp_drafter_support.cc, SetDefaultNvidiaCacheLocations)
// first takes back the values it set for the model that loaded before
// (ClearDefaultCacheValues: a value it set that still holds), then, for an NPU
// load on NVIDIA, sets them to `litert_nvidia_tensorrt_aot_cache` and
// `litert_nvidia_dispatch_runtime_cache` in the model file's folder — unless
// the environment names any of them (EnvironmentNamesCacheLocations, which
// also reads two older names), in which case it keeps the environment's.
// So an NPU load on NVIDIA with EngineConfig.cacheDir sets them first, here,
// to `<cacheDir>/nvidia/tensorrt_aot` and `<cacheDir>/nvidia/dispatch_runtime`,
// and the model file as the path that names a cached engine. No native change:
// LiteRT-LM only ever reads them.
//
// Not covered here: from 9fb36391 (upstream 258f40e6) LiteRT-LM also gives
// LiteRT a compiler cache directory for a model compiled on the device for
// the NPU (NVIDIA's JIT path). LiteRT's CompilationCache writes the whole
// re-serialized model there as a new file per entry, in the cacheDir itself
// (not under `<cacheDir>/nvidia`) or, without one, in the model's folder
// when it is writable, with no size limit. ":nocache" turns it off.
//
// Ownership is the process's, not an isolate's: every value this package set
// is recorded in one more variable, [nvidiaCacheOwnerVariable], so another
// isolate (or another load) knows them for its own. A value is this package's
// when it equals the recorded one; LiteRT-LM's own defaults (a cache folder
// under one of its two names, and the model beside it) are LiteRT-LM's; any
// other value is the app's, which is kept, and said once per process in
// release builds. A load without a cacheDir takes this package's values back
// out, so that LiteRT-LM's documented default applies to it, not the previous
// model's locations.
//
// Windows: NVIDIA's libraries open these paths in the process's ANSI code
// page (LiteRT-LM refuses a model path outside ASCII for the same reason), so
// a path outside ASCII goes as its 8.3 short form. A cacheDir that has no
// ASCII form, or cannot be created, keeps no engine cache (rebuilt at every
// load, said in release builds): the cache folders this package set before are
// removed, and only the model path is set, because a variable the environment
// names is what keeps LiteRT-LM from falling back to the model's folder, and a
// model path alone enables no cache. A model path with no ASCII form either is
// not set (and an earlier model's is removed): LiteRT-LM's own ASCII check then
// keeps no cache. Nothing is written outside cacheDir.
//
// A variable that cannot be set is a release-visible warning, never an error
// of the engine's create; only what was set is recorded.
//
// Concurrency: the variables are read by LiteRT-LM during the create that
// follows. Creates in one isolate run one at a time; NVIDIA loads in several
// isolates of one process at once are not serialised here, and must be by
// the app: a lock without native code is not process-wide (Dart's file
// locks are fcntl locks on Linux, which a process holds once for all its
// isolates). LiteRT-LM already requires models loaded at the same time on
// NVIDIA to be the same file (its variables follow the last load).
//
// Package-private.

import 'dart:convert';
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

/// The values this package set, as a JSON object of variable to value: what
/// makes a value this package's in every isolate of the process.
const nvidiaCacheOwnerVariable = 'LITERTLM_DART_NVIDIA_CACHE_OWNED';

/// Set once the app's own values were said, so that they are said once per
/// process.
const nvidiaCacheNoticeVariable = 'LITERTLM_DART_NVIDIA_CACHE_NOTICE';

/// Set once a marker this package does not write was said.
const nvidiaCacheMarkerNoticeVariable =
    'LITERTLM_DART_NVIDIA_CACHE_MARKER_NOTICE';

/// LiteRT-LM's names of the two cache folders it puts beside the model.
const _upstreamAotDirName = 'litert_nvidia_tensorrt_aot_cache';
const _upstreamRuntimeDirName = 'litert_nvidia_dispatch_runtime_cache';

/// What [setNvidiaCacheLocationsIn] did.
enum NvidiaCacheOutcome {
  /// The three variables name locations under cacheDir.
  set,

  /// The environment already named a location of the app's; left as it is.
  keptEnvironment,

  /// No engine cache: cacheDir could not be used (said as a warning).
  noCache,

  /// No cacheDir: this package's values were taken out, LiteRT-LM chooses.
  leftToLiteRtLm,
}

/// The process environment, read and written as NVIDIA's libraries see it.
abstract interface class NvidiaProcessEnvironment {
  /// The value of [name], or null when it has none.
  String? operator [](String name);

  /// Gives [name] the value [value]; null when done, else why not.
  String? set(String name, String value);

  /// Takes [name] out of the environment; null when done, else why not.
  String? remove(String name);
}

/// Replaces the process environment in tests.
@visibleForTesting
NvidiaProcessEnvironment? debugNvidiaProcessEnvironment;

/// Points NVIDIA's engine caches at [cacheDir] for an NPU load of
/// [modelPath] (see this file's header), in the real process environment; a
/// null [cacheDir] takes this package's earlier values back out.
NvidiaCacheOutcome setNvidiaCacheLocations({
  required String modelPath,
  required String? cacheDir,
}) => setNvidiaCacheLocationsIn(
  debugNvidiaProcessEnvironment ?? _processEnvironment(),
  modelPath: modelPath,
  cacheDir: cacheDir,
  operatingSystem: Platform.operatingSystem,
  shortPath: windowsShortPathName,
  // A release build must hear where the caches go when it is not cacheDir.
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
  required String? cacheDir,
  required String operatingSystem,
  required String Function(String path) shortPath,
  required void Function(String message) warn,
  required void Function(String message) log,
}) {
  final windows = operatingSystem == 'windows';
  final sep = windows ? r'\' : '/';
  // What this package set and still holds, in any isolate.
  final recorded = _readOwned(env);
  if (recorded == null && env[nvidiaCacheMarkerNoticeVariable] == null) {
    warn(
      '[litertlm_dart] WARNING: $nvidiaCacheOwnerVariable is not what this '
      'package writes there; it is read as owning nothing.',
    );
    env.set(nvidiaCacheMarkerNoticeVariable, '1');
  }
  final owned = <String, String>{
    for (final MapEntry(:key, :value) in (recorded ?? const {}).entries)
      if (env[key] == value) key: value,
  };

  final current = {
    for (final name in [...nvidiaCacheVariables, ...nvidiaOlderCacheVariables])
      if (env[name] case final value? when value.isNotEmpty) name: value,
  };
  final upstream = _upstreamDefaults(current, sep);
  final apps = [
    for (final MapEntry(key: name, value: value) in current.entries)
      if (owned[name] != value && !upstream.contains(name)) name,
  ];
  if (apps.isEmpty && upstream.isNotEmpty && cacheDir != null) {
    warn(
      '[litertlm_dart] NVIDIA TensorRT-RTX: replacing the cache locations '
      'LiteRT-LM set beside an earlier model loaded without a cacheDir '
      '(${[for (final n in upstream) current[n]].join(', ')}): this load '
      'uses $cacheDir when it can, and keeps no engine cache otherwise.',
    );
  }
  if (apps.isNotEmpty) {
    final message =
        '[litertlm_dart] NVIDIA TensorRT-RTX: the environment sets '
        '${apps.join(', ')}, so its engine caches go where the app said, not '
        'under the engine\'s cacheDir.';
    if (env[nvidiaCacheNoticeVariable] == null) {
      warn(message);
      env.set(nvidiaCacheNoticeVariable, '1');
    } else {
      log(message);
    }
    return NvidiaCacheOutcome.keptEnvironment;
  }

  /// Makes this package's variables exactly [wanted]: sets each, takes out
  /// every owned one not in it, records what holds.
  void apply(Map<String, String> wanted) {
    for (final name in owned.keys.toList()) {
      if (wanted.containsKey(name)) continue;
      if (env.remove(name) case final error?) {
        warn('[litertlm_dart] WARNING: could not remove $name: $error');
      } else {
        owned.remove(name);
      }
    }
    for (final MapEntry(key: name, value: value) in wanted.entries) {
      if (env.set(name, value) case final error?) {
        warn(
          '[litertlm_dart] WARNING: NVIDIA TensorRT-RTX: could not set $name '
          '($error); NVIDIA\'s libraries go without it.',
        );
        // A value of this package's left there would read as the app's:
        // taken out, else kept as ours for the next call to clean.
        if (owned.containsKey(name) && env.remove(name) == null) {
          owned.remove(name);
        }
      } else {
        owned[name] = value;
      }
    }
    final error = owned.isEmpty
        ? env.remove(nvidiaCacheOwnerVariable)
        : env.set(nvidiaCacheOwnerVariable, jsonEncode(owned));
    if (error != null) {
      warn(
        '[litertlm_dart] WARNING: could not record which NVIDIA cache '
        'variables litertlm_dart set ($error).',
      );
    }
  }

  if (cacheDir == null) {
    apply(const {});
    return NvidiaCacheOutcome.leftToLiteRtLm;
  }

  bool ascii(String s) => s.codeUnits.every((c) => c < 0x80);
  // The form NVIDIA's libraries can open: as it is, else (Windows, outside
  // ASCII) its short form, else null.
  String? usable(String path) {
    if (!windows || ascii(path)) return path;
    final short = shortPath(path);
    return short.isNotEmpty && ascii(short) ? short : null;
  }

  // Only this model's path (when it has a usable form): it keeps LiteRT-LM
  // from choosing the model's folder, and alone it enables no cache. Spelt
  // so that it never equals the plain path LiteRT-LM records for a load
  // without a cacheDir ([nvidiaModelPathSpelling]).
  Map<String, String> modelOnly() => {
    nvidiaAotModelPathVariable: ?switch (usable(modelPath)) {
      final path? => nvidiaModelPathSpelling(path, sep),
      null => null,
    },
  };

  // Sentinel cacheDir values (':nocache', ':memory') mean "keep no cache",
  // never a literal directory name (valid on Linux/macOS).
  if (cacheDir == ':nocache' || cacheDir == ':memory') {
    apply(modelOnly());
    return NvidiaCacheOutcome.noCache;
  }
  final aot = '$cacheDir${sep}nvidia${sep}tensorrt_aot';
  final runtime = '$cacheDir${sep}nvidia${sep}dispatch_runtime';
  try {
    Directory(aot).createSync(recursive: true);
    Directory(runtime).createSync(recursive: true);
  } on FileSystemException catch (e) {
    warn(
      '[litertlm_dart] WARNING: NVIDIA TensorRT-RTX keeps no engine cache: '
      '$cacheDir${sep}nvidia could not be created ($e), so the engines are '
      'rebuilt at every load.',
    );
    apply(modelOnly());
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
    apply(modelOnly());
    return NvidiaCacheOutcome.noCache;
  }
  apply({
    ...modelOnly(),
    nvidiaAotCacheDirVariable: aotDir,
    nvidiaRuntimeCacheDirVariable: runtimeDir,
  });
  log(
    '[litertlm_dart] NVIDIA TensorRT-RTX keeps its engine caches in $aotDir '
    'and $runtimeDir.',
  );
  return NvidiaCacheOutcome.set;
}

/// The values this package recorded ([nvidiaCacheOwnerVariable]): none when
/// unset, null when it holds something this package does not write.
Map<String, String>? _readOwned(NvidiaProcessEnvironment env) {
  final raw = env[nvidiaCacheOwnerVariable];
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map || decoded.values.any((v) => v is! String)) {
      return null;
    }
    return {
      for (final MapEntry(:key, :value) in decoded.entries) '$key': '$value',
    };
  } on FormatException {
    return null;
  }
}

/// [path] spelt with a `.` segment before its file name (`/a/./m.litertlm`,
/// `C:\a\.\m.litertlm`): the same file for NVIDIA's compiler plugin,
/// which resolves it (`realpath`, on Windows `GetFinalPathNameByHandleA`,
/// LiteRT a5d835ce `compiler_plugin.cc` BuildAotCacheKey, `windows_compat.h`),
/// but never the string LiteRT-LM recorded for a load of the same file
/// without a cacheDir, which its ClearDefaultCacheValues would otherwise
/// unset (nvidia_mtp_drafter_support.cc) and leave the load with no model
/// path: no AOT lookup, no weight store.
String nvidiaModelPathSpelling(String path, String sep) {
  // Win32 does not normalise `.` in a `\\?\` path, so NVIDIA's resolution
  // of the spelled path would fail: such a path is left as it is.
  if (path.startsWith(r'\\?\')) return path;
  final i = path.lastIndexOf(RegExp(r'[\\/]'));
  return i < 0
      ? '.$sep$path'
      : '${path.substring(0, i + 1)}.${path[i]}${path.substring(i + 1)}';
}

/// The names among [current] whose values are LiteRT-LM's own defaults: a
/// cache folder under one of its two names, and a model path in the folder
/// that holds that folder.
Set<String> _upstreamDefaults(Map<String, String> current, String sep) {
  String parentOf(String path) {
    final i = path.lastIndexOf(RegExp(r'[\\/]'));
    return i < 0 ? '' : path.substring(0, i);
  }

  bool named(String? path, String name) =>
      path != null && (path.endsWith('/$name') || path.endsWith('\\$name'));
  final aot = current[nvidiaAotCacheDirVariable];
  final runtime = current[nvidiaRuntimeCacheDirVariable];
  final model = current[nvidiaAotModelPathVariable];
  // LiteRT-LM sets the three together, for one model's folder: only that
  // whole group is its own; a lone folder of its name is the app's.
  if (model == null ||
      !named(aot, _upstreamAotDirName) ||
      !named(runtime, _upstreamRuntimeDirName) ||
      parentOf(aot!) != parentOf(model) ||
      parentOf(runtime!) != parentOf(model)) {
    return const {};
  }
  return {
    nvidiaAotCacheDirVariable,
    nvidiaRuntimeCacheDirVariable,
    nvidiaAotModelPathVariable,
  };
}

NvidiaProcessEnvironment _processEnvironment() =>
    Platform.isWindows ? _WindowsEnvironment() : _PosixEnvironment();

/// libc's `getenv` / `setenv` / `unsetenv` (Linux): what NVIDIA's libraries
/// read.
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
  String? set(String name, String value) {
    try {
      final setenv = _libc
          .lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Int32),
            int Function(Pointer<Utf8>, Pointer<Utf8>, int)
          >('setenv');
      return using(
        (arena) =>
            setenv(
                  name.toNativeUtf8(allocator: arena),
                  value.toNativeUtf8(allocator: arena),
                  1,
                ) ==
                0
            ? null
            : 'setenv failed',
      );
    } on Object catch (e) {
      return '$e';
    }
  }

  @override
  String? remove(String name) {
    try {
      final unsetenv = _libc
          .lookupFunction<
            Int32 Function(Pointer<Utf8>),
            int Function(Pointer<Utf8>)
          >('unsetenv');
      return using(
        (arena) => unsetenv(name.toNativeUtf8(allocator: arena)) == 0
            ? null
            : 'unsetenv failed',
      );
    } on Object catch (e) {
      return '$e';
    }
  }
}

/// The process environment block (`Get`/`SetEnvironmentVariableW`) and the
/// copy of the C runtime DLLs share (ucrtbase.dll `_wputenv_s`), which
/// NVIDIA's /MD libraries read — as LiteRT-LM's own SetEnvironmentValue
/// writes both. A value counts as set only when both took it.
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
      return n == 0 || n >= size ? null : buffer.toDartString(length: n);
    });
  }

  @override
  String? set(String name, String value) => _write(name, value);

  @override
  String? remove(String name) => _write(name, null);

  /// Both copies; a null [value] takes [name] out.
  String? _write(String name, String? value) {
    try {
      final setVariable = _kernel32
          .lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
            int Function(Pointer<Utf16>, Pointer<Utf16>)
          >('SetEnvironmentVariableW');
      return using(
        (arena) => nvidiaWindowsWrite(
          name,
          value,
          previous: this[name],
          setBlock: (n, v) =>
              setVariable(
                n.toNativeUtf16(allocator: arena),
                v == null ? nullptr : v.toNativeUtf16(allocator: arena),
              ) !=
              0,
          putUcrt: (n, v) {
            final DynamicLibrary ucrt;
            try {
              ucrt = DynamicLibrary.open('ucrtbase.dll');
            } on Object catch (e) {
              return 'ucrtbase.dll did not open ($e), so the copy of the '
                  "environment NVIDIA's libraries read cannot be changed";
            }
            final putenv = ucrt
                .lookupFunction<
                  Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
                  int Function(Pointer<Utf16>, Pointer<Utf16>)
                >('_wputenv_s');
            // An empty value takes the variable out of the C runtime's copy.
            return putenv(
                      n.toNativeUtf16(allocator: arena),
                      (v ?? '').toNativeUtf16(allocator: arena),
                    ) ==
                    0
                ? null
                : '_wputenv_s failed';
          },
        ),
      );
    } on Object catch (e) {
      return '$e';
    }
  }
}

/// Writes [value] (null: takes [name] out) to the Windows process block
/// ([setBlock]) and then to the C runtime copy DLLs share ([putUcrt]); null
/// when both took it. When the C runtime copy fails, the process block goes
/// back to [previous], its value before: one copy only would read as the
/// app's to a later load.
@visibleForTesting
String? nvidiaWindowsWrite(
  String name,
  String? value, {
  required String? previous,
  required bool Function(String name, String? value) setBlock,
  required String? Function(String name, String? value) putUcrt,
}) {
  if (!setBlock(name, value)) return 'SetEnvironmentVariableW failed';
  final error = putUcrt(name, value);
  if (error == null) return null;
  if (!setBlock(name, previous)) {
    return '$error, and the process block could not be set back';
  }
  return error;
}
