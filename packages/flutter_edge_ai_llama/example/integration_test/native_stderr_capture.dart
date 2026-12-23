// llama.cpp writes its log (model buffers, tensors moved off HTP0) to the
// process's stderr, which Android discards and llamadart does not forward to
// the LlamaLogging handler. This points fd 2 at a file, so a device test can
// read what llama.cpp printed.
import 'dart:ffi';
import 'dart:io';

typedef _CreatC = Int32 Function(Pointer<Uint8>, Uint32);
typedef _Creat = int Function(Pointer<Uint8>, int);
typedef _Dup2C = Int32 Function(Int32, Int32);
typedef _Dup2 = int Function(int, int);
typedef _MallocC = Pointer<Uint8> Function(IntPtr);
typedef _Malloc = Pointer<Uint8> Function(int);
typedef _FreeC = Void Function(Pointer<Uint8>);
typedef _Free = void Function(Pointer<Uint8>);

/// The process's stderr, redirected to a file from [start] on.
final class NativeStderrCapture {
  NativeStderrCapture._(this._file);

  final File _file;
  int _read = 0;

  /// Points fd 2 at a new file under [directory]; throws when the C library
  /// refuses.
  static NativeStderrCapture start(Directory directory) {
    final file = File('${directory.path}/native_stderr.log');
    final libc = DynamicLibrary.open('libc.so');
    final creat = libc.lookupFunction<_CreatC, _Creat>('creat');
    final dup2 = libc.lookupFunction<_Dup2C, _Dup2>('dup2');
    final malloc = libc.lookupFunction<_MallocC, _Malloc>('malloc');
    final free = libc.lookupFunction<_FreeC, _Free>('free');
    final bytes = file.path.codeUnits;
    final path = malloc(bytes.length + 1);
    try {
      for (var i = 0; i < bytes.length; i++) {
        path[i] = bytes[i];
      }
      path[bytes.length] = 0;
      final fd = creat(path, 420); // 0644
      if (fd < 0) throw StateError('creat(${file.path}) failed');
      if (dup2(fd, 2) < 0) throw StateError('dup2 to stderr failed');
    } finally {
      free(path);
    }
    return NativeStderrCapture._(file);
  }

  /// The lines written since the previous call.
  List<String> takeLines() {
    final all = _file.readAsStringSync();
    final fresh = all.substring(_read.clamp(0, all.length));
    _read = all.length;
    return fresh.split('\n');
  }
}

typedef _SetenvC = Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Int32);
typedef _Setenv = int Function(Pointer<Uint8>, Pointer<Uint8>, int);

/// Sets [name] to [value] in the C environment (`setenv`, overwriting), for
/// variables native code reads, such as `GGML_HEXAGON_PROFILE`, which
/// llama.cpp reads once when the Hexagon backend registers.
void setNativeEnvironment(String name, String value) {
  final libc = DynamicLibrary.open('libc.so');
  final setenv = libc.lookupFunction<_SetenvC, _Setenv>('setenv');
  final malloc = libc.lookupFunction<_MallocC, _Malloc>('malloc');
  final free = libc.lookupFunction<_FreeC, _Free>('free');
  Pointer<Uint8> cString(String s) {
    final bytes = s.codeUnits;
    final p = malloc(bytes.length + 1);
    for (var i = 0; i < bytes.length; i++) {
      p[i] = bytes[i];
    }
    p[bytes.length] = 0;
    return p;
  }

  final n = cString(name);
  final v = cString(value);
  try {
    if (setenv(n, v, 1) != 0) throw StateError('setenv($name) failed');
  } finally {
    free(n);
    free(v);
  }
}
