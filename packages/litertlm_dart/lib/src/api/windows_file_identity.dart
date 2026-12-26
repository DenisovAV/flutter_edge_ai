// Native only, Windows: the identity LiteRT-LM gives a LoRA adapter file.
import 'dart:ffi';
import 'dart:io'
    show FileStat, FileSystemEntityType, FileSystemException, OSError;

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart' show visibleForTesting;

/// What `GetFileInformationByHandle` reports for an open file: the fields
/// LiteRT-LM's `GetScopedLoraKey` keys an adapter by on Windows (volume
/// serial number, file index, size), and nothing else.
typedef WindowsFileInformation = ({
  int volumeSerialNumber,
  int fileIndexHigh,
  int fileIndexLow,
  int fileSizeHigh,
  int fileSizeLow,
});

/// Reads [path]'s [WindowsFileInformation]: null when there is no file there;
/// throws [FileSystemException] on any other failure.
typedef WindowsFileInformationReader =
    WindowsFileInformation? Function(String path);

/// The key LiteRT-LM's `GetScopedLoraKey` gives the file at [path] on
/// Windows (`vol:<serial>:idx:<high>:<low>:size:<high>:<low>`), read with
/// [read]: null when there is no file there. LiteRT-LM keys no time on
/// Windows, so a file whose creation or modification time changes keeps its
/// key, and another file of the same size has its own.
String? windowsFileKey(
  String path, {
  WindowsFileInformationReader read = readWindowsFileInformation,
}) {
  final info = read(path);
  if (info == null) return null;
  return 'vol:${info.volumeSerialNumber}'
      ':idx:${info.fileIndexHigh}:${info.fileIndexLow}'
      ':size:${info.fileSizeHigh}:${info.fileSizeLow}';
}

const _fileReadAttributes = 0x80;
const _fileShareAll = 0x1 | 0x2 | 0x4; // READ | WRITE | DELETE
const _openExisting = 3;
const _invalidHandle = -1;

/// `sizeof(BY_HANDLE_FILE_INFORMATION)` and the offsets of the fields read.
const _infoSize = 52;
const _volumeOffset = 28;
const _sizeHighOffset = 32;
const _sizeLowOffset = 36;
const _indexHighOffset = 44;
const _indexLowOffset = 48;

final _kernel32 = DynamicLibrary.open('kernel32.dll');

final _createFile = _kernel32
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

final _getFileInformation = _kernel32
    .lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint8>),
      int Function(int, Pointer<Uint8>)
    >('GetFileInformationByHandle');

final _closeHandle = _kernel32
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

final _getLastError = _kernel32
    .lookupFunction<Uint32 Function(), int Function()>(
      'GetLastError',
      isLeaf: true,
    );

/// [WindowsFileInformationReader] over kernel32: opens [path] for its
/// attributes only, sharing read, write and delete (so neither the app nor
/// LiteRT-LM is blocked), and reads it with `GetFileInformationByHandle`.
///
/// Whether a failed open means "no file" is asked of the file system again,
/// not read from `GetLastError`: the Dart VM may reset the last error between
/// two FFI calls (a missing file read as error 0 on windows-latest), so its
/// code is reported, never decided on.
@visibleForTesting
WindowsFileInformation? readWindowsFileInformation(String path) {
  // Every function is looked up before the first call.
  final (createFile, getInformation, closeHandle, getLastError) = (
    _createFile,
    _getFileInformation,
    _closeHandle,
    _getLastError,
  );
  final name = path.toNativeUtf16();
  final info = calloc<Uint8>(_infoSize);
  try {
    final handle = createFile(
      name,
      _fileReadAttributes,
      _fileShareAll,
      nullptr,
      _openExisting,
      0,
      0,
    );
    if (handle == _invalidHandle) {
      final error = getLastError();
      // A file created between the open and this stat is an error here,
      // which refuses more, never less.
      if (FileStat.statSync(path).type == FileSystemEntityType.notFound) {
        return null;
      }
      throw FileSystemException(
        'Cannot open the LoRA adapter to read its identity',
        path,
        OSError('CreateFileW failed (last error as read)', error),
      );
    }
    try {
      if (getInformation(handle, info) == 0) {
        throw FileSystemException(
          'Cannot read the LoRA adapter\'s identity',
          path,
          OSError(
            'GetFileInformationByHandle failed (last error as read)',
            getLastError(),
          ),
        );
      }
    } finally {
      // A failed close of a handle opened for attributes only leaves nothing
      // to undo.
      closeHandle(handle);
    }
    int field(int offset) => (info + offset).cast<Uint32>().value;
    return (
      volumeSerialNumber: field(_volumeOffset),
      fileIndexHigh: field(_indexHighOffset),
      fileIndexLow: field(_indexLowOffset),
      fileSizeHigh: field(_sizeHighOffset),
      fileSizeLow: field(_sizeLowOffset),
    );
  } finally {
    calloc.free(info);
    malloc.free(name);
  }
}
