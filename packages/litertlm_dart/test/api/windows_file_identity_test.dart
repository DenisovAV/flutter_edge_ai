// The Windows identity of a LoRA adapter file, as LiteRT-LM's
// GetScopedLoraKey builds it: the key from what GetFileInformationByHandle
// reports (every platform, through a fake reader), and on Windows the real
// kernel32 read: a creation time set with SetFileTime keeps the key, another
// file of the same size has its own.
@TestOn('vm')
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/src/api/windows_file_identity.dart';
import 'package:test/test.dart';

void main() {
  test('the key is the volume, the file index and the size, as LiteRT-LM '
      'writes it', () {
    WindowsFileInformation? read(String path) => switch (path) {
      'a' => (
        volumeSerialNumber: 7,
        fileIndexHigh: 1,
        fileIndexLow: 2,
        fileSizeHigh: 0,
        fileSizeLow: 9,
      ),
      'b' => (
        volumeSerialNumber: 7,
        fileIndexHigh: 1,
        fileIndexLow: 3,
        fileSizeHigh: 0,
        fileSizeLow: 9,
      ),
      'c' => (
        volumeSerialNumber: 8,
        fileIndexHigh: 1,
        fileIndexLow: 2,
        fileSizeHigh: 0,
        fileSizeLow: 9,
      ),
      'd' => (
        volumeSerialNumber: 7,
        fileIndexHigh: 1,
        fileIndexLow: 2,
        fileSizeHigh: 1,
        fileSizeLow: 9,
      ),
      _ => null,
    };
    expect(windowsFileKey('a', read: read), 'vol:7:idx:1:2:size:0:9');
    expect({
      for (final p in ['a', 'b', 'c', 'd']) windowsFileKey(p, read: read),
    }, hasLength(4));
    expect(windowsFileKey('missing', read: read), isNull);
  });

  group('kernel32', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('lora_identity'));
    tearDown(() => dir.deleteSync(recursive: true));

    String file(String name, List<int> bytes) {
      final path = '${dir.path}\\$name';
      File(path).writeAsBytesSync(bytes);
      return path;
    }

    test('a creation time set with SetFileTime keeps the key; so does a '
        'modification time and an in-place rewrite of the same size', () {
      final path = file('adapter.tflite', [1, 2, 3]);
      final before = windowsFileKey(path);
      expect(before, isNotNull);
      final created = File(path).statSync().changed;
      _setCreationTime(path, DateTime(2020));
      expect(File(path).statSync().changed, isNot(created));
      expect(windowsFileKey(path), before);
      File(path).setLastModifiedSync(DateTime(2021));
      File(path).writeAsBytesSync([4, 5, 6]);
      expect(windowsFileKey(path), before);
    });

    test('another file of the same size has its own key, and another size '
        'changes it', () {
      final a = file('a.tflite', [1, 2, 3]);
      final b = file('b.tflite', [1, 2, 3]);
      final key = windowsFileKey(a);
      expect(windowsFileKey(b), isNot(key));
      File(a).writeAsBytesSync([1, 2, 3, 4]);
      expect(windowsFileKey(a), isNot(key));
    });

    test('a hard link has the file\'s key; the volume is the one Windows '
        'reports for the drive', () {
      final a = file('a.tflite', [1, 2, 3]);
      final link = '${dir.path}\\link.tflite';
      final made = Process.runSync('cmd', ['/c', 'mklink', '/H', link, a]);
      expect(made.exitCode, 0, reason: '${made.stdout}${made.stderr}');
      expect(windowsFileKey(link), windowsFileKey(a));
      final info = readWindowsFileInformation(a)!;
      expect(info.volumeSerialNumber, _volumeSerial(a));
    });

    test('a missing file is null; a file that cannot be opened is an error, '
        'not a missing one', () {
      expect(windowsFileKey('${dir.path}\\none.tflite'), isNull);
      expect(windowsFileKey('${dir.path}\\no_dir\\none.tflite'), isNull);
      // A directory cannot be opened without FILE_FLAG_BACKUP_SEMANTICS.
      expect(
        () => windowsFileKey(dir.path),
        throwsA(isA<FileSystemException>()),
      );
    });
  }, testOn: 'windows');
}

/// Sets only [path]'s creation time, as SetFileTime does with null access
/// and write times.
void _setCreationTime(String path, DateTime time) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final createFile = kernel32
      .lookupFunction<
        IntPtr Function(
          Pointer<Utf16>,
          Uint32,
          Uint32,
          Pointer<Void>,
          Uint32,
          Uint32,
          IntPtr,
        ),
        int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
      >('CreateFileW');
  final setFileTime = kernel32
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint64>, Pointer<Void>, Pointer<Void>),
        int Function(int, Pointer<Uint64>, Pointer<Void>, Pointer<Void>)
      >('SetFileTime');
  final closeHandle = kernel32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final name = path.toNativeUtf16();
  final created = calloc<Uint64>()
    // FILETIME: 100 ns intervals since 1601-01-01 UTC.
    ..value = (time.toUtc().microsecondsSinceEpoch + 11644473600000000) * 10;
  try {
    // FILE_WRITE_ATTRIBUTES, share read/write/delete, OPEN_EXISTING.
    final handle = createFile(name, 0x100, 0x7, nullptr, 3, 0, 0);
    expect(handle, isNot(-1), reason: 'CreateFileW($path)');
    try {
      expect(setFileTime(handle, created, nullptr, nullptr), isNot(0));
    } finally {
      closeHandle(handle);
    }
  } finally {
    calloc
      ..free(created)
      ..free(name);
  }
}

/// The serial number GetVolumeInformationW reports for [path]'s drive.
int _volumeSerial(String path) {
  final getVolumeInformation = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Int32 Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          Uint32,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Utf16>,
          Uint32,
        ),
        int Function(
          Pointer<Utf16>,
          Pointer<Utf16>,
          int,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Utf16>,
          int,
        )
      >('GetVolumeInformationW');
  final root = '${File(path).absolute.path.substring(0, 2)}\\'.toNativeUtf16();
  final serial = calloc<Uint32>();
  try {
    expect(
      getVolumeInformation(
        root,
        nullptr,
        0,
        serial,
        nullptr,
        nullptr,
        nullptr,
        0,
      ),
      isNot(0),
    );
    return serial.value;
  } finally {
    calloc.free(serial);
    malloc.free(root);
  }
}
